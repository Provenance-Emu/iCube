"""Tests for BuildiOSXCFramework.py's check for CMake caches from before the minizip-ng bump."""
import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('build_xcframework', ROOT / 'BuildiOSXCFramework.py')
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)

CURRENT = 'MZ_SANITIZER:STRING=OFF\nHAVE_DIRENT_H:INTERNAL=1\n'


class CachePredatesMinizipBumpTests(unittest.TestCase):
    def test_a_current_cache_is_kept(self):
        self.assertFalse(build.cache_predates_minizip_bump(CURRENT))
        self.assertFalse(build.cache_predates_minizip_bump('MZ_SANITIZER:STRING=address\nHAVE_DIRENT_H:INTERNAL=1\n'))
        self.assertFalse(build.cache_predates_minizip_bump('MZ_SANITIZER-STRINGS:INTERNAL=Memory;Address\n' + CURRENT))

    def test_auto_under_any_type_tag_is_stale(self):
        for entry in ('MZ_SANITIZER:STRING=AUTO', 'MZ_SANITIZER:UNINITIALIZED=AUTO', 'MZ_SANITIZER:STRING=auto'):
            with self.subTest(entry=entry):
                self.assertTrue(build.cache_predates_minizip_bump(f'{entry}\nHAVE_DIRENT_H:INTERNAL=1\n'))

    def test_a_failed_dirent_probe_is_stale_even_with_a_valid_sanitizer(self):
        self.assertTrue(build.cache_predates_minizip_bump('MZ_SANITIZER:STRING=OFF\nHAVE_DIRENT_H:INTERNAL=\n'))
        self.assertTrue(build.cache_predates_minizip_bump('MZ_SANITIZER:STRING=OFF\nHAVE_DIRENT_H:INTERNAL=0\n'))

    def test_a_real_pre_bump_cache_is_stale(self):
        self.assertTrue(build.cache_predates_minizip_bump(
            'MZ_SANITIZER:STRING=AUTO\nMZ_SANITIZER-STRINGS:INTERNAL=Memory;Address;Undefined;Thread\nHAVE_DIRENT_H:INTERNAL=\n'))


if __name__ == '__main__':
    unittest.main()
