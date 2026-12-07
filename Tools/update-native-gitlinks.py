#!/usr/bin/env python3
"""Report stable, fast-forward updates for iCube's selected public submodules."""

import argparse
import json
import re
import subprocess
from pathlib import Path


DEPENDENCIES = (
    ("Externals/gtest", "google/googletest", "v"),
    ("Externals/hidapi/hidapi-src", "libusb/hidapi", "hidapi-"),
    ("Externals/libusb/libusb", "libusb/libusb", "v"),
    ("Externals/lz4/lz4", "lz4/lz4", "v"),
    ("Externals/miniupnpc/miniupnp", "miniupnp/miniupnp", "miniupnpc_"),
    ("Externals/watcher/watcher", "e-dant/watcher", ""),
    ("Externals/wil", "microsoft/wil", "v"),
    ("Externals/xxhash/xxHash", "Cyan4973/xxHash", "v"),
)
BATCH_BRANCH = "deps/native-gitlinks"


def run(*command):
    return subprocess.check_output(command, text=True).strip()


def latest_release(repository, prefix):
    refs = {}
    for line in run("git", "ls-remote", "--tags", f"https://github.com/{repository}.git",
                    f"refs/tags/{prefix}*").splitlines():
        revision, ref = line.split()
        refs[ref.removeprefix("refs/tags/")] = revision
    releases = []
    pattern = re.compile(re.escape(prefix) + r"(\d+(?:[._]\d+){2,3})")
    for tag, revision in refs.items():
        match = pattern.fullmatch(tag)
        if match:
            version = tuple(map(int, re.split(r"[._]", match[1])))
            releases.append((version, tag, refs.get(tag + "^{}", revision)))
    if not releases:
        raise ValueError(f"No stable release tags found for {repository}")
    return max(releases)[1:]


def open_pr_paths(repository):
    pulls = json.loads(run("gh", "pr", "list", "--repo", repository, "--base", "develop",
                           "--limit", "100", "--json", "number,headRefName"))
    paths = {}
    for pull in pulls:
        if pull["headRefName"] == BATCH_BRANCH:
            continue
        number = pull["number"]
        files = run("gh", "api", "--paginate", f"repos/{repository}/pulls/{number}/files",
                    "--jq", ".[].filename")
        paths.update((file, number) for file in files.splitlines())
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="Stage verified gitlink updates.")
    parser.add_argument("--repo", help="Skip paths already covered by an open PR in this repository.")
    parser.add_argument("--summary", type=Path, help="Save the Markdown report.")
    options = parser.parse_args()
    subprocess.run(["git", "diff", "--cached", "--quiet"], check=True)
    gitmodules = run("git", "config", "--file", ".gitmodules",
                     "--get-regexp", r"^submodule\..*\.path$")
    submodules = {}
    for row in gitmodules.splitlines():
        key, path = row.split(maxsplit=1)
        submodules[path] = key.removesuffix(".path") + ".url"
    covered = open_pr_paths(options.repo) if options.repo else {}
    proposed = []
    for path, repository, prefix in DEPENDENCIES:
        if path in covered:
            print(f"{path}: covered by PR #{covered[path]}")
            continue
        remote = run("git", "config", "--file", ".gitmodules", "--get", submodules[path])
        if remote.lower().removesuffix(".git") != f"https://github.com/{repository}".lower():
            print(f"{path}: remote changed; needs manual review")
            continue
        mode, kind, current = run("git", "ls-tree", "HEAD", "--", path).split("\t", 1)[0].split()
        if (mode, kind) != ("160000", "commit"):
            raise ValueError(f"{path} is no longer a submodule")
        tag, revision = latest_release(repository, prefix)
        if current == revision:
            continue
        status = run("gh", "api", f"repos/{repository}/compare/{current}...{revision}",
                     "--jq", ".status")
        if status != "ahead":
            print(f"{path}: {tag} is {status}; needs manual review")
            continue
        proposed.append((path, repository, tag, current, revision))

    lines = [
        f"- `{path}` → [`{tag}`](https://github.com/{repository}/tree/{tag}) "
        f"([compare](https://github.com/{repository}/compare/{current}...{revision}))"
        for path, repository, tag, current, revision in proposed
    ]
    report = "\n".join(lines) + "\n" if lines else "No eligible native gitlink updates.\n"
    print(report, end="")
    if options.summary:
        options.summary.write_text(report, encoding="utf-8")
    if options.apply:
        for path, _, _, _, revision in proposed:
            subprocess.run(["git", "update-index", "--cacheinfo", f"160000,{revision},{path}"],
                           check=True)


if __name__ == "__main__":
    main()
