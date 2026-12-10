# SmartTree — single build entry point.
#
# This Makefile replaces the former build.sh, deploy.sh, release.sh and
# tests/swift/run.sh.
# All recipes run under bash (`SHELL` below) with errexit, nounset and
# pipefail, matching the old `set -euo pipefail` contracts.
#
# Quick reference (`make help`):
#
#   make build                 build/SmartTree.app (Rust engine + Swift UI + signing)
#   make deploy                rebuild and clean-replace /Applications/SmartTree.app
#   make package               build, notarize (if Developer ID + notary profile),
#                              and produce SmartTree.dmg + SHA256SUMS.txt locally
#   make test                  the full suite: Rust engine tests, Swift suites, JSON CLI, l10n
#   make test-rust             cargo test --release (also runs inside `make test`)
#   make engine                cargo build --release only
#   make icon                  regenerate AppIcon source (assets/gen_icon.py)
#   make clean                 remove build/, .build/, SmartTree.dmg, SHA256SUMS.txt
#
# Notes:
# - `make build` syncs assets/logo.svg into assets/AppIcon.icon/Assets/logo.svg
#   before compiling the icon: assets/logo.svg is the single source of truth
#   for the icon artwork.
# - macOS ships GNU Make 3.81: no .ONESHELL. Every recipe line is a separate
#   shell; multi-step recipes chain with `; \` continuations.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DELETE_ON_ERROR:

VERSION := $(shell awk -F'"' '/^version/{print $$2; exit}' Cargo.toml)

# The build number — Apple's CFBundleVersion — which is NOT the marketing version.
#
# These were the same value, and that is what broke a second upload: App Store
# Connect requires CFBundleVersion to be unique for a given
# CFBundleShortVersionString and to increase. Pinned to the marketing version,
# every re-upload of one version collides, so a rebuilt pkg is rejected as a
# duplicate of the one already delivered.
#
# The default is a UTC timestamp to the second (YYYYMMDDHHMMSS): unique without
# anyone having to remember, larger on every later build, and safe against two
# builds in the same minute — which a minute-resolution stamp would collide on,
# in exactly the build-rebuild-upload loop this is meant to unblock. Apple treats
# CFBundleVersion as a dotted version string and compares it numerically, so
# digits alone are valid. Override for a specific number: `make pkg APP_BUILD=42`.
APP_BUILD ?= $(shell date -u +%Y%m%d%H%M%S)
MIN_MACOS := 14.0
APP := build/SmartTree.app
# A second, separately-named bundle for the App Store sandbox rehearsal: it is
# never the artifact `make build` produces, so a sandboxed test build can never
# be mistaken for the shipping one.
SANDBOX_APP := build/SmartTree-sandboxed.app
SANDBOX_ENTITLEMENTS := app/SmartTree.entitlements
CARGO := $(shell command -v cargo 2>/dev/null || echo "$$HOME/.cargo/bin/cargo")

# Signing keychain used so codesign never prompts interactively.
SIGN_KC := $(HOME)/Library/Keychains/smarttree-signing.keychain-db
SIGN_PASS := $(HOME)/.config/smarttree-signing/keychain.pass

# Shared swiftc contract: optimization, Swift 6 language mode, default
# MainActor isolation (needs Swift 6.1 / Xcode 16.3+), arm64, macOS 14.
# DiskArbitration + IOKit: Model.swift classifies mounted volumes to tell a
# real drive from a mounted disk image (ScanTargets.mountedDrives).
SWIFT_FLAGS := -O -parse-as-library -swift-version 6 -default-isolation MainActor \
               -target arm64-apple-macos$(MIN_MACOS) -framework AppKit -framework SwiftUI \
               -framework DiskArbitration -framework IOKit

# The same language contract for the test binaries, minus `-O` and the app's
# frameworks: a test target links only the sources it needs. Defined once so a
# Swift-version or deployment-target change is one edit, not ten.
SWIFT_TEST_FLAGS := -parse-as-library -swift-version 6 -default-isolation MainActor \
                    -target arm64-apple-macos$(MIN_MACOS)

.DEFAULT_GOAL := help
.PHONY: help all build engine bundle open deploy deploy-sandbox deploy-sandbox-undo package pkg test test-cli test-fda-grant test-scoped-access test-scan-gate test-drawer test-deletion test-selection test-links test-readme test-doclinks test-router test-privacy test-planner-selection test-prompt-scope test-shellenv test-engine-writer test-l10n test-mapweights test-rust icon clean

help:
	@echo 'SmartTree targets:'
	@echo '  make build              build/SmartTree.app (engine + UI + signing)'
	@echo '  make deploy             rebuild and clean-replace /Applications/SmartTree.app'
	@echo '  make deploy-sandbox     install the Mac App Store sandbox rehearsal alongside it'
	@echo '  make deploy-sandbox-undo  remove the sandbox rehearsal build'
	@echo '  make package            notarize (when possible) and package SmartTree.dmg locally'
	@echo '  make pkg                App Store .pkg for Transporter (Apple Distribution + installer cert)'
	@echo '  make test               the full suite: Rust engine, Swift unit tests, JSON CLI, l10n'
	@echo '  make test-cli           JSON CLI black-box contract (shipped interface)'
	@echo '  make test-rust          cargo test --release'
	@echo '  make test-fda-grant     the FDA card names the running bundle; the rehearsal signs stably'
	@echo '  make test-scoped-access security-scoped bookmark state contract + the retired exception'
	@echo '  make test-scan-gate     a blocked scan request is presented, even over a finished scan'
	@echo '  make test-drawer        right-drawer trash outcome and plan-group tests'
	@echo '  make test-deletion      "Delete Permanently" and the Delete/Backspace keys'
	@echo '  make test-selection     the multi-selection invariant and its operations'
	@echo '  make test-mapweights    small siblings stay clickable in the map and rings'
	@echo '  make test-links         Help-menu and About link destinations'
	@echo '  make test-readme        bundled README parses into renderable blocks'
	@echo '  make test-doclinks      document links resolve (no scheme-less paths)'
	@echo '  make test-router        Add-a-provider opens Model Providers + its form'
	@echo '  make test-privacy       policy reachable in-app + privacy manifest complete'
	@echo '  make test-planner-selection  picking another planner actually switches'
	@echo '  make test-shellenv      a failed login shell still finds brew and uv'
	@echo '  make test-engine-writer ProviderStore is the only owner of bz.engine'
	@echo '  make test-l10n          every .strings table has the same keys, no duplicates'
	@echo '  make test-prompt-scope  the planner prompt only describes folders the scan covered'
	@echo '  make engine             cargo build --release only'
	@echo '  make icon               regenerate AppIcon source (assets/gen_icon.py)'
	@echo '  make clean              remove build/, .build/, dmg and checksums'

