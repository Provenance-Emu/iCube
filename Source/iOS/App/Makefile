# iCube — task entrypoints for the iOS/tvOS app.
#
# Lives here rather than at the repo root because this is the app: Project.swift,
# Tuist.swift and the generated iCube.xcworkspace are all in this directory, and
# `tuist generate` must run from it. The repo root is the Dolphin CMake tree.
#
#   cd Source/iOS/App && make testflight
#
.PHONY: help core xcframework generate dev open lint format test ui test-ui gate-release testflight testflight-tvos \
	mac run-mac testflight-mac testflight-all release-dry clean mcp-install mcp-test mcp-smoke webserver-bench

# Repo root — BuildiOSXCFramework.py and ExportOptions/ live there, not here.
ROOT := $(shell git rev-parse --show-toplevel)

# --- 1Password secret resolution -------------------------------------------
# .env may hold `op://` REFERENCES rather than values. Sourcing it directly would
# export the literal string "op://..." into release.sh, which fails confusingly.
# When references are present, run release.sh under `op run`, which resolves them
# into the child process environment only — never to disk, and masked in output.
# With a plain .env (or none), RELEASE_RUNNER is empty and ordinary exported
# ASC_API_KEY_* variables work, so a flaky 1Password never blocks a release.
ENV_HAS_OP_REFS := $(shell test -f .env && grep -qE '^[A-Za-z_][A-Za-z0-9_]*=op://' .env && echo 1)
# The same references exported in the shell (no .env) need `op run` too; it
# resolves op:// values it finds in the inherited environment.
SHELL_HAS_OP_REFS := $(if $(filter op://%,$(ASC_API_KEY_ID) $(ASC_API_ISSUER_ID) $(ASC_API_KEY_PATH) $(ASC_API_KEY_CONTENT)),1)
ifeq ($(ENV_HAS_OP_REFS),1)
RELEASE_RUNNER := op run --env-file=.env --
else ifeq ($(SHELL_HAS_OP_REFS),1)
RELEASE_RUNNER := op run --
else
RELEASE_RUNNER :=
endif

help:
	@echo "iCube tasks (run from Source/iOS/App):"
	@echo "  make core         — download the pinned Dolphin core release into build/xcframework"
	@echo "  make xcframework  — build PVlibDolphin.xcframework from source (iOS + tvOS, device + sim)"
	@echo "  make generate     — make core, then tuist generate"
	@echo "  make test         — run iCubeTests on an iOS simulator (SIM=\"iPhone 17 Pro\")"
	@echo "  make ui           — build the app for a simulator without rebuilding the Dolphin core"
	@echo "  make test-ui      — run iCubeTests without rebuilding the core (ONLY=\"ClassA ClassB\")"
	@echo "  make gate-release — compile Release (Non-Jailbroken) for iOS and tvOS (what CI archives)"
	@echo "  make dev          — generate + open the workspace"
	@echo "  make lint         — SwiftLint"
	@echo "  make format       — SwiftFormat (check only, no writes)"
	@echo "  make testflight   — archive + auto-bump build number + upload iOS to TestFlight"
	@echo "  make testflight-tvos — same, tvOS"
	@echo "  make mac          — Mac Catalyst Debug build, ad-hoc signed (make run-mac also opens it)"
	@echo "  make testflight-mac  — same, Mac Catalyst (needs: python3 BuildiOSXCFramework.py -p MAC_CATALYST)"
	@echo "  make testflight-all  — iOS, tvOS, then the Mac if its core slice is built (never in parallel)"
	@echo "  make release-dry  — print the release commands without executing them"
	@echo "  make clean        — remove generated project + archives"
	@echo "  make mcp-install  — uv sync the Tools/mcp debug MCP project"
	@echo "  make mcp-test     — run Tools/mcp's pytest suite"
	@echo "  make mcp-smoke    — live smoke test against a device on iproxy (needs a game booted)"
	@echo "  make webserver-bench — WebDAV vs browser PUT vs multipart upload throughput (Bonjour or URL=http://ip/)"
	@echo ""
	@echo "First run on a fresh clone:"
	@echo "  make generate && make testflight"
	@echo ""
	@echo "TestFlight needs ASC_API_KEY_ID, ASC_API_ISSUER_ID, and one of"
	@echo "ASC_API_KEY_PATH / ASC_API_KEY_CONTENT. See .env.sample."
ifeq ($(ENV_HAS_OP_REFS),1)
	@echo "Secrets: resolving .env op:// references via 'op run'."
endif

# The Dolphin core is not tracked in git. `core` unpacks the release pinned in
# Tools/core/core-pin.json (cached after the first download; a no-op when it is already there).
# It keeps a core you built locally and says so; CORE_ARGS=--force replaces that with the pin.
# It must run BEFORE `tuist generate`, which resolves the binary target eagerly.
CORE_ARGS ?=
core:
	python3 "$(ROOT)/Tools/core/fetch_core.py" $(CORE_ARGS)

# Builds the core from source instead, over whatever `core` unpacked.
xcframework:
	cd "$(ROOT)" && python3 BuildiOSXCFramework.py \
		--platforms OS64 SIMULATORARM64 TVOS SIMULATOR_TVOS

generate: core
	tuist generate --no-open

dev: generate
	open iCube.xcworkspace

open: dev

lint:
	swiftlint lint --config "$(ROOT)/.swiftlint.yml"

format:
	swiftformat --lint --config "$(ROOT)/.swiftformat" .

# --- Release ----------------------------------------------------------------
# Wrap Scripts/release.sh, a local mirror of .github/workflows/testflight.yml.
# The build number auto-bumps to an epoch timestamp inside the script and is
# passed on the xcodebuild command line — no file to edit, no commit, no manual
# bump (iCube's version lives in Project.swift, not an xcconfig).

# Unit tests on the iOS simulator. CODE_SIGNING_ALLOWED=NO does NOT work here: the vendored
# Externals/MoltenVK-iOS xcframework is unsigned and current simulator runtimes refuse to dyld-load
# an unsigned image ("Trying to load an unsigned library"), so let the embed phase ad-hoc sign it.
# iCubeTests is iOS-only (no tvOS platform on the test target). 213 tests green on 2026-09-26.
#
# TEST_ARGS is an escape hatch for extra xcodebuild flags without duplicating this recipe
# elsewhere — CI (.github/workflows/tests.yml) passes `-resultBundlePath` through it so the
# xcresult bundle lands somewhere it can upload as an artifact; local runs leave it empty.
#
# DEST overrides the whole -destination. CI passes `platform=iOS Simulator,id=<udid>`: any
# `name=` in the specifier makes xcodebuild add OS:latest, so a udid on an older runtime (the
# newest one the pinned Xcode supports) never matches and the run dies before building.
SIM ?= iPhone 17 Pro
DEST ?= platform=iOS Simulator,name=$(SIM)
TEST_ARGS ?=
test:
	xcodebuild test -workspace iCube.xcworkspace -scheme "iCube (NJB)" \
	  -configuration "Debug (Non-Jailbroken)" -destination "$(DEST)" \
	  -derivedDataPath build-Xcode-ios \
	  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
	  $(TEST_ARGS)

# The fast loop for UI work: the "iCube (UI)" scheme (Project.swift) links the prebuilt core slice
# instead of rebuilding it, and warns when Source/Core is newer than that slice. Same configuration
# and derived data as `make test`, so the two share one incremental build.
# `make fast` (Tools/dev-loop) is the stricter loop: it pins an accepted core and refuses a stale one;
# this one needs no setup and is also a scheme in Xcode.
# ONLY names test classes: `make test-ui ONLY="ControllerHubModelBuilderTests PlaysAsTests"`.
UI_BUILD = -workspace iCube.xcworkspace -scheme "iCube (UI)" \
	  -configuration "Debug (Non-Jailbroken)" -destination "$(DEST)" \
	  -derivedDataPath build-Xcode-ios \
	  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
ONLY ?=
ui:
	xcodebuild build $(UI_BUILD)

test-ui:
	xcodebuild test $(UI_BUILD) $(foreach class,$(ONLY),-only-testing:iCubeTests/$(class)) $(TEST_ARGS)

# Mac Catalyst, Debug. Needs the Catalyst core slice first (from the repo root:
# python3 BuildiOSXCFramework.py -p MAC_CATALYST). The build is unsigned and then signed ad hoc with
# Project/Entitlements/MacDev.entitlements: the sandbox and network keys of the App Store build, and
# none of the keys an ad-hoc signature is refused for (app group, iCloud, shared keychain).
# The sandbox matters: without it the app keeps its library in your real ~/Documents and macOS
# blocks launch on a "would like to access your Documents folder" prompt.
# So this app has no iCloud, app group or shared keychain; a TestFlight build is the test for those.
MAC_APP = build-Xcode-mac/Build/Products/Debug (Non-Jailbroken)-maccatalyst/iCube.app
mac:
	xcodebuild build -workspace iCube.xcworkspace -scheme "iCube (UI)" \
	  -configuration "Debug (Non-Jailbroken)" -destination "generic/platform=macOS,variant=Mac Catalyst" \
	  -derivedDataPath build-Xcode-mac CODE_SIGNING_ALLOWED=NO
	codesign --force --deep --sign - "$(MAC_APP)"
	codesign --force --sign - --entitlements Project/Entitlements/MacDev.entitlements "$(MAC_APP)"
	@echo "Built: $(MAC_APP)"

run-mac: mac
	open -n "$(MAC_APP)"

# CI and TestFlight archive the Release configuration; the Debug gates and `make test` never
# compile it, so #if DEBUG mistakes only surface here. Run before pushing UI/Swift changes.
gate-release:
	xcodebuild build -workspace iCube.xcworkspace -scheme "iCube (NJB)" -configuration "Release (Non-Jailbroken)" \
	  -destination generic/platform=iOS  -derivedDataPath build-Xcode-ios  CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E ": error:|BUILD (SUCCEEDED|FAILED)"
	xcodebuild build -workspace iCube.xcworkspace -scheme "iCube (NJB)" -configuration "Release (Non-Jailbroken)" \
	  -destination generic/platform=tvOS -derivedDataPath build-Xcode-tvos CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E ": error:|BUILD (SUCCEEDED|FAILED)"

testflight:
	$(RELEASE_RUNNER) ./Scripts/release.sh --channel testflight --platform ios

testflight-tvos:
	$(RELEASE_RUNNER) ./Scripts/release.sh --channel testflight --platform tvos

testflight-mac:
	$(RELEASE_RUNNER) ./Scripts/release.sh --channel testflight --platform mac

testflight-all:
	$(RELEASE_RUNNER) ./Scripts/release.sh --channel testflight --platform all

release-dry:
	$(RELEASE_RUNNER) ./Scripts/release.sh --channel testflight --platform all --dry-run

clean:
	rm -rf iCube.xcodeproj iCube.xcworkspace Derived "$(ROOT)/build/archives" "$(ROOT)/build/export"

# --- Debug MCP (Tools/mcp) ---------------------------------------------------
mcp-install:
	cd "$(ROOT)/Tools/mcp" && uv sync
mcp-test:
	cd "$(ROOT)/Tools/mcp" && uv run pytest -q
# Needs a device on `iproxy 8723 8723` with a game booted.
mcp-smoke:
	cd "$(ROOT)/Tools/mcp" && uv run python -m icube_debug.smoke

# --- Upload server benchmark ----------------------------------------------
# Open Settings on the device first so the server is up. URL=http://ip/ skips Bonjour.
webserver-bench:
	./Scripts/webserver_transfer_bench.sh $(if $(URL),--url $(URL),)

# Incremental DEV build/test/capture loop; see Tools/dev-loop/README.md.
.PHONY: fast
fast:
	python3 "$(ROOT)/Tools/dev-loop/icube.py" $(ARGS)
