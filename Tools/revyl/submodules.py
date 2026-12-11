#!/usr/bin/env python3
"""Submodule pins for builds that get the source without git metadata.

Revyl's cloud build runner receives a tarball of the worktree: no .git, empty
submodule directories, and no commit id, so `git submodule update` cannot run there.
submodules.json records each top-level submodule's path, URL and pinned commit, and
`fetch` downloads exactly those commits.

  submodules.py generate   rewrite submodules.json from HEAD's gitlinks and .gitmodules
  submodules.py check      exit 1 when submodules.json no longer matches HEAD (CI runs this)
  submodules.py fetch      download every pinned submodule whose directory is empty

Nested submodules (cubeb's test deps, libadrenotools' Android deps) are not recorded:
no Apple build reads them.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

MANIFEST_NAME = "submodules.json"
DEFAULT_JOBS = 8
GITLINK_MODE = "160000"


def repo_root() -> Path:
    # The manifest sits in Tools/revyl, two levels below the root.
    return Path(__file__).resolve().parents[2]


def git(args: list[str], cwd: Path) -> str:
    return subprocess.run(
        ["git", *args], cwd=cwd, check=True, capture_output=True, text=True
    ).stdout


def gitmodules_urls(root: Path) -> dict[str, str]:
    """Map each submodule path in .gitmodules to its URL."""
    out = git(["config", "-f", ".gitmodules", "--get-regexp", r"^submodule\..*\.(path|url)$"], root)
    paths: dict[str, str] = {}
    urls: dict[str, str] = {}
    for line in out.splitlines():
        key, _, value = line.partition(" ")
        name, _, field = key[len("submodule."):].rpartition(".")
        (paths if field == "path" else urls)[name] = value
    return {path: urls[name] for name, path in paths.items() if name in urls}


def gitlinks(root: Path, rev: str = "HEAD") -> dict[str, str]:
    """Map each gitlink path at `rev` to its pinned commit."""
    out = git(["ls-tree", "-r", "-z", rev], root)
    links: dict[str, str] = {}
    for entry in out.split("\0"):
        if not entry:
            continue
        meta, _, path = entry.partition("\t")
        mode, _, rest = meta.partition(" ")
        if mode == GITLINK_MODE:
            links[path] = rest.split(" ")[1]
    return links


def build_manifest(root: Path) -> dict:
    urls = gitmodules_urls(root)
    links = gitlinks(root)
    missing = sorted(set(links) - set(urls))
    if missing:
        raise SystemExit(f"gitlinks without a .gitmodules URL: {', '.join(missing)}")
    return {
        "submodules": [
            {"path": path, "url": urls[path], "commit": links[path]} for path in sorted(links)
        ]
    }


def render(manifest: dict) -> str:
    return json.dumps(manifest, indent=2) + "\n"


def manifest_path(root: Path) -> Path:
    return root / "Tools" / "revyl" / MANIFEST_NAME


def cmd_generate(root: Path) -> int:
    manifest_path(root).write_text(render(build_manifest(root)))
    return 0


def cmd_check(root: Path) -> int:
    path = manifest_path(root)
    expected = render(build_manifest(root))
    actual = path.read_text() if path.exists() else ""
    if actual == expected:
        return 0
    old = {e["path"]: e for e in json.loads(actual)["submodules"]} if actual else {}
    new = {e["path"]: e for e in json.loads(expected)["submodules"]}
    for p in sorted(set(old) | set(new)):
        if old.get(p) != new.get(p):
            print(f"{p}: recorded {old.get(p)} but HEAD has {new.get(p)}", file=sys.stderr)
    print(
        f"{path.relative_to(root)} is stale; run: python3 Tools/revyl/submodules.py generate",
        file=sys.stderr,
    )
    return 1


def is_populated(directory: Path) -> bool:
    return directory.is_dir() and any(directory.iterdir())


def fetch_one(root: Path, entry: dict) -> str:
    target = root / entry["path"]
    if is_populated(target):
        return f"kept    {entry['path']} (not empty)"
    target.mkdir(parents=True, exist_ok=True)
    git(["init", "-q"], target)
    git(["remote", "add", "origin", entry["url"]], target)
    # Fetch the pinned commit itself: GitHub serves any reachable commit by id.
    git(["fetch", "-q", "--depth", "1", "origin", entry["commit"]], target)
    git(["checkout", "-q", "--detach", "FETCH_HEAD"], target)
    head = git(["rev-parse", "HEAD"], target).strip()
    if head != entry["commit"]:
        raise RuntimeError(f"{entry['path']}: checked out {head}, expected {entry['commit']}")
    return f"fetched {entry['path']} @ {entry['commit'][:10]}"


def cmd_fetch(root: Path, skip: list[str], jobs: int) -> int:
    entries = [
        e for e in json.loads(manifest_path(root).read_text())["submodules"] if e["path"] not in skip
    ]
    failures = 0
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = {pool.submit(fetch_one, root, e): e for e in entries}
        for future, entry in futures.items():
            try:
                print(future.result(), flush=True)
            except (subprocess.CalledProcessError, RuntimeError) as error:
                failures += 1
                detail = getattr(error, "stderr", "") or str(error)
                print(f"FAILED  {entry['path']}: {detail.strip()}", file=sys.stderr, flush=True)
    return 1 if failures else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=None, help=argparse.SUPPRESS)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("generate")
    sub.add_parser("check")
    fetch = sub.add_parser("fetch")
    fetch.add_argument("--skip", action="append", default=[], metavar="PATH",
                       help="submodule path to leave alone (repeatable)")
    fetch.add_argument("--jobs", type=int, default=DEFAULT_JOBS)
    args = parser.parse_args(argv)
    root = args.root or repo_root()
    if args.command == "generate":
        return cmd_generate(root)
    if args.command == "check":
        return cmd_check(root)
    return cmd_fetch(root, args.skip, args.jobs)


if __name__ == "__main__":
    sys.exit(main())
