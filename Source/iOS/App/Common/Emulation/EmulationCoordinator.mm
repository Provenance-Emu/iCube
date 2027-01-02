// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "EmulationCoordinator.h"
#include "AdaptiveClockFrameGuard.h"
#include "AdaptiveClockSeeds.h"
#import "AudioVolumeRuntime.h"

NSString* const DOLEmulationWillStartNotification = @"DOLEmulationWillStartNotification";
NSString* const DOLEmulationDidStartNotification = @"DOLEmulationDidStartNotification";
NSString* const DOLEmulationDidEndNotification = @"DOLEmulationDidEndNotification";
NSString* const DOLExternalDisplayDidChangeNotification =
    @"DOLExternalDisplayDidChangeNotification";

#include <atomic>
#include <chrono>
#include <cmath>
#include <fmt/format.h>
#include <mach/mach.h>
#include <memory>
#include <mutex>
#include <string>
#include <sys/sysctl.h>
#include <utility>
#include <variant>
#include "Common/Event.h"
#include "Common/ScopeGuard.h"

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "Common/Logging/Log.h"
#import "Common/MemoryUtil.h"
#import "Common/WindowSystemInfo.h"

#include <optional>
#include <strings.h>

#include "Common/Version.h"
#import "Core/Boot/Boot.h"
#import "Core/BootManager.h"
#import "Core/Config/GraphicsSettings.h"
#import "Core/Config/MainSettings.h"
#include "Core/ConfigManager.h"
#import "Core/Core.h"
#import "Core/HW/EXI/EXI_DeviceIPL.h"
#import "Core/System.h"
#import "DiscIO/Enums.h"
#import "DiscIO/Volume.h"

#import "VideoCommon/PerformanceMetrics.h"
#import "VideoCommon/StallMetrics.h"
#import "VideoCommon/VideoConfig.h"

#include "Common/FileUtil.h"
#include "Common/IniFile.h"
#include "Core/Config/MainSettings.h"
#include "Core/HW/GCPad.h"
#include "Core/HW/SI/SI_Device.h"
#include "Core/HW/VideoInterface.h"
#include "Core/HW/Wiimote.h"
#include "Core/HW/WiimoteEmu/WiimoteEmu.h"
#import "Core/PowerPC/PowerPC.h"
#include "InputCommon/ControllerEmu/ControllerEmu.h"
#include "InputCommon/ControllerInterface/ControllerInterface.h"
#include "InputCommon/ControllerInterface/CoreDevice.h"
#include "InputCommon/InputConfig.h"
#include "UICommon/UICommon.h"
#import "VideoCommon/Present.h"

// iCube: CIR hot-block profiler report (defined in CachedInterpreter.cpp). Declared locally instead
// of including CachedInterpreter.h, which pulls rangeset/* not on this target's include path.
namespace CIRProfiler
{
std::string BuildHotBlocksReport(u32 top_n);
void Reset();
}  // namespace CIRProfiler

#include "Core/Config/WiimoteSettings.h"
#include "Core/System.h"  // 2606: PerformanceMetrics lives on Core::System
#import "DOLConfigBridge.h"
#import "EmulationBootParameter.h"
#import "FastmemManager.h"
#import "HostNotifications.h"
#import "HostQueue.h"
#import "JitManager.h"
#import "LocalizationUtil.h"
#import "MainSceneCoordinator.h"
#import "TVControllerMappingBridge.h"
#import "TVEmulationBridge.h"
#import "iCube-Swift.h"

#import "ICubeLog.h"
#include "ProfileLoading.h"

// Dump the perf-relevant settings as one readable key=value block, once at game START and once at
// game EXIT. Goes to both NSLog (device console) and INFO_LOG_FMT(CORE, ...) (Dolphin log file) so
// Joe can copy-paste it straight into a bug report. Values are formatted human-readably
// (true/false, enum names) rather than raw ints. Build the perf-relevant settings as one readable
// key=value block. Shared by the START/EXIT logger
// (_ICubeDumpPerfSettings) and the "Copy State" clipboard button (+copyStateToClipboard) so both
// emit the exact same SETTINGS content.
static std::string _ICubeBuildPerfSettingsString(const char* phase)
{
  auto boolStr = [](bool v) { return v ? "true" : "false"; };
  auto triStr = [](TriState v) {
    switch (v)
    {
    case TriState::Off:
      return "Off";
    case TriState::On:
      return "On";
    default:
      return "Auto";
    }
  };

  const std::string gid = SConfig::GetInstance().GetGameID();
  const std::string title = SConfig::GetInstance().GetTitleName();
  const bool adaptiveClock =
      [[NSUserDefaults standardUserDefaults] boolForKey:@"adaptive_clock_enable"];
  const bool fastmemCfg = Config::Get(Config::MAIN_FASTMEM);
  const bool fastmemAvail = [FastmemManager shared].fastmemAvailable;

  std::string b;
  b.reserve(2800);
  auto line = [&](const char* k, const std::string& v) {
    b += "  ";
    b += k;
    b += "=";
    b += v;
    b += "\n";
  };
  auto lineB = [&](const char* k, bool v) { line(k, boolStr(v)); };
  auto lineI = [&](const char* k, long v) { line(k, std::to_string(v)); };
  auto lineF = [&](const char* k, float v) {
    char buf[32];
    snprintf(buf, sizeof(buf), "%.3f", v);
    line(k, buf);
  };
  auto section = [&](const char* title) {
    b += "  --- ";
    b += title;
    b += " ---\n";
  };

  b += "=== iCube settings @ ";
  b += phase;
  b += " ";
  b += gid.empty() ? "(no-gameid)" : gid;
  b += " ===\n";
  line("title", title.empty() ? "(unknown)" : title);

  section("CPU");
  line("MAIN_CPU_CORE", std::to_string((int)Config::Get(Config::MAIN_CPU_CORE)));
  lineB("MAIN_CPU_THREAD(dual-core)", Config::Get(Config::MAIN_CPU_THREAD));
  lineB("MAIN_OVERCLOCK_ENABLE", Config::Get(Config::MAIN_OVERCLOCK_ENABLE));
  lineF("MAIN_OVERCLOCK", (float)Config::Get(Config::MAIN_OVERCLOCK));
  lineB("MAIN_VI_OVERCLOCK_ENABLE", Config::Get(Config::MAIN_VI_OVERCLOCK_ENABLE));
  lineF("MAIN_VI_OVERCLOCK", (float)Config::Get(Config::MAIN_VI_OVERCLOCK));
  lineB("adaptive_clock_enable(NSUserDefault)", adaptiveClock);
  lineB("adaptive_clock_frame_feedback(NSUserDefault)",
        [NSUserDefaults.standardUserDefaults boolForKey:@"adaptive_clock_frame_feedback"]);
  lineB("MAIN_CIR_PIC_LOADSTORE", Config::Get(Config::MAIN_CIR_PIC_LOADSTORE));
  lineB("MAIN_CIR_MICROOP_FUSION", Config::Get(Config::MAIN_CIR_MICROOP_FUSION));
  lineB("MAIN_CIR_BLOCK_LINKING", Config::Get(Config::MAIN_CIR_BLOCK_LINKING));
  lineB("MAIN_CIR_SPECIALIZED_OPS", Config::Get(Config::MAIN_CIR_SPECIALIZED_OPS));
  lineB("MAIN_CIR_SPECIALIZED_FP_LS", Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_LS));
  lineB("MAIN_CIR_SPECIALIZED_PSQ", Config::Get(Config::MAIN_CIR_SPECIALIZED_PSQ));
  lineB("MAIN_CIR_SPECIALIZED_FP_ARITH", Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_ARITH));
  lineB("MAIN_CIR_QUANTIZED_STORES", Config::Get(Config::MAIN_CIR_QUANTIZED_STORES));
  lineB("MAIN_CIR_QUANTIZED_LOADS", Config::Get(Config::MAIN_CIR_QUANTIZED_LOADS));
  lineB("MAIN_CIR_POLL_COUNTERS", Config::Get(Config::MAIN_CIR_POLL_COUNTERS));
  lineB("MAIN_CIR_LOAD_COMPARE_FUSION", Config::Get(Config::MAIN_CIR_LOAD_COMPARE_FUSION));
  lineB("MAIN_CIR_NARROW_LOAD_FUSION", Config::Get(Config::MAIN_CIR_NARROW_LOAD_FUSION));
  lineB("MAIN_CIR_COMPARE_RETURN_FUSION", Config::Get(Config::MAIN_CIR_COMPARE_RETURN_FUSION));
  lineB("MAIN_CIR_UNSIGNED_LOAD_FUSION", Config::Get(Config::MAIN_CIR_UNSIGNED_LOAD_FUSION));
  lineB("MAIN_CIR_INDEXED_RETURN_FUSION", Config::Get(Config::MAIN_CIR_INDEXED_RETURN_FUSION));
  lineB("MAIN_CIR_ORDERED_LOAD_FUSION", Config::Get(Config::MAIN_CIR_ORDERED_LOAD_FUSION));
  lineB("MAIN_CIR_SIGNED_REGISTER_FUSION", Config::Get(Config::MAIN_CIR_SIGNED_REGISTER_FUSION));
  lineB("MAIN_CIR_SKIP_CACHE_HINTS", Config::Get(Config::MAIN_CIR_SKIP_CACHE_HINTS));
  lineB("MAIN_CIR_PSQ_ADDRESS_FUSION", Config::Get(Config::MAIN_CIR_PSQ_ADDRESS_FUSION));
  lineB("MAIN_CIR_MATRIX_LOADS", Config::Get(Config::MAIN_CIR_MATRIX_LOADS));
  lineB("MAIN_RELAXED_IDLE_DETECTION", Config::Get(Config::MAIN_RELAXED_IDLE_DETECTION));
  lineB("MAIN_FAST_FORWARD_CTR_IDLE", Config::Get(Config::MAIN_FAST_FORWARD_CTR_IDLE));
  lineB("MAIN_CACHED_INTERPRETER_PREFETCH", Config::Get(Config::MAIN_CACHED_INTERPRETER_PREFETCH));
  lineB("MAIN_CIR_REGISTER_BURSTS", Config::Get(Config::MAIN_CIR_REGISTER_BURSTS));
  lineB("MAIN_CIR_PSQ_FASTPATH", Config::Get(Config::MAIN_CIR_PSQ_FASTPATH));
  lineB("MAIN_CIR_PS_NEON", Config::Get(Config::MAIN_CIR_PS_NEON));
  lineB("MAIN_CIR_DEAD_FPRF_ELIM", Config::Get(Config::MAIN_CIR_DEAD_FPRF_ELIM));
  lineB("MAIN_DSP_HLE", Config::Get(Config::MAIN_DSP_HLE));
  lineB("MAIN_FAST_DISC_SPEED", Config::Get(Config::MAIN_FAST_DISC_SPEED));
  lineB("MAIN_SYNC_ON_SKIP_IDLE", Config::Get(Config::MAIN_SYNC_ON_SKIP_IDLE));
  lineB("MAIN_FASTMEM(cfg)", fastmemCfg);
  lineB("fastmem_available(host)", fastmemAvail);

  section("GFX");
  lineI("GFX_EFB_SCALE", Config::Get(Config::GFX_EFB_SCALE));
  line("MAIN_GFX_BACKEND", Config::Get(Config::MAIN_GFX_BACKEND));
  lineB("GFX_FAST_DEPTH_CALC", Config::Get(Config::GFX_FAST_DEPTH_CALC));
  lineB("GFX_ENABLE_GPU_TEXTURE_DECODING", Config::Get(Config::GFX_ENABLE_GPU_TEXTURE_DECODING));
  lineI("GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES",
        Config::Get(Config::GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES));
  // GameSpecific/PerfQueriesEnable — no global UI; set per-game INI or NetPlay sync.
  lineB("GFX_PERF_QUERIES_ENABLE(game-ini/netplay)", Config::Get(Config::GFX_PERF_QUERIES_ENABLE));

  section("GFX Hacks");
  lineB("GFX_HACK_EFB_ACCESS_ENABLE", Config::Get(Config::GFX_HACK_EFB_ACCESS_ENABLE));
  lineB("GFX_HACK_SKIP_EFB_COPY_TO_RAM", Config::Get(Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM));
  lineB("GFX_HACK_SKIP_XFB_COPY_TO_RAM", Config::Get(Config::GFX_HACK_SKIP_XFB_COPY_TO_RAM));
  lineB("GFX_HACK_DEFER_EFB_COPIES", Config::Get(Config::GFX_HACK_DEFER_EFB_COPIES));
  lineB("GFX_HACK_IMMEDIATE_XFB", Config::Get(Config::GFX_HACK_IMMEDIATE_XFB));
  lineB("GFX_HACK_EARLY_XFB_OUTPUT", Config::Get(Config::GFX_HACK_EARLY_XFB_OUTPUT));
  lineB("GFX_HACK_SKIP_DUPLICATE_XFBS", Config::Get(Config::GFX_HACK_SKIP_DUPLICATE_XFBS));
  line("GFX_HACK_VI_SKIP_MODE", triStr(Config::Get(Config::GFX_HACK_VI_SKIP_MODE)));
  lineB("GFX_HACK_VI_DECIMATE_INTERLACE", Config::Get(Config::GFX_HACK_VI_DECIMATE_INTERLACE));
  lineB("GFX_HACK_BBOX_ENABLE", Config::Get(Config::GFX_HACK_BBOX_ENABLE));
  lineB("GFX_HACK_FAST_TEXTURE_SAMPLING", Config::Get(Config::GFX_HACK_FAST_TEXTURE_SAMPLING));

  section("iCube");
  lineB("GFX_HACK_FAST_MATH", Config::Get(Config::GFX_HACK_FAST_MATH));
  lineB("GFX_HACK_NEON_TEXTURE_DECODE", Config::Get(Config::GFX_HACK_NEON_TEXTURE_DECODE));
  lineB("GFX_ASYNC_PRESENT", Config::Get(Config::GFX_ASYNC_PRESENT));
  lineB("GFX_USE_COMPUTE_EFBXFB", Config::Get(Config::GFX_USE_COMPUTE_EFBXFB));
  lineB("GFX_USE_COMPUTE_VERTEX_DECODE", Config::Get(Config::GFX_USE_COMPUTE_VERTEX_DECODE));
#ifdef __APPLE__
  lineB("GFX_HACK_NO_MIPMAPPING", Config::Get(Config::GFX_HACK_NO_MIPMAPPING));
#endif
  {
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"icube_vertex_loader_mode"] == nil)
      line("icube_vertex_loader_mode", "default(NEON)");
    else
      lineI("icube_vertex_loader_mode", [ud integerForKey:@"icube_vertex_loader_mode"]);
    const VertexLoaderType vlt = Config::Get(Config::GFX_VERTEX_LOADER_TYPE);
    line("GFX_VERTEX_LOADER_TYPE(runtime)", vlt == VertexLoaderType::Software ? "Software" :
                                            vlt == VertexLoaderType::NEON     ? "NEON" :
                                            vlt == VertexLoaderType::Compare  ? "Compare" :
                                                                                "Native");
  }

  b += "=== end ===";
  return b;
}

// Dump the perf-relevant settings once at game START and once at game EXIT, to both NSLog (device
// console) and INFO_LOG_FMT(CORE, ...) (Dolphin log file) so Joe can copy-paste it into a bug
// report.
static void _ICubeDumpPerfSettings(const char* phase)
{
  const std::string b = _ICubeBuildPerfSettingsString(phase);
  DOLDebugLog(@"%s", b.c_str());
  INFO_LOG_FMT(CORE, "{}", b);
}

// A lightweight host view that notifies us when its bounds change so we can
// update the CAMetalLayer frame and drawableSize.
@interface RenderHostView : UIView
@property(nonatomic, copy) void (^onLayout)(void);
@end

@implementation RenderHostView
- (void)layoutSubviews
{
  [super layoutSubviews];
  if (self.onLayout)
    self.onLayout();
}
@end

@interface SafeMainThreadMetalLayer : CAMetalLayer
@property(atomic, assign) BOOL ownsDrawablePolicy;
- (void)configureDrawables:(BOOL)triple managed:(BOOL)managed;
@end

@implementation SafeMainThreadMetalLayer
// The backend also sends these two setters on every bind. Publish ownership before applying
// preferences, and recheck queued legacy updates in case ownership changed in the meantime.
- (void)configureDrawables:(BOOL)triple managed:(BOOL)managed
{
  NSAssert([NSThread isMainThread], @"Configure the layer on main");
  self.ownsDrawablePolicy = managed;
  // YES permits nextDrawable to time out. It can still wait for a drawable.
  [super setAllowsNextDrawableTimeout:managed];
  [super setMaximumDrawableCount:triple ? 3 : 2];
}

