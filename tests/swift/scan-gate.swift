// A blocked scan request must be presented — even when a scan is on screen.
//
// Build (from repo root):
//   swiftc tests/swift/scan-gate.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
//       -import-objc-header app/bz.h -parse-as-library \
//       -swift-version 6 -default-isolation MainActor \
//       -target arm64-apple-macos14.0 -L target/release -lsmarttree \
//       -framework DiskArbitration -framework IOKit -framework Security \
//       -o .build/scan-gate-tests
//   .build/scan-gate-tests
//
// Report: "I click Macintosh HD but it does not scan or do anything. The app
// opened and scanned Applications first… After I turned scan-at-launch off and
// reopened, the same click showed me the Full Disk Access card, and 'Scan
// without it' worked."
//
// That pair is the whole defect. `requestScan` refuses a whole-disk request
// without FDA, sets `needsFDA`, and returns — but the card that asks the
// question was only rendered inside `if model.tree == nil`. With a finished
// tree on screen (scan Applications, then ask for the disk) the state was set
// and nothing was drawn: the click did nothing and said nothing. The same shape
// hid the sandboxed build's "that folder gave no access" card, which is reached
// the same way — a pick made while a finished scan is showing.
//
// What this pins:
//   1. `ScanOverlay`'s precedence, and that both gate states report they cover
//      a scan (`isCovering`) — the question the window asks to decide whether
//      to draw the cover at all.
//   2. The window's cover condition consults it, so a gate is no longer
//      reachable only from the empty state.
//   3. Both cards can be dismissed, so a gate that interrupts a finished scan
//      can be backed out of and the tree returned to.
//   4. Starting a scan retires the pending question, and the model's own
//      "could not hold the grant" flag does not survive a scan that got one.
//   5. The AppKit views under a cover take no pointer or key input, and the
//      hover they had already put on screen is dropped when the cover appears
//      (AppKit does not occlusion-test tracking areas).
//
// Sources are read comment-stripped and scoped to the function that owns the
// behaviour, like tests/swift/fda-grant.swift: ContentView is a SwiftUI view,
// and the claim is about wiring no typecheck can see.

import AppKit

var failed = 0
var passed = 0

func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        passed += 1
        print("PASS \(name)")
    } else {
        failed += 1
        print("FAIL \(name)\(detail.isEmpty ? "" : ": \(detail)")")
    }
}

/// The source with `//` and `/* */` comments removed.
///
/// Required for positive assertions: a comment that merely names the symbol
/// must not satisfy a check about what the code does.
func strippingComments(_ source: String) -> String {
    var out = ""
    var i = source.startIndex
    var inLine = false, inBlock = false, inString = false
    while i < source.endIndex {
        let c = source[i]
        let next = source.index(after: i)
        let pair = source[i..<min(next, source.endIndex)]
        if inLine {
            if c == "\n" { inLine = false; out.append(c) }
        } else if inBlock {
            if pair.hasPrefix("*/") {
                inBlock = false
                i = source.index(i, offsetBy: 1)
            }
        } else if inString {
            out.append(c)
            if c == "\\" {
                if next < source.endIndex {
                    out.append(source[next])
                    i = next
                }
            } else if c == "\"" {
                inString = false
            }
        } else if pair.hasPrefix("//") {
            inLine = true
            i = source.index(i, offsetBy: 1)
        } else if pair.hasPrefix("/*") {
            inBlock = true
            i = source.index(i, offsetBy: 1)
        } else {
            out.append(c)
            if c == "\"" { inString = true }
        }
        i = source.index(after: i)
    }
    return out
}

/// One declaration's body, from its signature to its matching closing brace.
///
/// Scoping an assertion to the declaration that owns the behaviour is what
/// makes it mean something: the same symbol appears elsewhere in the file, so a
/// whole-file search cannot say *where* it is used.
func body(startingAt signature: String, in code: String) -> String {
    guard let start = code.range(of: signature),
          let open = code.range(of: "{", range: start.upperBound..<code.endIndex) else {
        return ""
    }
    var depth = 0
    var i = open.lowerBound
    while i < code.endIndex {
        let c = code[i]
        if c == "{" {
            depth += 1
        } else if c == "}" {
            depth -= 1
            if depth == 0 { return String(code[start.lowerBound...i]) }
        }
        i = code.index(after: i)
    }
    return ""
}

/// The real engine's answer for a directory, so the views below lay out the
/// tree the app lays out — not a stand-in shape.
func scanTree(_ path: String) -> Tree? {
    guard let handle = bz_scan_start(path) else { return nil }
    var done: Int32 = 0
    var files: UInt64 = 0, dirs: UInt64 = 0, bytes: UInt64 = 0
    let deadline = Date().addingTimeInterval(30)
    while Date() < deadline {
        bz_progress(handle, &files, &dirs, &bytes, &done)
        if done != 0 { break }
        usleep(2000)
    }
    guard done != 0, let tree = Tree(handle: handle) else {
        bz_free(handle)
        return nil
    }
    return tree
}

