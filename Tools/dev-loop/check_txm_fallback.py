"""Check one ICUBE-1BF device run without exporting raw device logs."""

import argparse
import re
from pathlib import Path


def check_run(game, *logs):
    """Require four distinct cold launches in fallback, seed, recovery, repeat order."""
    phases = ("fallback", "seed", "recovery", "repeat")
    if len(logs) != len(phases):
        raise ValueError("expected four console captures")
    pids = set()
    for phase, log in zip(phases, logs):
        cookie = int(phase == "recovery")
        launches = re.findall(r"iCube\[(\d+):\d+\] \[QA397\] launch cookie=([01])\b", log)
        if len(launches) != 1 or launches[0][1] != str(cookie):
            raise ValueError(f"{phase}: expected one launch with cookie={cookie}")
        pid = launches[0][0]
        if set(re.findall(r"iCube\[(\d+):\d+\]", log)) != {pid}:
            raise ValueError(f"{phase}: mixed app processes")
        if pid in pids:
            raise ValueError(f"{phase}: reused process, expected a cold launch")
        pids.add(pid)

        expected = [f"launch cookie={cookie}"]
        if phase == "seed":
            expected.append("persisted interrupted-handshake fixture=1")
        else:
            expected.extend([
                f"txm=1 acquired=1 attached=0 cookieBefore={cookie}",
                "mode=txm-interpreter-fallback cpu=5 software=1 authorized=0 cookieAfter=0",
            ])
        markers = re.findall(r"\[QA397\] ([^\r\n]*)", log)
        if [line.strip() for line in markers] != expected:
            raise ValueError(f"{phase}: unexpected TXM decision or cookie sequence")
        starts = re.findall(r"@ START (\S+)", log)
        if phase == "seed":
            if starts:
                raise ValueError("seed: a game started before relaunch")
            continue
        if starts != [game]:
            raise ValueError(f"{phase}: expected one start of {game}")
        decision = log.index("[QA397] mode=")
        start = log.index("@ START ")
        if start < decision or re.findall(r"\bMAIN_CPU_CORE=(\d+)\b", log[start:]) != ["5"]:
            raise ValueError(f"{phase}: missing cached interpreter at game start")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--game", default="GLME01", help="expected game ID (default GLME01)")
    for phase in ("fallback", "seed", "recovery", "repeat"):
        parser.add_argument(phase, type=Path)
    args = parser.parse_args()
    try:
        paths = (args.fallback, args.seed, args.recovery, args.repeat)
        check_run(args.game, *(path.read_text(errors="replace") for path in paths))
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(f"PASS {args.game}: TXM fallback, seeded cookie recovery and repeat boot")
    print("Not evaluated: successful JIT, execution beyond 64 MiB or full 160 MiB coverage.")


if __name__ == "__main__":
    main()