- (void)setContentsScale:(CGFloat)contentsScale
{
  if ([NSThread isMainThread])
  {
    [super setContentsScale:contentsScale];
  }
  else
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      [super setContentsScale:contentsScale];
    });
  }
}
- (void)setFramebufferOnly:(BOOL)framebufferOnly
{
  if ([NSThread isMainThread])
  {
    [super setFramebufferOnly:framebufferOnly];
  }
  else
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      [super setFramebufferOnly:framebufferOnly];
    });
  }
}
- (void)setMaximumDrawableCount:(NSUInteger)maximumDrawableCount
{
  if (self.ownsDrawablePolicy)
    return;
  if ([NSThread isMainThread])
  {
    if ([self respondsToSelector:@selector(setMaximumDrawableCount:)])
      [super setMaximumDrawableCount:maximumDrawableCount];
  }
  else
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!self.ownsDrawablePolicy)
        [super setMaximumDrawableCount:maximumDrawableCount];
    });
  }
}
- (void)setAllowsNextDrawableTimeout:(BOOL)allowsNextDrawableTimeout
{
  if (self.ownsDrawablePolicy)
    return;
  if ([NSThread isMainThread])
  {
    if ([self respondsToSelector:@selector(setAllowsNextDrawableTimeout:)])
      [super setAllowsNextDrawableTimeout:allowsNextDrawableTimeout];
  }
  else
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!self.ownsDrawablePolicy)
        [super setAllowsNextDrawableTimeout:allowsNextDrawableTimeout];
    });
  }
}
- (void)setDrawableSize:(CGSize)drawableSize
{
  if ([NSThread isMainThread])
  {
    [super setDrawableSize:drawableSize];
  }
  else
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      [super setDrawableSize:drawableSize];
    });
  }
}
- (void)setPixelFormat:(MTLPixelFormat)pixelFormat
{
  if ([NSThread isMainThread])
  {
    [super setPixelFormat:pixelFormat];
  }
  else
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      [super setPixelFormat:pixelFormat];
    });
  }
}
@end

// iCube: the jitless vertex loader is user-selectable from Settings via the NSUserDefaults
// key "icube_vertex_loader_mode": 0 = Software, 1 = NEON (default), 2 = Compare
// (bit-validate NEON vs Software through Dolphin's VertexLoaderTester).
// Native is JIT codegen, so it stays on the acquiredJit non-fallback path only and is
// never returned here.
static VertexLoaderType ICubeJitlessVertexLoaderType()
{
  NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
  // Default to NEON when the user hasn't picked (matches ConfigAdvancedView @AppStorage default).
  if ([d objectForKey:@"icube_vertex_loader_mode"] == nil)
    return VertexLoaderType::NEON;
  switch ([d integerForKey:@"icube_vertex_loader_mode"])
  {
  case 0:
    return VertexLoaderType::Software;
  case 2:
    return VertexLoaderType::Compare;
  default:
    return VertexLoaderType::NEON;  // 1
  }
}

// Adaptive clock v3 phases.
enum
{
  ACPhase_Verify = 0,  // seeded from a per-game f* clock; confirm it still holds, then ±1 re-find
  ACPhase_Search,      // find the cliff: predictive jump (max_speed estimate) or coarse descent
  ACPhase_FineTune,    // refine onto the cliff via the max_speed predictor (post predictive-jump)
  ACPhase_Settle,      // observe the settle clock over a longer window before committing
  ACPhase_Hold         // converged at f*; light monitoring, re-enter Search on degradation
};

// Which lever an in-flight Hold-phase headroom up-probe raised (for revert/attribution).
enum
{
  AC_LEVER_NONE = 0,
  AC_LEVER_CPU,
  AC_LEVER_VI
};

// Tunables. The CONTROL LAW (cliff-find: stop descending at the first/highest clock that meets the
// f* criterion) is the thing under test; these constants are reasoned starting points and still
// need on-device tuning against real CPU-bound titles. (See research synthesis §#1: validate with a
// manual underclock sweep + PerfSnapshot log first.)
static const int ACTickMs = 500;         // timer cadence (ms)
static const int ACSearchStepTicks = 3;  // ~1.5s between sweep steps (3 * 500ms)
static const int ACSettleTicks = 14;     // ~7s settle/observation window
static const int ACVerifyTicks = 5;      // ~2.5s verify of a seeded per-game clock
static const int ACHoldTicks = 6;        // ~3s between hold-phase health checks
static const float ACSweepStep = 0.10f;  // CPU-clock decrement per coarse search step
static const float ACVIStep = 0.10f;     // VI-clock decrement (secondary lever, CPU floored)
// Predictive-seed convergence: max_speed (=emulated/work) estimates the cliff directly — at clock c
// with measured max_speed m, the CPU-bound cliff f* ≈ c·m. So instead of stepping down 0.10 at a
// time from 1.0 (~7.5s of degraded play, landing on a coarse grid that can't hit e.g. 0.47), JUMP
// to the estimate (gated on bound==CpuBound; meaningless when GPU-bound/Unknown -> coarse fallback)
// and then REFINE by re-estimating from the new clock (Newton-style; converges in ~2-3 windows and
// lands on the fine grid). Idle loops make c·m UNDER-estimate (host work is sublinear in clock) —
// the safe direction: land below, refine up. ACFineStep is the landing grid; ACFineTicks the
// per-refine window.
static const float ACFineStep = 0.025f;  // fine grid the predictor rounds onto
static const int ACFineTicks = 8;        // ~4s window per fine-refine evaluation
// GPU-bound guard. On single-core iOS (CPUThread forced off — dual-core deadlocks the lean CIR),
// GPU work runs INLINE on the CPU timeline, so a GPU-bound title depresses max_speed and
// ClassifyBound mislabels it CpuBound. The predictive jump would then ratchet the CPU clock to the
// floor for ZERO fps gain (slow-motion). Guard the CPU clock probe: if lowering the clock from the
// pre-jump baseline does NOT raise achieved speed by at least this much, the CPU lever isn't the
// bottleneck (it's a GPU/video wall) — restore the baseline clock and PARK the lever.
static const float ACProbeMinGain =
    0.05f;                              // min speed gain from underclocking to call it CPU-bound
static const float ACCpuFloor = 0.30f;  // never sweep below this (game logic goes slow-mo)
static const float ACViFloor = 0.50f;   // VI underclock floor
// f* GO/NO-GO: the emulated speed (vs realtime) must hold at/above this to count as "keeps up".
// At and above f* on a CPU-bound title the interpreter can't keep up -> speed drops below this ->
// keep descending. This is the PRIMARY discriminator (it is the only sensor that moves AT f*).
static const float ACSpeedThreshold = 0.99f;
// Hysteresis below ACSpeedThreshold for the settle decision: keeps a marginal windowed-speed dip
// right at the cliff (e.g. 98.5%) from descending one step PAST f*. Speed is the ONLY GO/NO-GO
// sensor. The former VPS≈FPS and dup-ratio guards were REMOVED: a 30fps-by-design title (common on
// GC/Wii) presents ~50% duplicate fields at FULL speed, so those guards vetoed legit 30fps games
// and walked the sweep to the floor (slow-motion). Audio underrun is the one remaining honesty
// guard.
static const float ACSpeedHysteresis = 0.02f;
// Audio-underrun honesty-guard tolerance: allowed underruns per elapsed tick before a window is
// judged too-slow. The old guard vetoed the clock on the FIRST underrun in a window, which
// rejected the narrow CPU-bound optimum where the host sits right at the edge and emits the
// occasional crackle (the Tony Hawk Underground symptom: manual tuning finds a clock the auto
// loop refused to settle on, because every probe there tripped one underrun and read NO-GO).
// A genuinely starved buffer underruns continuously (many per tick), so this still catches real
// too-slow clocks; and the speed>=threshold term remains the primary gate. Tune on-device.
static const double ACUnderrunPerTickBudget = 1.0;
// --- Headroom recovery (fix for the one-way-ratchet convergence bug). ---
// The controller used to only ever DESCEND, so a transient-heavy moment (boot, scene transition,
// thermal) walked the clock down and it could NEVER climb back when the scene lightened — leaving
// the game underclocked (slow-motion / half field-rate) with huge idle headroom (observed: Max 198%
// on a static Colosseum scene). max_speed (= emulated/work_time, throttle-sleep removed) is the
// direct cliff sensor: ~1.0 at f*, >1 below it. In Hold we probe UP one step when max_speed shows
// real headroom, reverting if the step overshoots f*. The threshold MUST exceed 1 + sweepStep so a
// clock sitting one step below f* (max_speed ≈ 1.10 with a 0.10 step) does NOT re-probe — that
// dead-band is what keeps steady-state at the cliff from oscillating (the reason up-probing was
// originally removed). Bias high: under-recovery is invisible, oscillation is visible stutter.
// Up-probe gate is STEP-RELATIVE, not a fixed headroom number. One step below the cliff, max_speed
// = f*/(f*-step), which ranges ~1.11 (f*->1.0) to >1.25 (low f*) — so a fixed 1.15 oscillates on
// low-f* titles (e.g. F-Zero f*~0.47: settles 0.40, up-probes 0.50, fails, reverts, repeats) and
// under-recovers on high-f* ones. Instead estimate the cliff f_hat = clock * max_speed (CPU-bound,
// ~linear work-vs-clock) and only probe a lever UP if f_hat sits this margin ABOVE where the probe
// would LAND. If the only upward neighbor is the clock Search already rejected, f_hat won't clear
// it and we stay put (converged) instead of oscillating.
static const float ACUpMargin = 0.04f;  // estimated cliff must exceed the post-probe clock by this
static const int ACUpFailCooldownEvals = 4;  // Hold evals to wait after an up-probe overshoot
// --- Starvation guard: new game frames per wall second (AdaptiveClockFrameGuard.h). ---
// The speed sensor is blind to a title whose own frame rate is what the clock buys: on a CPU-bound
// 60fps title (Melee with 4 players, F-Zero GX) every underclock step raises VPS-speed toward 1.0
// while the game finishes FEWER frames per real second (observed on iPhone 16 Pro Max: Melee at
// clock 1.0 -> 25-30 game fps at 85 % speed; clock 0.4 -> 18 game fps at "100 %"). The sweep
// therefore walks to the floor, persists it, and every later boot of that title starts in
// slow-motion. Every window below the reference point (CPU and VI at their ceiling, measured this
// run) is judged by the frames it delivers; a point that delivers clearly less is re-measured at
// the reference and, if confirmed, the reference is restored and the CPU lever parked (same
// parking as the GPU-wall guard). The first guard compared duplicate-present ratios, but with Skip
// Duplicate XFBs on (the default) duplicates are never presented or counted, so it never tripped.
// A 30fps-by-design title is not caught: it delivers 30 frames per second at every clock that
// keeps up, so a lower clock that reaches full speed delivers MORE, not fewer.

// A window spanning a gap this long (four missed ticks: pause, background) is stale: measure again.
static const double ACWindowGapSeconds = 4.0 * ACTickMs / 1000.0;

// The controller's last guard decision and the last clock it learned, kept apart because a
// confirmed starvation is persisted right after it is recorded. Release builds have no core log
// sink by default, so without these a TestFlight report of "auto made it slow" could not say what
// the controller chose or why. Copy State prints both; the core log gets them at NOTICE.
static std::mutex s_acDecisionMutex;
static std::string s_acDecision;
static std::string s_acLearned;

static void ACRecordDecision(const std::string& text)
{
  NOTICE_LOG_FMT(CORE, "AdaptiveClock: {}", text);
  std::lock_guard lock(s_acDecisionMutex);
  s_acDecision = text;
}

static void ACRecordLearned(const std::string& text)
{
  NOTICE_LOG_FMT(CORE, "AdaptiveClock: {}", text);
  std::lock_guard lock(s_acDecisionMutex);
  s_acLearned = text;
}

static std::pair<std::string, std::string> ACLastDecisionAndLearned()
{
  std::lock_guard lock(s_acDecisionMutex);
  return {s_acDecision, s_acLearned};
}

@implementation EmulationCoordinator
{
  UIView* _renderHost;
  UIWindow* _pinballAlertWindow;
  SafeMainThreadMetalLayer* _metalLayer;
  id<MTLDevice> _device;
  UIView* _mainDisplayView;
  dispatch_source_t _adaptiveClockTimer;
  AdaptiveClock::Session _clockSession;
  dispatch_source_t _inputPumpTimer;

  // --- Adaptive clock v3 (descending CLIFF-FIND, highest-clock-at-full-speed objective) ---
  // OBJECTIVE (matches what Joe does by hand): find f* = the HIGHEST emulated CPU clock at which
  // achieved emulation speed is still ~100% AND VPS tracks FPS (honest frame delivery, not inflated
  // by duplicate presents). f* is the edge of the speed cliff:
  //   - at/above f*  on a CPU-bound title the interpreter can't keep up -> speed < ~99% -> laggy.
  //   - below f*     speed is still ~100% but the game gets LESS virtual CPU than the host can
  //                  afford -> internal logic runs slow-motion. Wasteful.
  // The cliff is found ONLY by direction of approach: descend from 1.0 and STOP at the FIRST clock
  // meeting the criterion — that first match is, by construction, the highest match. SPEED alone
  // can't tell f* from a lower clock (both read ≈100% because the throttle caps speed), which is
  // exactly why the prior loop (which kept descending while "stable") sailed past f* to the floor.
  // v3 stops at first match. v3.1 adds the missing recovery direction: max_speed (throttle-sleep
  // removed) DOES distinguish them — ≈1.0 at f*, >1 below it — so Hold uses it to climb back up
  // when the scene lightens (the prior strict one-way descent could never recover; see ACUpMargin).
  float _acCPU;  // current applied CPU overclock (the lever we sweep). [floor .. 1.0]
  float _acVI;   // current applied VI overclock (the second lever, used only when CPU is
                 // already floored and still short). Adapted since v2 (v1 never touched it).
  AdaptiveClockFrameGuard::ThermalWindow _acThermal;
  float _acLastApplied;    // last MAIN_OVERCLOCK we wrote; if it changes underneath us, user did it
  float _acLastAppliedVI;  // last MAIN_VI_OVERCLOCK we wrote; for per-knob manual-move detection
  float _acStableCPU;  // f* — highest CPU clock confirmed at-full-speed this session (converged)
  float _acLastPersisted;  // last value written to NSUserDefaults, to avoid redundant writes
  // Per-knob, re-armable arbitration (step #2), replacing the global session-sticky _acYielded:
  // a manual move of ONE clock yields only THAT lever for the session; the auto controller keeps
  // regulating the other. Re-arm = toggle the adaptive clock off then on
  // (startAdaptiveClockIfEnabled re-inits both flags). A manual CPU touch must NOT freeze the VI
  // lever and vice versa.
  BOOL _acCpuYielded;      // user took manual CPU-clock control -> stop auto-adjusting CPU-oc
  BOOL _acViYielded;       // user took manual VI-clock control  -> stop auto-adjusting VI-oc
  BOOL _acVerifyProbedUp;  // in the seeded re-find: have we already tried the +1 step above f*?
  // Headroom up-recovery (Hold phase) — see ACUpMargin. Fixes the one-way ratchet.
  int _acUpProbeLever;        // lever raised by the in-flight up-probe (AC_LEVER_*), for revert
  int _acUpCooldown;          // Hold evals remaining before another up-probe is allowed
  BOOL _acViRecoveryStalled;  // a VI up-probe overshot -> stop retrying VI, let CPU climb instead
  float _acPreProbeCPU;       // CPU clock before the in-flight up-probe (revert target)
  float _acPreProbeVI;        // VI clock before the in-flight up-probe (revert target)
  // Predictive-seed (FineTune) state + GPU-bound guard.
  BOOL _acFineConfirmed;  // FineTune has confirmed at least one keeps-up clock this cycle
  float _acProbeBaseCPU;  // clock just before the predictive jump (restore target if not CPU-bound)
  double _acProbeBaseSpeed;  // achieved speed just before the jump (CPU-bound = lowering raised it)
  BOOL _acCpuLeverParked;  // GPU/video wall: CPU lever gives no gain -> stop fighting it with clock
  // Frame-rate starvation guard (AdaptiveClockFrameGuard.h).
  AdaptiveClockFrameGuard::Reference _acRef;  // highest point measured this run and its frame rate
  BOOL _acStarveConfirming;  // tripped: re-measuring at the reference point before parking
  double _acStarveTripRate;  // frame rate of the window that tripped the guard
  float _acStarveTripCPU;    // clocks that tripped it (resumed if the trip is not confirmed)
  float _acStarveTripVI;
  int _acStarveResumePhase;  // phase to resume if the trip is not confirmed
  BOOL _acPointVetted;       // a window at the current point passed the guard (gates persisting)
  CFTimeInterval _acWindowStart;  // wall time the observation window began
  CFTimeInterval _acLastTick;     // wall time of the previous tick (gap = stale window)

  int _acPhase;       // ACPhase_* below
  int _acPhaseTicks;  // ticks elapsed in the current phase (timer fires every ACTickMs)
  // Underrun baseline captured at the start of an observation window, to detect NEW underruns.
  unsigned long long _acUnderrunBase;
  unsigned long long _acDupBase;    // duplicate-present count at window start
  unsigned long long _acTotalBase;  // total-present count at window start

  CGSize _lastDrawableSize;
  /// Last scale read on main thread; safe for emulation thread WSI setup.
  CGFloat _cachedRenderSurfaceScale;
}

