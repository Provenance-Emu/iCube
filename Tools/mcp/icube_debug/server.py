"""FastMCP server exposing the iCube debug API as MCP tools.

Route reference: `docs/dev/debug-api.md` in the main repo. All routes are
loopback-only (127.0.0.1:8723 on-device); reach them from a Mac via
`iproxy 8723 8723` (see the README).

Key namespaces (do not confuse these -- see `compare_with_upstream` below):
- `settings_get`/`settings_set`/`settings_all`/`settings_reset` and the
  `settings_overrides` dict on `run_scenario`/`compare_with_upstream` take
  DEVICE settings keys: the camelCase names from `GET /api/settings`
  (`DOLSettingsKeyBridge`), e.g. `gfxHackFastMath`, `gfxEfbScale`.
- The oracle (upstream Dolphin.app, used by `compare_with_upstream`) is
  configured with Dolphin's own `-C` INI-style keys instead:
  `Graphics.Settings.*` / `Dolphin.Core.*`, e.g.
  `Graphics.Settings.InternalResolution`, `Dolphin.Core.CPUCore`. These are
  never auto-translated from device keys -- a scenario that wants a
  non-default oracle run must set `oracle_overrides` explicitly.

`run_scenario`, `compare_with_upstream`, and `bisect_settings` do not boot
the game themselves: they assume it is already booted and paused at frame 0
on the device (the `boot` and `pause` tools), and pass a no-op `boot`
callback into the scenario helpers.
"""
from __future__ import annotations
import asyncio, time
from pathlib import Path
from fastmcp import FastMCP
from fastmcp.utilities.types import Image
from .config import load_config
from .device import Device
from .events import collect_events
from . import pgo as _pgo
from .scenario import Scenario, run_on_device, compare_with_upstream as _compare, bisect_settings as _bisect

mcp = FastMCP("icube", instructions=(
    "Drive an iCube device over its debug API (port 8723 via `iproxy 8723 8723`). "
    "Read render_state to learn what is actually running, not just configured. "
    "run_scenario, compare_with_upstream, and bisect_settings all require the "
    "game to already be booted and paused at frame 0 on the device: use `boot` "
    "then `pause`, they do not boot it themselves. The pgo_* tools record PGO "
    "profiles and need a core built with DOL_PGO=generate (pgo_status says)."))


def _device(base: str) -> Device:
    return Device(base)


@mcp.tool()
def health(device: str = "127.0.0.1:8723") -> dict:
    """Build, game, core state and fps."""
    return _device(device).get("/api/health")


@mcp.tool()
def settings_get(key: str, device: str = "127.0.0.1:8723") -> dict:
    """One setting with its metadata. `key` is a DEVICE key (camelCase, from GET /api/settings), e.g. gfxHackFastMath."""
    return _device(device).get("/api/settings").get(key, {"error": f"unknown key {key}"})


@mcp.tool()
def settings_set(key: str, value: bool | int | float | str, device: str = "127.0.0.1:8723") -> dict:
    """Set a setting; reply says whether it applied live or needs a reboot. `key` is a DEVICE key (camelCase, from GET /api/settings)."""
    return _device(device).post(f"/api/settings/{key}", {"value": value})


@mcp.tool()
def settings_all(device: str = "127.0.0.1:8723") -> dict:
    """Every key with resolved value and per-layer values."""
    return _device(device).get("/api/settings/all")


@mcp.tool()
def settings_reset(keys: list[str] | None = None, all: bool = False, device: str = "127.0.0.1:8723") -> dict:
    """Delete keys from Base/PerGame/CurrentRun layers.

    Pass `keys=[...]` to reset specific DEVICE settings keys (camelCase, from
    GET /api/settings), or `all=True` to reset every key. Calling this with
    neither raises ValueError rather than silently doing nothing -- an empty
    `keys` list posted to the device means "reset all keys" server-side, so
    an accidental empty call would otherwise wipe every setting.
    """
    if not keys and not all:
        raise ValueError("pass keys=[...] or all=True")
    return _device(device).post("/api/settings/reset", {"keys": [] if all else keys})


@mcp.tool()
def snapshot_save(name: str, device: str = "127.0.0.1:8723") -> dict:
    """Save the current resolved value of every settings key under `name` for later diffing with snapshot_diff."""
    return _device(device).post("/api/settings/snapshots", {"name": name})


@mcp.tool()
def snapshot_list(device: str = "127.0.0.1:8723") -> list:
    """Names of all settings snapshots saved on the device via snapshot_save."""
    return _device(device).get("/api/settings/snapshots")


@mcp.tool()
def snapshot_diff(a: str, b: str, device: str = "127.0.0.1:8723") -> list:
    """Settings keys whose resolved value differs between two saved snapshots (by name)."""
    return _device(device).get(f"/api/settings/snapshots/{a}/diff/{b}")


