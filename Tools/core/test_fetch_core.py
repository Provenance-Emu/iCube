#!/usr/bin/env python3
"""Tests for fetch_core.py. macOS only (the script unpacks with ditto)."""
import hashlib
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


class PinTests(unittest.TestCase):
    def test_checked_in_pin_is_valid(self):
        pin = core.load_pin()
        self.assertTrue(pin['tag'].startswith('dolphin-core-'))
        self.assertEqual(pin['xcframework']['asset'], 'PVlibDolphin.xcframework.zip')


if __name__ == '__main__':
    unittest.main()
