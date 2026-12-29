import unittest

from check_txm_fallback import check_run


def capture(pid, cookie=0, seed=False):
    launch = f"iCube[{pid}:123] [QA397] launch cookie={cookie}\n"
    if seed:
        return launch + f"iCube[{pid}:123] [QA397] persisted interrupted-handshake fixture=1\n"
    return launch + (
        f"[QA397] txm=1 acquired=1 attached=0 cookieBefore={cookie}\n"
        "[QA397] mode=txm-interpreter-fallback cpu=5 software=1 authorized=0 cookieAfter=0\n"
        f"iCube[{pid}:456] === iCube settings @ START GLME01 ===\n"
        "  MAIN_CPU_CORE=5\n"
    )


class FallbackTests(unittest.TestCase):
    def setUp(self):
        self.run_logs = [capture(1), capture(2, seed=True), capture(3, 1), capture(4)]

    def test_cold_boot_sequence(self):
        check_run("GLME01", *self.run_logs)

    def test_reject_incomplete_or_contradictory_evidence(self):
        for phase, before, after in [
            (0, "acquired=1", "acquired=0"),
            (0, "txm-interpreter-fallback", "none"),
            (0, "authorized=0", "authorized=1"),
            (0, "software=1", "software=0"),
            (1, "fixture=1", "fixture=0"),
            (2, "cookieBefore=1", "cookieBefore=0"),
            (2, "cookieAfter=0", "cookieAfter=1"),
            (3, "launch cookie=0", "launch cookie=1"),
            (3, "iCube[4:", "iCube[1:"),
            (3, "iCube[4:456]", "iCube[9:456]"),
            (3, "GLME01", "GFZE01"),
            (3, "MAIN_CPU_CORE=5", "MAIN_CPU_CORE=4"),
            (3, "@ START", "@ STOP"),
        ]:
            with self.subTest(phase=phase, field=before):
                logs = self.run_logs.copy()
                logs[phase] = logs[phase].replace(before, after)
                with self.assertRaises(ValueError):
                    check_run("GLME01", *logs)

    def test_reject_multiple_boot_attempts(self):
        with self.assertRaises(ValueError):
            check_run("GLME01", *self.run_logs[:3], capture(4) + capture(5))