static NSString* const kGfxOverscanFullscreenKey = @"gfx_overscan_fullscreen";

+ (EmulationCoordinator*)shared
{
  static EmulationCoordinator* sharedInstance = nil;
  static dispatch_once_t onceToken;

  dispatch_once(&onceToken, ^{
    sharedInstance = [[self alloc] init];
  });

  return sharedInstance;
}

- (UIScreen*)activeRenderScreen
{
  if (![NSThread isMainThread])
  {
    return UIScreen.mainScreen;
  }
  UIWindow* window = _renderHost.window;
  if (window.windowScene.screen)
  {
    return window.windowScene.screen;
  }
  return UIScreen.mainScreen;
}

- (BOOL)isOverscanCompensationApplicable
{
#if TARGET_OS_TV
  return YES;
#else
  return self.isExternalDisplayConnected;
#endif
}

- (BOOL)overscanFullscreenEnabled
{
  return [NSUserDefaults.standardUserDefaults boolForKey:kGfxOverscanFullscreenKey];
}

- (void)setOverscanFullscreenEnabled:(BOOL)enabled
{
  [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kGfxOverscanFullscreenKey];
  [self applyOverscanCompensationPreference];
}

- (void)applyOverscanCompensationPreference
{
  if (![NSThread isMainThread])
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self applyOverscanCompensationPreference];
    });
    return;
  }
  if (![self isOverscanCompensationApplicable])
  {
    return;
  }
  UIScreen* screen = [self activeRenderScreen];
  screen.overscanCompensation = [self overscanFullscreenEnabled] ?
                                    UIScreenOverscanCompensationNone :
                                    UIScreenOverscanCompensationScale;
  [self updateMetalLayerFrame];
  if (g_presenter)
  {
    g_presenter->ResizeSurface();
  }
}

- (void)applyMetalLayerPreferences
{
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  // On unless turned off, as Graphics → General shows it: two drawables made the GPU thread wait
  // for a free one whenever a frame ran long.
  BOOL tripleBuffering = YES;
  if ([defaults objectForKey:@"gfx_triple_buffering"] != nil)
    tripleBuffering = [defaults boolForKey:@"gfx_triple_buffering"];
  BOOL edrEnabled = [defaults boolForKey:@"gfx_edr_enabled"];

  if (_metalLayer)
  {
    _metalLayer.framebufferOnly = YES;
    BOOL managed = [defaults objectForKey:@"gfx_managed_drawables"] == nil ||
                   [defaults boolForKey:@"gfx_managed_drawables"];
    [_metalLayer configureDrawables:tripleBuffering managed:managed];
    _metalLayer.contentsScale = [self currentRenderSurfaceScale];
    _metalLayer.pixelFormat = edrEnabled ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
  }
}

- (void)setPresentationScaleCap:(CGFloat)cap
{
  if (_presentationScaleCap == cap)
    return;
  _presentationScaleCap = cap;
  [self updateMetalLayerFrame];
}

- (CGSize)renderDrawableSize
{
  return _metalLayer.drawableSize;
}

- (CGFloat)currentRenderSurfaceScale
{
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  BOOL forceScaleOneOnNonProMotion = [defaults boolForKey:@"gfx_force_scale_one_non_promo"];
  if (![NSThread isMainThread])
  {
    if (_cachedRenderSurfaceScale > 0.0)
    {
      return _cachedRenderSurfaceScale;
    }
    UIScreen* screen = UIScreen.mainScreen;
    CGFloat surfaceScale = screen.scale;
    if (forceScaleOneOnNonProMotion && screen.maximumFramesPerSecond <= 60)
    {
      surfaceScale = 1.0;
    }
    return surfaceScale;
  }
  UIScreen* screen = [self activeRenderScreen];
  CGFloat surfaceScale = screen.scale;
  if (_presentationScaleCap > 0)
    surfaceScale = MIN(surfaceScale, _presentationScaleCap);
  if (forceScaleOneOnNonProMotion && screen.maximumFramesPerSecond <= 60)
    surfaceScale = 1.0;
  _cachedRenderSurfaceScale = surfaceScale;
  return surfaceScale;
}

- (id)init
{
  if (self = [super init])
  {
    _renderHost = [RenderHostView new];
    _renderHost.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _renderHost.backgroundColor = [UIColor blackColor];

    _device = MTLCreateSystemDefaultDevice();
    _metalLayer = [SafeMainThreadMetalLayer layer];
    _metalLayer.device = _device;
    [self applyMetalLayerPreferences];
    ((RenderHostView*)_renderHost).onLayout = ^{
      [self updateMetalLayerFrame];
    };

    self.isExternalDisplayConnected = false;
    _lastDrawableSize = CGSizeZero;
    _cachedRenderSurfaceScale = 0;
  }

  return self;
}

- (void)setIsExternalDisplayConnected:(bool)connected
{
  self->_isExternalDisplayConnected = connected;

  if (!_isExternalDisplayConnected)
  {
    [self requestDisplayOnSuperview:_mainDisplayView];
  }

  [[NSNotificationCenter defaultCenter] postNotificationName:DOLExternalDisplayDidChangeNotification
                                                      object:nil];

  if (connected)
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self applyOverscanCompensationPreference];
    });
  }
}

- (void)registerMainDisplayView:(UIView*)mainView
{
  _mainDisplayView = mainView;

  if (!self.isExternalDisplayConnected)
  {
    [self requestDisplayOnSuperview:mainView];
  }
}

- (UIView*)mainDisplayView
{
  return _mainDisplayView;
}

- (void)registerExternalDisplayView:(UIView*)externalView
{
  [self requestDisplayOnSuperview:externalView];
}

- (void)requestDisplayOnSuperview:(UIView*)superview
{
  [_renderHost removeFromSuperview];
  [superview addSubview:_renderHost];
  _renderHost.frame = superview.bounds;
  [self applyMetalLayerPreferences];

  if (_metalLayer.superlayer != _renderHost.layer)
  {
    [_metalLayer removeFromSuperlayer];
    _metalLayer.frame = _renderHost.layer.bounds;
    [_renderHost.layer addSublayer:_metalLayer];
  }
  else
  {
    _metalLayer.frame = _renderHost.layer.bounds;
  }

  [self updateMetalLayerFrame];
  [self applyOverscanCompensationPreference];

  if (g_presenter)
  {
    g_presenter->ResizeSurface();
  }
}

- (void)updateMetalLayerFrame
{
  if (![NSThread isMainThread])
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self updateMetalLayerFrame];
    });
    return;
  }
  const CGSize size = _renderHost.bounds.size;
  if (size.width <= 0.0 || size.height <= 0.0)
  {
    return;
  }
  _metalLayer.frame = _renderHost.layer.bounds;
  const CGFloat scale = [self currentRenderSurfaceScale];
  _metalLayer.contentsScale = scale;
  const CGSize newDrawable = CGSizeMake(floor(size.width * scale), floor(size.height * scale));
  const bool changed = !CGSizeEqualToSize(_lastDrawableSize, newDrawable);
  _metalLayer.drawableSize = newDrawable;
  // Apply HDR/EDR preference dynamically
  BOOL edrEnabled = [NSUserDefaults.standardUserDefaults boolForKey:@"gfx_edr_enabled"];
  _metalLayer.pixelFormat = edrEnabled ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
  if (changed && g_presenter)
  {
    _lastDrawableSize = newDrawable;
    g_presenter->ResizeSurface();
  }
}

- (void)presentMissingPinballData:(NSNotification*)notification
{
  NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
  [center removeObserver:self name:UISceneDidActivateNotification object:nil];
  UIWindowScene* scene = [MainSceneCoordinator shared].mainScene;
  if (!scene || scene.activationState != UISceneActivationStateForegroundActive)
  {
    // A scene can disconnect during cancellation. Wait for the main scene to return.
    [center addObserver:self
               selector:@selector(presentMissingPinballData:)
                   name:UISceneDidActivateNotification
                 object:nil];
    return;
  }
  if (_pinballAlertWindow && _pinballAlertWindow.windowScene == scene &&
      !_pinballAlertWindow.hidden)
    return;
  _pinballAlertWindow.hidden = YES;
  UIWindow* window = [[UIWindow alloc] initWithWindowScene:scene];
  _pinballAlertWindow = window;
  __weak EmulationCoordinator* weakSelf = self;
  __weak UIWindow* weakWindow = window;
  window.frame = scene.coordinateSpace.bounds;
  window.rootViewController = [[UIViewController alloc] init];
  window.windowLevel = UIWindowLevelAlert;
  UIAlertController* alert = [UIAlertController
      alertControllerWithTitle:DOLCoreLocalizedString(@"Space Cadet needs game data")
                       message:DOLCoreLocalizedString(
                                   @"Copy the Data folder from your game into "
                                   @"Software/Homebrew/space-cadet-pinball/. It must include "
                                   @"PINBALL.DAT or CADET.DAT. Then launch again.")
                preferredStyle:UIAlertControllerStyleAlert];
  [alert
      addAction:[UIAlertAction actionWithTitle:DOLCoreLocalizedString(@"OK")
                                         style:UIAlertActionStyleDefault
                                       handler:^(UIAlertAction* action) {
                                         EmulationCoordinator* owner = weakSelf;
                                         UIWindow* presentedWindow = weakWindow;
                                         presentedWindow.hidden = YES;
                                         presentedWindow.rootViewController = nil;
                                         if (owner && owner->_pinballAlertWindow == presentedWindow)
                                           owner->_pinballAlertWindow = nil;
                                       }]];
  [window makeKeyAndVisible];
  [window.rootViewController presentViewController:alert animated:YES completion:nil];
}

// BootCore installs these layers after preflight. Read only the IPL keys here so a
// lookup cannot install a game layer or trigger controller profile alerts.
static bool MissingDiscIPL(const DiscIO::Volume& volume)
{
  const auto installed = [](DiscIO::Region region) {
    return File::Exists(BootParameters::IPL{region}.path);
  };
  auto region = volume.GetRegion();
  if (region != DiscIO::Region::Unknown && installed(region))
    return false;

  const auto id = volume.GetGameID();
  const auto revision = volume.GetRevision().value_or(0);
  const auto local = SConfig::LoadLocalGameIni(id, revision);
  const auto bundled = SConfig::LoadDefaultGameIni(id, revision);
  const auto effective = [&](const auto& setting, const char* key) {
    const auto active = Config::GetActiveLayerForConfig(setting);
    const auto current = Config::Get(setting);
    if (active == Config::LayerType::CurrentRun || active == Config::LayerType::Netplay ||
        active == Config::LayerType::Movie)
      return current;

    for (const auto* ini : {&local, &bundled})
    {
      auto value = current;
      bool found = false;
      for (const auto& section : ini->GetSections())
      {
        const auto& name = section.GetName();
        // MapINIToRealLocation uses the first two components of qualified names.
        // Its legacy aliases are exact, while Location compares section/key ignoring case.
        constexpr std::string_view prefix = "Dolphin.";
        const bool qualified = name.starts_with(prefix) &&
                               strncasecmp(name.c_str() + prefix.size(), "Core", 4) == 0 &&
                               (name.size() == prefix.size() + 4 || name[prefix.size() + 4] == '.');
        if (name != "Core" && !qualified)
          continue;
        for (const auto& entry : section.GetValues())
        {
          const auto& candidate = entry.first;
          const bool legacy =
              name == "Core" && candidate == "HLE_BS2" && std::string_view(key) == "SkipIPL";
          if (legacy || strcasecmp(candidate.c_str(), key) == 0)
          {
            // A malformed key shadows lower layers with the compiled default.
            section.Get(candidate, &value, setting.GetDefaultValue());
            found = true;
          }
        }
      }
      if (found)
        return value;
    }
    return current;
  };

  if (effective(Config::MAIN_SKIP_IPL, "SkipIPL"))
    return false;
  if (region == DiscIO::Region::Unknown)
    region = effective(Config::MAIN_FALLBACK_REGION, "FallbackRegion");
  return !installed(region);
}

- (void)runEmulationWithBootParameter:(EmulationBootParameter*)bootParameter
{
  if ([DOLHomebrewSDCard missingPinballDataAtPath:bootParameter.path])
  {
    dispatch_async(dispatch_get_main_queue(), ^{
      // Cancel the pending launch just like a cancelled IPL prompt. The emulation
      // screen may already be up and waiting for the first frame.
      [[NSNotificationCenter defaultCenter] postNotificationName:DOLEmulationDidEndNotification
                                                          object:nil];
      [self presentMissingPinballData:nil];
    });
    return;
  }

  NSMutableDictionary* willStartInfo = [@{@"bootID" : NSUUID.UUID.UUIDString} mutableCopy];
  if (bootParameter.path)
    willStartInfo[@"path"] = bootParameter.path;
  [[NSNotificationCenter defaultCenter] postNotificationName:DOLEmulationWillStartNotification
                                                      object:self
                                                    userInfo:willStartInfo];

  const uint64_t syncGeneration = [ICubeCloudSyncBootGate currentGeneration];
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    [self emulationLoopWithBootParameter:bootParameter
                             skipIPLOnce:NO
                                prepared:nullptr
                          syncGeneration:syncGeneration
                                bootInfo:willStartInfo];
  });
}

// iCube: alert shown when a launch would boot through the GameCube menu/IPL but no IPL/BIOS dump is
// installed. "Boot Game Directly" skips the IPL once (so the game boots
// without the menu); "Learn More" opens the GameCube BIOS help page; "Cancel" abandons the launch.
// Presented via the MainSceneCoordinator scene so it works on both iOS and tvOS (same pattern as
// MsgAlertManager).
- (void)presentMissingGCIPLAlertForGeneration:(uint64_t)generation
                                  canBootDisc:(BOOL)canBootDisc
                                   completion:(void (^)(BOOL))completion
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (![ICubeCloudSyncBootGate isCurrentEmulation:generation])
      return;
    UIWindowScene* mainScene = [MainSceneCoordinator shared].mainScene;
    if (!mainScene || mainScene.activationState == UISceneActivationStateUnattached)
    {
      completion(NO);
      return;
    }

    UIWindow* window = [[UIWindow alloc] initWithWindowScene:mainScene];
    window.frame = UIScreen.mainScreen.bounds;
    window.rootViewController = [[UIViewController alloc] init];
    UIWindow* topWindow = mainScene.windows.lastObject;
    window.windowLevel = topWindow.windowLevel + 1;

    NSString* message =
        canBootDisc ?
            DOLCoreLocalizedString(@"This game is set to boot to the GameCube menu, but the "
                                   @"required GameCube BIOS (IPL) for this region is missing. You "
                                   @"can boot the game directly without the menu, or install a "
                                   @"GameCube BIOS dump. Learn More explains how.") :
            DOLCoreLocalizedString(@"The GameCube menu requires a GameCube BIOS (IPL) for the "
                                   @"requested region. Learn More explains how to install it.");
    UIAlertController* alert = [UIAlertController
        alertControllerWithTitle:DOLCoreLocalizedString(@"GameCube BIOS not found")
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];

    // The prompt owns a pending boot. Losing its scene cancels that boot. A new
    // WillStart owns its own drain, so only dismiss the old window on replacement.
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    __block __weak id disconnect;
    __block __weak id replacement;
    __block BOOL finished = NO;
    BOOL (^finish)(void) = ^BOOL {
      if (finished)
        return NO;
      finished = YES;
      [center removeObserver:disconnect];
      [center removeObserver:replacement];
      window.hidden = YES;
      window.rootViewController = nil;
      return YES;
    };
    disconnect = [center addObserverForName:UISceneDidDisconnectNotification
                                     object:mainScene
                                      queue:NSOperationQueue.mainQueue
                                 usingBlock:^(NSNotification* note) {
                                   if (finish())
                                     completion(NO);
                                 }];
    replacement = [center addObserverForName:DOLEmulationWillStartNotification
                                      object:nil
                                       queue:NSOperationQueue.mainQueue
                                  usingBlock:^(NSNotification* note) {
                                    finish();
                                  }];

    if (canBootDisc)
    {
      [alert addAction:[UIAlertAction actionWithTitle:DOLCoreLocalizedString(@"Boot Game Directly")
                                                style:UIAlertActionStyleDefault
                                              handler:^(UIAlertAction* action) {
                                                if (!finish())
                                                  return;
                                                completion(YES);
                                              }]];
    }

    [alert addAction:[UIAlertAction
                         actionWithTitle:DOLCoreLocalizedString(@"Learn More")
                                   style:UIAlertActionStyleDefault
                                 handler:^(UIAlertAction* action) {
                                   if (!finish())
                                     return;
                                   completion(NO);
                                   NSURL* url = [NSURL
                                       URLWithString:@"https://icube-emu.com/help/gamecube-bios"];
                                   [UIApplication.sharedApplication openURL:url
                                                                    options:@{}
                                                          completionHandler:nil];
                                 }]];

    [alert addAction:[UIAlertAction actionWithTitle:DOLCoreLocalizedString(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction* action) {
                                              if (!finish())
                                                return;
                                              completion(NO);
                                            }]];

    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
  });
}

