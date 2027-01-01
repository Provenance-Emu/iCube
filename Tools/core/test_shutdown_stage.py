"""Exercise the actual shutdown checkpoints with stand-ins for blocking core calls."""
from pathlib import Path
import subprocess
import tempfile
import unittest

CORE = Path(__file__).resolve().parents[2] / "Source/Core/Core"


class ShutdownStageTest(unittest.TestCase):
    def test_stop_checkpoints(self):
        header = (CORE / "Core.h").read_text()
        source = (CORE / "Core.cpp").read_text()

        def section(start, end):
            pos = source.index(start)
            return source[pos:source.index(end, pos)]

        # Execute the same fragments in guard destruction order. No device, renderer or SDK.
        code = PROBE.replace("// ENUM", header[header.index("enum class ShutdownStage"):
                                              header.index("ShutdownStage GetShutdownStage();")])
        code = code.replace("// STORAGE", section("static_assert(std::atomic<ShutdownStage>", "\n#ifdef"))
        code = code.replace("// CPU", section("cpu_thread_func(system,", "\n}"))
        code = code.replace("// GPU", section("MarkShutdownStage(ShutdownStage::FifoDrainStarted)",
                                               'INFO_LOG_FMT'))
        code = code.replace("// HW", section("MarkShutdownStage(ShutdownStage::HardwareShutdownStarted)",
                                              'INFO_LOG_FMT'))
        code = code.replace("// NOTIFY", section("MarkShutdownStage(ShutdownStage::UninitializedPublished)",
                                                  'INFO_LOG_FMT'))
        with tempfile.TemporaryDirectory() as temp:
            exe = Path(temp) / "shutdown"
            subprocess.run(["c++", "-std=c++20", "-O2", "-x", "c++", "-", "-o", str(exe)],
                           input=code, text=True, check=True)
            subprocess.run([exe], check=True, timeout=10)


PROBE = r"""
#include <atomic>
#include <cassert>
// ENUM
// STORAGE
using S = ShutdownStage;
struct System {
  System& GetFifo() { return *this; }
  void ExitGpuLoop() { assert(GetShutdownStage() == S::FifoDrainStarted); }
};
struct GPU {
  void join() { assert(GetShutdownStage() == S::GpuJoinStarted); }
};
namespace HW {
void Shutdown(System&) { assert(GetShutdownStage() == S::HardwareShutdownStarted); }
}
enum class State { Uninitialized };
void NotifyStateChanged(State) { assert(GetShutdownStage() == S::UninitializedPublished); }
int main() {
  System system;
  const int savestate_path = 0;
  const bool delete_savestate = false;
  auto cpu_thread_func = [](System&, int, bool) { assert(GetShutdownStage() == S::Idle); };
  GPU gpu_thread;
  for (int dual = 0; dual < 2; ++dual) {
    assert(GetShutdownStage() == S::Idle);
    // CPU
    assert(GetShutdownStage() == S::CpuLoopReturned);
    if (dual) {
      // GPU
    }
    // HW
    assert(GetShutdownStage() == S::HardwareShutdownFinished);
    // NOTIFY
    assert(GetShutdownStage() == S::Idle);
  }
}
"""