all: build

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

# Last three macOS releases. Newer-only UI (Liquid Glass) is gated with
# #available, so the compiler enforces that nothing newer slips in unguarded.
#
# MACOSX_DEPLOYMENT_TARGET only governs crates cargo actually compiles; it does
# NOT retarget the prebuilt `std` a binary rustc ships with. Homebrew's rustc
# builds std for the host OS, so its objects keep that OS as `minos` and the
# final link warns "built for newer 'macOS' version than being linked". The
# check below reads the archive itself, because the env var is not evidence of
# what the objects declare; STRICT_DEPLOYMENT_TARGET=1 turns it into an error.
#
# A Homebrew std cannot be retargeted in place — the only fix is a toolchain
# whose std was built for $(MIN_MACOS) (a rustup toolchain, not Homebrew's).
#
# Keep it to one otool pass: `otool -l` over the 9 MB archive takes ~16 ms, so
# this stays in the noise of the build it follows.
engine:
	@echo '==> Rust engine'
	MACOSX_DEPLOYMENT_TARGET=$(MIN_MACOS) $(CARGO) build --release
	OTOOL=$$(otool -l target/release/libsmarttree.a 2>/dev/null || true); \
	BAD=$$(printf '%s\n' "$$OTOOL" | awk -v want='$(MIN_MACOS)' '/^ *(minos|version) / { n=split(want,w,"."); split($$2,v,"."); if (v[1]+0 > w[1]+0 || (v[1]+0 == w[1]+0 && v[2]+0 > w[2]+0)) print $$2 }'); \
	if [[ -n "$$BAD" ]]; then \
	    N=$$(printf '%s\n' "$$BAD" | wc -l | tr -d ' '); \
	    WORST=$$(printf '%s\n' "$$BAD" | awk '{split($$1,v,"."); k=v[1]*10000+v[2]; if (k>m) {m=k; w=$$1}} END {print w}'); \
	    if [[ '$(STRICT_DEPLOYMENT_TARGET)' == 1 ]]; then \
	        echo "ERROR: $$N object(s) in target/release/libsmarttree.a declare macOS $$WORST," >&2; \
	        echo "       newer than the $(MIN_MACOS) this build declares." >&2; \
	    else \
	        echo "WARNING: $$N object(s) in target/release/libsmarttree.a were built for" >&2; \
	        echo "         macOS $$WORST, newer than the $(MIN_MACOS) this build declares." >&2; \
	    fi; \
	    echo '         MACOSX_DEPLOYMENT_TARGET does not retarget a prebuilt std, so' >&2; \
	    echo '         the app declares minos $(MIN_MACOS) but those objects may not' >&2; \
	    echo "         load on the macOS $(MIN_MACOS) that LSMinimumSystemVersion promises." >&2; \
	    echo '         Fix: build with a rustup toolchain whose std targets $(MIN_MACOS)' >&2; \
	    echo '         instead of the Homebrew rustc (rustup install + rustup override).' >&2; \
	    if [[ '$(STRICT_DEPLOYMENT_TARGET)' == 1 ]]; then exit 1; fi; \
	fi

# Probe the installed Swift for -default-isolation (Swift 6.1, Xcode 16.3+).
SWIFT_PROBE := if ! echo 'func bzProbe() {}' | swiftc -swift-version 6 -default-isolation MainActor -typecheck - >/dev/null 2>&1; then echo 'error: the installed Swift predates 6.1 and cannot build the UI; default-MainActor isolation needs Xcode 16.3 or newer.' >&2; exit 1; fi