- (void)startAdaptiveClockIfEnabled
{
  std::lock_guard startLock(_clockSession.mutex);
  if (_adaptiveClockTimer)
    return;
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;

  // One-time cleanup of damage from older loops. Runs regardless of whether adaptive clock is
  // currently enabled — an older loop may already have poisoned saved config, and merely disabling
  // adaptive clock must not leave that poison in place.
  //
  // schema_v < 2: the original open-loop ratchet.
  // schema_v < 3: the hill-climb loop (sought the HIGHEST clock holding speed>=92 — setpoint
  //   inversion).
  // schema_v < 4: the v2 descending-MINIMIZE loop persisted the LOWEST-stable clock. v3's stored
  //   value is f* = the HIGHEST clock at full speed — a DIFFERENT meaning. A v2 "lowest-stable"
  //   value is below f* and, if reused as a seed, would settle the controller below f*
  //   (slow-motion). Purge per-game clocks and relearn so no stale lowest-stable value is ever
  //   reused as f*.
  // schema_v < 5: clocks learned before the starvation guard existed could be floor-pinned by a
  //   CPU-bound title (Melee, 4 players: 0.4 persisted on an iPhone 16 Pro Max, so every boot of
  //   the title — including its auto-resume — started in slow-motion). Purge and relearn.
  // schema_v < 6: that guard compared duplicate-present ratios, which stay 0 with Skip Duplicate
  //   XFBs on (the default), so it never tripped and CPU-bound titles kept persisting floor clocks
  //   (F-Zero GX at ~0.3). Purge once more for the frame-rate guard.
  // schema_v < 7: the frame-rate guard parked the CPU lever at native over a 3-5 % frame gap, the
  //   small cost of running at full speed, and learned 1.0 for titles that only play well
  //   underclocked (GoldenEye 007 on an iPad Pro A12Z: auto pinned 1.0 in slow motion, a hand-set
  //   0.68 ran at full speed). Purge those learned clocks for the wider thresholds.
  const NSInteger schema = [defaults integerForKey:@"adaptive_clock_schema_v"];
  if (schema < 7)
  {
    for (NSString* key in [[defaults dictionaryRepresentation] allKeys])
    {
      if ([key hasPrefix:@"adaptive_clock_cpu_"] || [key hasPrefix:@"adaptive_clock_vi_"])
        [defaults removeObjectForKey:key];
    }
    [defaults setInteger:7 forKey:@"adaptive_clock_schema_v"];
  }
  // Before schema 6, older loops wrote the clock to the Base layer (Dolphin.ini). Since then the
  // controller writes only CurrentRun, so a Base underclock is the user's own setting and is kept.
  if (schema < 6)
  {
    // Reset artifact underclocks (< 1.0) to default; a deliberate overclock (> 1.0) is untouched.
    bool repaired = false;
    if (Config::Get(Config::MAIN_OVERCLOCK) < 1.0f)
    {
      Config::SetBase(Config::MAIN_OVERCLOCK, 1.0f);
      Config::SetBase(Config::MAIN_OVERCLOCK_ENABLE, false);
      repaired = true;
    }
    if (Config::Get(Config::MAIN_VI_OVERCLOCK) < 1.0f)
    {
      Config::SetBase(Config::MAIN_VI_OVERCLOCK, 1.0f);
      Config::SetBase(Config::MAIN_VI_OVERCLOCK_ENABLE, false);
      repaired = true;
    }
    if (repaired)
      Config::Save();
  }

  // Learned clocks are kept across core revisions. Every app update changes the revision, so
  // relearning on each one put every game back at 1.0: a full search per title after each
  // TestFlight build, and on a slow device (A10X) a game that only reaches full speed underclocked
  // ran slow until it relearned. A seeded boot already probes one step up (ACPhase_Verify), so a
  // faster core still raises a seed, one step per boot. The key below is no longer read.
  [defaults removeObjectForKey:@"adaptive_clock_engine_rev"];

  // The adaptive loop itself only runs when the user has enabled it (existing toggle — no new one).
  if (![defaults boolForKey:@"adaptive_clock_enable"])
    return;

  // Optional NSUserDefaults override tunables (no Config/bridge entries; read here only). Any of
  // these absent -> the compiled defaults above are used.
  const bool frameFeedback = [defaults boolForKey:@"adaptive_clock_frame_feedback"];
  const auto ticket = _clockSession.Start(frameFeedback);
  const float speedThreshold = [defaults objectForKey:@"adaptive_clock_speed_threshold"] ?
                                   [defaults floatForKey:@"adaptive_clock_speed_threshold"] :
                                   ACSpeedThreshold;
  const float sweepStep = [defaults objectForKey:@"adaptive_clock_sweep_step"] ?
                              [defaults floatForKey:@"adaptive_clock_sweep_step"] :
                              ACSweepStep;

  // Start BOTH levers at native (1.0), NOT the current Config value. Two reasons: (1) a fresh sweep
  // finds f* by descending from the top, so it must begin at 1.0; (2) when Auto engages it must
  // take OWNERSHIP of CPU *and* VI, not inherit wherever the manual sliders were left — otherwise a
  // stale manual VI overclock bleeds through (Auto looked like it only moved the CPU). VI used to
  // init from Config::Get here while CPU started at 1.0; that asymmetry was the bug. The per-game
  // seed below overrides these if we've already converged for this title.
  _acCPU = 1.0f;
  _acVI = 1.0f;
  _acStableCPU = 1.0f;
  _acThermal = {};
  _acLastApplied = -1.f;
  _acLastAppliedVI = -1.f;
  _acLastPersisted = -1.f;
  _acCpuYielded = NO;
  _acViYielded = NO;
  _acVerifyProbedUp = NO;
  _acUpProbeLever = AC_LEVER_NONE;
  _acUpCooldown = 0;
  _acViRecoveryStalled = NO;
  _acFineConfirmed = NO;
  _acCpuLeverParked = NO;
  _acRef = AdaptiveClockFrameGuard::Reference{};
  _acStarveConfirming = NO;
  _acStarveTripRate = 0.0;
  _acStarveTripCPU = 1.0f;
  _acStarveTripVI = 1.0f;
  _acStarveResumePhase = ACPhase_Search;
  _acPointVetted = NO;
  _acWindowStart = CACurrentMediaTime();
  _acLastTick = _acWindowStart;
  _acPhase = ACPhase_Search;  // default: full descending sweep from 1.0
  _acPhaseTicks = 0;
  _acUnderrunBase = PerformanceMetrics::GetAudioUnderrunCount();
  _acDupBase = PerformanceMetrics::GetDuplicatePresentCount();
  _acTotalBase = PerformanceMetrics::GetTotalPresentCount();
  PerformanceMetrics::SetBound(PerformanceMetrics::Bound::Unknown);

  // Per-game seed: if we converged + verified f* for this title before, start there and run a
  // SHORT verify + bounded ±1-step re-find (thermal drift), instead of a full sweep.
  const std::string gid = SConfig::GetInstance().GetGameID();
  const auto seeds =
      AdaptiveClock::KeysForGame([NSString stringWithUTF8String:gid.c_str()], frameFeedback);
  if (seeds.cpu)
  {
    if ([defaults objectForKey:seeds.cpu])
    {
      _acCPU = MIN(1.0f, MAX(ACCpuFloor, [defaults floatForKey:seeds.cpu]));
      _acStableCPU = _acCPU;
      _acLastPersisted = _acCPU;
      _acPhase = ACPhase_Verify;
    }
    if ([defaults objectForKey:seeds.vi])
      _acVI = MAX(ACViFloor, [defaults floatForKey:seeds.vi]);
  }

  // Apply the starting clocks on the CurrentRun layer only (never Base/Dolphin.ini).
  Config::SetCurrent(Config::MAIN_OVERCLOCK_ENABLE, _acCPU < 1.0f);
  Config::SetCurrent(Config::MAIN_OVERCLOCK, _acCPU);
  _acLastApplied = _acCPU;
  // Restore the seeded VI overclock too (otherwise the per-game VI seed is read but never applied).
  Config::SetCurrent(Config::MAIN_VI_OVERCLOCK_ENABLE, _acVI < 1.0f);
  Config::SetCurrent(Config::MAIN_VI_OVERCLOCK, _acVI);
  _acLastAppliedVI = _acVI;

  _adaptiveClockTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                               dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
  dispatch_source_set_timer(_adaptiveClockTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                            (uint64_t)NSEC_PER_MSEC * ACTickMs, NSEC_PER_MSEC * 50);
  dispatch_source_set_event_handler(_adaptiveClockTimer, ^{
    auto& sys = Core::System::GetInstance();
    if (Core::GetState(sys) != Core::State::Running)
      return;
    const NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
    // Capture by value (self, thermal, tunables): the host job can run after this handler returns.
    Core::QueueHostJob(
        [self, thermal, speedThreshold, sweepStep, frameFeedback, seeds, ticket](Core::System& s) {
          std::lock_guard tickLock(self->_clockSession.mutex);
          if (!self->_clockSession.IsCurrent(ticket) || Core::GetState(s) != Core::State::Running)
            return;

          // --- Per-knob manual-override detection (step #2). ---
          // Manual control wins, but PER KNOB: a user CPU-clock slider yields only the CPU lever; a
          // user VI-clock slider yields only the VI lever. The other lever keeps auto-regulating,
          // and both re-arm when the adaptive clock is toggled off/on (full re-init in
          // start...IfEnabled).
          const float curOC = (float)Config::Get(Config::MAIN_OVERCLOCK);
          if (!self->_acCpuYielded && self->_acLastApplied >= 0.f &&
              fabsf(curOC - self->_acLastApplied) > 0.005f)
          {
            self->_acCpuYielded = YES;
          }
          const float curVI = (float)Config::Get(Config::MAIN_VI_OVERCLOCK);
          if (!self->_acViYielded && self->_acLastAppliedVI >= 0.f &&
              fabsf(curVI - self->_acLastAppliedVI) > 0.005f)
          {
            // EXCLUDE the RA-hardcore VI stomp (VideoInterface.cpp:321 forces VI->1.0 on CurrentRun
            // when hardcore mode is active): a move TO ~1.0 is either that stomp or a user no-op
            // (1.0 is the default), so resync our tracking instead of yielding the lever. A genuine
            // user VI move to any value other than 1.0 still yields VI.
            if (fabsf(curVI - 1.0f) <= 0.005f)
            {
              self->_acLastAppliedVI = curVI;
            }
            else
            {
              self->_acViYielded = YES;
            }
          }
          // Both levers under manual control: nothing left to auto-adjust (matches the old global
          // yield).
          if (self->_acCpuYielded && self->_acViYielded)
            return;

          // --- Sample the sensors. ---
          const double vps =
              Core::System::GetInstance().GetPerfMetrics().GetVPS();  // emulated field rate
          const double speed = Core::System::GetInstance()
                                   .GetPerfMetrics()
                                   .GetSpeed();  // achieved emulation speed vs realtime
          const double maxSpeed = Core::System::GetInstance()
                                      .GetPerfMetrics()
                                      .GetMaxSpeed();  // speed with throttle sleep removed
          const unsigned long long underruns = PerformanceMetrics::GetAudioUnderrunCount();
          const unsigned long long dups = PerformanceMetrics::GetDuplicatePresentCount();
          const unsigned long long total = PerformanceMetrics::GetTotalPresentCount();

          // Target = the title's native field rate (NOT a fixed 60: a 30/50Hz title is fine below
          // 60).

          // Thermal caps the APPLIED clock; we only PERSIST a baseline while cool.
          const bool cool = (thermal <= NSProcessInfoThermalStateFair);
          float ceiling = 1.0f;
          if (thermal == NSProcessInfoThermalStateCritical)
            ceiling = 0.65f;
          else if (thermal == NSProcessInfoThermalStateSerious)
            ceiling = 0.80f;

          // Health of the window since it began. Tolerate occasional edge-of-cliff underruns
          // (budget scales with elapsed ticks); only a sustained rate counts as genuinely too-slow.
          const unsigned long long windowUnderruns =
              (underruns > self->_acUnderrunBase) ? (underruns - self->_acUnderrunBase) : 0ULL;
          const double underrunBudget =
              ACUnderrunPerTickBudget * (double)MAX(1, self->_acPhaseTicks);
          const bool newUnderrun = ((double)windowUnderruns > underrunBudget);

          // --- The f* GO/NO-GO criterion: SPEED ONLY (+ underrun honesty guard). ---
          // f* = the HIGHEST clock at which the host keeps up. The throttle caps emulated speed at
          // 100%, so speed >= threshold is true for EVERY clock <= f* and false above it;
          // descending top-down, the FIRST clock that meets it is f* by construction. No second
          // term is needed to FIND the cliff — and any extra gate that can be false AT f* can only
          // push the settle point one step LOW. That is why the VPS≈FPS and dup-ratio guards were
          // REMOVED: a 30fps-by-design title (common on GC/Wii) presents ~50% duplicate fields at
          // FULL speed, so those guards vetoed legit 30fps games and walked the sweep to the floor
          // (slow-motion) — the exact inversion this controller exists to kill. Audio underrun
          // stays as the one honesty guard (a starved buffer is genuinely too-slow regardless of
          // the speed% average). The small hysteresis keeps a marginal windowed-speed dip right at
          // the cliff from descending one step past f*.
          const bool meetsFStar = (speed >= speedThreshold - ACSpeedHysteresis) && !newUnderrun;

          // Resolution no longer adapts to performance. This CPU/VI clock loop owns bottleneck
          // classification, independent of legacy adaptive-resolution preferences.
          PerformanceMetrics::SetBound(
              PerformanceMetrics::ClassifyBound(speed, maxSpeed, speedThreshold));
          const PerformanceMetrics::Bound bound = PerformanceMetrics::GetBound();

          const CFTimeInterval now = CACurrentMediaTime();
          const auto resetWindow = ^{
            self->_acUnderrunBase = underruns;
            self->_acDupBase = dups;
            self->_acTotalBase = total;
            self->_acPhaseTicks = 0;
            self->_acWindowStart = now;
          };
          const auto applyCPU = ^(float v) {
            // CPU lever yielded to manual control: don't fight the user's slider (step #2).
            if (self->_acCpuYielded)
              return;
            self->_acCPU = self->_acThermal.Limit(MAX(ACCpuFloor, v));
            const float applied = MIN(self->_acCPU, ceiling);
            if (fabsf(applied - self->_acLastApplied) > AdaptiveClockFrameGuard::kClockEpsilon)
              self->_acPointVetted = NO;
            Config::SetCurrent(Config::MAIN_OVERCLOCK_ENABLE, applied < 1.0f);
            Config::SetCurrent(Config::MAIN_OVERCLOCK, applied);
            self->_acLastApplied = applied;
          };
          namespace FG = AdaptiveClockFrameGuard;
          const auto applyVI = ^(float v) {
            // VI lever yielded to manual control: leave it to the user (step #2).
            if (self->_acViYielded)
              return;
            self->_acVI = MAX(ACViFloor, MIN(1.0f, v));
            if (fabsf(self->_acVI - self->_acLastAppliedVI) >
                AdaptiveClockFrameGuard::kClockEpsilon)
              self->_acPointVetted = NO;
            Config::SetCurrent(Config::MAIN_VI_OVERCLOCK_ENABLE, self->_acVI < 1.0f);
            Config::SetCurrent(Config::MAIN_VI_OVERCLOCK, self->_acVI);
            self->_acLastAppliedVI = self->_acVI;
          };
          if (frameFeedback && self->_acThermal.Changing(ceiling, self->_acCpuYielded))
          {
            // Discard a speculative raise and start Search at the clock that can actually
            // be applied. Reset once per transition so a prolonged cap never freezes a probe.
            if (self->_acUpProbeLever == AC_LEVER_VI)
              applyVI(self->_acPreProbeVI);
            float restart = self->_acStarveConfirming ? self->_acStarveTripCPU : self->_acCPU;
            if (self->_acUpProbeLever == AC_LEVER_CPU)
              restart = self->_acPreProbeCPU;
            else if ((self->_acPhase == ACPhase_Verify && self->_acVerifyProbedUp) ||
                     (self->_acPhase == ACPhase_FineTune && self->_acFineConfirmed))
              restart = self->_acStableCPU;
            applyCPU(self->_acThermal.Restart(ceiling, restart));
            self->_acPhase = ACPhase_Search;
            self->_acUpProbeLever = AC_LEVER_NONE;
            self->_acFineConfirmed = NO;
            self->_acVerifyProbedUp = NO;
            self->_acStarveConfirming = NO;
            self->_acPointVetted = NO;
            self->_acRef = FG::Reference{};
            resetWindow();
            return;
          }
          if (vps <= 0.0)
            return;  // Metrics have not warmed up yet.
          const auto persistConverged = ^{
            if (!cool || !seeds.cpu)
              return;
            // Only a point the frame guard passed this run is learned (1.0/1.0 needs no vetting):
            // an unchecked underclock saved here is where every later boot of the title would
            // start.
            const bool atNative = self->_acCPU >= 1.0f - AdaptiveClockFrameGuard::kClockEpsilon &&
                                  self->_acVI >= 1.0f - AdaptiveClockFrameGuard::kClockEpsilon;
            if (!atNative && !self->_acPointVetted)
              return;
            if (self->_acCPU != self->_acLastPersisted)
            {
              ACRecordLearned(
                  fmt::format("learned cpu {:.3f} vi {:.3f}", self->_acCPU, self->_acVI));
              [NSUserDefaults.standardUserDefaults setFloat:self->_acCPU forKey:seeds.cpu];
              self->_acLastPersisted = self->_acCPU;
            }
            [NSUserDefaults.standardUserDefaults setFloat:self->_acVI forKey:seeds.vi];
          };

          // A window that spans a pause or a stalled host thread does not measure the current
          // point.
          if (now - self->_acLastTick > ACWindowGapSeconds)
          {
            self->_acLastTick = now;
            resetWindow();
            return;
          }
          self->_acLastTick = now;

          self->_acPhaseTicks++;
          const auto fineRollback =
              self->_acPhase == ACPhase_FineTune && !meetsFStar ?
                  FG::FineTuneRollback(self->_acFineConfirmed, self->_acStableCPU, self->_acCPU,
                                       speed - self->_acProbeBaseSpeed, ACProbeMinGain) :
                  FG::FineRollback::None;

          // Starvation guard (AdaptiveClockFrameGuard.h): evaluated once per completed window (same
          // tick thresholds the phases use). A window below the reference point that delivers
          // clearly fewer new game frames per second is re-measured at the reference; if the
          // reference delivers more, it is restored and the CPU lever parked. Windows at the
          // reference point refresh it, so the comparison tracks the current scene. With no
          // reference yet (a seeded boot starts below native) the top point is measured before any
          // lower point is trusted.
          {
            int needTicks = ACHoldTicks;
            switch (self->_acPhase)
            {
            case ACPhase_Verify:
              needTicks = ACVerifyTicks;
              break;
            case ACPhase_Search:
              needTicks = ACSearchStepTicks;
              break;
            case ACPhase_FineTune:
              needTicks = ACFineTicks;
              break;
            case ACPhase_Settle:
              needTicks = ACSettleTicks;
              break;
            default:
              break;
            }
            // While confirming a trip, the phases wait: the window runs at the reference point.
            if (self->_acStarveConfirming && self->_acPhaseTicks < needTicks)
              return;
            if (self->_acPhaseTicks >= needTicks)
            {
              const unsigned long long wTotal =
                  (total > self->_acTotalBase) ? (total - self->_acTotalBase) : 0ULL;
              const unsigned long long wDups =
                  (dups > self->_acDupBase) ? (dups - self->_acDupBase) : 0ULL;
              const FG::FrameWindow window{wTotal > wDups ? wTotal - wDups : 0ULL,
                                           now - self->_acWindowStart};
              // A lever under manual control is the user's, not a point the guard judges.
              const FG::OperatingPoint top{self->_acCpuYielded ? curOC : ceiling,
                                           self->_acViYielded ? curVI : 1.0f};
              const FG::OperatingPoint bar = self->_acRef.valid ? self->_acRef.point : top;
              const FG::OperatingPoint point{self->_acCpuYielded ? bar.cpu :
                                                                   MIN(self->_acCPU, ceiling),
                                             self->_acViYielded ? bar.vi : self->_acVI};
              if (frameFeedback)
              {
                const bool measuringReference =
                    self->_acStarveConfirming || !FG::IsBelow(point, bar);
                switch (FG::SampleWindow(window, measuringReference))
                {
                case FG::WindowAction::Extend:
                  return;  // Keep the original start time and present counters.
                case FG::WindowAction::Restart:
                  resetWindow();
                  return;
                case FG::WindowAction::Evaluate:
                  break;
                }
              }
              const double rate = FG::Rate(window);
              if (self->_acStarveConfirming)
              {
                if (!FG::CanConfirm(window))
                {
                  // Loading or a black screen: measure the confirmation again.
                  resetWindow();
                  return;
                }
                self->_acStarveConfirming = NO;
                self->_acRef = FG::Reference{true, point, rate};
                if (FG::ConfirmsStarvation(self->_acStarveTripRate, window))
                {
                  ACRecordDecision(fmt::format("starvation at cpu {:.2f} vi {:.2f} confirmed "
                                               "({:.1f} vs {:.1f} fps), keeping "
                                               "cpu {:.2f} vi {:.2f}, CPU lever parked",
                                               self->_acStarveTripCPU, self->_acStarveTripVI,
                                               self->_acStarveTripRate, rate, point.cpu, point.vi));
                  self->_acPointVetted = YES;
                  self->_acStableCPU = self->_acCPU;
                  self->_acCpuLeverParked = YES;
                  self->_acUpProbeLever = AC_LEVER_NONE;
                  self->_acPhase = ACPhase_Hold;
                  persistConverged();
                  resetWindow();
                  return;
                }
                // The reference delivers no more new frames than the tripped point: the scene
                // changed, not the clock's effect. The reference is re-based on this scene; resume.
                ACRecordDecision(fmt::format("starvation not confirmed ({:.1f} vs {:.1f} fps), "
                                             "resuming cpu {:.2f} vi {:.2f}",
                                             self->_acStarveTripRate, rate, self->_acStarveTripCPU,
                                             self->_acStarveTripVI));
                applyCPU(self->_acStarveTripCPU);
                applyVI(self->_acStarveTripVI);
                self->_acPhase = self->_acStarveResumePhase;
                resetWindow();
                return;
              }
              const FG::Verdict verdict = FG::Judge(point, window, self->_acRef, top);
              switch (verdict)
              {
              case FG::Verdict::Suspect:
              case FG::Verdict::NeedsReference:
              {
                const FG::OperatingPoint target =
                    (verdict == FG::Verdict::Suspect) ? self->_acRef.point : top;
                ACRecordDecision(fmt::format(
                    "{} at cpu {:.2f} vi {:.2f} ({:.1f} fps), measuring cpu {:.2f} vi {:.2f}",
                    verdict == FG::Verdict::Suspect ? "starvation suspected" : "no reference",
                    point.cpu, point.vi, rate, target.cpu, target.vi));
                self->_acStarveConfirming = YES;
                self->_acStarveTripRate = rate;
                self->_acStarveTripCPU = self->_acCPU;
                self->_acStarveTripVI = self->_acVI;
                self->_acStarveResumePhase = self->_acPhase;
                applyCPU(target.cpu);
                applyVI(target.vi);
                resetWindow();
                return;
              }
              case FG::Verdict::Reference:
                if (!self->_acRef.valid || FG::IsBelow(self->_acRef.point, point) ||
                    fabs(rate - self->_acRef.rate) > 0.10 * self->_acRef.rate)
                {
                  INFO_LOG_FMT(CORE,
                               "AdaptiveClock: reference cpu {:.2f} vi {:.2f} at {:.1f} fps "
                               "({} frames)",
                               point.cpu, point.vi, rate, window.uniqueFrames);
                }
                self->_acRef = FG::Reference{true, point, rate};
                self->_acPointVetted = YES;
                break;
              case FG::Verdict::Keep:
                self->_acPointVetted = YES;
                break;
              case FG::Verdict::Ignore:
                break;
              }

              const bool rollbackPending =
                  self->_acUpProbeLever != AC_LEVER_NONE ||
                  (self->_acPhase == ACPhase_Verify && self->_acVerifyProbedUp) ||
                  fineRollback != FG::FineRollback::None;
              if (frameFeedback && FG::HoldForGpu(bound == PerformanceMetrics::Bound::GpuBound,
                                                  meetsFStar, rollbackPending, cool))
              {
                // Leave the current point and phase intact. Re-evaluate the next fresh window.
                resetWindow();
                return;
              }
            }
          }

          switch (self->_acPhase)
          {
          case ACPhase_Verify:
          {
            // Seeded from a per-game f*. Confirm it still holds, then do a BOUNDED ±1-step re-find
            // to track thermal drift — NOT a full sweep.
            if (self->_acPhaseTicks < ACVerifyTicks)
              break;
            const float applied_now = MIN(self->_acCPU, ceiling);
            if (!meetsFStar)
            {
              if (!self->_acVerifyProbedUp)
              {
                // The seed no longer meets f* (the host got slower — thermal/scene). f* dropped:
                // descend one step and settle (still bounded, not a full re-sweep).
                if (applied_now - sweepStep >= ACCpuFloor)
                {
                  applyCPU(self->_acCPU - sweepStep);
                }
                self->_acStableCPU = self->_acCPU;
                self->_acPhase = ACPhase_Settle;
              }
              else
              {
                // We had probed UP and it failed — the seed itself was f*. Step back to the seed.
                applyCPU(self->_acCPU - sweepStep);
                self->_acStableCPU = self->_acCPU;
                self->_acPhase = ACPhase_Settle;
              }
              resetWindow();
              break;
            }
            // Seed still meets f*. Probe ONE step up to see if f* rose (cooler than when learned).
            if (!self->_acVerifyProbedUp &&
                applied_now + sweepStep <= self->_acThermal.ceiling + 0.001f)
            {
              self->_acVerifyProbedUp = YES;
              applyCPU(self->_acCPU + sweepStep);
              resetWindow();
              break;  // re-enter Verify at the higher clock; if it also meets f*, we keep it.
            }
            // Either we just confirmed a successful +1 probe (f* rose), or there's no room to probe
            // up. This clock is f*. Settle.
            self->_acStableCPU = self->_acCPU;
            self->_acPhase = ACPhase_Settle;
            resetWindow();
            break;
          }

          case ACPhase_Search:
          {
            // CLIFF-FIND. If 1.0 already keeps up, settle there (easy/GPU-bound case). Otherwise,
            // when we have a valid CPU-bound classification, PREDICTIVELY JUMP to the max_speed
            // cliff estimate (f* ≈ clock·max_speed) and hand off to FineTune — far faster and finer
            // than the coarse descent. Fall back to one-coarse-step descent when the estimate isn't
            // usable (GPU-bound / Unknown / no headroom signal). The coarse descent still STOPS at
            // the first match (that first match is the highest = f*); we never keep descending
            // while meeting (the MINIMIZE bug).
            if (self->_acPhaseTicks < ACSearchStepTicks)
              break;

            const float applied_now = MIN(self->_acCPU, ceiling);
            if (meetsFStar)
            {
              // First (=highest) clock that keeps up with honest delivery. This is f*. Settle here.
              self->_acStableCPU = self->_acCPU;
              self->_acPhase = ACPhase_Settle;
              resetWindow();
              break;
            }

            // Doesn't keep up here. Prefer a predictive jump (one window vs many coarse steps,
            // lands on the fine grid). Only when positively CpuBound: c·max_speed is meaningful
            // only then.
            if (bound == PerformanceMetrics::Bound::CpuBound && !self->_acCpuYielded &&
                maxSpeed > 0.05 && maxSpeed < 0.999)
            {
              const float fhat = applied_now * (float)maxSpeed;       // estimated cliff
              float target = floorf(fhat / ACFineStep) * ACFineStep;  // fine grid, biased down
              target = MAX(ACCpuFloor, self->_acThermal.Limit(target));
              if (target < applied_now - 0.001f)
              {
                // Record the pre-jump baseline so FineTune can tell CPU-bound (lowering raised
                // speed) from a GPU wall misclassified as CpuBound on single-core (lowering changed
                // nothing).
                self->_acProbeBaseCPU = applied_now;
                self->_acProbeBaseSpeed = speed;
                self->_acFineConfirmed = NO;
                applyCPU(target);
                self->_acStableCPU = self->_acCPU;  // best estimate so far (refined in FineTune)
                self->_acPhase = ACPhase_FineTune;
                resetWindow();
                break;
              }
            }

            // Coarse fallback: descend one step toward the feasible region (or floor +
            // best-effort).
            if (applied_now - sweepStep >= ACCpuFloor - 0.001f)
            {
              applyCPU(self->_acCPU - sweepStep);
              resetWindow();
            }
            else
            {
              applyCPU(ACCpuFloor);
              self->_acStableCPU = self->_acCPU;
              self->_acPhase = ACPhase_Settle;
              resetWindow();
            }
            break;
          }

          case ACPhase_FineTune:
          {
            // We jumped to the max_speed cliff estimate. Refine onto the cliff by RE-estimating
            // from the new clock (Newton-style): keep up here -> confirmed-good, re-predict and
            // jump UP if there's room, else settle. Climbing-up-stop-at-first-failure finds the
            // ceiling correctly (unlike descending, where every lower clock also "meets" — the
            // MINIMIZE trap). Converges in ~2-3 windows. Two guards: a GPU wall (lowering didn't
            // help -> not CPU-bound) and overshoot recovery by RE-PREDICTING from the overshot
            // clock (there max_speed≈speed, so c·m≈cliff).
            const float applied_ft = MIN(self->_acCPU, ceiling);  // capped, consistent with Search
            if (self->_acPhaseTicks < ACFineTicks)
              break;
            if (meetsFStar)
            {
              self->_acFineConfirmed = YES;
              self->_acStableCPU = self->_acCPU;  // confirmed good
              const float fhat = applied_ft * (float)maxSpeed;
              float target = floorf(fhat / ACFineStep) * ACFineStep;
              target = MAX(ACCpuFloor, self->_acThermal.Limit(target));
              if (target > self->_acCPU + 0.001f && !self->_acCpuYielded)
              {
                applyCPU(target);  // estimate says room above: jump up and re-verify
                resetWindow();
                break;
              }
              // Estimate puts the cliff at (or below) the current clock: we're on it. Settle.
              self->_acStableCPU = self->_acCPU;
              self->_acPhase = ACPhase_Hold;
              persistConverged();
              resetWindow();
              break;
            }
            // Not keeping up at this clock.
            if (fineRollback == FG::FineRollback::Stable)
            {
              // We had climbed up and just overshot the cliff: settle at the last confirmed-good.
              applyCPU(self->_acStableCPU);
              self->_acPhase = ACPhase_Hold;
              persistConverged();
              resetWindow();
              break;
            }
            // Never confirmed a keeps-up clock. GPU GUARD: if dropping from the baseline didn't
            // raise achieved speed, the CPU lever isn't the bottleneck (GPU/video wall misread as
            // CpuBound on single-core) — restore the baseline clock and PARK the lever so we don't
            // ratchet to slow-mo.
            if (fineRollback == FG::FineRollback::Baseline)
            {
              ACRecordDecision(
                  fmt::format("no speed gain below cpu {:.2f} ({:.2f} vs {:.2f}), CPU lever parked",
                              self->_acProbeBaseCPU, speed, self->_acProbeBaseSpeed));
              applyCPU(self->_acProbeBaseCPU);
              self->_acCpuLeverParked = YES;
              self->_acPhase = ACPhase_Hold;
              persistConverged();
              resetWindow();
              break;
            }
            // CPU-bound but the seed was still a touch high: RE-PREDICT downward from here (fast —
            // one window — vs slow fine-stepping). At an overshoot max_speed≈speed, so
            // c·max_speed≈cliff.
            float target = floorf(applied_ft * (float)maxSpeed / ACFineStep) * ACFineStep;
            target = MAX(ACCpuFloor, self->_acThermal.Limit(target));
            if (target < applied_ft - 0.001f)
            {
              applyCPU(target);
              resetWindow();
              break;
            }
            // Can't predict lower (estimate not below current): floor it and settle, best-effort.
            applyCPU(ACCpuFloor);
            self->_acStableCPU = self->_acCPU;
            self->_acPhase = ACPhase_Hold;
            persistConverged();
            resetWindow();
            break;
          }

          case ACPhase_Settle:
          {
            // Observe f* over a longer window before committing to HOLD.
            if (self->_acPhaseTicks < ACSettleTicks)
              break;
            if (meetsFStar)
            {
              self->_acStableCPU = self->_acCPU;
              self->_acPhase = ACPhase_Hold;
              persistConverged();
            }
            else if (self->_acCPU - sweepStep < ACCpuFloor + 0.001f &&
                     self->_acVI - ACVIStep >= ACViFloor &&
                     bound == PerformanceMetrics::Bound::CpuBound)
            {
              // CPU clock already at/near the floor AND positively CPU-bound (step #5): dropping
              // CPU more won't help (game logic is the limit). Shed VI overclock for its DISTINCT
              // refresh-rate effect (lowering the emulated field rate cuts CPU work per real
              // second), not to chase the throttle — that double-counts with the CPU lever. Require
              // CpuBound (not merely "not GpuBound"): on Unknown we must not act, or auto-VI fires
              // on unclassified data. Depends on #1's now-live classification.
              applyVI(self->_acVI - ACVIStep);
            }
            else if (self->_acCPU - sweepStep >= ACCpuFloor - 0.001f)
            {
              // f* fell (the scene got heavier than when we picked it). Direction is DOWN, not up:
              // descend one step and re-settle. (Nudging UP here would be MINIMIZE-era recovery and
              // would chase the can't-keep-up cliff — the exact inversion we removed.)
              applyCPU(self->_acCPU - sweepStep);
              self->_acStableCPU = self->_acCPU;
            }
            resetWindow();
            break;
          }

          case ACPhase_Hold:
          default:
          {
            // Converged at f*. Light monitoring in BOTH directions.
            //  - Lost f* (scene heavier / thermal): the cliff moved DOWN -> descend to re-find it.
            //  - Still at f* but max_speed shows real headroom: the cliff moved UP (scene lightened
            //  /
            //    cooled) -> climb back. This recovery direction is the fix for the one-way ratchet;
            //    without it a transient walked the clock down for good (see ACUpMargin).
            if (self->_acPhaseTicks < ACHoldTicks)
              break;
            if (!meetsFStar)
            {
              if (self->_acUpProbeLever != AC_LEVER_NONE)
              {
                // Our headroom up-probe overshot f* (host can't keep up at the raised clock).
                // Revert the probed lever and back off with a cooldown before retrying — a
                // transient could also cause this. Stay in HOLD: this was our own probe, not a real
                // scene change.
                if (self->_acUpProbeLever == AC_LEVER_VI)
                {
                  applyVI(self->_acPreProbeVI);
                  self->_acViRecoveryStalled = YES;  // stop retrying VI; let CPU climb instead.
                }
                else
                {
                  applyCPU(self->_acPreProbeCPU);
                }
                self->_acUpProbeLever = AC_LEVER_NONE;
                self->_acUpCooldown = ACUpFailCooldownEvals;
              }
              else if (self->_acCpuLeverParked)
              {
                // GPU/video wall (FineTune's guard parked the CPU lever): underclocking won't help,
                // so do NOT re-descend / re-Search — that would just ratchet to slow-mo. Hold at
                // the baseline clock and keep monitoring; the meetsFStar branch re-arms if the
                // scene lifts.
                persistConverged();
              }
              else if (self->_acCPU - sweepStep < ACCpuFloor + 0.001f &&
                       self->_acVI - ACVIStep >= ACViFloor &&
                       bound == PerformanceMetrics::Bound::CpuBound)
              {
                // CPU already floored AND positively CPU-bound: shed VI for its distinct
                // refresh-rate effect (step #5). Require CpuBound, not "!= GpuBound", so Unknown
                // never triggers it.
                applyVI(self->_acVI - ACVIStep);
                self->_acVerifyProbedUp = NO;
                self->_acPhase = ACPhase_Search;
              }
              else if (self->_acCPU - sweepStep >= ACCpuFloor - 0.001f)
              {
                // f* dropped: descend one step and re-find by sweeping down from here.
                applyCPU(self->_acCPU - sweepStep);
                self->_acViRecoveryStalled = NO;  // fresh conditions: re-arm VI recovery.
                self->_acVerifyProbedUp = NO;
                self->_acPhase = ACPhase_Search;
              }
            }
            else
            {
              // At full speed. First: if a prior up-probe is in flight, it HELD -> keep the climb.
              if (self->_acUpProbeLever != AC_LEVER_NONE)
              {
                self->_acStableCPU = self->_acCPU;
                self->_acUpProbeLever = AC_LEVER_NONE;
              }
              // Scene is keeping up again: re-arm the CPU lever if a GPU wall had parked it.
              self->_acCpuLeverParked = NO;
              if (self->_acUpCooldown > 0)
              {
                self->_acUpCooldown--;
                // NOTE: do NOT clear _acViRecoveryStalled here. Clearing it the instant the
                // cooldown expired (one eval before the probe branch below could ever observe it)
                // made the "VI overshot -> stop retrying VI, let CPU climb instead" hand-off dead
                // code — VI would jitter forever instead of yielding to CPU. The stall is re-armed
                // only on a genuine re-search (the descend path), which is the correct LIFO
                // behavior.
                persistConverged();
              }
              else if (cool && !newUnderrun)
              {
                // Headroom recovery toward f*, gated by the step-relative cliff estimate (see
                // ACUpMargin) so we never probe into the clock Search already rejected. Restore
                // LIFO: the VI lever is shed last (only at CPU floor) and its underclock is the
                // visible slow-motion, so raise it first; once VI is back at native (or stalled)
                // climb CPU. One lever per step.
                const double fhatCPU =
                    (double)self->_acCPU * maxSpeed;  // estimated CPU cliff (VI fixed)
                const double fhatVI =
                    (double)self->_acVI * maxSpeed;  // proportional headroom for VI work
                self->_acPreProbeCPU = self->_acCPU;
                self->_acPreProbeVI = self->_acVI;
                if (self->_acVI < 1.0f - 0.001f && !self->_acViYielded &&
                    !self->_acViRecoveryStalled &&
                    fhatVI >= (double)(self->_acVI + ACVIStep) * (1.0 + ACUpMargin))
                {
                  applyVI(self->_acVI + ACVIStep);
                  self->_acUpProbeLever = AC_LEVER_VI;
                  self->_acUpCooldown = 1;  // observe one eval before the next climb
                }
                else if (self->_acCPU < 1.0f - 0.001f && !self->_acCpuYielded &&
                         fhatCPU >= (double)(self->_acCPU + sweepStep) * (1.0 + ACUpMargin))
                {
                  applyCPU(self->_acCPU + sweepStep);
                  self->_acUpProbeLever = AC_LEVER_CPU;
                  self->_acUpCooldown = 1;
                }
                else
                {
                  persistConverged();  // at the cliff (no estimated room beyond a step) or yielded.
                }
              }
              else
              {
                // At/just below f* with no spare headroom (dead-band): the converged steady state.
                persistConverged();
              }
            }
            resetWindow();
            break;
          }
          }
        },
        false);
  });
  // Mark the adaptive clock active so CoreTiming::GetVISkip forces VI-skip Off while it runs
  // (step #4): the two catch-up mechanisms must not overlap or VI-skip's dropped IRQs corrupt the
  // clock's speed sensor.
  PerformanceMetrics::SetAdaptiveClockActive(true);
  dispatch_resume(_adaptiveClockTimer);
}

