import pytest

from icube_debug import pgo
from icube_debug.device import DeviceError


class FakeDevice:
    """Scripted debug API: records calls; stop and boot move core_state like the app does."""

    base = "http://fake"

    def __init__(self, state, available=True, files=None):
        self.states = [state]
        self.available = available
        self.files = files or []
        self.calls = []
        self.capture = "icube"
        self.settings = {"gfxShaderCompilationMode": {"value": 2}, "mainCpuCore": {"value": 5}}

    def _state(self):
        return self.states.pop(0) if len(self.states) > 1 else self.states[0]

    def get(self, path, **params):
        if path == "/api/health":
            return {"core_state": self._state()}
        if path == "/api/settings":
            return self.settings
        if path == "/api/debug/pgo":
            return {"available": self.available, "capture": self.capture, "files": self.files,
                    "directory": "/pgo"}
        raise AssertionError(path)

    def post(self, path, body=None):
        self.calls.append((path, body))
        if path.startswith("/api/settings/"):
            self.settings[path.rsplit("/", 1)[1]]["value"] = body["value"]
        if path == "/api/debug/stop":
            self.states = ["stopping", "uninitialized"]
        if path == "/api/debug/boot":
            self.states = ["starting", "running"]
        if path == "/api/debug/pgo/capture":
            self.capture = body["name"]
        return {"capture": self.capture, "directory": "/pgo"}

    def get_bytes(self, path):
        self.calls.append((path, None))
        return b"raw"


def no_sleep(_):
    pass


def paths(dev):
    return [p for p, _ in dev.calls]


def test_begin_boots_with_preset_then_resets_counters():
    dev = FakeDevice("running")
    out = pgo.begin(dev, "ww", "GZLE01", "specialized", sleep=no_sleep)
    assert paths(dev) == ["/api/debug/stop", "/api/settings/gfxShaderCompilationMode",
                          "/api/debug/boot", "/api/debug/pgo/capture"]
    assert dev.calls[-1][1] == {"name": "ww", "reset": True}
    assert out["previous"] == {"gfxShaderCompilationMode": 2}
    assert dev.settings["gfxShaderCompilationMode"]["value"] == 0


def test_begin_loads_the_slot_before_the_reset():
    dev = FakeDevice("uninitialized")
    pgo.begin(dev, "ww", "GZLE01", slot=3, sleep=no_sleep)
    assert paths(dev) == ["/api/debug/boot", "/api/debug/loadstate", "/api/debug/pgo/capture"]


def test_begin_without_a_game_only_resets():
    dev = FakeDevice("running")
    pgo.begin(dev, "manual", sleep=no_sleep)
    assert paths(dev) == ["/api/debug/pgo/capture"]


def test_begin_rejects_a_preset_without_a_game():
    with pytest.raises(ValueError):
        pgo.begin(FakeDevice("running"), "manual", preset="hybrid", sleep=no_sleep)


def test_begin_refuses_a_core_that_is_not_instrumented():
    dev = FakeDevice("uninitialized", available=False)
    with pytest.raises(DeviceError):
        pgo.begin(dev, "ww", "GZLE01", sleep=no_sleep)
    assert dev.calls == []


@pytest.mark.parametrize("name", ["", "../x", "a/b", ".hidden", "x" * 65, "sp ace"])
def test_bad_names_are_rejected(name):
    with pytest.raises(ValueError):
        pgo.check_name(name)


def test_unknown_preset_and_key():
    with pytest.raises(ValueError):
        pgo.settings_for("nope")
    with pytest.raises(ValueError):
        pgo.apply_settings(FakeDevice("uninitialized"), {"notAKey": 1})


def test_end_pulls_only_this_capture_and_restores_settings(tmp_path):
    files = [{"name": "ww-123.profraw"}, {"name": "icube-123.profraw"}, {"name": "../ww-evil.profraw"}]
    dev = FakeDevice("uninitialized", files=files)
    pgo.begin(dev, "ww", "GZLE01", "specialized", sleep=no_sleep)
    dev.calls.clear()
    out = pgo.end(dev, tmp_path, sleep=no_sleep)
    assert [f["name"] for f in out["files"]] == ["ww-123.profraw"]
    assert (tmp_path / "ww-123.profraw").read_bytes() == b"raw"
    assert not list(tmp_path.parent.glob("ww-evil*"))
    assert dev.settings["gfxShaderCompilationMode"]["value"] == 2
    assert paths(dev)[0] == "/api/debug/pgo/flush"
    assert dev.calls[-1] == ("/api/debug/pgo/capture", {"name": "icube", "reset": True})


def test_capture_ends_even_when_the_wait_is_interrupted(tmp_path):
    dev = FakeDevice("uninitialized")

    def sleep(seconds):
        if seconds == 30:
            raise KeyboardInterrupt

    with pytest.raises(KeyboardInterrupt):
        pgo.capture(dev, "ww", "GZLE01", 30, out_dir=tmp_path, sleep=sleep)
    assert "/api/debug/pgo/flush" in paths(dev)


def test_capture_bounds_seconds():
    with pytest.raises(ValueError):
        pgo.capture(FakeDevice("running"), "ww", "GZLE01", 0, sleep=no_sleep)