# build/SmartTree.app: Rust staticlib + Swift UI, bundled, icon compiled,
# localizations copied, then signed.
#
# Signing prefers a real identity so a stable code requirement keeps TCC/FDA
# grants alive across rebuilds: Developer ID (paid program) with hardened
# runtime and secure timestamp — what notarization needs — falls back to
# Apple Development, then ad-hoc. The Developer ID key lives in its own
# keychain so codesign never prompts; unlock it when present.
bundle: engine
	@echo '==> Swift UI'
	@$(SWIFT_PROBE)
	rm -rf '$(APP)'
	mkdir -p '$(APP)/Contents/MacOS' '$(APP)/Contents/Resources' build
	# assets/logo.svg is the icon source of truth; the AppIcon.icon copy must
	# not go stale (this cp used to be a manual step before every build).
	cp assets/logo.svg assets/AppIcon.icon/Assets/logo.svg
	swiftc app/*.swift \
	    -import-objc-header app/bz.h \
	    $(SWIFT_FLAGS) \
	    -L target/release -lsmarttree \
	    -o '$(APP)/Contents/MacOS/SmartTree'
	# ATS: user-configured model providers are plain HTTP on the local
	# machine or LAN (http://localhost:11434/v1, http://192.168.1.20:11434/v1).
	# NSAllowsLocalNetworking is Apple's narrow key for local resources
	# (unqualified domains, .local domains, IP addresses); public hosts stay
	# HTTPS-only. NSAllowsArbitraryLoads is deliberately NOT set: it would
	# disable ATS for every connection this app makes.
	{ printf '%s\n' \
	    '<?xml version="1.0" encoding="UTF-8"?>' \
	    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
	    '<plist version="1.0">' \
	    '<dict>' \
	    '    <key>CFBundleName</key><string>SmartTree</string>' \
	    '    <key>CFBundleDisplayName</key><string>SmartTree</string>' \
	    '    <key>CFBundleIdentifier</key><string>com.erklab.apps.smarttree</string>' \
	    "    <key>CFBundleVersion</key><string>$(APP_BUILD)</string>" \
	    "    <key>CFBundleShortVersionString</key><string>$(VERSION)</string>" \
	    '    <key>CFBundleExecutable</key><string>SmartTree</string>' \
	    '    <key>CFBundlePackageType</key><string>APPL</string>' \
	    "    <key>LSMinimumSystemVersion</key><string>$(MIN_MACOS)</string>" \
	    '    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>' \
	    '    <key>CFBundleIconFile</key><string>AppIcon</string>' \
	    '    <key>CFBundleIconName</key><string>AppIcon</string>' \
	    '    <key>NSHighResolutionCapable</key><true/>' \
	    '    <key>NSHumanReadableCopyright</key><string>Emircan ERKUL</string>' \
	    '    <key>CFBundleDevelopmentRegion</key><string>en</string>' \
	    '    <key>ITSAppUsesNonExemptEncryption</key><false/>' \
	    '    <key>NSAppTransportSecurity</key>' \
	    '    <dict>' \
	    '        <key>NSAllowsLocalNetworking</key><true/>' \
	    '    </dict>' \
	    '</dict>' \
	    '</plist>'; } > '$(APP)/Contents/Info.plist'
	echo -n 'APPL????' > '$(APP)/Contents/PkgInfo'
	# Icon Composer source → Assets.car (Liquid Glass, macOS 26+) plus a flat
	# AppIcon.icns that older systems use. Regenerate the source with `make icon`.
	xcrun actool $$(pwd)/assets/AppIcon.icon \
	    --compile $$(pwd)/$(APP)/Contents/Resources \
	    --platform macosx --target-device mac \
	    --minimum-deployment-target $(MIN_MACOS) \
	    --app-icon AppIcon \
	    --output-partial-info-plist $$(pwd)/build/icon-partial.plist >/dev/null
	# Classic .lproj Localizable.strings tables (swiftc, no Xcode build system).
	for lproj in app/*.lproj; do cp -R "$$lproj" '$(APP)/Contents/Resources/'; done
	# The README ships inside the app: Help → SmartTree README reads it with no
	# browser and no network, so it cannot be fetched from GitHub at view time.
	cp README.md '$(APP)/Contents/Resources/README.md'
	# Same for the license: About's "View license" reads it in-app.
	cp LICENSE '$(APP)/Contents/Resources/LICENSE'
	# And the privacy policy: Guideline 5.1.1(i) wants it reachable in the app,
	# so About and Help both open this bundled copy rather than a URL.
	cp docs/wiki/Privacy-Policy.md '$(APP)/Contents/Resources/PrivacyPolicy.md'
	# erklab wordmark, as SVG. AppKit renders SVG natively (macOS 13+), so one
	# file serves every scale; the template rendering tints it per appearance.
	cp assets/erklab-logo.svg '$(APP)/Contents/Resources/erklab-logo.svg'
	# Privacy manifest. Required for submission: App Store Connect refuses an
	# upload whose binary links required-reason APIs without declaring them
	# (ITMS-91053). It goes in Resources, NOT the bundle root — codesign refuses
	# to seal an unsigned bundle-root item ("code object is not signed at all /
	# In subcomponent: .../Contents/PrivacyInfo.xcprivacy"), and real macOS apps
	# such as GarageBand carry theirs in Contents/Resources.
	cp app/PrivacyInfo.xcprivacy '$(APP)/Contents/Resources/PrivacyInfo.xcprivacy'
	if [[ -f '$(SIGN_KC)' && -f '$(SIGN_PASS)' ]]; then \
	    security unlock-keychain -p "$$(<$(SIGN_PASS))" '$(SIGN_KC)'; \
	fi
	IDS=$$(security find-identity -v -p codesigning 2>/dev/null); \
	DEVID=$$(awk -F'"' '/Developer ID Application/{print $$2; exit}' <<<"$$IDS"); \
	DEV=$$(awk -F'"' '/Apple Development/{print $$2; exit}' <<<"$$IDS"); \
	if [[ -n "$$DEVID" ]]; then \
	    codesign --force --options runtime --timestamp --sign "$$DEVID" '$(APP)'; \
	elif [[ -n "$$DEV" ]]; then \
	    codesign --force --sign "$$DEV" '$(APP)'; \
	else \
	    echo 'WARNING: no codesigning identity found; signing AD-HOC.' >&2; \
	    echo '         An ad-hoc signature pins the designated requirement to a' >&2; \
	    echo '         cdhash, which changes on every rebuild, so macOS TCC will' >&2; \
	    echo '         drop the app Full Disk Access grant each time you rebuild.' >&2; \
	    echo '         Fix: Xcode > Settings > Accounts > Manage Certificates > +' >&2; \
	    codesign --force --sign - '$(APP)'; \
	fi
	@echo "==> Built $(APP)"

build: bundle

open: build
	@open '$(APP)'

icon:
	python3 assets/gen_icon.py
	cp assets/logo.svg assets/AppIcon.icon/Assets/logo.svg

# ---------------------------------------------------------------------------
# Deploy
# ---------------------------------------------------------------------------

# Clean replace, not a ditto-merge over the old bundle: a merged bundle can
# corrupt the signature, and an invalid signature makes TCC silently ignore
# the FDA grant.
deploy: build
	@echo '==> Deploying to /Applications/SmartTree.app'
	rm -rf /Applications/SmartTree.app
	ditto '$(APP)' /Applications/SmartTree.app
	codesign --verify --strict /Applications/SmartTree.app
	@echo '==> Deployed to /Applications/SmartTree.app (signature verified)'

# The App Store rehearsal: the REAL app, with the REAL sandbox entitlements,
# installed where a person can actually use it.
#
# Why this exists. Every Mac App Store build is sandboxed, and the sandbox
# decides which features can ship at all — not a formality, and not something to
# discover from a rejected submission. docs/appstore/app-store-metadata.md §2
# argues about what survives it. This target is how that claim gets checked
# instead of believed: build, re-sign with
# `app/SmartTree.entitlements`, install to a DIFFERENT /Applications name, and let
# the user click through the app.
#
# Measured result on this codebase (2026-10-07): the app launches and the scan,
# treemap, rings, Clean Up panel and the custom-provider AI path work, and the
# file grant in `app/SmartTree.entitlements` lets the Clean Up panel Trash a real
# cache folder with no subprocess. What the sandbox still denies is `exec`: the
# login shell runs but sees a container filesystem, so the cleanup tools it
# resolves through PATH are not found and exec of an absolute path fails with
# "doesn't exist". The app therefore offers no command item at all — it tells the
# planner the sandbox forbids one (`AgentPrompt.build(commandsAvailable:)`), so
# the panel cannot propose a card that would silently do nothing.
#
# Earlier measurement (2026-10-06), kept because it is what motivated the file
# grant: with no file access at all, enumerate/mkdir/trashItem/removefile all
# fail in the real home, so the Clean Up panel could not clean anything.
#
# The grant is now Route B, a bookmark for a folder the user picks: the
# home-relative temporary exception was retired (2026-10-08), so this rehearsal
# ASKS for the folder once and remembers it. Measured on a build with only the
# surviving three keys, `/Users` and `/` are DENIED until that pick, while
# `/Applications`, `/System/Volumes/Data/Library` and `/Volumes` are readable.
#
# Signs with a real identity when one exists, and only falls back to ad-hoc with
# a warning. This matters beyond aesthetics: an ad-hoc signature pins the
# designated requirement to a cdhash, which changes on every rebuild, so macOS
# TCC drops the Full Disk Access grant each time the rehearsal is rebuilt — the
# "I already granted it and restarted" loop. The recipe below selects
# `Developer ID Application`, then `Apple Development`, then warns and uses `-`.
# The sandbox itself is enforced from the entitlement rather than the
# certificate, so an ad-hoc build still reproduces the boundary; the identity is
# what makes a TCC grant survive. It is NOT a submittable artifact — see §3 of
# the metadata doc for what that needs.
#
# The non-sandboxed app is left untouched, so `make deploy` (or `make
# deploy-sandbox-undo`) puts the ordinary build back at the usual path.
deploy-sandbox: build
	@test -f '$(SANDBOX_ENTITLEMENTS)' || { \
	    echo "error: $(SANDBOX_ENTITLEMENTS) is missing; it defines the sandbox this target rehearses." >&2; exit 1; }
	@echo '==> Building the sandboxed rehearsal bundle'
	rm -rf '$(SANDBOX_APP)'
	ditto '$(APP)' '$(SANDBOX_APP)'
	# Sign with a real identity when one exists, and fall back to ad-hoc only
	# when there is none.
	#
	# Why this is not optional. TCC identifies an app by its *designated
	# requirement*, and an ad-hoc signature pins that to a cdhash — which changes
	# on every rebuild. So the Full Disk Access permission the user grants is
	# dropped by the next `make deploy-sandbox`, which reads as "I already granted
	# it and restarted" while the app keeps asking. That is exactly the failure
	# this rehearsal exists to let a person find, so it must not manufacture it.
	# The main `build` target already selects an identity for the same reason; see
	# its own WARNING a few targets above.
	#
	# Full Disk Access stays a TCC grant, and a sandboxed app still needs one to
	# read the protected paths a whole-disk scan covers. With an Apple Development
	# identity the designated requirement is certificate-based and survives a
	# rebuild, which is what makes granting it once meaningful.
	#
	# --deep is required: assets, the Rust-built executable and the icon are
	# sealed as one unit, and the entitlement has to end up on the process the
	# kernel actually launches.
	IDS=$$(security find-identity -v -p codesigning 2>/dev/null); \
	DEVID=$$(awk -F'"' '/Developer ID Application/{print $$2; exit}' <<<"$$IDS"); \
	DEV=$$(awk -F'"' '/Apple Development/{print $$2; exit}' <<<"$$IDS"); \
	if [[ -n "$$DEVID" ]]; then \
	    SIGN="$$DEVID"; \
	elif [[ -n "$$DEV" ]]; then \
	    SIGN="$$DEV"; \
	else \
	    echo '    NOTE: no codesigning identity found; signing AD-HOC.' >&2; \
	    echo '          An ad-hoc signature pins the designated requirement to a cdhash,' >&2; \
	    echo '          so macOS drops the Full Disk Access grant on every rebuild and the' >&2; \
	    echo '          app keeps asking for it. Add an Apple Development identity in' >&2; \
	    echo '          Xcode > Settings > Accounts > Manage Certificates > + to avoid that.' >&2; \
	    SIGN="-"; \
	fi; \
	codesign --force --deep --sign "$$SIGN" --entitlements '$(SANDBOX_ENTITLEMENTS)' '$(SANDBOX_APP)'
	codesign --verify --strict '$(SANDBOX_APP)'
	@echo '==> Entitlements sealed into the bundle:'
	@codesign -d --entitlements - '$(SANDBOX_APP)' 2>/dev/null \
	    | grep -E 'app-sandbox|network|user-selected|library-validation|bookmarks' | sed 's/^/      /' || true
	@echo '==> Installing to /Applications/SmartTree (Sandboxed).app'
	rm -rf '/Applications/SmartTree (Sandboxed).app'
	ditto '$(SANDBOX_APP)' '/Applications/SmartTree (Sandboxed).app'
	@echo ''
	@echo '    A sandboxed SmartTree is now installed. It is a SEPARATE app with a'
	@echo '    different name, so your normal install at /Applications/SmartTree.app'
	@echo '    is untouched. Launch it and try:'
	@echo '      - the Clean Up panel, the treemap, the rings, Delete  (expected: work)'
	@echo '      - a Home or whole-disk scan, then Move to Trash        (expected: work, and'
	@echo '        the pnpm store / npm cache / Homebrew cache are offered as folders)'
	@echo '      - "Clean up with <provider>"                           (expected: work; the plan'
	@echo '        contains trash items only, never a command row)'
	@echo '      - a command item in the plan                           (expected: impossible —'
	@echo '        the prompt is told the sandbox forbids one)'
	@echo ''
	@echo '    Then remove it with:  make deploy-sandbox-undo'

# Remove the sandboxed rehearsal build. The normal install is not touched — this
# only deletes what deploy-sandbox created.
deploy-sandbox-undo:
	@echo '==> Removing the sandboxed rehearsal build'
	rm -rf '$(SANDBOX_APP)' '/Applications/SmartTree (Sandboxed).app'
	@echo '==> Removed. /Applications/SmartTree.app is untouched.'
	@test -d /Applications/SmartTree.app \
	    && echo '    Your normal install is still there.' \
	    || echo '    Note: no normal install present; run `make deploy` to create one.'

# ---------------------------------------------------------------------------
# Package
# ---------------------------------------------------------------------------

# Build, notarize when possible, and package a distributable dmg — locally.
#
# This target publishes NOTHING. It used to end in `gh release create/upload/
# edit`, which made a local "I want a dmg" request also re-publish a GitHub
# release; that responsibility has been retired. Nothing here contacts the
# network except Apple's notary service, and only when a Developer ID signature
# is present. Uploading the dmg somewhere is a deliberate, separate act.
#
# Notarization needs a Developer ID signature and stored notary credentials
# (one-time: `xcrun notarytool store-credentials smarttree-notary --key
# <AuthKey.p8> --key-id <id> --issuer <uuid>`). The app is stapled before
# packaging so it opens offline once copied out of the dmg; the dmg is then
# signed, notarized and stapled itself. (-dvv: plain -dv never prints the
# Authority lines.)
#
# Without a Developer ID identity it still packages: the dmg is built and the
# signature is whatever `make build` produced, so a Development-signed or
# ad-hoc build is usable locally (Gatekeeper will ask for "Open Anyway"
# elsewhere). It prints which case it took rather than claiming a notarized one.
#
# notarytool submit exits 0 even for a REJECTED submission (it prints
# "status: Invalid"), so the output is captured and required to read Accepted
# before anything is stapled or reported — otherwise a rejected build was
# described as releasable.
package:
	@$(MAKE) --no-print-directory build
	@DEVID=$$(codesign -dvv '$(APP)' 2>&1 | awk -F= '/^Authority=Developer ID Application/ && !n++ {print $$2}'); \
	if [[ -n "$$DEVID" ]]; then \
	    echo '==> Notarizing app'; \
	    ZIP=$$(mktemp -d)/SmartTree.zip; \
	    ditto -c -k --keepParent '$(APP)' "$$ZIP"; \
	    OUT=$$(xcrun notarytool submit "$$ZIP" --keychain-profile smarttree-notary --wait 2>&1) || { printf '%s\n' "$$OUT" >&2; echo 'ERROR: notarytool submit failed for the app.' >&2; exit 1; }; \
	    printf '%s\n' "$$OUT"; \
	    grep -qE '^ *status: Accepted$$' <<<"$$OUT" || { \
	        echo 'ERROR: notarization of the app was not Accepted; refusing to staple or package it.' >&2; \
	        echo '       Inspect the rejection with: xcrun notarytool log <submission-id> --keychain-profile smarttree-notary' >&2; \
	        exit 1; \
	    }; \
	    xcrun stapler staple '$(APP)'; \
	    rm -f "$$ZIP"; \
	fi; \
	STAGE=$$(mktemp -d); \
	cp -R '$(APP)' "$$STAGE/"; \
	ln -s /Applications "$$STAGE/Applications"; \
	rm -f SmartTree.dmg; \
	hdiutil create -volname SmartTree -srcfolder "$$STAGE" -ov -format UDZO -quiet SmartTree.dmg; \
	rm -rf "$$STAGE"; \
	if [[ -n "$$DEVID" ]]; then \
	    echo '==> Notarizing dmg'; \
	    codesign --force --timestamp --sign "$$DEVID" SmartTree.dmg; \
	    OUT=$$(xcrun notarytool submit SmartTree.dmg --keychain-profile smarttree-notary --wait 2>&1) || { printf '%s\n' "$$OUT" >&2; echo 'ERROR: notarytool submit failed for the dmg.' >&2; exit 1; }; \
	    printf '%s\n' "$$OUT"; \
	    grep -qE '^ *status: Accepted$$' <<<"$$OUT" || { \
	        echo 'ERROR: notarization of the dmg was not Accepted; refusing to staple it.' >&2; \
	        echo '       Inspect the rejection with: xcrun notarytool log <submission-id> --keychain-profile smarttree-notary' >&2; \
	        exit 1; \
	    }; \
	    xcrun stapler staple SmartTree.dmg; \
	    spctl --assess --type open --context context:primary-signature -v SmartTree.dmg; \
	fi; \
	shasum -a 256 SmartTree.dmg > SHA256SUMS.txt; \
	echo "==> packaged SmartTree.dmg"; \
	cat SHA256SUMS.txt; \
	echo "    Uploading it anywhere is a separate, deliberate act; this target does not."

# ---------------------------------------------------------------------------
# App Store submission (.pkg for Transporter)
# ---------------------------------------------------------------------------
#
# Transporter takes a **signed .pkg** for a macOS app. (.ipa is iOS-only and .aar
# is Android; neither applies here.) This target produces exactly that one file,
# and refuses to produce a misleading one: every prerequisite is checked before
# anything is built, because an unsigned or wrongly-entitled pkg uploads fine and
# is then rejected by review with no useful message.
#
# The four things App Store submission needs, and what this target does about
# each:
#
#   1. **Apple Distribution certificate** — signs the .app. Present on this
#      machine (see `security find-identity -v`). NOT "Developer ID Application",
#      which is for direct download and notarization; uploading a Developer
#      ID-signed app is the most common way this fails.
#   2. **Embedded provisioning profile** naming com.erklab.apps.smarttree. A
#      macOS App Store build has no profile embedded in the binary the way iOS
#      does, but the submission still has to match one in the account, and
#      `macOS App Store` profiles are what `-exportArchive`/Xcode would use. If
#      you have one, point PROVISIONING_PROFILE at it and it is copied in.
#   3. **Sandbox entitlements** — app/SmartTree.entitlements, the sealed 5-key
#      set this repo already ships and rehearses.
#   4. **Installer certificate** ("3rd Party Mac Developer Installer" or the
#      newer "Mac Installer Distribution") — signs the .pkg itself. This is a
#      SEPARATE certificate from the app-signing one and is NOT on this machine
#      as of 1.1.0, so the target stops and tells you rather than emitting an
#      unsigned pkg.
#
# Usage:
#   make pkg                                  # uses the first Apple Distribution identity
#   make pkg INSTALLER_ID="Mac Installer Distribution: ..."   # pin the installer cert
#   make pkg PROVISIONING_PROFILE=~/path/to.provisionprofile
#
# Verify before uploading:
#   pkgutil --check-signature SmartTree.pkg
#   xcrun altool --validate-app -f SmartTree.pkg -t macos -u <apple-id> -p <app-pw>
# or just drag SmartTree.pkg into Transporter, which validates on delivery.
pkg: build
	@test -f '$(SANDBOX_ENTITLEMENTS)' || { \
	    echo "error: $(SANDBOX_ENTITLEMENTS) is missing; it is the App Store entitlement set." >&2; exit 1; }
	@IDS=$$(security find-identity -v 2>/dev/null); \
	DIST=$$(awk -F'"' '/Apple Distribution/{print $$2; exit}' <<<"$$IDS"); \
	INST=$$(awk -F'"' '/Mac Installer Distribution|3rd Party Mac Developer Installer/{print $$2; exit}' <<<"$$IDS"); \
	if [[ -n '$(INSTALLER_ID)' ]]; then INST='$(INSTALLER_ID)'; fi; \
	if [[ -z "$$DIST" ]]; then \
	    echo 'error: no "Apple Distribution" certificate found.' >&2; \
	    echo '       App Store submission needs it (Developer ID is for direct download).' >&2; \
	    echo '       Xcode > Settings > Accounts > Manage Certificates > + > Apple Distribution' >&2; \
	    exit 1; \
	fi; \
	if [[ -z "$$INST" ]]; then \
	    echo 'error: no installer certificate found.' >&2; \
	    echo '       Signing the .pkg needs "Mac Installer Distribution" (or the older' >&2; \
	    echo '       "3rd Party Mac Developer Installer"), which is a DIFFERENT certificate' >&2; \
	    echo '       from the one that signs the .app.' >&2; \
	    echo '       Xcode > Settings > Accounts > Manage Certificates > + > Mac Installer Distribution' >&2; \
	    echo '       Transporter will reject an unsigned pkg, so this target stops here.' >&2; \
	    exit 1; \
	fi; \
	echo "==> Signing the app with: $$DIST"; \
	echo "==> Signing the pkg with: $$INST"; \
	STAGE=$$(mktemp -d); \
	ditto '$(APP)' "$$STAGE/SmartTree.app"; \
	if [[ -n '$(PROVISIONING_PROFILE)' ]]; then \
	    cp '$(PROVISIONING_PROFILE)' "$$STAGE/SmartTree.app/Contents/embedded.provisionprofile"; \
	    echo "    embedded provisioning profile: $(PROVISIONING_PROFILE)"; \
	fi; \
	codesign --force --deep --options runtime --timestamp \
	    --sign "$$DIST" \
	    --entitlements '$(SANDBOX_ENTITLEMENTS)' \
	    "$$STAGE/SmartTree.app"; \
	codesign --verify --strict --verbose=2 "$$STAGE/SmartTree.app"; \
	echo '==> Entitlements sealed into the app:'; \
	codesign -d --entitlements - "$$STAGE/SmartTree.app" 2>/dev/null \
	    | grep -E 'app-sandbox|network|user-selected|library-validation|bookmarks' | sed 's/^/      /' || true; \
	echo '==> Building the pkg'; \
	rm -f SmartTree.pkg; \
	productbuild --component "$$STAGE/SmartTree.app" /Applications \
	    --sign "$$INST" SmartTree.pkg; \
	rm -rf "$$STAGE"; \
	echo '==> Verifying the pkg signature'; \
	pkgutil --check-signature SmartTree.pkg; \
	shasum -a 256 SmartTree.pkg > SHA256SUMS.pkg.txt; \
	echo ''; \
	echo '==> SmartTree.pkg is ready to upload with Transporter'; \
	cat SHA256SUMS.pkg.txt; \
	echo ''; \
	echo '    Transporter: drag SmartTree.pkg in, or'; \
	echo '      xcrun altool --validate-app -f SmartTree.pkg -t macos -u <apple-id> -p <app-specific-password>'; \
	echo '    Uploading is a separate, deliberate act; this target does not.'

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

test-rust:
	$(CARGO) test --release

# Guard unit tests (plan T8). Same swiftc contract as the app build:
# -import-objc-header, Swift 6, default-MainActor isolation, linked against
# the Rust staticlib because the guard's command table comes from the
# bz_cleanup_allowlist FFI (fail-closed).
# The .strings check runs first: it is instant, and a table that drifted is a
# bug the Swift tests cannot see, so there is no reason to compile first.
# The Rust engine suite is a prerequisite, not a separate errand: it is the only
# coverage for recognition (`src/cleanup.rs`), the FFI bridge and the JSON CLI's
# report shape, and there is no CI in this repository. Leaving it out made
# `make test` green while all 31 engine tests never ran (audit CD-1/L1).
test: test-rust engine test-l10n test-drawer test-deletion test-selection test-mapweights test-links test-readme test-doclinks test-router test-privacy test-planner-selection test-planner-refresh test-prompt-scope test-shellenv test-engine-writer test-cli test-fda-grant test-scoped-access test-scan-gate
	@mkdir -p .build
	swiftc tests/swift/main.swift app/CleanupGuard.swift app/AppEnvironment.swift \
	    -import-objc-header app/bz.h \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree -framework Security \
	    -o .build/guard-tests
	.build/guard-tests

# Right-drawer regression net: the trash outcome vocabulary and the plan-group
# classification. Compiled against the real shipping sources (the whole app
# except Main.swift, whose @main the test binary supplies), so these fail if the
# owner types drift. The fixture needs the real home directory and a guard that
# permits it, hence no stubs.
test-drawer: engine
	@mkdir -p .build
	swiftc tests/swift/drawer.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
	    -import-objc-header app/bz.h \
	    -parse-as-library \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree \
	    -framework DiskArbitration -framework IOKit -framework Security \
	    -o .build/drawer-tests
	.build/drawer-tests

# Permanent removal: the "Delete Permanently" row, the Delete/Backspace keys and
# their Shift chords. Compiled against the real shipping sources (the whole app
# except Main.swift) because the lasting bugs live at seams a typecheck cannot
# see — a shortcut that quietly trashes instead of deleting, or a modifier test
# that turns Option-Delete into an irreversible delete. Erase's fixtures are
# real folders, a real symlink and its target, so "unlink the link, not what it
# points at" is checked against the filesystem rather than asserted.
#
# NOTE: the test file MUST NOT be named after any app/*.swift source. On a
# case-insensitive filesystem both would emit the same object file into one
# swiftc invocation, which silently clobbers one of them and fails the link.
test-deletion: engine
	@mkdir -p .build
	swiftc tests/swift/deletion.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
	    -import-objc-header app/bz.h \
	    -parse-as-library \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree \
	    -framework DiskArbitration -framework IOKit -framework Security \
	    -o .build/deletion-tests
	.build/deletion-tests

# Multi-selection: the antichain invariant (no selected node contains another)
# and the operations every view calls. Compiled against the real shipping
# sources and given a real engine-built tree, because the invariant is what keeps
# a batch delete honest: a nested pair double-counts bytes and hands the Trash
# two paths where one contains the other. The property is asserted after EVERY
# writer over a long mixed sequence, not just in the hand-picked cases.
#
# NOTE: the test file MUST NOT be named after any app/*.swift source (see the
# test-deletion note). `multiselect.swift` vs `app/Selection.swift` is safe.
test-selection: engine
	@mkdir -p .build
	swiftc tests/swift/multiselect.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
	    -import-objc-header app/bz.h \
	    -parse-as-library \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree \
	    -framework DiskArbitration -framework IOKit -framework Security \
	    -o .build/multiselect-tests
	.build/multiselect-tests

# Small-sibling clickability: the map's and the rings' layout weights.
#
# Compiled against the real shipping sources (the whole app except Main.swift)
# because the regression lives at a seam no typecheck can see — a sibling sized
# purely by its bytes is a sub-pixel sliver, which compiles and draws fine and is
# still impossible to click. The fixture is a disposable scan built with the real
# engine (a preallocated sparse file stands in for the 1.08 GB sibling), so the
# node layout, sizes and child order are the ones the app actually reads.
#
# NOTE: the test file MUST NOT be named `shareweight.swift`. On a
# case-insensitive filesystem the test and `app/ShareWeight.swift` would both
# emit `ShareWeight.o` into one invocation, and swiftc silently clobbers one of
# them — the link then fails on an undefined `ShareWeight.share`. Same trap the
# NOTE on test-router documents for `settingsrouter.swift`.
test-mapweights: engine
	@mkdir -p .build
	swiftc tests/swift/mapweights.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
	    -import-objc-header app/bz.h \
	    -parse-as-library \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree \
	    -framework DiskArbitration -framework IOKit -framework Security \
	    -o .build/mapweight-tests
	.build/mapweight-tests

# Help-menu and About link destinations. Pure data — no FFI, no fixtures — so it
# stays fast and hermetic (it asserts the URLs, never that github.com answers).
# It exists because the first cut of the menu pointed two rows at Discussions,
# which this repository does not enable: a 404 for every reporter.
test-links:
	@mkdir -p .build
	swiftc tests/swift/links.swift app/AppMenu.swift app/DocumentView.swift app/ReadmeMarkdown.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -framework AppKit \
	    -o .build/link-tests
	.build/link-tests

# README viewer: the bundled markdown must parse into real blocks (headings,
# code fences, list items) with no HTML header leaking through as literal text.
# Compiles only ReadmeMarkdown.swift on purpose — the parsing is deliberately
# free of SwiftUI so it can be tested without linking a view framework.
test-readme:
	@mkdir -p .build
	swiftc tests/swift/readme.swift app/ReadmeMarkdown.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -o .build/readme-tests
	.build/readme-tests

# Document links: every relative link in the bundled README/LICENSE must resolve
# to something openable. A scheme-less link reaches macOS as a filesystem path
# and fails with "The application can't be opened. (-50)", which is what made
# clicking SECURITY.md or LICENSE in the README break.
test-doclinks:
	@mkdir -p .build
	swiftc tests/swift/doclinks.swift app/ReadmeMarkdown.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -o .build/doclink-tests
	.build/doclink-tests

# Privacy compliance: the policy must be reachable in the app (5.1.1(i)), the
# AI disclosure must name the destination (5.1.2(i)), and the manifest must
# declare exactly the required-reason APIs the binary links (ITMS-91053).
test-privacy:
	@mkdir -p .build
	swiftc tests/swift/privacy.swift app/ReadmeMarkdown.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -o .build/privacy-tests
	.build/privacy-tests

# Picking another planner must actually switch. The Picker's `get` used to read
# UserDefaults directly, which is not observable, so the stored value changed
# while the checkmark stayed on the old row — the pick looked ignored. The tag
# now lives on the @Observable ProviderStore. The store's defaults are injected,
# so this never touches the user's real choice, which is itself asserted.
test-planner-selection:
	@mkdir -p .build
	swiftc tests/swift/planner-selection.swift app/ModelProvider.swift \
	    app/AgentSupport.swift app/AppEnvironment.swift app/PlanParsing.swift \
	    $(SWIFT_TEST_FLAGS) -framework Security \
	    -o .build/planner-selection-tests
	.build/planner-selection-tests

# The planner's step one must make the views follow the disk.
#
# `AgentRun` holds a `Tree`, but only `ScanModel` may edit it, and the run had
# exactly one refresh point — `onFinish`, called from step TWO. Step one really
# moved folders out of the scan root and told nobody, so the list, the map, the
# rings and every byte total kept counting folders already in the Trash; closing
# the run with "Keep in the Trash" left them there until a manual Rescan.
#
# Compiled against the real shipping sources (whole app except Main.swift) and
# driven through the REAL path — `ScanModel.startProvider` → `AgentRun` →
# `moveToTrash` → the model's own closure → the real engine — because the defect
# was a missing report at a seam between two owners, not a wrong calculation: a
# test that called `forgetPath` itself would pass on the broken code. The plan is
# served by a registered `URLProtocol`, so there is no server and no port.
#
# NOTE: the test file MUST NOT be named after any app/*.swift source (see the
# test-deletion note).
test-planner-refresh: engine
	@mkdir -p .build
	swiftc tests/swift/planner-refresh.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
	    -import-objc-header app/bz.h \
	    -parse-as-library \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree \
	    -framework DiskArbitration -framework IOKit -framework Security \
	    -o .build/planner-refresh-tests
	.build/planner-refresh-tests

# The planner prompt's scope: it may only describe folders the scan covered.
# An /Applications scan used to hand the planner Xcode's /System simulator
# runtimes, because `AgentPrompt.appData()` appended that section
# unconditionally, so the plan filled with cards for folders never scanned.
# Compiled against the real shipping sources (whole app except Main.swift)
# because the gate turns on `Tree.node(at:)` and the real `simctl` output.
test-prompt-scope: engine
	@mkdir -p .build
	swiftc tests/swift/prompt-scope.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
	    -import-objc-header app/bz.h \
	    -parse-as-library \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree \
	    -framework DiskArbitration -framework IOKit -framework Security \
	    -o .build/prompt-scope-tests
	.build/prompt-scope-tests

# The shell PATH a cleanup command runs under. A login shell that fails or
# times out prints no BZPATH=, and the old code kept the bare Apple default —
# under which brew and uv are not found — so every allowlisted tool row failed
# with "command not found". The PATH decision is exercised against literal shell
# output, and the timeout path against a real child that ignores SIGTERM, which
# must be SIGKILLed rather than left holding the stdout pipe.
#
# NOTE: the test file MUST NOT be named after any app/*.swift source (see the
# test-deletion note). `shellenv.swift` vs `app/AgentSupport.swift` is safe.
test-shellenv:
	@mkdir -p .build
	swiftc tests/swift/shellenv.swift app/AgentSupport.swift app/AppEnvironment.swift \
	    app/PlanParsing.swift app/ModelProvider.swift \
	    $(SWIFT_TEST_FLAGS) -framework Security \
	    -o .build/shellenv-tests
	.build/shellenv-tests

# One owner for bz.engine. The picker bug was a second reader of the key: a
# Picker `get` read UserDefaults directly while the write went through
# ProviderStore, and UserDefaults is not observable, so the checkmark never
# followed the click. This asserts structurally that no source outside the
# store touches the key, so the regression cannot be reintroduced quietly.
#
# NOTE: the test file MUST NOT be named after any app/*.swift source (see the
# test-deletion note). `engine-writer.swift` vs `app/ModelProvider.swift` is safe.
test-engine-writer:
	@mkdir -p .build
	swiftc tests/swift/engine-writer.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -o .build/engine-writer-tests
	.build/engine-writer-tests

# The JSON CLI is a shipped interface (README documents it, the privacy policy
# §5.5 describes what it may do), so its black-box contract tests are part of
# `test`, not an optional extra.
#
# `required-features = ["cli"]` on the `smarttree` bin means `make engine`'s
# plain `cargo build --release` does NOT produce it, so this target builds the
# binary itself before running the suite. Without that, a clean clone cannot run
# these tests at all.
test-cli: engine
	$(CARGO) build --locked --release --features cli --bin smarttree
	python3 -m unittest tests.test_cli -v

# Route B: reaching folders the sandbox denies, via a security-scoped bookmark.
#
# A sandboxed build cannot reach /Users, /private/var or /opt, and measured,
# Full Disk Access does NOT lift App Sandbox — so whole-disk coverage needs the
# user to choose the folder once and the app to store a bookmark. This suite
# pins the entitlement the route depends on (without
# `files.bookmarks.app-scope` bookmark creation fails outright, error 256) and
# the state contract the scan path reads: no bookmark grants nothing, a corrupt
# one fails safe, `forget()` really clears it, and a repeated `hold()` does not
# leak the process-wide extension. The bookmark round-trip itself needs the
# sandbox and the entitlement, so the user's own click is its end-to-end
# evidence.
test-scoped-access:
	@mkdir -p .build
	swiftc tests/swift/scoped-access.swift app/ScopedAccess.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -o .build/scoped-access-tests
	.build/scoped-access-tests

# The Full Disk Access grant must be reachable for the running build.
#
# TCC identifies an app by its designated requirement, and two shapes in this
# repo broke that: the FDA card named the *other* bundle (so the user granted the
# wrong app), and `deploy-sandbox` signed ad-hoc, pinning the DR to a cdhash that
# changes on every rebuild (so the grant was dropped by the next build). Both are
# reported as "I already granted it and restarted" with the prompt still up.
# Structural assertions on the sources, because neither can be reproduced without
# installing both bundles and clicking through System Settings.
test-fda-grant:
	@mkdir -p .build
	swiftc tests/swift/fda-grant.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -o .build/fda-grant-tests
	.build/fda-grant-tests

# A blocked scan request must be presented — even when a scan is on screen.
#
# Reported as "I click Macintosh HD but it does not scan or do anything", after
# the app had already scanned Applications, while the same click from the empty
# window showed the FDA card and worked. `requestScan` refuses a whole-disk
# request without FDA and returns; the card asking the question was rendered
# only when `model.tree == nil`, so with a finished tree the request was set and
# never shown. The same shape hid the sandboxed build's "that folder gave no
# access" card, which a pick can raise while a scan is displayed.
#
# Compiled against the real shipping sources (the whole app except Main.swift),
# because the defect is the wiring between the view's cover condition and the
# gate state — no typecheck sees it. `ScanOverlay`'s precedence is executed;
# the window's use of it is pinned structurally, comment-stripped and scoped to
# the declarations that own the behaviour.
test-scan-gate: engine
	@mkdir -p .build
	swiftc tests/swift/scan-gate.swift $(filter-out app/Main.swift,$(wildcard app/*.swift)) \
	    -import-objc-header app/bz.h \
	    -parse-as-library \
	    -swift-version 6 -default-isolation MainActor \
	    -target arm64-apple-macos$(MIN_MACOS) \
	    -L target/release -lsmarttree \
	    -framework DiskArbitration -framework IOKit -framework Security \
	    -o .build/scan-gate-tests
	.build/scan-gate-tests

# The Settings handoff: "Add a model provider" must select the Model Providers
# pane AND raise the add form, including when the click arrives before Settings
# exists. NOTE the test file MUST NOT be named `settingsrouter.swift`: swiftc
# then collides with the app's own SettingsRouter source and silently drops the
# @main entry point ("Undefined symbols: _main"), which is a compiler quirk, not
# a code error.
# test-router depends on the two suites whose binaries it re-runs, so the
# target is correct when invoked on its own — not only when `test` happens to
# run them first (which is how it silently relied on ordering before).
test-router: test-doclinks test-readme
	@mkdir -p .build
	swiftc tests/swift/router-handoff.swift app/SettingsRouter.swift \
	    $(SWIFT_TEST_FLAGS) \
	    -o .build/router-tests
	.build/router-tests

# The 7 Localizable.strings tables must stay in lockstep: a key added to one
# and forgotten in another renders English in that language, and a duplicate
# key makes which translation wins undefined. Also checks that every
# String(localized:) key in app/*.swift is actually defined somewhere.
test-l10n:
	python3 tests/check-l10n.py

# ---------------------------------------------------------------------------
# Clean
# ---------------------------------------------------------------------------

clean:
	rm -rf build .build SmartTree.dmg SHA256SUMS.txt