- (uint64_t)stopAdaptiveClockTimer
{
  std::lock_guard stopLock(_clockSession.mutex);
  if (_adaptiveClockTimer)
  {
    dispatch_source_cancel(_adaptiveClockTimer);
    _adaptiveClockTimer = nil;
  }
  PerformanceMetrics::SetAdaptiveClockActive(false);
  return _clockSession.Stop();
}

// Live adaptive-clock toggle. ON: persist the default, then start the controller now (the start
// method early-returns unless the default is true, so order matters). OFF: cancel + nil the timer
// (mirror the inputPump stop pattern; start() guards on a non-nil source, so a
// cancelled-but-not-nil source would block re-enable) and clear the CurrentRun overclock overrides
// the controller wrote so the manual/Base values underneath are revealed again.
- (void)setAdaptiveClockEnabled:(BOOL)on
{
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  [defaults setBool:on forKey:@"adaptive_clock_enable"];
  if (on)
  {
    [self startAdaptiveClockIfEnabled];
  }
  else
  {
    const auto stopped = [self stopAdaptiveClockTimer];
    // Clear the four CurrentRun keys the controller sets (CPU + VI clock + their enables). The
    // controller writes only the CurrentRun layer (never Base/Dolphin.ini), so deleting these keys
    // restores whatever the user set manually (Base) or the 1.0 default — no override left stuck.
    Core::QueueHostJob(
        [self, stopped](Core::System&) {
          std::lock_guard cleanupLock(self->_clockSession.mutex);
          if (!self->_clockSession.IsCurrent(stopped))
            return;
          if (Config::GetLayer(Config::LayerType::CurrentRun))
          {
            Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_OVERCLOCK);
            Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_OVERCLOCK_ENABLE);
            Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_VI_OVERCLOCK);
            Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_VI_OVERCLOCK_ENABLE);
          }
        },
        false);
  }
}

