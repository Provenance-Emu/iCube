"""PGO captures over the debug API (`/api/debug/pgo...`, an instrumented core only).

A capture is a named run: set the settings a preset asks for, boot a game, zero the
counters so launch and boot stay out of the profile, let it run, flush, pull the
`.profraw` files to this Mac. `begin` and `end` are the two halves, for a capture
somebody plays by hand; `capture` runs both with a sleep between.

Command line (same thing, for scripts and agents without MCP):

    uv run python -m icube_debug.pgo capture --game GZLE01 --seconds 120 --preset hybrid
    uv run python -m icube_debug.pgo presets
"""
from __future__ import annotations
import argparse, json, re, subprocess, sys, time
from pathlib import Path
from typing import Callable
from .device import Device, DeviceError

REPO_ROOT = Path(__file__).resolve().parents[3]
DEFAULT_OUT = REPO_ROOT / "build-pgo" / "profraw"
MERGE_SCRIPT = REPO_ROOT / "Tools" / "pgo" / "pgo.sh"
NAME_RE = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}")
MAX_CAPTURE_SECONDS = 1800
BOOT_TIMEOUT_SECONDS = 120
STOP_TIMEOUT_SECONDS = 60
POLL_SECONDS = 1.0
IDLE_STATES = ("uninitialized", "unknown")

# DEVICE settings keys (GET /api/settings). gfxShaderCompilationMode: 0 specialized,
# 1 exclusive ubershaders, 2 hybrid ubershaders. mainCpuCore 5 is the cached interpreter.
PRESETS: dict[str, dict] = {
    "current": {},
    "hybrid": {"gfxShaderCompilationMode": 2},
    "specialized": {"gfxShaderCompilationMode": 0},
    "exclusive": {"gfxShaderCompilationMode": 1},
    "interpreter": {"mainCpuCore": 5},
    "interpreter-hybrid": {"mainCpuCore": 5, "gfxShaderCompilationMode": 2},
    "interpreter-specialized": {"mainCpuCore": 5, "gfxShaderCompilationMode": 0},
}

# Settings to put back at `end`, per device base URL, for a begin/end pair split over two calls.
_restore: dict[str, dict] = {}


def check_name(name: str) -> str:
    if not NAME_RE.fullmatch(name):
        raise ValueError(f"bad capture name {name!r}: letters, digits, '.', '-', '_', at most 64")
    return name


def settings_for(preset: str, overrides: dict | None = None) -> dict:
    if preset not in PRESETS:
        raise ValueError(f"unknown preset {preset!r}; one of {', '.join(PRESETS)}")
    return {**PRESETS[preset], **(overrides or {})}


def wait_for_state(dev: Device, want: Callable[[str], bool], timeout: float,
                   sleep: Callable[[float], None] = time.sleep) -> str:
    deadline = time.monotonic() + timeout
    while True:
        state = dev.get("/api/health").get("core_state", "unknown")
        if want(state):
            return state
        if time.monotonic() >= deadline:
            raise DeviceError(f"core still '{state}' after {timeout:.0f}s")
        sleep(POLL_SECONDS)


def stop_game(dev: Device, sleep: Callable[[float], None] = time.sleep) -> None:
    if dev.get("/api/health").get("core_state", "unknown") in IDLE_STATES:
        return
    dev.post("/api/debug/stop")
    wait_for_state(dev, lambda s: s in IDLE_STATES, STOP_TIMEOUT_SECONDS, sleep)


def apply_settings(dev: Device, values: dict) -> dict:
    """Set `values`; return what each key held before, for `restore_settings`."""
    if not values:
        return {}
    known = dev.get("/api/settings")
    unknown = [k for k in values if k not in known]
    if unknown:
        raise ValueError(f"unknown settings keys: {', '.join(unknown)}")
    previous = {k: known[k].get("value") for k in values}
    for key, value in values.items():
        dev.post(f"/api/settings/{key}", {"value": value})
    return previous


def restore_settings(dev: Device, previous: dict) -> None:
    for key, value in previous.items():
        dev.post(f"/api/settings/{key}", {"value": value})


