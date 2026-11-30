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
| iOS core xcframework build | `BuildiOSXCFramework.py` → `build/xcframework/` |
| iOS build docs | [`Source/iOS/BUILDING.md`](Source/iOS/BUILDING.md) |

## Bootstrap (cold start)

```sh
git submodule update --init --recursive
brew install cmake ninja tuist bartycrouch
cd Source/iOS/App && tuist generate
```

Open `Source/iOS/App/iCube.xcworkspace`. Do **not** rely on the root `Readme.md` iOS section alone — use `Source/iOS/BUILDING.md`.

For **iOS Simulator** builds, rebuild the xcframework with simulator slices first:

```sh
python3 BuildiOSXCFramework.py -a
```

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
- Do not assume simulator builds work out of the box — the committed xcframework may be device-only.
- Do not run a full Dolphin desktop build to validate an iOS UI tweak.

## CI reference

GitHub Actions workflow: `.github/workflows/build.yml` — builds the PVlibDolphin xcframework, runs `tuist generate`, then archives the `iCube (NJB)` / `iCube (JB)` schemes from `iCube.xcworkspace`. `release.yml` does the same for a published release. There is no committed Xcode project.
