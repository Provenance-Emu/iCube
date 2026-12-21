"""Republish retained iOS IPAs only for matching, pre-existing nightly tags."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import zipfile

REPO = os.environ["GITHUB_REPOSITORY"]


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/{path}"]))


def download(url, target, digest):
    # Actions ZIP redirects require JSON negotiation. Release assets require binary.
    headers = [] if url.endswith("/zip") else ["-H", "Accept: application/octet-stream"]
    with target.open("wb") as stream:
        subprocess.run(["gh", "api", *headers, url],
                       stdout=stream, check=True)
    with target.open("rb") as stream:
        if "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest() != digest:
            raise ValueError(f"Checksum mismatch for {target.name}")


def recover(run, rolling, tmp):
    number = run["run_number"]
    sha = run["head_sha"]
    tag = f"alpha-{number}"
    asset = rolling.get(f"Non-Jailbroken-{number}.ipa")
    # A tagged build can retain valid products even if publication was cancelled.
    ipa = tmp / "Non-Jailbroken.ipa"
    if asset:
        download(asset["url"], ipa, asset["digest"])
        date = asset["updated_at"]
    else:
        artifacts = api(f"actions/runs/{run['id']}/artifacts")["artifacts"]
        candidates = [a for a in artifacts if a["name"] == "icube-ipas" and not a["expired"]]
        if not candidates:
            print(f"::warning::{tag} has no retained IPA")
            return
        artifact, = candidates
        date = artifact["created_at"]
        archive = tmp / "products.zip"
        download(artifact["archive_download_url"], archive, artifact["digest"])
        with zipfile.ZipFile(archive) as products:
            products.extract("Non-Jailbroken.ipa", tmp)

    with zipfile.ZipFile(ipa) as bundle:
        name, = [n for n in bundle.namelist() if n.startswith("Payload/") and
                 n.endswith(".app/Info.plist") and n.count("/") == 2]
        info = plistlib.loads(bundle.read(name))
    if (info["CFBundleIdentifier"], info["CFBundleVersion"]) != ("com.joemattiello.iCube", str(number)):
        raise ValueError(f"Wrong IPA for {tag}")
    if api(f"git/ref/tags/{tag}")["object"]["sha"] != sha:
        raise ValueError(f"Wrong commit for {tag}")
    notes = (f"Unsigned iOS nightly (`{sha[:7]}`). Original build: {date}\n\n"
             f"[Build log]({run['html_url']}) · [Current nightly](https://icube-emu.com/downloads/)")
    subprocess.run(["gh", "release", "create", tag, "--verify-tag", "--prerelease",
                    "--latest=false", "--title", f"iCube Nightly #{number}", "--notes", notes,
                    str(ipa)], check=True)


def main():
    first, last = int(os.environ["FIRST"]), int(os.environ["LAST"])
    if not 0 < first <= last < first + 1000:
        raise ValueError("Choose a positive range of at most 1000 build numbers")
    rolling = {a["name"]: a for a in api("releases/tags/alpha")["assets"] if a["state"] == "uploaded"}
    existing = set(subprocess.check_output(
        ["gh", "api", "--paginate", f"repos/{REPO}/releases?per_page=100",
         "--jq", ".[].tag_name"], text=True).splitlines())
    tags = set(subprocess.check_output(
        ["gh", "api", "--paginate", f"repos/{REPO}/git/matching-refs/tags/alpha-",
         "--jq", ".[].ref"], text=True).splitlines())
    runs = []
    page = 1
    while True:
        batch = api(f"actions/workflows/build.yml/runs?branch=develop&per_page=100&page={page}")["workflow_runs"]
        runs.extend(r for r in batch if first <= r["run_number"] <= last)
        if len(batch) < 100 or batch[-1]["run_number"] <= first:
            break
        page += 1
    for run in sorted(runs, key=lambda r: r["run_number"]):
        tag = f"alpha-{run['run_number']}"
        if run["event"] not in ("push", "workflow_dispatch") or tag in existing:
            continue
        if f"refs/tags/{tag}" not in tags:
            print(f"Skipping untagged build {tag}")
            continue
        with tempfile.TemporaryDirectory() as directory:
            recover(run, rolling, Path(directory))


if __name__ == "__main__":
    main()