@main
enum ScanGateTests {
    static func main() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        // --- 1. The gate is a surface in its own right -------------------------
        //
        // The two states the window may be covering itself with because a scan
        // request was blocked. `isCovering` is what tells the window to draw
        // them over a finished tree; an empty-state-only presentation is the
        // defect, so a gate that reports false here would put the click back in
        // the silent state it was reported in.
        let fda = ScanOverlay(scanning: false, needsFDA: true, needsFolderAccess: false)
        check("the FDA question is the FDA surface", fda == .fullDiskAccess)
        check("the FDA question covers a scan that is already on screen", fda.isCovering)

        let folder = ScanOverlay(scanning: false, needsFDA: false, needsFolderAccess: true)
        check("a refused pick is the folder surface", folder == .folderAccess)
        check("a refused pick covers a scan that is already on screen", folder.isCovering)

        // One question at a time: the FDA request holds a specific target, so it
        // must win over a report about an earlier pick.
        check("the FDA question outranks a folder report",
              ScanOverlay(scanning: false, needsFDA: true, needsFolderAccess: true) == .fullDiskAccess)

        // A running scan wins over a stale gate: the answer is already a scan.
        let running = ScanOverlay(scanning: true, needsFDA: true, needsFolderAccess: true)
        check("a running scan is the surface", running == .progress)
        check("a running scan is itself a cover", running.isCovering)

        // Nothing pending: the empty window offers the scan targets as before.
        let idle = ScanOverlay(scanning: false, needsFDA: false, needsFolderAccess: false)
        check("nothing pending is the idle surface", idle == .idle)
        check("the idle surface covers nothing", !idle.isCovering)

        // --- 2. The window asks the gate whether to cover a live tree ----------
        let contentPath = root.appendingPathComponent("app/ContentView.swift")
        let rawContent = (try? String(contentsOf: contentPath, encoding: .utf8)) ?? ""
        check("ContentView.swift was read", !rawContent.isEmpty, contentPath.path)
        let content = strippingComments(rawContent)

        check("the window covers itself when a gate needs one [structural]",
              content.contains("model.tree == nil || scanOverlay.isCovering"),
              "a gate drawn only in the empty state swallows a request made over a tree")
        check("the covered surface is chosen from the gate state [structural]",
              content.contains("switch scanOverlay"))
        check("the model's refused-grant flag is presented by the same state [structural]",
              content.contains("needsFolderChosen || model.needsFolderBeforeScan"),
              "startScan's needsFolderBeforeScan must reach the card, not only the empty window")

        // --- 3. A gate can be backed out of, and a start retires it ------------
        let fdaCard = body(startingAt: "private var fdaOverlay: some View", in: content)
        let folderCard = body(startingAt: "private var folderChoiceOverlay: some View", in: content)
        check("the FDA card was found [structural]", !fdaCard.isEmpty)
        check("the folder card was found [structural]", !folderCard.isEmpty)
        check("the FDA card can be dismissed [structural]",
              fdaCard.contains("Button(\"Cancel\") { dismissScanGate() }"),
              "an interrupt over a finished scan must be refusable")
        check("the folder card can be dismissed [structural]",
              folderCard.contains("Button(\"Cancel\") { dismissScanGate() }"),
              "an interrupt over a finished scan must be refusable")

        let request = body(startingAt: "private func requestScan(", in: content)
        check("requestScan's body was found [structural]", !request.isEmpty)
        check("starting a scan goes through the one owner [structural]",
              request.contains("beginScan(path)"),
              "the request must be retired when the scan it authorized starts")
        let begin = body(startingAt: "private func beginScan(", in: content)
        check("beginScan's body was found [structural]", !begin.isEmpty)
        check("starting a scan drops the pending gate [structural]",
              begin.contains("dismissScanGate()"),
              "a stale card would reappear over the scan that answered it")
        // Dismissing must clear every flag the gate was raised from. The model
        // flag is the trap: clearing only the view's own state would leave the
        // card up forever, because `scanOverlay` reads that flag too.
        let dismiss = body(startingAt: "private func dismissScanGate(", in: content)
        check("dismissScanGate's body was found [structural]", !dismiss.isEmpty)
        for flag in ["needsFDA = false", "pendingScanPath = nil",
                     "needsFolderChosen = false", "model.needsFolderBeforeScan = false"] {
            check("dismissing the gate clears \(flag) [structural]",
                  dismiss.contains(flag),
                  "a flag the gate reads must not outlive the dismissal")
        }