def begin(dev: Device, name: str, game_id: str | None = None, preset: str = "current",
          settings_overrides: dict | None = None, slot: int | None = None,
          sleep: Callable[[float], None] = time.sleep) -> dict:
    """Start capture `name`. With `game_id`, stops whatever runs, applies the preset and
    boots it (settings are boot-time for the most part); without, captures what is running."""
    check_name(name)
    values = settings_for(preset, settings_overrides)
    status = dev.get("/api/debug/pgo")
    if not status.get("available"):
        raise DeviceError("core is not instrumented (build it with DOL_PGO=generate)")
    if game_id:
        stop_game(dev, sleep)
        previous = apply_settings(dev, values)
        _restore[dev.base] = previous
        dev.post("/api/debug/boot", {"gameID": game_id})
        wait_for_state(dev, lambda s: s == "running", BOOT_TIMEOUT_SECONDS, sleep)
        if slot is not None:
            dev.post("/api/debug/loadstate", {"slot": slot})
    else:
        if values:
            raise ValueError("a preset or settings_overrides needs game_id: they apply at boot")
        previous = {}
    status = dev.post("/api/debug/pgo/capture", {"name": name, "reset": True})
    return {"capture": name, "game_id": game_id, "settings": values, "previous": previous,
            "directory": status.get("directory")}


def fetch(dev: Device, out_dir: Path | str = DEFAULT_OUT, capture: str | None = None) -> list[dict]:
    """Download the device's .profraw files (only `capture`'s when given) into `out_dir`."""
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    pulled = []
    for entry in dev.get("/api/debug/pgo").get("files", []):
        name = entry["name"]
        if capture and not name.startswith(f"{capture}-"):
            continue
        if not NAME_RE.fullmatch(name) or not name.endswith(".profraw"):
            continue  # the name is device data and becomes a local path
        data = dev.get_bytes(f"/api/debug/pgo/file?name={name}")
        (out / name).write_bytes(data)
        pulled.append({"name": name, "bytes": len(data), "path": str(out / name)})
    return pulled


def end(dev: Device, out_dir: Path | str = DEFAULT_OUT, stop: bool = True,
        sleep: Callable[[float], None] = time.sleep) -> dict:
    """Flush the running capture, pull its files, stop the game, put settings back."""
    status = dev.post("/api/debug/pgo/flush")
    capture = status.get("capture")
    files = fetch(dev, out_dir, capture)
    if stop:
        stop_game(dev, sleep)
    previous = _restore.pop(dev.base, {})
    restore_settings(dev, previous)
    dev.post("/api/debug/pgo/capture", {"name": "icube", "reset": True})
    return {"capture": capture, "files": files, "restored": previous}


def capture(dev: Device, name: str, game_id: str, seconds: int, preset: str = "current",
            settings_overrides: dict | None = None, slot: int | None = None,
            out_dir: Path | str = DEFAULT_OUT,
            sleep: Callable[[float], None] = time.sleep) -> dict:
    if not 1 <= seconds <= MAX_CAPTURE_SECONDS:
        raise ValueError(f"seconds must be 1...{MAX_CAPTURE_SECONDS}")
    started = begin(dev, name, game_id, preset, settings_overrides, slot, sleep)
    try:
        sleep(seconds)
    finally:
        result = end(dev, out_dir, True, sleep)
    return {**started, **result, "seconds": seconds}


def merge(profraw_dir: Path | str = DEFAULT_OUT) -> dict:
    """Run `Tools/pgo/pgo.sh merge DIR`: writes pgo/icube.profdata if the result passes its gate."""
    done = subprocess.run([str(MERGE_SCRIPT), "merge", str(profraw_dir)], cwd=REPO_ROOT,
                          capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return {"ok": done.returncode == 0, "exit": done.returncode,
            "output": (done.stdout + done.stderr)[-4000:]}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="icube_debug.pgo", description=__doc__.split("\n")[0])
    parser.add_argument("--device", default="127.0.0.1:8723")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("presets")
    sub.add_parser("status")
    cap = sub.add_parser("capture")
    cap.add_argument("--game", required=True)
    cap.add_argument("--seconds", type=int, required=True)
    cap.add_argument("--preset", default="current", choices=sorted(PRESETS))
    cap.add_argument("--name")
    cap.add_argument("--slot", type=int)
    cap.add_argument("--out", default=str(DEFAULT_OUT))
    pull = sub.add_parser("fetch")
    pull.add_argument("--out", default=str(DEFAULT_OUT))
    mrg = sub.add_parser("merge")
    mrg.add_argument("--dir", default=str(DEFAULT_OUT))
    args = parser.parse_args(argv)

    if args.command == "presets":
        result = PRESETS
    elif args.command == "merge":
        result = merge(args.dir)
    else:
        dev = Device(args.device, timeout=120)
        if args.command == "status":
            result = dev.get("/api/debug/pgo")
        elif args.command == "fetch":
            result = fetch(dev, args.out)
        else:
            name = args.name or f"{args.game}-{args.preset}"
            result = capture(dev, name, args.game, args.seconds, args.preset, None, args.slot, args.out)
    json.dump(result, sys.stdout, indent=2)
    print()
    return 0 if not isinstance(result, dict) or result.get("ok", True) else 1


if __name__ == "__main__":
    sys.exit(main())
