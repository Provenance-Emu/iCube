"""Job limits for concurrent CI builds sharing the same Studio."""
import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    'build_xcframework', Path(__file__).resolve().parents[2] / 'BuildiOSXCFramework.py')
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)


class BuildJobTests(unittest.TestCase):
    def jobs(self, runner, ram):
        def config(key):
            if ram is None:
                raise ValueError(key)
            return {'SC_PHYS_PAGES': ram * 1024 ** 3 // 4096, 'SC_PAGE_SIZE': 4096}[key]

        with patch.dict(build.os.environ, {'RUNNER_ENVIRONMENT': runner}), \
                patch.object(build.multiprocessing, 'cpu_count', return_value=16), \
                patch.object(build.os, 'sysconf', side_effect=config):
            return build._safe_job_count()

    def test_shared_host_obeys_both_limits(self):
        self.assertEqual(self.jobs('self-hosted', 64), 4)
        self.assertEqual(self.jobs('self-hosted', 8), 2)
        self.assertLessEqual(self.jobs('self-hosted', None), 4)

    def test_dedicated_builds_keep_existing_limits(self):
        for runner in ('github-hosted', ''):
            self.assertEqual(self.jobs(runner, 64), 16)
            self.assertEqual(self.jobs(runner, None), 8)
