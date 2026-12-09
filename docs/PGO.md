# Profile-Guided Optimization for the core

The jitless engine is dozens of tiny handlers with cold tails, which is exactly what PGO lays out
and inlines well. One command records a profile; after that every core build uses it on its own.

```bash
Tools/pgo/pgo.sh record     # build + install the instrumented app, play, pull, merge, rebuild
Tools/pgo/pgo.sh status     # what the profile was recorded from, and how stale it is
Tools/pgo/pgo.sh device     # which connected device `record` would use (PGO_DEVICE=<name|udid>)
Tools/pgo/pgo.sh merge DIR  # merge .profraw files you already have
Tools/pgo/pgo.sh clean      # drop the instrumented build dirs
```

## What `record` does
1. Builds the app with `DOL_PGO=generate` (scheme `iCube (NJB)`, configuration
   `Debug (Non-Jailbroken)`, so it installs next to your everyday app). The instrumented core lives
   in its own build dir (`build-<platform>-Release-pgogen`); the normal one is untouched.
2. Checks the embedded core really is instrumented, installs and launches it.
3. You play: a few minutes per game, in heavy scenes, exiting to the library between games. The mix
   you play IS the profile. Go to the Home Screen when done: that flushes the counters to
   `Documents/Software/pgo/icube-*.profraw` (the app also flushes whenever a game is stopped).
4. Pulls that folder with `devicectl`, merges with `llvm-profdata` into `pgo/icube.profdata`, and
   refuses the result unless it contains the interpreter's hot code (`CachedInterpreter`,
   `MicroOpHandlers`). The previous profile is kept as `icube.profdata.prev`.
5. Rebuilds the optimized core (`PGO_NO_REBUILD=1` skips this).

## Captures over the debug API
With the instrumented app running and `iproxy 8723 8723` up, a script or an agent can record
without touching the phone or `devicectl`. A capture sets a preset's settings, boots a game, zeroes
the counters once it runs, waits, flushes, and downloads the `.profraw` to `build-pgo/profraw`:

```bash
cd Tools/mcp
uv run python -m icube_debug.pgo presets
uv run python -m icube_debug.pgo capture --game GZLE01 --seconds 120 --preset hybrid --slot 1
uv run python -m icube_debug.pgo merge
```

The presets are shader compilation modes and the cached interpreter (`icube_debug/pgo.py`); the
settings they change are put back afterwards. Nobody plays during an unattended capture, so give a
save-state `--slot` that starts inside gameplay. The MCP server has the same thing as `pgo_begin`,
`pgo_end`, `pgo_capture`, `pgo_merge` (`Tools/mcp/README.md`); `pgo_begin` without a game marks the
start of a capture you play by hand. Routes: `docs/dev/debug-api.md`.

## Automatic use
`BuildiOSXCFramework.py` (`resolve_pgo()`) uses `pgo/icube.profdata` whenever it exists: Xcode's
"Build Dolphin Core" phase, manual runs and CI alike. `DOL_PGO=off` opts a build out;
`DOL_PGO=use DOL_PGO_PROFILE=<path>` picks another profile. Commit `pgo/icube.profdata` and its
`.meta.json` so CI and TestFlight builds get it too.

## Staleness
Clang ignores the profile for any function whose code changed since recording, so an old profile is
harmless but does less and less. `pgo.sh status` counts core commits since the recording; re-record
after significant engine work (it says when).

## Notes
- IR-based PGO (`-fprofile-generate` / `-fprofile-use`): counters sit after inlining, which is what
  the handlers' block layout wants.
- The first instrumented build and the first optimized build are each a full core build.
- `PGO_KEEP_OLD=1` merges a new recording into the existing profile (e.g. to add one more game).
