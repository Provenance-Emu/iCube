#!/usr/bin/env python3
"""Tests for fetch_core.py. macOS only (the script unpacks with ditto)."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import fetch_core as core

SLICES = [('ios-arm64', 'PVlibDolphin-ios'), ('ios-arm64-simulator', 'PVlibDolphin-ios-sim'),
          ('tvos-arm64', 'PVlibDolphin-tvos'), ('tvos-arm64-simulator', 'PVlibDolphin-tvos-sim'),
          ('ios-arm64-maccatalyst', 'PVlibDolphin-maccatalyst')]


def make_archive(folder, payload=b'core', slices=SLICES, binaries=True):
    """A zip shaped like the release asset: PVlibDolphin.xcframework with the given slices."""
    xcf = folder / 'src' / core.XCFRAMEWORK
    libraries = []
    for identifier, name in slices:
        framework = xcf / identifier / f'{name}.framework'
        framework.mkdir(parents=True)
        if binaries:
            (framework / name).write_bytes(payload + name.encode())
        (framework / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name}))
        libraries.append({'LibraryIdentifier': identifier, 'LibraryPath': f'{name}.framework'})
    (xcf / 'Info.plist').write_bytes(plistlib.dumps({'AvailableLibraries': libraries}))
    archive = folder / 'PVlibDolphin.xcframework.zip'
    subprocess.run(['ditto', '-c', '-k', '--keepParent', str(xcf), str(archive)], check=True)
    return archive


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


@unittest.skipUnless(shutil.which('ditto'), 'needs macOS ditto')
class FetchCoreTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.archive = make_archive(self.tmp)
        self.dest = self.tmp / 'build/xcframework'
        self.pin = {'repo': 'example/repo', 'tag': 'dolphin-core-aaaa',
                    'xcframework': {'asset': self.archive.name, 'sha256': sha(self.archive)},
                    'dsyms': {'asset': 'PVlibDolphin.dSYMs.zip', 'sha256': '0' * 64}}
        self.downloads = []
        env = mock.patch.dict(os.environ, {'ICUBE_CORE_CACHE': str(self.tmp / 'cache')})
        env.start()
        self.addCleanup(env.stop)

    def fetch(self, pin, asset, target):
        self.downloads.append(asset)
        shutil.copyfile(self.archive, target)

    def run_core(self, **kwargs):
        return core.run(self.pin, self.dest, fetch=self.fetch, **kwargs)

    def test_fresh_checkout_downloads_and_unpacks_packed_and_loose_slices(self):
        self.assertEqual(core.classify(self.pin, self.dest), core.MISSING)
        self.assertEqual(self.run_core(), core.CURRENT)
        for identifier, name in SLICES:
            loose = self.dest / f'{name}.framework' / name
            packed = self.dest / core.XCFRAMEWORK / identifier / f'{name}.framework' / name
            self.assertEqual(loose.read_bytes(), packed.read_bytes())
        self.assertEqual(self.downloads, ['PVlibDolphin.xcframework.zip'])

    def test_unpacked_files_are_dated_now_not_at_build_time(self):
        os.utime(self.archive, (0, 0))
        self.run_core()
        binary = self.dest / 'PVlibDolphin-ios.framework/PVlibDolphin-ios'
        self.assertLess(abs(binary.stat().st_mtime - os.path.getmtime(self.dest / core.STAMP_NAME)), 60)

    def test_current_pin_is_left_alone_and_uses_the_cache(self):
        self.run_core()
        stamp = (self.dest / core.STAMP_NAME).stat().st_mtime_ns
        self.assertEqual(self.run_core(), core.CURRENT)
        self.assertEqual((self.dest / core.STAMP_NAME).stat().st_mtime_ns, stamp)
        shutil.rmtree(self.dest)
        self.run_core()
        self.assertEqual(len(self.downloads), 1)

    def test_touched_but_identical_core_stays_current(self):
        self.run_core()
        os.utime(self.dest / 'PVlibDolphin-ios.framework/PVlibDolphin-ios', (1, 1))
        self.assertEqual(core.classify(self.pin, self.dest), core.CURRENT)

    def test_local_build_is_kept_unless_forced(self):
        self.run_core()
        binary = self.dest / 'PVlibDolphin-ios.framework/PVlibDolphin-ios'
        binary.write_bytes(b'built locally')
        self.assertEqual(self.run_core(), core.LOCAL)
        self.assertEqual(binary.read_bytes(), b'built locally')
        self.assertEqual(self.run_core(force=True), core.CURRENT)
        self.assertNotEqual(binary.read_bytes(), b'built locally')

    def test_unstamped_core_counts_as_local(self):
        (self.dest / 'PVlibDolphin-ios.framework').mkdir(parents=True)
        self.assertEqual(core.classify(self.pin, self.dest), core.LOCAL)

    def test_symlinked_slice_counts_as_local(self):
        self.run_core()
        target = self.tmp / 'elsewhere.framework'
        target.mkdir()
        shutil.rmtree(self.dest / 'PVlibDolphin-ios.framework')
        (self.dest / 'PVlibDolphin-ios.framework').symlink_to(target)
        self.assertEqual(core.classify(self.pin, self.dest), core.LOCAL)
        self.assertEqual(self.run_core(), core.LOCAL)
        self.assertTrue((self.dest / 'PVlibDolphin-ios.framework').is_symlink())

    def test_older_unpacked_pin_is_replaced_without_force(self):
        self.run_core()
        newer = make_archive(self.tmp / 'newer', payload=b'newer')
        self.archive = newer
        self.pin = dict(self.pin, tag='dolphin-core-bbbb',
                        xcframework={'asset': newer.name, 'sha256': sha(newer)})
        self.assertEqual(core.classify(self.pin, self.dest), core.STALE)
        self.assertEqual(self.run_core(), core.CURRENT)
        self.assertTrue((self.dest / 'PVlibDolphin-ios.framework/PVlibDolphin-ios').read_bytes().startswith(b'newer'))

    def test_strict_replaces_a_local_build(self):
        (self.dest / 'PVlibDolphin-ios.framework').mkdir(parents=True)
        self.assertEqual(self.run_core(strict=True), core.CURRENT)
        self.assertEqual(core.classify(self.pin, self.dest, verify=True), core.CURRENT)

    def test_download_with_the_wrong_hash_is_rejected_and_not_cached(self):
        self.pin['xcframework']['sha256'] = '1' * 64
        with self.assertRaises(core.CoreError):
            self.run_core()
        self.assertEqual(list(core.cache_dir(self.pin).iterdir()), [])
        self.assertFalse(self.dest.exists() and core.core_entries(self.dest))

    def test_corrupt_cache_is_downloaded_again(self):
        cached = core.cache_dir(self.pin) / self.archive.name
        cached.parent.mkdir(parents=True)
        cached.write_bytes(b'truncated')
        self.run_core()
        self.assertEqual(sha(cached), self.pin['xcframework']['sha256'])
        self.assertEqual(len(self.downloads), 1)

    def use_archive(self, archive):
        self.archive = archive
        self.pin['xcframework'] = {'asset': archive.name, 'sha256': sha(archive)}

    def test_archive_missing_a_slice_is_rejected_and_the_old_core_kept(self):
        self.run_core()
        before = core.inventory(self.dest, hashes=True)
        self.use_archive(make_archive(self.tmp / 'partial', slices=SLICES[:4]))
        with self.assertRaisesRegex(core.CoreError, 'maccatalyst'):
            self.run_core(strict=True)
        self.assertEqual(core.inventory(self.dest, hashes=True), before)

    def test_archive_missing_an_executable_is_rejected(self):
        self.use_archive(make_archive(self.tmp / 'empty', binaries=False))
        with self.assertRaisesRegex(core.CoreError, 'executable'):
            self.run_core()
        self.assertFalse(self.dest.exists() and core.core_entries(self.dest))

    def test_interrupted_install_is_finished_not_kept_as_local(self):
        self.run_core()
        core.write_stamp(self.dest, {'installing': self.pin['tag']})
        shutil.rmtree(self.dest / 'PVlibDolphin-tvos.framework')
        self.assertEqual(core.classify(self.pin, self.dest), core.STALE)
        self.assertEqual(self.run_core(), core.CURRENT)
        self.assertTrue((self.dest / 'PVlibDolphin-tvos.framework/PVlibDolphin-tvos').is_file())

    def test_a_source_build_after_an_interrupted_fetch_is_kept(self):
        self.run_core()
        core.write_stamp(self.dest, {'installing': self.pin['tag']})
        # What BuildiOSXCFramework.py does when it publishes a build: drop the stamp, write slices.
        (self.dest / core.STAMP_NAME).unlink()
        binary = self.dest / 'PVlibDolphin-ios.framework/PVlibDolphin-ios'
        binary.write_bytes(b'built from source')
        with mock.patch.object(core, 'say'):
            self.assertEqual(self.run_core(), core.LOCAL)
        self.assertEqual(binary.read_bytes(), b'built from source')

    def test_a_failed_stamp_write_keeps_the_previous_stamp(self):
        self.run_core()
        core.write_stamp(self.dest, {'installing': self.pin['tag']})
        with mock.patch.object(core.json, 'dumps', side_effect=OSError('disk full')):
            with self.assertRaises(OSError):
                core.write_stamp(self.dest, {'tag': 'partial'})
        self.assertEqual(core.read_stamp(self.dest), {'installing': self.pin['tag']})
        self.assertEqual([p.name for p in self.dest.glob('.core-pin.*')], [core.STAMP_NAME])
        self.assertEqual(core.classify(self.pin, self.dest), core.STALE)

    def test_a_stalled_gh_download_falls_back_to_curl_and_a_stalled_curl_fails(self):
        target = self.tmp / 'asset.zip'
        calls = []

        def stalled(command, **kwargs):
            calls.append(command[0])
            self.assertIn('timeout', kwargs)
            raise subprocess.TimeoutExpired(command, kwargs['timeout'])

        with mock.patch.object(core.shutil, 'which', return_value='/usr/bin/gh'), \
                mock.patch.object(core.subprocess, 'run', side_effect=stalled), \
                mock.patch.object(core, 'say'):
            with self.assertRaisesRegex(core.CoreError, 'no progress'):
                core.download(self.pin, 'asset.zip', target)
        self.assertEqual(calls, ['gh', 'curl'])
        self.assertFalse(target.exists())

    def test_strict_reinstalls_even_when_core_and_stamp_were_both_altered(self):
        self.run_core()
        binary = self.dest / 'PVlibDolphin-ios.framework/PVlibDolphin-ios'
        binary.write_bytes(b'tampered')
        stamp = core.read_stamp(self.dest)
        stamp['files']['PVlibDolphin-ios.framework/PVlibDolphin-ios'] = {
            'size_mtime': core.inventory(self.dest)['PVlibDolphin-ios.framework/PVlibDolphin-ios'],
            'sha256': sha(binary)}
        core.write_stamp(self.dest, stamp)
        self.assertEqual(core.classify(self.pin, self.dest), core.CURRENT)
        self.assertEqual(self.run_core(strict=True), core.CURRENT)
        self.assertNotEqual(binary.read_bytes(), b'tampered')

    def test_status_never_writes_the_stamp(self):
        self.run_core()
        os.utime(self.dest / 'PVlibDolphin-ios.framework/PVlibDolphin-ios', (1, 1))
        before = (self.dest / core.STAMP_NAME).read_bytes()
        self.assertEqual(core.main(['--status', '--dest', str(self.dest)]), 0)
        self.assertEqual((self.dest / core.STAMP_NAME).read_bytes(), before)

    def test_device_only_local_build_warns_about_missing_simulator_slices(self):
        local = make_archive(self.tmp / 'local', slices=[SLICES[0], SLICES[2]])
        subprocess.run(['ditto', '-x', '-k', str(local), str(self.dest)], check=True)
        with mock.patch.object(core, 'say') as said:
            self.assertEqual(self.run_core(), core.LOCAL)
        message = ' '.join(call.args[0] for call in said.call_args_list)
        self.assertIn('ios-arm64-simulator', message)
        self.assertIn('tvos-arm64-simulator', message)


def git(root, *arguments):
    return subprocess.run(['git', '-C', str(root), *arguments], check=True, capture_output=True,
                          text=True).stdout.strip()


def commit_all(root, message='change'):
    git(root, 'add', '-A')
    git(root, '-c', 'user.name=t', '-c', 'user.email=t@example.com', 'commit', '-q', '-m', message)
    return git(root, 'rev-parse', 'HEAD')


class FreshnessTests(unittest.TestCase):
    """The CI check that decides between the pinned core and a rebuild from source."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        git(self.root, 'init', '-q')
        for path in core.CORE_SOURCE_PATHS:
            target = self.root / path
            if Path(path).suffix:   # a file such as CMakeLists.txt or ApprovedInis.json
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text('original\n')
            else:
                target.mkdir(parents=True, exist_ok=True)
                (target / 'file.cpp').write_text('original\n')
        (self.root / 'Source/iOS/App').mkdir(parents=True)
        (self.root / 'Source/iOS/App/View.swift').write_text('app\n')
        self.pin = {'tag': 'dolphin-core-test', 'source_commit': commit_all(self.root, 'pinned core')}

    def state(self, **kwargs):
        return core.freshness(self.pin, root=self.root, **kwargs)[0]

    def test_unchanged_sources_are_fresh(self):
        self.assertEqual(self.state(), core.FRESH)

    def test_app_only_changes_stay_fresh(self):
        (self.root / 'Source/iOS/App/View.swift').write_text('changed\n')
        commit_all(self.root)
        self.assertEqual(self.state(), core.FRESH)

    def test_a_profile_only_change_is_stale(self):
        (self.root / 'pgo/icube.profdata').write_text('new profile\n')
        commit_all(self.root)
        self.assertEqual(core.freshness(self.pin, root=self.root), (core.STALE, ['pgo/icube.profdata']))

    def test_a_build_recipe_change_renames_the_build_but_keeps_the_pin_fresh(self):
        recipe = self.root / core.CORE_BUILD_RECIPE_PATHS[0]
        recipe.parent.mkdir(parents=True, exist_ok=True)
        recipe.write_text("XCODE_VERSION: '27.2'\n")
        commit_all(self.root)
        before = core.core_key(root=self.root)
        recipe.write_text("XCODE_VERSION: '27.3'\n")
        commit_all(self.root)
        self.assertNotEqual(core.core_key(root=self.root), before)
        self.assertEqual(self.state(), core.FRESH)

    def test_the_build_name_is_stable_for_unchanged_inputs(self):
        before = core.core_key(root=self.root)
        (self.root / 'Source/iOS/App/View.swift').write_text('changed\n')
        commit_all(self.root)
        self.assertEqual(core.core_key(root=self.root), before)

    def test_build_name_names_any_commits_inputs(self):
        pinned = self.pin['source_commit']
        name = core.build_name(root=self.root, rev=pinned)
        self.assertEqual(name, core.BUILD_NAME_PREFIX + core.core_key(root=self.root)[:core.BUILD_KEY_LENGTH])
        (self.root / 'Source/Core/file.cpp').write_text('changed\n')
        commit_all(self.root)
        # A later commit with other core inputs has another name; the pinned commit keeps its own,
        # which is how publish_core.sh finds the build a reusing run points at.
        self.assertNotEqual(core.build_name(root=self.root), name)
        self.assertEqual(core.build_name(root=self.root, rev=pinned), name)

    def test_build_name_refuses_an_unknown_commit(self):
        with self.assertRaises(core.CoreError):
            core.build_name(root=self.root, rev='1' * 40)

    def test_a_commit_under_any_core_path_is_stale(self):
        for path in core.CORE_SOURCE_PATHS:
            with self.subTest(path=path):
                git(self.root, 'reset', '-q', '--hard', self.pin['source_commit'])
                target = self.root / path
                (target if Path(path).suffix else target / 'file.cpp').write_text(f'changed {path}\n')
                commit_all(self.root)
                state, changed = core.freshness(self.pin, root=self.root)
                self.assertEqual(state, core.STALE)
                self.assertTrue(changed and changed[0].startswith(path), changed)

    def test_a_bumped_submodule_gitlink_is_stale_without_a_submodule_checkout(self):
        git(self.root, 'update-index', '--add', '--cacheinfo', f'160000,{"1" * 40},Externals/lib')
        git(self.root, '-c', 'user.name=t', '-c', 'user.email=t@example.com', 'commit', '-q', '-m', 'add')
        self.pin['source_commit'] = git(self.root, 'rev-parse', 'HEAD')
        git(self.root, 'update-index', '--cacheinfo', f'160000,{"2" * 40},Externals/lib')
        git(self.root, '-c', 'user.name=t', '-c', 'user.email=t@example.com', 'commit', '-q', '-m', 'bump')
        self.assertEqual(self.state(), core.STALE)

    def test_an_unknown_pinned_commit_is_stale_never_fresh(self):
        self.pin['source_commit'] = '3' * 40
        state, changed = core.freshness(self.pin, root=self.root)
        self.assertEqual(state, core.STALE)
        self.assertIn('not available', changed[0])

    def test_uncommitted_edits_count_only_for_the_worktree_check(self):
        (self.root / 'Source/Core/file.cpp').write_text('edited\n')
        (self.root / 'Source/Core/new.cpp').write_text('new\n')
        self.assertEqual(self.state(), core.FRESH)
        state, changed = core.freshness(self.pin, root=self.root, worktree=True)
        self.assertEqual(state, core.STALE)
        self.assertEqual(changed, ['Source/Core/file.cpp', 'Source/Core/new.cpp'])