// Build a chat-ready plaintext state block and place it on the general pasteboard. Sections:
// GAME / HARDWARE / LIVE PERF / SETTINGS (SETTINGS reuses _ICubeBuildPerfSettingsString).
+ (void)copyStateToClipboard
{
  std::string b;
  b.reserve(2048);

  // --- GAME ---
  const std::string gid = SConfig::GetInstance().GetGameID();
  const std::string title = SConfig::GetInstance().GetTitleName();
  b += "=== GAME ===\n";
  b += "  title=" + (title.empty() ? std::string("(unknown)") : title) + "\n";
  b += "  game_id=" + (gid.empty() ? std::string("(no-gameid)") : gid) + "\n";

  // --- HARDWARE ---
  b += "=== HARDWARE ===\n";
  {
    char machine[256] = {0};
    size_t len = sizeof(machine);
    if (sysctlbyname("hw.machine", machine, &len, NULL, 0) != 0)
    {
      len = sizeof(machine);
      sysctlbyname("hw.model", machine, &len, NULL, 0);
    }
    b += "  device=" + std::string(machine[0] ? machine : "(unknown)") + "\n";
  }
  NSProcessInfo* pi = [NSProcessInfo processInfo];
  b += "  cpu_count=" + std::to_string((long)pi.processorCount) + "\n";
  {
    const double ramGB = (double)pi.physicalMemory / (1024.0 * 1024.0 * 1024.0);
    char buf[64];
    snprintf(buf, sizeof(buf), "%.2f GB", ramGB);
    b += "  physical_ram=" + std::string(buf) + "\n";
  }
  b += "  ios_version=" + std::string([[[UIDevice currentDevice] systemVersion] UTF8String]) + "\n";

  // --- LIVE PERF ---
  b += "=== LIVE PERF ===\n";
  {
    char buf[96];
    snprintf(buf, sizeof(buf), "%.2f", Core::System::GetInstance().GetPerfMetrics().GetFPS());
    b += "  fps=" + std::string(buf) + "\n";
    snprintf(buf, sizeof(buf), "%.2f", Core::System::GetInstance().GetPerfMetrics().GetVPS());
    b += "  vps=" + std::string(buf) + "\n";
    snprintf(buf, sizeof(buf), "%.1f%%",
             Core::System::GetInstance().GetPerfMetrics().GetSpeed() * 100.0);
    b += "  speed=" + std::string(buf) + "\n";
    snprintf(buf, sizeof(buf), "%.1f%%",
             Core::System::GetInstance().GetPerfMetrics().GetMaxSpeed() * 100.0);
    b += "  max_speed=" + std::string(buf) + "\n";
    snprintf(buf, sizeof(buf), "%.3f",
             Core::System::GetInstance().GetPerfMetrics().GetFrameDtAvgSeconds() * 1000.0);
    b += "  frame_dt_avg_ms=" + std::string(buf) + "\n";
    snprintf(buf, sizeof(buf), "%.3f",
             Core::System::GetInstance().GetPerfMetrics().GetFrameDtStdSeconds() * 1000.0);
    b += "  frame_dt_std_ms=" + std::string(buf) + "\n";

    // Present decimation: duplicate VI presents vs total (explains FPS << VPS when hacks skip dup
    // XFBs).
    {
      const u64 total_presents = PerformanceMetrics::GetTotalPresentCount();
      const u64 dup_presents = PerformanceMetrics::GetDuplicatePresentCount();
      const u64 unique_presents = total_presents > dup_presents ? total_presents - dup_presents : 0;
      b += "  present_total=" + std::to_string(total_presents) + "\n";
      b += "  present_duplicate=" + std::to_string(dup_presents) + "\n";
      b += "  present_unique=" + std::to_string(unique_presents) + "\n";
      if (total_presents > 0)
      {
        snprintf(buf, sizeof(buf), "%.1f%%",
                 100.0 * static_cast<double>(dup_presents) / static_cast<double>(total_presents));
        b += "  present_dup_ratio=" + std::string(buf) + "\n";
      }
    }

    // Bound classification (same sensor the adaptive clock uses).
    {
      const char* bound_str = "unknown";
      switch (PerformanceMetrics::GetBound())
      {
      case PerformanceMetrics::Bound::CpuBound:
        bound_str = "cpu";
        break;
      case PerformanceMetrics::Bound::GpuBound:
        bound_str = "gpu";
        break;
      default:
        break;
      }
      b += "  bound=" + std::string(bound_str) + "\n";
    }

    // App resident memory: phys_footprint from TASK_VM_INFO.
    task_vm_info_data_t vmInfo = {};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS)
    {
      const double footMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
      snprintf(buf, sizeof(buf), "%.1f MB", footMB);
      b += "  app_resident_mem=" + std::string(buf) + "\n";
    }
  }

  // --- STALL REPORT --- (iCube stall instrumentation; FormatReport() emits the full
  // "=== STALL REPORT ===" block itself — header included — so we just append it.)
  b += StallMetrics::FormatReport();

  // --- A/B BASELINE --- (fields to diff adaptive-off @ CPU 100% vs adaptive-on seeded clocks)
  b += "=== A/B BASELINE ===\n";
  {
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    const bool acOn = [ud boolForKey:@"adaptive_clock_enable"];
    b += std::string("  adaptive_clock_enable=") + (acOn ? "true" : "false") + "\n";
    const bool preference = [ud boolForKey:@"adaptive_clock_frame_feedback"];
    auto& session = [EmulationCoordinator shared]->_clockSession;
    const bool feedback = [&] {
      std::lock_guard reportLock(session.mutex);
      return session.feedback.value_or(preference);
    }();
    b += std::string("  adaptive_clock_frame_feedback=") + (feedback ? "true" : "false") + "\n";
    const auto seeds =
        AdaptiveClock::KeysForGame([NSString stringWithUTF8String:gid.c_str()], feedback);
    if (seeds.cpu)
    {
      if ([ud objectForKey:seeds.cpu])
      {
        char buf[32];
        snprintf(buf, sizeof(buf), "%.3f", [ud floatForKey:seeds.cpu]);
        b += "  adaptive_clock_cpu_seed=" + std::string(buf) + "\n";
      }
      if ([ud objectForKey:seeds.vi])
      {
        char buf[32];
        snprintf(buf, sizeof(buf), "%.3f", [ud floatForKey:seeds.vi]);
        b += "  adaptive_clock_vi_seed=" + std::string(buf) + "\n";
      }
    }
    const auto [acLast, acLearned] = ACLastDecisionAndLearned();
    const std::string none = "(none this launch)";
    b += "  adaptive_clock_last=" + (acLast.empty() ? none : acLast) + "\n";
    b += "  adaptive_clock_learned=" + (acLearned.empty() ? none : acLearned) + "\n";
    b += "  ab_hint=Compare fps/speed/max_speed with adaptive OFF and MAIN_OVERCLOCK=1.0 vs this "
         "capture\n";
  }

  // --- SETTINGS ---
  b += "=== SETTINGS ===\n";
  b += _ICubeBuildPerfSettingsString("COPY");

  // --- CIR HOT BLOCKS --- (iCube hot-block profiler; only populated when MAIN_CIR_PROFILE is on)
  {
    const std::string cir = CIRProfiler::BuildHotBlocksReport(40);
    b += "=== CIR HOT BLOCKS ===\n";
    b += cir;
    // Also emit the hot-block report to the log on BOTH platforms (Copy State on iOS only puts the
    // full dump on the clipboard; this guarantees the profiler output is grep-able in the device
    // log).
    NSLog(@"[iCube CIR hotblocks]\n%s", cir.c_str());
  }

  NSString* text = [NSString stringWithUTF8String:b.c_str()];
#if TARGET_OS_TV
  // tvOS has no UIPasteboard; the perf-state dump still goes to the log/OSD.
  NSLog(@"[iCube perf-state]\n%@", text);
#else
  dispatch_async(dispatch_get_main_queue(), ^{
    [UIPasteboard generalPasteboard].string = text;
  });
#endif
}