@mcp.tool()
def pause(device: str = "127.0.0.1:8723") -> dict:
    """Pause the emulated core. Required before frame_advance; 409 if the core isn't running."""
    return _device(device).post("/api/debug/pause")


@mcp.tool()
def resume(device: str = "127.0.0.1:8723") -> dict:
    """Resume the emulated core from a paused state; 409 if the core isn't running."""
    return _device(device).post("/api/debug/resume")


@mcp.tool()
def frame_advance(n: int = 1, device: str = "127.0.0.1:8723") -> dict:
    """Advance exactly n emulated frames; core must be paused.

    The device route caps `n` at 600 per call (`DebugAPIRoutes.swift`); calling
    this tool with n > 600 will fail. `run_scenario`/`compare_with_upstream`
    already split larger frame counts into chunks of <= 600 internally -- use
    those instead of calling frame_advance directly in a loop for big advances.
    """
    return _device(device).post("/api/debug/frame-advance", {"n": n})


@mcp.tool()
def savestate(slot: int = 1, device: str = "127.0.0.1:8723") -> dict:
    """Save emulator state to a numbered slot on the device."""
    return _device(device).post("/api/debug/savestate", {"slot": slot})


@mcp.tool()
def loadstate(slot: int | None = None, path: str | None = None, device: str = "127.0.0.1:8723") -> dict:
    """Load emulator state from a numbered slot (default 1), or from an explicit `path` if given."""
    return _device(device).post("/api/debug/loadstate", {"path": path} if path else {"slot": slot or 1})


@mcp.tool()
def screenshot(device: str = "127.0.0.1:8723") -> Image:
    """Current frame as PNG; also saved under ~/.icube-debug/shots/."""
    png = _device(device).get_bytes("/api/debug/screenshot")
    cfg = load_config(); shots = cfg.home / "shots"; shots.mkdir(parents=True, exist_ok=True)
    (shots / f"{time.strftime('%Y%m%d-%H%M%S')}.png").write_bytes(png)
    return Image(data=png, format="png")


@mcp.tool()
def render_state(device: str = "127.0.0.1:8723") -> dict:
    """Mix of runtime and configured state -- field names say which.

    Runtime (actually observed): backend, internal resolution, vertex loader,
    active hacks, and `vi_skip_active` (whether VI-skip is currently in
    effect, from Core::System's CoreTiming). Configured (what Config says,
    NOT verified against the running core -- suffixed `_configured`):
    `cpu_core_configured`, `dual_core_configured`, `vi_skip_mode_configured`,
    `overclock_enable_configured`, `overclock_configured`,
    `vi_overclock_configured`. There is no cheap way to read which CPU core
    is actually in use at runtime, so cpu core state stays configured-only.
    """
    return _device(device).get("/api/debug/render-state")


@mcp.tool()
def logs(tail: int = 200, device: str = "127.0.0.1:8723") -> dict:
    """Last `tail` lines of the device's log buffer."""
    return _device(device).get("/api/logs", tail=tail)


@mcp.tool()
def build_info(device: str = "127.0.0.1:8723") -> dict:
    """Build identification (version, git SHA, build date) reported by the device."""
    return _device(device).get("/api/debug/build-info")


@mcp.tool()
def watch_events(kinds: list[str] | None = None, seconds: int = 10, device: str = "127.0.0.1:8723") -> list:
    """Collect WebSocket events (settings.changed, perf.sample, log.line, core.state) for up to 120 s."""
    return asyncio.run(collect_events(device, kinds, min(seconds, 120)))


@mcp.tool()
def run_scenario(game_id: str, frames: int, settings_overrides: dict | None = None, device: str = "127.0.0.1:8723") -> Image:
    """Pause, advance `frames`, screenshot. `settings_overrides` are DEVICE keys
    (camelCase, e.g. gfxHackFastMath). The game must already be booted and
    paused at frame 0 on the device (`boot`, then `pause`).

    `frames` may exceed the device's 600-frame-per-call cap (DebugAPIRoutes.swift)
    -- this tool posts frame-advance in chunks of at most 600 frames internally.
    """
    png = run_on_device(_device(device), Scenario(game_id, frames, "boot", settings_overrides or {}), lambda g: None)
    return Image(data=png, format="png")


