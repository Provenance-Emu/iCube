"""Exercise the actual shutdown checkpoints with stand-ins for blocking core calls."""
from pathlib import Path
import re
import subprocess
import sys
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
        code = code.replace("// RESET", section("MarkShutdownStage(ShutdownStage::CpuLoopPending)",
                                                "s_state.store(State::Starting)"))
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

    @unittest.skipUnless(sys.platform == "darwin", "Objective-C++ bridge uses Foundation")
    def test_replacement_does_not_inherit_snapshot(self):
        header = (CORE / "Core.h").read_text()
        app = CORE.parents[1] / "iOS/App/Common"
        bridge = (app / "Emulation/TVEmulationBridge.mm").read_text()
        methods = bridge[bridge.index("static NSString* s_shutdownBootID;"):
                         bridge.index("+ (void)runWithBootParameter:")]
        names = sorted(set(re.findall(r"DOLExitStage\w+", methods)))
        code = BRIDGE.replace("// METHODS", methods).replace("// NAMES", ", ".join(names))
        code = code.replace("// ENUM", header[header.index("enum class ShutdownStage"):
                                              header.index("ShutdownStage GetShutdownStage();")])
        with tempfile.TemporaryDirectory() as temp:
            exe = Path(temp) / "bridge"
            subprocess.run(["clang++", "-std=c++20", "-x", "objective-c++", "-fobjc-arc",
                            "-Werror=switch", "-framework", "Foundation", "-", "-o", str(exe)],
                           input=code, text=True, check=True)
            subprocess.run([exe], check=True, timeout=10)


BRIDGE = r"""
#import <Foundation/Foundation.h>
#include <cassert>
namespace Core {
// ENUM
ShutdownStage stage;
ShutdownStage GetShutdownStage() { return stage; }
}
enum Stage { Missing,
// NAMES
};
static Stage snapshot;
@interface DOLSentryTelemetryBridge : NSObject
@end
@implementation DOLSentryTelemetryBridge
+ (void)recordExitStage:(Stage)value { assert(snapshot == Missing); snapshot = value; }
@end
@interface TVEmulationBridge : NSObject
@end
@implementation TVEmulationBridge
// METHODS
@end
static void Check(NSString* boot, Stage expected) {
  snapshot = Missing;
  [TVEmulationBridge recordShutdownStageForBootID:boot];
  assert(snapshot == expected);
}
int main() {
  using S = Core::ShutdownStage;
  Check(nil, DOLExitStageBootPending);
  [TVEmulationBridge trackShutdownForBootID:@"first"];
  Core::stage = S::CpuLoopPending;
  Check(@"first", DOLExitStageCpuLoopPending);
  Core::stage = S::GpuJoinStarted;
  Check(@"second", DOLExitStageBootPending);
  Core::stage = S::UninitializedNotified;
  Check(@"first", DOLExitStageUninitializedNotified);
  Check(@"second", DOLExitStageBootPending);
  Core::stage = S::CpuLoopPending;
  [TVEmulationBridge trackShutdownForBootID:@"second"];
  Check(@"second", DOLExitStageCpuLoopPending);
}
"""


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
  auto cpu_thread_func = [](System&, int, bool) { assert(GetShutdownStage() == S::CpuLoopPending); };
  GPU gpu_thread;
  for (int dual = 0; dual < 2; ++dual) {
    // RESET
    assert(GetShutdownStage() == S::CpuLoopPending);
    // CPU
    assert(GetShutdownStage() == S::CpuLoopReturned);
    if (dual) {
      // GPU
    }
    // HW
    assert(GetShutdownStage() == S::HardwareShutdownFinished);
    // NOTIFY
    assert(GetShutdownStage() == S::UninitializedNotified);
  }
}
"""