        // `needsFolderBeforeScan` is raised by the model itself, and the card is
        // now visible whenever it is true — so the model must clear it when a
        // scan actually starts, or the card would cover that scan's own tree.
        let modelPath = root.appendingPathComponent("app/Model.swift")
        let model = strippingComments((try? String(contentsOf: modelPath, encoding: .utf8)) ?? "")
        check("Model.swift was read", !model.isEmpty, modelPath.path)
        let startScan = body(startingAt: "func startScan(path: String? = nil)", in: model)
        check("startScan's body was found [structural]", !startScan.isEmpty)
        check("a started scan clears the refused-grant flag [structural]",
              startScan.contains("needsFolderBeforeScan = false"))
        check("a failed grant still raises the refused-grant flag [structural]",
              startScan.contains("needsFolderBeforeScan = true"),
              "the card must still appear when the grant genuinely cannot be held")

        // --- 4. The views under the cover take no input ------------------------
        //
        // Reported next: with the FDA card over a finished Applications scan,
        // moving the pointer kept lighting tiles under the card, showing the
        // map's tooltip on top of it and writing a hover path into the status
        // bar — and the covered map kept taking keys, so Return could re-root
        // the tree behind the question. A cover is another view's pixels:
        // AppKit does not occlusion-test tracking areas, so "covered" has to be
        // passed down. The map and the rings are checked by executing the real
        // views against a real scan.
        let fixture = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scan-gate-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.removeItem(at: fixture)
        try? FileManager.default.createDirectory(at: fixture.appendingPathComponent("A"),
                                                withIntermediateDirectories: true)
        try? String(repeating: "x", count: 200_000)
            .write(to: fixture.appendingPathComponent("A/big.bin"), atomically: true, encoding: .utf8)
        try? "y".write(to: fixture.appendingPathComponent("small.txt"),
                       atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: fixture) }

        if let tree = scanTree(fixture.path) {
            let box = NSRect(x: 0, y: 0, width: 900, height: 600)
            let hoverModel = ScanModel()
            hoverModel.tree = tree

            let map = TreemapNSView(frame: box)
            map.model = hoverModel
            map.relayout()
            _ = map.hover(at: CGPoint(x: box.midX, y: box.midY))
            check("the map follows the pointer while it is visible", hoverModel.hovered != nil)
            map.setCovered(true)
            check("covering the map drops the hover it put on screen", hoverModel.hovered == nil)
            _ = map.hover(at: CGPoint(x: 120, y: 120))
            check("a covered map no longer follows the pointer", hoverModel.hovered == nil)
            map.setCovered(false)
            _ = map.hover(at: CGPoint(x: box.midX, y: box.midY))
            check("the map follows the pointer again once the cover is gone",
                  hoverModel.hovered != nil)

            hoverModel.hovered = nil
            let rings = SunburstNSView(frame: box)
            rings.model = hoverModel
            rings.relayout()
            _ = rings.hover(at: CGPoint(x: box.midX + 100, y: box.midY))
            check("the rings follow the pointer while they are visible", hoverModel.hovered != nil)
            rings.setCovered(true)
            check("covering the rings drops the hover they put on screen", hoverModel.hovered == nil)
            _ = rings.hover(at: CGPoint(x: box.midX + 100, y: box.midY))
            check("covered rings no longer follow the pointer", hoverModel.hovered == nil)
        } else {
            check("the hover fixture could be scanned", false, fixture.path)
        }

        // The list is left in place under the cover, so it is told to be inert;
        // structural, because driving a real outline's keyDown would raise the
        // removal question the guard exists to prevent.
        check("the covered surface reaches the list [structural]",
              content.contains("context.coordinator.outline?.isCovered = covered"))
        check("a covered list takes no key action [structural]",
              content.contains("guard !isCovered else { return }"))
        for (name, relPath, marker) in [
            ("map", "app/TreemapView.swift", "struct TreemapView: NSViewRepresentable"),
            ("rings", "app/SunburstView.swift", "struct SunburstView: NSViewRepresentable"),
        ] {
            let source = strippingComments(
                (try? String(contentsOf: root.appendingPathComponent(relPath), encoding: .utf8)) ?? ""
            )
            check("the \(name) view takes the covering surface as an input [structural]",
                  source.contains(marker) && source.contains("var covered: Bool = false")
                      && source.contains("view.setCovered(covered)"),
                  relPath)
            check("the \(name) view refuses pointer and key input while covered [structural]",
                  source.contains("guard !covered else {")
                      && source.contains("func setCovered(_ covered: Bool)"),
                  relPath)
        }

        print("")
        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
