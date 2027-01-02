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
                                              header.index("void SaveScreenShot();")])
        code = code.replace("// STORAGE", section("static_assert(std::atomic<ShutdownStage>", "\n#ifdef"))
        code = code.replace("// RESET", section("MarkShutdownStage(ShutdownStage::CpuLoopPending)",
                                                "s_state.store(State::Starting)"))
        # Each path has its own cleanup immediately after the CPU loop.
        paths = re.findall(r"system\.GetCPU\(\)\.Run\(\);\s*"
                           r"MarkShutdownStage\(ShutdownStage::CpuLoopReturned\);", source)
        self.assertEqual(len(paths), 2)
        code = code.replace("// CPU", f"if (dual) {{ {paths[0]} }} else {{ {paths[1]} }}")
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
                                              header.index("void SaveScreenShot();")])
        with tempfile.TemporaryDirectory() as temp:
            exe = Path(temp) / "bridge"
            for has_snapshot in (0, 1):
                with self.subTest(has_snapshot=has_snapshot):
                    subprocess.run(["clang++", "-std=c++20", "-x", "objective-c++", "-fobjc-arc",
                                    f"-DHAS_SNAPSHOT={has_snapshot}", "-Wl,-export_dynamic",
                                    "-Werror=switch", "-framework", "Foundation", "-", "-o", str(exe)],
                                   input=code, text=True, check=True)
                    subprocess.run([exe], check=True, timeout=10)


BRIDGE = r"""
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <cassert>
namespace Core {
// ENUM
ShutdownStage stage;
#if HAS_SNAPSHOT
ShutdownStage DOLGetShutdownStageV1() { return stage; }
#endif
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
#if !HAS_SNAPSHOT
  Check(@"first", DOLExitStageSnapshotUnavailable);
  return 0;
#endif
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
  System& GetCPU() { return *this; }
  void Run() { assert(DOLGetShutdownStageV1() == S::CpuLoopPending); }
  System& GetFifo() { return *this; }
  void ExitGpuLoop() { assert(DOLGetShutdownStageV1() == S::FifoDrainStarted); }
};
struct GPU {
  void join() { assert(DOLGetShutdownStageV1() == S::GpuJoinStarted); }
};
namespace HW {
void Shutdown(System&) { assert(DOLGetShutdownStageV1() == S::HardwareShutdownStarted); }
}
enum class State { Uninitialized };
void NotifyStateChanged(State) { assert(DOLGetShutdownStageV1() == S::UninitializedPublished); }
int main() {
  System system;
  GPU gpu_thread;
  for (int dual = 0; dual < 2; ++dual) {
    // RESET
    assert(DOLGetShutdownStageV1() == S::CpuLoopPending);
    // CPU
    assert(DOLGetShutdownStageV1() == S::CpuLoopReturned);
    if (dual) {
      // GPU
    }
    // HW
    assert(DOLGetShutdownStageV1() == S::HardwareShutdownFinished);
    // NOTIFY
    assert(DOLGetShutdownStageV1() == S::UninitializedNotified);
  }
}
"""