- (void)startInputPump
{
  if (_inputPumpTimer)
    return;
  _inputPumpTimer = dispatch_source_create(
      DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
  // Pump at ~120 Hz
  dispatch_source_set_timer(_inputPumpTimer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_MSEC * 8,
                            NSEC_PER_MSEC * 1);
  dispatch_source_set_event_handler(_inputPumpTimer, ^{
    Core::QueueHostJob(
        ^(Core::System& s) {
          g_controller_interface.SetCurrentInputChannel(ciface::InputChannel::Host);
          g_controller_interface.UpdateInput();
        },
        false);
  });
  dispatch_resume(_inputPumpTimer);
}

- (void)stopInputPump
{
  if (_inputPumpTimer)
  {
    dispatch_source_cancel(_inputPumpTimer);
    _inputPumpTimer = nil;
  }
}

// iCube: the iOS backend registers EIGHT "Touchscreen" devices (iOS.mm PopulateDevices): ids 0-3
// carry the GameCube pad inputs, ids 4-7 the Wii Remote inputs (Touchscreen.mm). They share the
// name, so "the first device called Touchscreen" is always the GC instance for Pad 1 — binding a
// Wii Remote to it leaves every on-screen Wii control unbound (observed: WiimoteNew.ini
// `Device = iOS/0/Touchscreen`, Wii touch pad dead). Always resolve the instance by id.
static constexpr int kTouchscreenWiimoteIdBase = 4;

static bool FindTouchscreenQualifier(int controller_id, ciface::Core::DeviceQualifier* out)
{
  for (const auto& dev : g_controller_interface.GetAllDevices())
  {
    if (dev && dev->GetSource() == "iOS" && dev->GetName() == std::string("Touchscreen") &&
        dev->GetId() == controller_id)
    {
      out->FromDevice(dev.get());
      return true;
    }
  }
  return false;
}

// iCube: the emulated Wiimote's own IMU pointer ("IMUIR", enabled by default upstream) folds the
// gyro/accelerometer it receives into the IR camera transform. That is right for a physical
// motion controller, wrong for the touchscreen: the app synthesizes the pointer itself (drag /
// follow from touches, gyro mode from device attitude) and only feeds raw IMU so games can read
// tilt and shake. With real motion flowing (2026-09-23 motion fix) the core added the phone's
// actual pitch/roll on top, the virtual sensor bar left the camera's view and the touch pointer
// went dead ("touch controls not working"; turning the gyro toggle off does not help because the
// core keeps the last integrated rotation). Disable it on every Wiimote bound to a Touchscreen
// device so IR comes from the app alone, exactly as it did while the IMU feed was inert. The same
// pass re-binds a touchscreen slot's IR directions when they are empty or dead (a profile without
// `IR/` keys, the core defaults), which no reload here would otherwise notice.
// The per-slot work (and the save) lives in TVControllerMappingBridge so a profile load from the
// player screen applies the same rules.
static void EnforceTouchscreenPointerOnWiimotes()
{
  auto* config = Wiimote::GetConfig();
  if (!config)
    return;
  for (int i = 0; i < config->GetControllerCount(); ++i)
    [TVControllerMappingBridge enforceTouchscreenPointerForWiimote:i + 1];
}

// ---- Touchscreen binding: one mechanical helper ---------------------------------------------
//
// The policies (Pad 1 fallback, Wii Remote 1 fallback, explicit per-slot assignment) used to carry
// three copies of the profile search with three different rules. The policy now lives in Swift
// (AssignmentEngine, ControllerAssignmentService; the boot pass is
// ControllerManager.prepareForBoot); what stays here is mechanical: bind, load profile, save.

static bool HasAnyBoundControl(const ControllerEmu::EmulatedController* controller)
{
  for (const auto& group : controller->groups)
    for (const auto& control : group->controls)
      if (control->control_ref && !control->control_ref->GetExpression().empty())
        return true;
  return false;
}

// Loads the on-screen profile: the user's Touchscreen.ini first, then the bundled one, then
// LoadDefaults. Returns the path loaded (empty when defaults were used). The old Wii Remote 1
// path preferred "Wii Remote with MotionPlus Pointing.ini", a profile for a real Bluetooth
// remote (`Device = Bluetooth/0/Wii Remote`, inputs named `A`, `Gyro Pitch Up`, ...): loaded into
// a touchscreen slot it rebinds the slot to that Bluetooth device and leaves every control dead.
static std::string LoadTouchscreenProfile(ControllerEmu::EmulatedController* controller,
                                          InputConfig* config)
{
  const auto join = [](const std::string& dir, const char* file) {
    return dir + (dir.empty() || dir.back() == '/' ? "" : "/") + std::string(file);
  };
  for (const std::string& dir :
       {config->GetUserProfileDirectoryPath(), config->GetSysProfileDirectoryPath()})
  {
    const std::string path = join(dir, "Touchscreen.ini");
    Common::IniFile ini;
    if (File::Exists(path) && ini.Load(path))
    {
      LoadProfileKeepingExtension(controller, ini.GetOrCreateSection("Profile"));
      return path;
    }
  }
  controller->LoadDefaults(g_controller_interface);
  return {};
}

// Binds player `index` of `config` to Touchscreen instance `dq_touch` and persists it.
//
// The profile is (re)loaded only when the binding actually changes or the slot has no mapping at
// all, so a touch mapping the user edited survives every boot and pause-menu pass. (Two of the
// old copies reloaded it unconditionally; the third skipped it whenever ANY .ini existed in the
// user profile directory, including the user's own Touchscreen.ini -- audit defect #9.)
// `EmulatedController::LoadConfig` applies the profile's own `Device =` line, and the bundled Wii
// profile names instance 4, which is only right for Wii Remote 1; the requested instance is
// therefore set AFTER the load.
// "Has a mapping" is not "has a pointer": a Wii slot that kept a mapping with blank or dead IR rows
// gets only its IR block repaired afterwards (TVControllerMappingBridge), not a full reload that
// would discard the user's other bindings.
static void BindTouchscreen(InputConfig* config, int index,
                            const ciface::Core::DeviceQualifier& dq_touch)
{
  auto* controller = config->GetController(index);
  if (!controller)
    return;
  const bool rebinding = !(controller->GetDefaultDevice() == dq_touch);
  std::string what = "mapping kept";
  if (rebinding || !HasAnyBoundControl(controller))
  {
    const std::string loaded = LoadTouchscreenProfile(controller, config);
    what = loaded.empty() ? "defaults" : loaded;
  }
  controller->SetDefaultDevice(dq_touch);
  controller->UpdateReferences(g_controller_interface);
  config->SaveConfig();
  // The LoadDefaults fallback and a user Touchscreen.ini without `IMUIR/Enabled` both leave the
  // core's motion pointer on, and a kept mapping may come from a physical-remote profile with no
  // `IR/` keys; this turns the former off and re-binds the IR directions for the latter.
  if (config == Wiimote::GetConfig())
    [TVControllerMappingBridge enforceTouchscreenPointerForWiimote:index + 1];
  DOLDebugLog(@"[iCube][Input] %s %d -> %s (%s)", config->GetGUIName().c_str(), index + 1,
              dq_touch.ToString().c_str(), what.c_str());
}

// The platform of the title about to boot, from its boot parameters: the system is not booted yet,
// so `isCurrentSystemWii()` cannot say. The GameCube menu (IPL) and FIFO logs count as GameCube.
static bool IsWiiBoot(const BootParameters& boot)
{
  return std::visit(
      [](const auto& parameters) -> bool {
        using T = std::decay_t<decltype(parameters)>;
        if constexpr (std::is_same_v<T, BootParameters::Disc>)
          return parameters.volume &&
                 parameters.volume->GetVolumeType() == DiscIO::Platform::WiiDisc;
        else if constexpr (std::is_same_v<T, BootParameters::Executable>)
          return parameters.reader && parameters.reader->IsWii();
        else if constexpr (std::is_same_v<T, DiscIO::VolumeWAD> ||
                           std::is_same_v<T, BootParameters::NANDTitle>)
          return true;
        else
          return false;
      },
      boot.parameters);
}

// Explicit assignment: the caller (ControllerAssignmentService / DS4 touchpad slots) has already
// decided this slot is touchscreen-driven, so no "owned elsewhere" veto here. Each Wii Remote N
// gets its own Touchscreen instance (4+N-1), so several slots can be touch-driven at once; the old
// veto made this call a no-op whenever Wii Remote 1 was on the touchscreen, i.e. always.
+ (void)ensureWiimoteDefaultsToTouchscreenForPort:(NSInteger)portOneBased
{
  const int idx = (int)MAX(1, portOneBased) - 1;
  if (!Wiimote::GetConfig() || Wiimote::GetConfig()->GetControllerCount() <= idx)
    return;
  if (!Wiimote::GetConfig()->GetController(idx))
    return;

  Config::SetBaseOrCurrent(Config::GetInfoForWiimoteSource(idx), WiimoteSource::Emulated);

  ciface::Core::DeviceQualifier dq_touch;
  if (!FindTouchscreenQualifier(kTouchscreenWiimoteIdBase + idx, &dq_touch))
    return;
  BindTouchscreen(Wiimote::GetConfig(), idx, dq_touch);
  EnforceTouchscreenPointerOnWiimotes();
}

// iCube: block (bounded) until the previous emulation session has fully shut down.
//
// The run loop below leaves its `while (Core::IsRunning(...))` wait as soon as the state becomes
// Stopping, so exiting a game and quickly launching another can reach BootManager::BootCore while
// the old emu thread is still tearing down (state Stopping, not yet Uninitialized). Core::Init
// refuses to start in that case, and before the BootManager guards existed that left SYSCONF owned
// by the guest and tripped ASSERT(!s_sysconf_controlled_by_guest) on every later boot.
//
// MUST be called from the emulation background queue only: never from the main queue (teardown of
// the renderer can need it) and never from inside DOLHostQueueRunSync (the host queue may be needed
// to finish the teardown). DidEnd follows render-host and SD cleanup. The separate sync-drain
// guard also waits for Uninitialized before allowing library writes.
static bool DOLWaitForCoreUninitialized(NSTimeInterval timeoutSeconds)
{
  Core::System& system = Core::System::GetInstance();
  if (Core::IsUninitialized(system))
    return true;

  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  // Dropping the EventHook (end of scope) unregisters the callback.
  Common::EventHook hook = Core::AddOnStateChangedCallback([semaphore](Core::State state) {
    if (state == Core::State::Uninitialized)
      dispatch_semaphore_signal(semaphore);
  });

  const dispatch_time_t deadline =
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSeconds * NSEC_PER_SEC));
  // Re-check the state after every wake-up (and once more after a timeout) rather than trusting the
  // semaphore: the transition can happen between the first check above and the callback
  // registering.
  while (!Core::IsUninitialized(system))
  {
    if (dispatch_semaphore_wait(semaphore, deadline) != 0)
      break;
  }
  return Core::IsUninitialized(system);
}