@unittest.skipUnless(shutil.which('ditto'), 'needs macOS ditto')
class PrepareReleaseCoreTests(unittest.TestCase):
    """prepare-release-core.sh on a checkout whose core sources are newer than the pin."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        repo = Path(core.__file__).resolve().parents[2]
        for path in ('Tools/core/fetch_core.py', 'Tools/release-audit/prepare-release-core.sh'):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(repo / path, self.root / path)
        (self.root / 'Source/Core').mkdir(parents=True)
        (self.root / 'Source/Core/Core.cpp').write_text('original\n')
        git(self.root, 'init', '-q')
        source = commit_all(self.root, 'pinned core')
        pin = json.loads((repo / 'Tools/core/core-pin.json').read_text())
        pin['source_commit'] = source
        (self.root / 'Tools/core/core-pin.json').write_text(json.dumps(pin))
        (self.root / 'Source/Core/Core.cpp').write_text('newer than the pin\n')
        commit_all(self.root, 'core change')
        self.env = dict(os.environ, RUNNER_TEMP=str(self.root / 'tmp'), GITHUB_ENV=str(self.root / 'env'))
        self.env.pop('GITHUB_OUTPUT', None)
        (self.root / 'tmp').mkdir()

    def prepare(self, **env):
        return subprocess.run(['bash', 'Tools/release-audit/prepare-release-core.sh'], cwd=self.root,
                              env=dict(self.env, **env), capture_output=True, text=True)

    def test_stale_sources_without_a_core_build_fail_instead_of_shipping_the_pin(self):
        result = self.prepare()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('newer than', result.stdout + result.stderr)
        self.assertFalse((self.root / 'build/xcframework').exists())

    def test_stale_sources_take_the_core_built_from_them(self):
        artifact = self.root / 'artifact'
        archive = make_archive(artifact, payload=b'rebuilt')
        symbols = artifact / 'PVlibDolphin.dSYMs'
        (symbols / 'iphoneos.dSYM').mkdir(parents=True)
        subprocess.run(['ditto', '-c', '-k', '--keepParent', str(symbols),
                        str(artifact / 'PVlibDolphin.dSYMs.zip')], check=True)
        self.assertEqual(archive, artifact / 'PVlibDolphin.xcframework.zip')
        result = self.prepare(DOL_CORE_ARTIFACT_DIR=str(artifact))
        self.assertEqual(result.returncode, 0, result.stderr)
        binary = self.root / 'build/xcframework/PVlibDolphin-ios.framework/PVlibDolphin-ios'
        self.assertTrue(binary.read_bytes().startswith(b'rebuilt'))
        env = dict(line.split('=', 1) for line in (self.root / 'env').read_text().splitlines())
        self.assertEqual(env['DOL_CORE_SOURCE'], 'ci-build')
        self.assertTrue(Path(env['DOL_RELEASE_SYMBOLS'], 'iphoneos.dSYM').is_dir())


class PinTests(unittest.TestCase):
    def test_checked_in_pin_is_valid(self):
        pin = core.load_pin()
        self.assertTrue(pin['tag'].startswith('dolphin-core-'))
        self.assertEqual(pin['xcframework']['asset'], 'PVlibDolphin.xcframework.zip')


if __name__ == '__main__':
    unittest.main()
