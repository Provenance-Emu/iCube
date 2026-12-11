# Building iCube (iOS / tvOS)

iCube is the Dolphin GameCube/Wii emulator app for iOS, iPadOS, and tvOS. The app target is generated with [Tuist](https://tuist.io); the Dolphin core is a prebuilt `PVlibDolphin.xcframework`, downloaded from a pinned GitHub release.

## Prerequisites

- macOS with Xcode 15+ (Xcode 16+ recommended)
- [Homebrew](https://brew.sh)

Install build tools:

```sh
brew install cmake ninja tuist bartycrouch
```

Clone with submodules:

```sh
git submodule update --init --recursive
```

## Generate the Xcode project

The Tuist workspace (`iCube.xcworkspace`) is gitignored and must be generated locally:

```sh
cd Source/iOS/App
make generate     # make core (the pinned Dolphin core, below), then tuist generate
```

Open `Source/iOS/App/iCube.xcworkspace` in Xcode.

There is no committed Xcode project: **Tuist is the source of truth** for project structure, and CI (`build.yml`, `tests.yml`, `testflight.yml`, `release.yml`) generates it the same way.

## Dolphin core (PVlibDolphin.xcframework)

The app links `build/xcframework/PVlibDolphin.xcframework`. Nothing under `build/` is tracked in git.
Every core is published as a `dolphin-core-<sha>` GitHub release holding `PVlibDolphin.xcframework.zip`
(all five slices: iOS, iOS Simulator, tvOS, tvOS Simulator, Mac Catalyst), `PVlibDolphin.dSYMs.zip` and
`SHA256SUMS`. [`Tools/core/core-pin.json`](../../Tools/core/core-pin.json) names the release this
checkout builds against, with the sha256 of both zips.

`make core` (run by `make generate`, `make dev` and `make open`) unpacks that release:

```sh
cd Source/iOS/App && make core
# or, from the repo root:  python3 Tools/core/fetch_core.py
```

- It downloads the zip with `gh release download` (or `curl` from the public URL), checks its sha256
  and caches it in `~/Library/Caches/iCube/core/<tag>/` (`ICUBE_CORE_CACHE` overrides).
- It unpacks the xcframework and a loose `PVlibDolphin-<slice>.framework` per slice (the
  **Build Dolphin Core** phase and `Scripts/release.sh` read those), and writes a stamp,
  `build/xcframework/.core-pin.json`. When the stamp matches the pin it does nothing.
- A core you built yourself (`BuildiOSXCFramework.py`, PGO, Provenance's `build_slice.py` symlinks) is
  kept, with a warning. `make core CORE_ARGS=--force` replaces it with the pinned one.
  `--strict` (CI) always reinstalls from the verified zip and re-checks every file by sha256.
- `python3 Tools/core/fetch_core.py --status` prints `missing`, `current`, `stale` or `local`.

| Goal | What to do |
|------|------------|
| Build the app (device or simulator) | `make generate`; the pinned core has every slice |
| Rebuild the core after C++ changes | `python3 BuildiOSXCFramework.py` from the repo root (`-p SIMULATORARM64` for one slice); the **Build Dolphin Core** phase also rebuilds it unless `DOL_SKIP_CORE_BUILD=1` or the `iCube (UI)` scheme is used |
| Go back to the pinned core | `make core CORE_ARGS=--force` |

The first full core build compiles a large CMake/Ninja tree and can take 30–60+ minutes depending on
hardware. Subsequent builds are incremental. Local builds are ignored by git, so there is nothing to
restore before committing.

### Publishing a new core

The app's CI (`build.yml`, `testflight.yml`, `release.yml`, via `Tools/release-audit/prepare-release-core.sh`)
always embeds the pinned release, never a core built in that job. To ship a core change:

1. Run the **Build** workflow by hand with **export_core** checked
   (`gh workflow run build.yml --ref <branch> -f export_core=true`). It builds all five slices, checks
   each against its dSYM and uploads `PVlibDolphin.xcframework.zip` and `PVlibDolphin.dSYMs.zip` as the
   run artifact `PVlibDolphin-xcframework-<sha>`.
2. Download that artifact and publish it as a prerelease tagged `dolphin-core-<short sha>`, with a
   `SHA256SUMS` of both zips:
   ```sh
   gh run download <run-id> -n PVlibDolphin-xcframework-<sha> -D core
   (cd core && shasum -a 256 PVlibDolphin.dSYMs.zip PVlibDolphin.xcframework.zip > SHA256SUMS)
   gh release create dolphin-core-<short sha> core/* --prerelease --target <sha> --title "Dolphin core …"
   ```
   (`release.yml` skips `dolphin-core-*` tags: the release already holds the verified core.)
3. Bump `Tools/core/core-pin.json`: the new tag and both sha256 values from `SHA256SUMS`. Run
   `make core CORE_ARGS=--strict` (it replaces any local core build) and build the app against it
   without rebuilding the core (`make ui`, or `DOL_SKIP_CORE_BUILD=1`), then commit the pin.

`Scripts/release.sh` (`make testflight`) does not set `DOL_SKIP_CORE_BUILD`, so a local archive
rebuilds the core from this checkout's sources, as it always has. CI archives embed the pin.

## Build from the command line

From the repo root, after `tuist generate`:

**iOS device (no code signing):**

```sh
xcodebuild \
  -workspace Source/iOS/App/iCube.xcworkspace \
  -scheme "iCube (NJB)" \
  -configuration "Release (Non-Jailbroken)" \
  -destination "generic/platform=iOS" \
  CODE_SIGNING_ALLOWED=NO \
  build
```

**iOS Simulator:**

```sh
xcodebuild \
  -workspace Source/iOS/App/iCube.xcworkspace \
  -scheme "iCube (NJB)" \
  -configuration "Debug (Non-Jailbroken)" \
  -destination "generic/platform=iOS Simulator" \
  CODE_SIGNING_ALLOWED=NO \
  build
```

### Schemes

| Scheme | Use |
|--------|-----|
| `iCube (NJB)` | Non-jailbroken sideload / development |
| `iCube (JB)` | Jailbroken / TrollStore builds |
| `iCube (AppStore)` | App Store configuration |

## Code signing

For local device installs, set your team ID in `Source/iOS/App/Project/Config/DevelopmentTeam.xcconfig` and bundle identifier in `BundleIdentifier.xcconfig`. Command-line builds above disable signing with `CODE_SIGNING_ALLOWED=NO` for CI and smoke tests.

## Troubleshooting

| Symptom | Likely cause |
|---------|--------------|
| `no such module` / missing workspace | Run `make generate` in `Source/iOS/App` |
| `Couldn't find xcframework at …/PVlibDolphin.xcframework` | Run `make core` (or `make generate`) in `Source/iOS/App` |
| Undefined core symbols after pulling | The pin moved but a local core build was kept: `make core CORE_ARGS=--force`, or rebuild the core |
| Missing Externals/watcher sources | Run `git submodule update --init --recursive` |
| Long first build | Expected — the Dolphin core CMake build runs on first link |