- (void)emulationLoopWithBootParameter:(EmulationBootParameter*)bootParameter
                           skipIPLOnce:(BOOL)skipIPLOnce
                              prepared:(std::unique_ptr<BootParameters>)prepared
                        syncGeneration:(uint64_t)syncGeneration
                              bootInfo:(NSDictionary*)bootInfo
{
  // Every worker exit, including pre-Starting failures, separately
  // waits for actual card/NAND/config teardown before admitting sync file mutations again.
  Common::ScopeGuard syncDrain([syncGeneration] {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      while ([ICubeCloudSyncBootGate currentGeneration] == syncGeneration)
      {
        if (DOLWaitForCoreUninitialized(5.0))
        {
          [ICubeCloudSyncBootGate finishCoreDrain:syncGeneration];
          break;
        }
      }
    });
  });
  if (![ICubeCloudSyncBootGate ensureEmulationForWorker:syncGeneration])
    return;

  // The previous game may still be in Core::State::Stopping if the user relaunched right after
  // exiting. Wait for the teardown to finish instead of racing it in BootCore.
  const bool previousCoreDrained = DOLWaitForCoreUninitialized(5.0);
  if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
    return;
  if (!previousCoreDrained)
  {
    NSLog(@"[Emulation] Previous emulation session did not shut down within 5s (state=%d); not "
          @"booting",
          (int)Core::GetState(Core::System::GetInstance()));
    PanicAlertFmt(
        "{}",
        [DOLCoreLocalizedString(
            @"The previous game is still shutting down. Wait a moment, then try launching again.")
            UTF8String]);
    // Same end-of-run cleanup as a normal exit so the UI leaves the emulation screen.
    [[NSNotificationCenter defaultCenter] postNotificationName:DOLEmulationDidEndNotification
                                                        object:self
                                                      userInfo:bootInfo];
    _mainDisplayView = nil;
    return;
  }

  // Wait on this worker, never the main thread, for sync file I/O admitted before launch.
  [ICubeCloudSyncBootGate waitForLocalIO];
  if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
    return;

  // A launcher/WAD or the Wii Menu mounts MAIN_DEFAULT_ISO through Boot.cpp. Ordinary disc
  // boots remain usable even when an unrelated saved Default ISO has moved or been removed.
  const BOOL defaultISOReady = [DOLConfigBridge prepareDefaultISOForBoot];
  if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
    return;
  NSString* extension = bootParameter.path.pathExtension.lowercaseString;
  const BOOL needsDefaultISO = bootParameter.bootType == EmulationBootTypeSystemMenu ||
                               (bootParameter.bootType == EmulationBootTypeFile &&
                                [@[ @"dol", @"elf", @"wad" ] containsObject:extension]);
  if (!defaultISOReady && needsDefaultISO)
  {
    PanicAlertFmt("{}",
                  [DOLCoreLocalizedString(
                      @"The selected Default ISO is missing or unreadable. Select its new location "
                      @"in the library or clear it in General settings.") UTF8String]);
    [[NSNotificationCenter defaultCenter] postNotificationName:DOLEmulationDidEndNotification
                                                        object:self
                                                      userInfo:bootInfo];
    _mainDisplayView = nil;
    return;
  }

  // Read the disc and its GameINI off main, after admitted downloads finish. Transfer
  // this same boot to the host queue (or to the one-shot retry) without reopening it.
  __block std::unique_ptr<BootParameters> boot = std::move(prepared);
  // A BIOS imported like a game may still be in Software. Menu boots need it even with skip-IPL.
  const bool hadDump = ExpansionInterface::CEXIIPL::HasIPLDump();
  if (!hadDump)
    [DOLGameCubeBIOSInstaller adoptFromSoftwareFolder];

  bool missingIPL = false;
  // A local GameINI can request the menu even when the global setting skips it.
  // Keep WAD, executable and Wii menu generation in the normal host setup.
  const bool checkFile = bootParameter.bootType == EmulationBootTypeFile && !needsDefaultISO;
  const bool checkMenu = bootParameter.bootType == EmulationBootTypeGCIPL;
  const bool preflight = !skipIPLOnce && (checkFile || checkMenu);
  if (preflight)
  {
    boot = [bootParameter generateDolphinBootParameter];
    if (boot)
    {
      if (const auto* disc = std::get_if<BootParameters::Disc>(&boot->parameters))
      {
        if (disc->volume && disc->volume->GetVolumeType() == DiscIO::Platform::GameCubeDisc)
        {
          missingIPL = MissingDiscIPL(*disc->volume);
          if (missingIPL && hadDump && [DOLGameCubeBIOSInstaller adoptFromSoftwareFolder])
            missingIPL = MissingDiscIPL(*disc->volume);
        }
      }
      else if (const auto* menu = std::get_if<BootParameters::IPL>(&boot->parameters))
      {
        // Explicit menu boots require this region even if disc boots skip the IPL.
        missingIPL = !File::Exists(menu->path);
        if (missingIPL && hadDump && [DOLGameCubeBIOSInstaller adoptFromSoftwareFolder])
        {
          boot = [bootParameter generateDolphinBootParameter];
          missingIPL = !boot || !File::Exists(std::get<BootParameters::IPL>(boot->parameters).path);
        }
      }
    }
  }
  if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
    return;
  if (missingIPL)
  {
    // This generation owns sync admission until Cancel or the retry worker drains it.
    syncDrain.Dismiss();
    [self presentMissingGCIPLAlertForGeneration:syncGeneration
                                    canBootDisc:checkFile
                                     completion:^(BOOL direct) {
                                       if (![ICubeCloudSyncBootGate
                                               isCurrentEmulation:syncGeneration])
                                         return;
                                       if (!direct)
                                       {
                                         [[NSNotificationCenter defaultCenter]
                                             postNotificationName:DOLEmulationDidEndNotification
                                                           object:self
                                                         userInfo:bootInfo];
                                         [ICubeCloudSyncBootGate finishCoreDrain:syncGeneration];
                                         return;
                                       }
                                       dispatch_async(
                                           dispatch_get_global_queue(
                                               DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
                                           ^{
                                             [self emulationLoopWithBootParameter:bootParameter
                                                                      skipIPLOnce:YES
                                                                         prepared:std::move(boot)
                                                                   syncGeneration:syncGeneration
                                                                         bootInfo:bootInfo];
                                           });
                                     }];
    return;
  }

  __block CGFloat renderSurfaceScale = UIScreen.mainScreen.scale;
  dispatch_sync(dispatch_get_main_queue(), ^{
    Core::UndeclareAsHostThread();
    if ([ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
      renderSurfaceScale = [self currentRenderSurfaceScale];
  });

  // An installed homebrew program reads its package from an SD card. Packed here, off the main
  // queue; a boot that is superseded below drops it again.
  [DOLHomebrewSDCard prepareForProgramAtPath:bootParameter.path];

  __block BOOL supersededBoot = NO;
  __block bool bootAccepted = false;
  DOLHostQueueRunSync(^{
    if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
    {
      supersededBoot = YES;
      return;
    }
    __block WindowSystemInfo wsi;
    wsi.type = WindowSystemType::iOS;
    wsi.render_surface = (__bridge void*)self->_metalLayer;
    wsi.render_surface_scale = renderSurfaceScale;

    auto& system = Core::System::GetInstance();

    // Set up JIT type and allocate executable memory region.
    //
    // txmInterpreterFallback: true when we're on an iOS 26 TXM device but cannot use
    // JIT (running under Xcode, not StikDebug). In this case we use LuckNoTXM for
    // memory typing (no brk required, writes go through RW alias) but force
    // CachedInterpreter + Software VertexLoader so nothing ever executes from JIT pages.
    bool txmInterpreterFallback = false;
    // Sentry tag for which JIT path this boot took (see DOLSentryTelemetryBridge).
    NSString* jitMode = @"none";

    // Fresh CS_DEBUGGED / P_TRACED read: StikDebug attaches after launch (URL hand-off)
    // and detaches once the handshake below has been answered.
    JitManager* jitManager = [JitManager shared];
    [jitManager recheckIfJitIsAcquired];
#if DEBUG && TARGET_OS_IOS
    const bool observeTXM =
        [NSProcessInfo.processInfo.environment[@"ICUBE_QA_TXM"] isEqualToString:@"observe"];
    if (observeTXM)
      NSLog(@"[QA397] txm=%d acquired=%d attached=%d cookieBefore=%d", jitManager.deviceHasTxm,
            jitManager.acquiredJit, jitManager.debuggerAttached, jitManager.txmHandshakeBlocked);
#endif

    if (jitManager.acquiredJit)
    {
      if (@available(iOS 26, tvOS 26, *))
      {
        if (jitManager.deviceHasTxm)
        {
          // TXM device + CS_DEBUGGED.
          //
          // The LuckTXM brk #0x69 handshake is answered by whichever debugger is
          // attached: StikDebug's broker script (stays attached until it has blessed
          // the region) or Xcode / lldb running dolphin_jit_lldb.py. CS_DEBUGGED alone
          // cannot tell an attached broker from an old-style enabler (which detaches
          // immediately), so the decision is made by -[JitManager
          // shouldAttemptTXMHandshake]: a debugger attached right now (P_TRACED). Once
          // authorized, the region survives the broker's detach, so later boots in this
          // process reuse it without a brk.
          // An unanswered brk is caught by the SIGTRAP net inside
          // AllocateExecutableMemoryRegion_LuckTXM and degrades to the interpreter.
          const bool regionAlreadyAuthorized = Common::IsTXMJITAvailable_LuckTXM();

          if (regionAlreadyAuthorized || [jitManager shouldAttemptTXMHandshake])
          {
            // Persist a crash cookie first: if the attached debugger is not a broker, the brk
            // is an uncatchable EXC_BREAKPOINT and this process dies here. The cookie makes the
            // NEXT launch decline the handshake instead of crashing on every boot forever.
            if (!regionAlreadyAuthorized)
            {
              [jitManager beginTXMHandshake];
              [DOLSentryTelemetryBridge
                  recordJitStep:@"TXM handshake begin"
                           data:@{
                             @"debugger_attached" : @(jitManager.debuggerAttached)
                           }];
            }

            Common::SetJitType(Common::JitType::LuckTXM);
            Common::AllocateExecutableMemoryRegion();

            if (!Common::IsTXMAvailable())
            {
              Common::SetJitType(Common::JitType::LuckNoTXM);
              txmInterpreterFallback = true;
            }
          }
          else
          {
            Common::SetJitType(Common::JitType::LuckNoTXM);
            txmInterpreterFallback = true;
          }

          [jitManager noteTXMHandshakeResult:!txmInterpreterFallback];
          jitMode = txmInterpreterFallback ? @"txm-interpreter-fallback" : @"txm";
          [DOLSentryTelemetryBridge
              recordJitStep:@"TXM boot decided"
                       data:@{
                         @"authorized" : @(jitManager.txmAuthorized),
                         @"region_reused" : @(regionAlreadyAuthorized),
                         @"fallback" : @(txmInterpreterFallback),
                         @"region_address" : [NSString
                             stringWithFormat:@"0x%lx",
                                              (unsigned long)
                                                  Common::GetTXMRegionMappedAddress_LuckTXM()]
                       }];
          DOLDebugLog(@"[JitManager] TXM boot: attached=%d authorized=%d fallback=%d",
                      (int)jitManager.debuggerAttached, (int)jitManager.txmAuthorized,
                      (int)txmInterpreterFallback);
        }
        else
        {
          // Non-TXM iOS 26 device: dual-mapping works fine.
          Common::SetJitType(Common::JitType::LuckNoTXM);
          Common::AllocateExecutableMemoryRegion();  // no-op for LuckNoTXM
          jitMode = @"luck-no-txm";
        }
      }
      else
      {
        Common::SetJitType(Common::JitType::Legacy);
        Common::AllocateExecutableMemoryRegion();  // no-op for Legacy
        // iCube#46: an unhandled fault inside a Legacy JIT region reports the write-protect
        // tracker's state (region, nest count, recent toggles) from the Mach exception thread.
        // addBreadcrumb does not block, so the crash report that follows carries it.
        Common::SetLegacyJITFaultReporter([](const char* text) {
          [DOLSentryTelemetryBridge recordJitStep:@"legacy JIT fault"
                                             data:@{
                                               @"tracker" : @(text ?: "")
                                             }];
        });
        jitMode = @"legacy";
      }

      Config::SetBase(Config::GFX_VERTEX_LOADER_TYPE, txmInterpreterFallback ?
                                                          ICubeJitlessVertexLoaderType() :
                                                          VertexLoaderType::Native);
    }
    else
    {
      Config::SetBase(Config::GFX_VERTEX_LOADER_TYPE, ICubeJitlessVertexLoaderType());
    }

    // Clear any lingering per-run CPU core override so we honor current availability/config
    if (Config::GetLayer(Config::LayerType::CurrentRun))
    {
      Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_CPU_CORE);
    }

    // A foreign JIT value can arrive through a synced Dolphin.ini. Let the linked
    // core select the native backend. An authorization failure is per launch, so
    // the next boot can recover without replacing the user's stored choice.
    const auto requested = Config::Get(Config::MAIN_CPU_CORE);
    if (requested != PowerPC::CPUCore::Interpreter &&
        requested != PowerPC::CPUCore::CachedInterpreter &&
        requested != PowerPC::CPUCore::CachedInterpreterIR)
    {
      const auto effective = jitManager.jitReady && !txmInterpreterFallback ?
                                 PowerPC::DefaultCPUCore() :
                                 PowerPC::CPUCore::CachedInterpreter;
      if (effective != requested)
        Config::SetCurrent(Config::MAIN_CPU_CORE, effective);
    }

#if DEBUG && TARGET_OS_IOS
    if (observeTXM)
      NSLog(@"[QA397] mode=%@ cpu=%d software=%d authorized=%d cookieAfter=%d", jitMode,
            static_cast<int>(Config::Get(Config::MAIN_CPU_CORE)),
            Config::Get(Config::GFX_VERTEX_LOADER_TYPE) == VertexLoaderType::Software,
            jitManager.txmAuthorized, jitManager.txmHandshakeBlocked);
#endif
    [DOLSentryTelemetryBridge
        recordEmulationBootWithJitMode:jitMode
                               cpuCore:(NSInteger)Config::Get(Config::MAIN_CPU_CORE)
                            gfxBackend:@(Config::Get(Config::MAIN_GFX_BACKEND).c_str())];

    if (!preflight && !boot)
      boot = [bootParameter generateDolphinBootParameter];

    // Important: Renderer initialization may mutate CAMetalLayer properties.
    // UIKit requires layer mutations on the main thread. Run BootCore on main.
    dispatch_sync(dispatch_get_main_queue(), ^{
      if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
      {
        supersededBoot = YES;
        return;
      }
      // Ensure we have a valid drawable size before booting to avoid CAMetalLayer warnings
      [self updateMetalLayerFrame];
      [self->_renderHost layoutIfNeeded];
      const CFTimeInterval deadline = CACurrentMediaTime() + 2.0;  // up to 2s
      while ((self->_metalLayer.drawableSize.width <= 0.0 ||
              self->_metalLayer.drawableSize.height <= 0.0) &&
             CACurrentMediaTime() < deadline)
      {
        // Pump runloop briefly to let layout complete
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
          break;
        [self updateMetalLayerFrame];
      }
      if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
      {
        supersededBoot = YES;
        return;
      }

      // Publish the run identity only once this boot still owns admission after layout.
      [DOLModdedBoot beginBootAtPath:bootParameter.path];
      auto local_boot = std::move(boot);
      [DOLHomebrewSDCard insertWithIsWii:local_boot && IsWiiBoot(*local_boot)];
      // Initialize controller backends before boot so devices are available
      UICommon::InitControllers(wsi);
      // Which ports play and what Player 1 / Wii Remote 1 fall back to is the Swift boot pass's
      // decision (pins, pads switched off at boot, a Player 1 the user turned off in a Wii title);
      // it binds through the mechanical helpers above.
      [[ControllerManager shared] prepareForBootWithIsWii:local_boot && IsWiiBoot(*local_boot)];
      EnforceTouchscreenPointerOnWiimotes();
      // iCube: bridge the hot-block profiler toggle from an NSUserDefault into the Dolphin config
      // BEFORE boot, so CachedInterpreter::Init() reads MAIN_CIR_PROFILE for this run. Default OFF
      // (absent key => false). Set `defaults write <bundleid> icube.cirProfile -bool YES` (or via
      // the debug API) and reboot the game to profile; grab the report from Copy State.
      {
        const bool cirProfile =
            [[NSUserDefaults standardUserDefaults] boolForKey:@"icube.cirProfile"];
        Config::SetCurrent(Config::MAIN_CIR_PROFILE, cirProfile);
      }
      if (![ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration])
      {
        supersededBoot = YES;
        return;
      }
#if TARGET_OS_SIMULATOR
      // Per-game backend selection happens inside BootCore. Use conservative shader settings
      // across Simulator boots: framebuffer fetch and MTLBinaryArchive can abort in its Metal
      // stack. Save only CurrentRun values so a rejected boot cannot leak overrides or change Base.
      const auto shaderLayer = Config::GetLayer(Config::LayerType::CurrentRun);
      const auto overrideShader = [&](const auto& setting, auto value) {
        const auto previous = shaderLayer->Get<decltype(value)>(setting.GetLocation());
        Config::SetCurrent(setting, value);
        return previous;
      };
      const auto mode =
          overrideShader(Config::GFX_SHADER_COMPILATION_MODE, ShaderCompilationMode::Synchronous);
      const auto wait = overrideShader(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, false);
      const auto cache = overrideShader(Config::GFX_SHADER_CACHE, false);
#endif
      // BootCore chooses the IPL synchronously. Restore the current-run key even on a
      // rejected boot, unless teardown already replaced the layer. Never edit the base setting.
      const auto iplLayer = skipIPLOnce ? Config::GetLayer(Config::LayerType::CurrentRun) : nullptr;
      std::optional<std::string> previousSkip;
      if (iplLayer)
      {
        previousSkip = iplLayer->Get<std::string>(Config::MAIN_SKIP_IPL.GetLocation());
        Config::SetCurrent(Config::MAIN_SKIP_IPL, true);
      }
      bootAccepted = BootManager::BootCore(system, std::move(local_boot), wsi);
      if (iplLayer && Config::GetLayer(Config::LayerType::CurrentRun) == iplLayer)
      {
        if (previousSkip)
          Config::Set(Config::LayerType::CurrentRun, Config::MAIN_SKIP_IPL.GetLocation(),
                      *previousSkip);
        else
          Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_SKIP_IPL);
      }
      if (bootAccepted)
        [TVEmulationBridge trackShutdownForBootID:bootInfo[@"bootID"]];
      if (!bootAccepted)
      {
#if TARGET_OS_SIMULATOR
        if (Config::GetLayer(Config::LayerType::CurrentRun) == shaderLayer)
        {
          const auto restoreShader = [](const auto& setting, const auto& previous) {
            if (previous)
              Config::SetCurrent(setting, *previous);
            else
              Config::DeleteKey(Config::LayerType::CurrentRun, setting);
          };
          restoreShader(Config::GFX_SHADER_COMPILATION_MODE, mode);
          restoreShader(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, wait);
          restoreShader(Config::GFX_SHADER_CACHE, cache);
        }
#endif
        PanicAlertFmt("Failed to init core!");
      }
    });
  });

  if (supersededBoot)
  {
    [DOLHomebrewSDCard finish];
    return;
  }

  // ICUBE-17V crashed in dispatch_semaphore_wait during startup. Keep the wakeup and the
  // terminal flag together, owned by both the waiting thread and the registered callback.
  // Common::Event can coalesce transitions: the loops always recheck the actual state.
  struct SessionSignal
  {
    Common::Event changed;
    std::atomic_bool ended{false};
  };
  auto signal = std::make_shared<SessionSignal>();
  Common::EventHook callbackHandle = Core::AddOnStateChangedCallback([signal](Core::State state) {
    if (state == Core::State::Uninitialized)
      signal->ended.store(true);
    if (state == Core::State::Running || state == Core::State::Paused ||
        state == Core::State::Uninitialized)
      signal->changed.Set();
  });

  while (bootAccepted && !signal->ended.load() &&
         Core::GetState(Core::System::GetInstance()) == Core::State::Starting)
  {
    signal->changed.WaitFor(std::chrono::milliseconds(500));
  }

  // The core can stop while we wait for the CPU. Only publish a recorded start
  // and arm its timers. A rejected start still takes the normal teardown path.
  if (bootAccepted && !signal->ended.load() &&
      [ICubeCloudSyncBootGate isCurrentEmulation:syncGeneration] &&
      [TVEmulationBridge markCurrentSessionStarted])
  {
    // A volume edit after PostInitSoundStream's initial gain read was deferred
    // while Starting. Replay the latest Config once ready; the helper looks up
    // the live stream on the host queue and safely ignores shutdown/null streams.
    ICubeUpdateAudioVolumeAsync();

    [[NSNotificationCenter defaultCenter] postNotificationName:DOLEmulationDidStartNotification
                                                        object:self
                                                      userInfo:bootInfo];

    // Perf test-bench: start the loopback HTTP/JSON server once emulation is live
    // (System::GetPerfMetrics() meaningful). DebugServerManager self-gates — it always starts
    // in DEBUG, and in Release only when the user has flipped the "Perf Test Bench
    // (HTTP)" toggle (UserDefaults "ICubeBenchServerEnabled", default OFF). It is
    // @MainActor and idempotent (guards !isRunning). We are on the emulation
    // background queue here, so hop to main.
    // App Store safety: default-off + loopback-only (NativeWebServer binds 127.0.0.1)
    // + user-visible toggle = a benign, opt-in developer feature, never reachable
    // off-device without an explicit USB iproxy forward.
    dispatch_async(dispatch_get_main_queue(), ^{
      [[DebugServerManager sharedManager] start];
    });

    [self startAdaptiveClockIfEnabled];
    [self startInputPump];

    _ICubeDumpPerfSettings("START");
  }

  // A stop during Starting can skip Running entirely. Wait for the outgoing CPU and GPU
  // to finish, even if another launch is already waiting for this notification.
  while (bootAccepted && !signal->ended.load() &&
         !Core::IsUninitialized(Core::System::GetInstance()))
  {
    signal->changed.Wait();
  }

  [DOLSentryTelemetryBridge recordExitStage:DOLExitStageTeardownStarted];
  _ICubeDumpPerfSettings("EXIT");
  NSLog(@"[UserStop] emulation ended (boot accepted: %d)", bootAccepted);

  callbackHandle.reset();

  dispatch_sync(dispatch_get_main_queue(), ^{
    Core::DeclareAsHostThread();
  });

  [self stopInputPump];
  // Tear down the adaptive clock timer + flag on game exit so it doesn't leak into the next launch
  // (the timer's state guard would otherwise keep a stale source around, and the VISkip rule must
  // not stay forced Off once emulation stops). Mirrors the OFF branch of setAdaptiveClockEnabled.
  [self stopAdaptiveClockTimer];
  [DOLModdedBoot endBoot];

  if ([DOLHomebrewSDCard hasCard])
  {
    // The core writes the card image until it has shut down; what the program saved is copied
    // back to its folder only then.
    DOLWaitForCoreUninitialized(5.0);
    [DOLHomebrewSDCard finish];
  }

  _mainDisplayView = nil;
  [DOLSentryTelemetryBridge recordExitStage:DOLExitStageTeardownFinished];
  NSMutableDictionary* endInfo = [bootInfo mutableCopy];
  endInfo[@"bootAccepted"] = @(bootAccepted);
  [[NSNotificationCenter defaultCenter] postNotificationName:DOLEmulationDidEndNotification
                                                      object:self
                                                    userInfo:endInfo];
}

- (void)clearMetalLayer
{
  id<CAMetalDrawable> drawable = [_metalLayer nextDrawable];

  if (drawable == nil)
  {
    return;
  }

  MTLRenderPassDescriptor* renderPass = [MTLRenderPassDescriptor renderPassDescriptor];
  renderPass.colorAttachments[0].texture = drawable.texture;
  renderPass.colorAttachments[0].loadAction = MTLLoadActionClear;
  renderPass.colorAttachments[0].storeAction = MTLStoreActionStore;
  renderPass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

  id<MTLCommandQueue> commandQueue = [_device newCommandQueue];
  id<MTLCommandBuffer> commandBuffer = [commandQueue commandBuffer];

  id<MTLRenderCommandEncoder> commandEncoder =
      [commandBuffer renderCommandEncoderWithDescriptor:renderPass];
  commandEncoder.label = @"Clear";
  [commandEncoder endEncoding];

  [commandBuffer presentDrawable:drawable];
  [commandBuffer commit];
}

@end
