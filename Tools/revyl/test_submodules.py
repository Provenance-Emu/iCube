#!/usr/bin/env python3
"""Tests for submodules.py, against throwaway local git repositories."""

from __future__ import annotations

import io
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import submodules  # noqa: E402


def run(cwd: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid",
         "-c", "commit.gpgsign=false", *args],
        cwd=cwd, check=True, capture_output=True, text=True,
    ).stdout.strip()


class SubmodulesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        # The "upstream" a submodule points at, serving any commit by id like GitHub does.
        self.upstream = self.tmp / "upstream"
        self.upstream.mkdir()
        run(self.upstream, "init", "-q")
        run(self.upstream, "config", "uploadpack.allowAnySHA1InWant", "true")
        (self.upstream / "lib.h").write_text("v1\n")
        run(self.upstream, "add", ".")
        run(self.upstream, "commit", "-qm", "v1")
        self.v1 = run(self.upstream, "rev-parse", "HEAD")
        (self.upstream / "lib.h").write_text("v2\n")
        run(self.upstream, "commit", "-qam", "v2")
        self.v2 = run(self.upstream, "rev-parse", "HEAD")

        self.repo = self.tmp / "repo"
        (self.repo / "Tools" / "revyl").mkdir(parents=True)
        run(self.repo, "init", "-q")
        (self.repo / ".gitmodules").write_text(
            f'[submodule "lib"]\n\tpath = ext/lib\n\turl = {self.upstream.as_uri()}\n'
        )
        run(self.repo, "add", ".gitmodules")
        self.pin(self.v1)

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def pin(self, commit: str):
        run(self.repo, "update-index", "--add", "--cacheinfo", f"160000,{commit},ext/lib")
        run(self.repo, "commit", "-qm", f"pin {commit[:7]}")

    def main(self, *args: str, root: Path | None = None) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = submodules.main(["--root", str(root or self.repo), *args])
        return code, out.getvalue(), err.getvalue()

    def manifest(self, root: Path | None = None) -> dict:
        return json.loads((submodules.manifest_path(root or self.repo)).read_text())

    def test_generate_records_path_url_and_commit(self):
        self.assertEqual(self.main("generate")[0], 0)
        self.assertEqual(
            self.manifest()["submodules"],
            [{"path": "ext/lib", "url": self.upstream.as_uri(), "commit": self.v1}],
        )

    def test_check_passes_when_current_and_fails_after_a_pin_moves(self):
        self.main("generate")
        self.assertEqual(self.main("check")[0], 0)
        self.pin(self.v2)
        code, _, err = self.main("check")
        self.assertEqual(code, 1)
        self.assertIn("ext/lib", err)
        self.assertIn("submodules.py generate", err)

    def test_check_fails_without_a_manifest(self):
        self.assertEqual(self.main("check")[0], 1)

    def tarball_copy(self) -> Path:
        """What a cloud runner gets: the files, no .git, an empty submodule directory."""
        copy = self.tmp / "copy"
        shutil.copytree(self.repo, copy, ignore=shutil.ignore_patterns(".git"))
        (copy / "ext" / "lib").mkdir(parents=True, exist_ok=True)
        return copy

    def test_fetch_checks_out_the_pinned_commit_not_the_newest(self):
        self.main("generate")
        copy = self.tarball_copy()
        code, out, err = self.main("fetch", root=copy)
        self.assertEqual(code, 0, err)
        self.assertIn("fetched ext/lib", out)
        self.assertEqual(run(copy / "ext" / "lib", "rev-parse", "HEAD"), self.v1)
        self.assertEqual((copy / "ext" / "lib" / "lib.h").read_text(), "v1\n")

    def test_fetch_keeps_a_populated_directory(self):
        self.main("generate")
        copy = self.tarball_copy()
        (copy / "ext" / "lib" / "local.h").write_text("mine\n")
        code, out, _ = self.main("fetch", root=copy)
        self.assertEqual(code, 0)
        self.assertIn("kept    ext/lib", out)
        self.assertFalse((copy / "ext" / "lib" / ".git").exists())

    def test_fetch_honours_skip(self):
        self.main("generate")
        copy = self.tarball_copy()
        code, out, _ = self.main("fetch", "--skip", "ext/lib", root=copy)
        self.assertEqual(code, 0)
        self.assertEqual(out, "")
        self.assertFalse(any((copy / "ext" / "lib").iterdir()))

    def test_fetch_fails_on_an_unknown_commit(self):
        self.main("generate")
        copy = self.tarball_copy()
        data = self.manifest(copy)
        data["submodules"][0]["commit"] = "0" * 40
        submodules.manifest_path(copy).write_text(json.dumps(data))
        code, _, err = self.main("fetch", root=copy)
        self.assertEqual(code, 1)
        self.assertIn("FAILED  ext/lib", err)

        # The failure leaves nothing a rerun would mistake for a finished checkout.
        self.assertEqual(list((copy / "ext").iterdir()), [copy / "ext" / "lib"])
        self.assertFalse(any((copy / "ext" / "lib").iterdir()))

    def test_rerun_after_a_failed_fetch_fetches_again(self):
        self.main("generate")
        copy = self.tarball_copy()
        good = self.manifest(copy)
        bad = json.loads(json.dumps(good))
        bad["submodules"][0]["commit"] = "0" * 40
        submodules.manifest_path(copy).write_text(json.dumps(bad))
        self.assertEqual(self.main("fetch", root=copy)[0], 1)
        submodules.manifest_path(copy).write_text(json.dumps(good))
        code, out, err = self.main("fetch", root=copy)
        self.assertEqual(code, 0, err)
        self.assertIn("fetched ext/lib", out)
        self.assertEqual(run(copy / "ext" / "lib", "rev-parse", "HEAD"), self.v1)

    def test_a_directory_holding_only_git_metadata_is_fetched(self):
        # What an older version of this script left behind after a failed fetch.
        self.main("generate")
        copy = self.tarball_copy()
        run(copy / "ext" / "lib", "init", "-q")
        code, out, err = self.main("fetch", root=copy)
        self.assertEqual(code, 0, err)
        self.assertIn("fetched ext/lib", out)
        self.assertEqual((copy / "ext" / "lib" / "lib.h").read_text(), "v1\n")

    def test_fetch_never_deletes_a_directory_it_did_not_make(self):
        # A sibling named like an older version's fixed staging directory is someone else's.
        self.main("generate")
        copy = self.tarball_copy()
        other = copy / "ext" / "lib.fetching"
        other.mkdir()
        (other / "keep.txt").write_text("not the fetch's\n")
        code, out, err = self.main("fetch", root=copy)
        self.assertEqual(code, 0, err)
        self.assertIn("fetched ext/lib", out)
        self.assertEqual((other / "keep.txt").read_text(), "not the fetch's\n")
        self.assertEqual(sorted(p.name for p in (copy / "ext").iterdir()), ["lib", "lib.fetching"])

    def test_files_that_appear_during_the_fetch_are_kept(self):
        self.main("generate")
        copy = self.tarball_copy()
        target = copy / "ext" / "lib"
        real_git = submodules.git

        def git_then_fill(args, cwd):
            result = real_git(args, cwd)
            if args[0] == "checkout":
                (target / "local.h").write_text("mine\n")
            return result

        submodules.git = git_then_fill
        try:
            code, out, err = self.main("fetch", root=copy)
        finally:
            submodules.git = real_git
        self.assertEqual(code, 0, err)
        self.assertIn("kept    ext/lib (filled while fetching)", out)
        self.assertEqual(sorted(p.name for p in target.iterdir()), ["local.h"])
        self.assertEqual(list((copy / "ext").iterdir()), [target])

    def test_fetch_refuses_a_path_outside_the_checkout(self):
        self.main("generate")
        copy = self.tarball_copy()
        data = self.manifest(copy)
        data["submodules"][0]["path"] = "../escaped"
        submodules.manifest_path(copy).write_text(json.dumps(data))
        code, _, err = self.main("fetch", root=copy)
        self.assertEqual(code, 1)
        self.assertIn("outside", err)
        self.assertFalse((self.tmp / "escaped").exists())

    def test_fetch_refuses_a_path_through_a_symlink_out_of_the_checkout(self):
        self.main("generate")
        copy = self.tarball_copy()
        outside = self.tmp / "outside"
        outside.mkdir()
        shutil.rmtree(copy / "ext")
        (copy / "ext").symlink_to(outside)
        code, _, err = self.main("fetch", root=copy)
        self.assertEqual(code, 1)
        self.assertIn("outside", err)
        self.assertEqual(list(outside.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
