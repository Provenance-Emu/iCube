# Agent workflow guide

This repository is a Dolphin emulator fork with an iOS/tvOS app (**iCube**). Most agent work happens in `Source/iOS/App/` (Swift/ObjC UI) or `Source/Core/` (C++ emulator).

**Start with [GitHub ownership and handoffs](docs/dev/github-work-coordination.md)** for current issue/PR ownership and release priorities. GitHub issues, pull requests and milestones are the project-management source of truth for Claude, Codex and local sessions. Check the owner and linked PRs before editing, record the session/branch/checkpoint, and preserve tested versus pending work before handing off or archiving. Do not start a second implementation for already-owned work.

Read [`docs/HANDOFF.md`](docs/HANDOFF.md) for implementation history, design-system context and traps; reconcile its dated snapshots against the live GitHub records. Continue release work through the existing [App Store tracker #51](https://github.com/Provenance-Emu/iCube/issues/51) and linked milestone/issues.

## Quick orientation

| Area | Path |
|------|------|
| iOS/tvOS app (Tuist) | `Source/iOS/App/` |
| App UI (Swift) | `Source/iOS/App/Common/Swift/` |
| Emulation bridge | `Source/iOS/App/Common/Emulation/` |
| Dolphin core (C++) | `Source/Core/` |
| Pinned Dolphin core (release download) | `Tools/core/core-pin.json`, `make core` → `build/xcframework/` (untracked) |
| iOS core xcframework build from source | `BuildiOSXCFramework.py` → `build/xcframework/` |
| iOS build docs | [`Source/iOS/BUILDING.md`](Source/iOS/BUILDING.md) |

## Bootstrap (cold start)

```sh
git submodule update --init --recursive
brew install cmake ninja tuist bartycrouch
cd Source/iOS/App && make generate   # downloads the pinned core, then tuist generate
```

Open `Source/iOS/App/iCube.xcworkspace`. Do **not** rely on the root `Readme.md` iOS section alone — use `Source/iOS/BUILDING.md`.

The Dolphin core is not in git. `make core` unpacks the `dolphin-core-<sha>` release named in `Tools/core/core-pin.json` (all five slices, sha256-checked) into `build/xcframework/`. A core built locally is kept there, untracked; `make core CORE_ARGS=--force` restores the pin. CI checks whether the core sources are newer than the pin (`fetch_core.py --freshness`) and then builds the core from them (`.github/workflows/core.yml`) instead of shipping or testing the older one. To make a new core the pin, publish it with `Tools/core/publish_core.sh <run-id>` (see "Publishing a new core" in `Source/iOS/BUILDING.md`).

## Validate a small change

Prefer targeted checks over full core rebuilds:

1. **Swift/ObjC UI only** — build the app scheme without touching C++:
   ```sh
   xcodebuild -workspace Source/iOS/App/iCube.xcworkspace \
     -scheme "iCube (NJB)" -configuration "Debug (Non-Jailbroken)" \
     -destination "generic/platform=iOS" CODE_SIGNING_ALLOWED=NO build
   ```
2. **C++ core change** — expect a long rebuild via `BuildiOSXCFramework.py` or the Xcode **Build Dolphin Core** phase.
3. **Unit tests** — `iCubeTests` target via scheme `iCube (NJB)` test action.

## Conventions

- iOS and tvOS share most Swift sources; gate platform-specific APIs with `#if os(iOS)` / `#if os(tvOS)`.
- Tuist project definition: `Source/iOS/App/Project.swift`. Regenerate with `tuist generate` after structural changes.
- ObjC notification name constants use `FOUNDATION_EXPORT` in headers and a single definition in one `.m`/`.mm` file — do not define string constants inline in headers.
- Swift bridging header: `Source/iOS/App/Common/Swift/BridgingHeader.h`.
- **Push first on an open PR.** When a branch already has a pull request, commit and push each fix as soon as it is written (review-bot fixes included), then run local builds and tests while CI runs. Never hold a push for a local build; if the local build fails, push a follow-up. Say in the PR what is still unverified.

## What not to do

- Do not commit `Source/iOS/App/iCube.xcodeproj` or `iCube.xcworkspace` (gitignored; Tuist-generated).
- Do not commit anything under `build/`; the core comes from the pinned release, not git.
- Do not run a full Dolphin desktop build to validate an iOS UI tweak.

## CI reference

GitHub Actions workflow: `.github/workflows/build.yml` — unpacks the pinned PVlibDolphin release (`Tools/release-audit/prepare-release-core.sh`; a manual `export_core` run builds a new one instead), runs `tuist generate`, then archives the `iCube (NJB)` / `iCube (JB)` schemes from `iCube.xcworkspace`. `release.yml` does the same for a published release. There is no committed Xcode project.

<!-- revyl:skills:start -->
## Revyl
Revyl work (cloud iOS/Android/browser devices, Revyl tests, Atlas) starts at the `revyl-cli` skill. Explore the project first, then read the one guide that fits before running `revyl`:
- run or verify the app on a device: `revyl skill show dev-loop` · write a test: `create` · failed run: `analyze`
- import existing tests: `import-tests` · simplify tests: `optimize-tests` · app screens and coverage: `atlas`
- Figma vs app: `figma-review` · iOS vs Android: `cross-platform-review` · a page or board of the app: `artifacts`
- Only when explicitly asked: `auth-bypass`, `atlas-review` (Atlas feedback edits).
<!-- revyl:skills:end -->