@mcp.tool()
def compare_with_upstream(game_id: str, frames: int, settings_overrides: dict | None = None, threshold: float = 0.97, device: str = "127.0.0.1:8723") -> dict:
    """Run the same scenario on the device and on /Applications/Dolphin.app (the
    upstream oracle); return SSIM score, verdict (pass/fail/indeterminate), and
    image paths. The game must already be booted and paused at frame 0 on the
    device (`boot`, then `pause`).

    `frames` may exceed the device's 600-frame-per-call cap -- frame-advance is
    posted in chunks of at most 600 frames internally.

    `settings_overrides` are DEVICE keys (camelCase, from GET /api/settings,
    e.g. gfxHackFastMath) applied on the device before the run. They are
    NEVER translated into oracle settings -- the oracle always runs with its
    defaults (forced to 1x internal resolution to match the device) unless
    the scenario itself carries an explicit `oracle_overrides` dict of
    Dolphin `-C` keys (`Graphics.Settings.*` / `Dolphin.Core.*`), which this
    tool does not currently expose as a parameter.

    This tool does not call `boot` itself yet, so it cannot restart the game
    from a known origin, so its internal determinism guard (comparing two
    back-to-back device runs before trusting the upstream comparison) will
    usually report `verdict: "indeterminate"` -- the second run starts from
    wherever the first run left the core running, not from frame 0 again.
    Boot and pause the game by hand at frame 0 before calling this."""
    return _compare(_device(device), load_config(), Scenario(game_id, frames, "boot", settings_overrides or {}), lambda g: None, threshold)


@mcp.tool()
def bisect_settings(game_id: str, frames: int, keys: list[str], upstream_png: str, device: str = "127.0.0.1:8723") -> list:
    """Flip each boolean DEVICE settings key (camelCase, e.g. gfxHackFastMath),
    re-run the scenario, and score the result against a saved upstream PNG
    file. The game must already be booted and paused at frame 0 on the
    device (`boot`, then `pause`).
    A key absent from GET /api/settings is reported with `note: "unknown key"`
    rather than being silently skipped like a non-boolean value."""
    return _bisect(_device(device), Scenario(game_id, frames), keys, lambda g: None, Path(upstream_png).read_bytes())


@mcp.tool()
def boot(game_id: str, no_jit: bool = True, device: str = "127.0.0.1:8723") -> dict:
    """Boot a library title by game ID (e.g. GZLE01). The library must be on screen: `stop` a
    running game first. Returns once requested; poll `health` until core_state is running."""
    return _device(device).post("/api/debug/boot", {"gameID": game_id, "noJIT": no_jit})


@mcp.tool()
def stop(device: str = "127.0.0.1:8723") -> dict:
    """Quit the running game back to the library. Poll `health` until core_state is uninitialized."""
    return _device(device).post("/api/debug/stop")


@mcp.tool()
def pgo_status(device: str = "127.0.0.1:8723") -> dict:
    """Whether the core is instrumented, the current capture name, and the .profraw files on the device."""
    return _device(device).get("/api/debug/pgo")


@mcp.tool()
def pgo_presets() -> dict:
    """The capture presets: name -> DEVICE settings applied before the boot."""
    return _pgo.PRESETS


@mcp.tool()
def pgo_begin(name: str, game_id: str | None = None, preset: str = "current",
              settings_overrides: dict | None = None, slot: int | None = None,
              device: str = "127.0.0.1:8723") -> dict:
    """Start a named PGO capture and return; somebody (or `pgo_end` after a wait) finishes it.

    With `game_id`: stops the running game, applies `preset` (see pgo_presets) plus
    `settings_overrides` (DEVICE keys), boots the game, loads save-state `slot` if given, then
    zeroes the counters so launch and boot stay out of the profile. Without `game_id`: zeroes the
    counters for the game already running. Flushes go to <name>-*.profraw until `pgo_end`.
    """
    return _pgo.begin(_device(device), name, game_id, preset, settings_overrides, slot)


@mcp.tool()
def pgo_end(out_dir: str | None = None, stop_game: bool = True, device: str = "127.0.0.1:8723") -> dict:
    """Finish the capture: flush, download its .profraw files to `out_dir` (default
    build-pgo/profraw in the repo), stop the game, restore the settings `pgo_begin` changed."""
    return _pgo.end(_device(device), out_dir or _pgo.DEFAULT_OUT, stop_game)


@mcp.tool()
def pgo_capture(game_id: str, seconds: int, preset: str = "current", name: str | None = None,
                settings_overrides: dict | None = None, slot: int | None = None,
                out_dir: str | None = None, device: str = "127.0.0.1:8723") -> dict:
    """One unattended capture: pgo_begin, run `seconds` (at most 1800), pgo_end.

    Nobody plays, so the profile is whatever the game does alone: pass a save-state `slot` to
    start inside gameplay. This call blocks for the whole run; if your client times tool calls
    out sooner, use pgo_begin and pgo_end instead. `name` defaults to <game_id>-<preset>.
    """
    return _pgo.capture(_device(device), name or f"{game_id}-{preset}", game_id, seconds, preset,
                        settings_overrides, slot, out_dir or _pgo.DEFAULT_OUT)


@mcp.tool()
def pgo_merge(profraw_dir: str | None = None) -> dict:
    """Merge downloaded .profraw files into pgo/icube.profdata (`Tools/pgo/pgo.sh merge`), which
    every later core build uses. Fails if the profile lacks the interpreter's hot code."""
    return _pgo.merge(profraw_dir or _pgo.DEFAULT_OUT)


def main():
    mcp.run()


if __name__ == "__main__":
    main()
