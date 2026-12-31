// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "DOLConfigBridge.h"
#import "AudioVolumeRuntime.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

// C++ includes
#include "Common/Config/Config.h"
#include "Core/Config/DefaultLocale.h"
#include "Core/Config/GraphicsSettings.h"
#include "Core/Config/MainSettings.h"
// Full definition of `enum class TriState` (GraphicsSettings.h only forward-declares it). Needed
// for the (TriState)mode cast in the VISkipMode setter (setVISkipMode:).
#include <algorithm>
#include <atomic>
#include <vector>
#include "AudioCommon/AudioCommon.h"
#include "Common/IOFile.h"
#include "Common/Logging/Log.h"
#include "Core/AchievementManager.h"
#include "Core/Config/AchievementSettings.h"
#include "Core/Config/SYSCONFSettings.h"
#include "Core/Config/UISettings.h"
#include "Core/Config/WiimoteSettings.h"
#include "Core/Config/iOSSettings.h"
#include "Core/Core.h"
#include "Core/HW/SI/SI_Device.h"
#include "Core/HW/Wiimote.h"
#include "Core/IOS/USB/Emulated/Skylanders/Skylander.h"
#include "Core/IOS/USB/Emulated/Skylanders/SkylanderFigure.h"
#include "Core/System.h"
#import "EmulationCoordinator.h"
#include "InputCommon/ControllerInterface/DualShockUDPClient/DualShockUDPClient.h"
#import "Swift.h"
#include "VideoCommon/VideoConfig.h"

#include "AudioCommon/Enums.h"
#import "AudioSessionManager.h"
#include "Common/StringUtil.h"
#include "Core/HW/EXI/EXI_Device.h"
#import "FastmemManager.h"
#import "TVEmulationBridge.h"

#include "Common/FileUtil.h"
#include "Common/IniFile.h"
#include "DiscIO/Volume.h"
#include "DiscIO/VolumeDisc.h"

// Extern DSU client RX counter for DEBUG HUD (defined in DualShockUDPClient.cpp)
namespace ciface
{
namespace DualShockUDPClient
{
extern std::atomic<uint64_t> g_rx_counter;
}
}  // namespace ciface

NSNotificationName const DOLConfigChangedNotification = @"DOLConfigChanged";

// iCube settings-sync backbone (see startConfigAutoSyncBridge). Coalescing flags so a burst of
// Config changes (e.g. a Reset writing ~120 keys) collapses to ONE UI notification + ONE debounced
// save instead of 120 of each.
static std::atomic_bool s_cfg_notify_pending{false};
static std::atomic_bool s_cfg_save_pending{false};

// The A/B preset also controls idle skipping and host prefetch, which predate the CIR prefix.
static bool IsCirKey(const Config::Location& location)
{
  if (location == Config::MAIN_RELAXED_IDLE_DETECTION.GetLocation() ||
      location == Config::MAIN_FAST_FORWARD_CTR_IDLE.GetLocation() ||
      location == Config::MAIN_CACHED_INTERPRETER_PREFETCH.GetLocation())
    return true;
  return location.system == Config::System::Main &&
         Common::CaseInsensitiveEquals(location.section, "Core") && location.key.size() > 3 &&
         Common::CaseInsensitiveEquals(std::string_view(location.key).substr(0, 3), "CIR");
}

// Delete every CIR key from one layer, so each falls back to its compiled default.
static void DeleteCirKeys(Config::LayerType layer_type)
{
  const std::shared_ptr<Config::Layer> layer = Config::GetLayer(layer_type);
  if (!layer)
    return;
  std::vector<Config::Location> doomed;
  for (const auto& [location, value] : layer->GetLayerMap())
  {
    if (value && IsCirKey(location))
      doomed.push_back(location);
  }
  for (const Config::Location& location : doomed)
    layer->DeleteKey(location);
  if (!doomed.empty())
    Config::OnConfigChanged();
}

// True while the core is actively executing. Config changes then are mostly runtime overrides
// (adaptive clock, per-run layer) that churn rapidly and that Save() (Base-only) shouldn't thrash
// I/O for — the save-on-background path persists those. Settings the user edits in menus happen
// outside this state.
static bool ICubeEmulationActive()
{
  const Core::State st = Core::GetState(Core::System::GetInstance());
  return st == Core::State::Running || st == Core::State::Starting;
}

// Device-local by design: CloudSync mirrors User/Config, not app preferences. A sandbox-relative
// path survives the install-container UUID changing; no game identity or cross-device path is
// implied.
static NSString* const ICubeDefaultISOSelectionKey = @"icube.defaultISO.localSelection";

static NSString* ICubeDefaultISOHome()
{
  return NSHomeDirectory().stringByResolvingSymlinksInPath.stringByStandardizingPath;
}

static NSString* ICubeDefaultISOSelectionPath()
{
  NSDictionary* record =
      [NSUserDefaults.standardUserDefaults dictionaryForKey:ICubeDefaultISOSelectionKey];
  NSString* relative = record[@"relativePath"];
  if ([relative isKindOfClass:NSString.class] && relative.length && !relative.isAbsolutePath)
  {
    NSString* home = ICubeDefaultISOHome();
    NSString* resolved = [[home stringByAppendingPathComponent:relative] stringByStandardizingPath];
    return [resolved hasPrefix:[home stringByAppendingString:@"/"]] ? resolved : @"";
  }
  NSString* absolute = record[@"absolutePath"];
  return [absolute isKindOfClass:NSString.class] && absolute.isAbsolutePath ? absolute : @"";
}

static bool ICubeDefaultISOUsable(NSString* path)
{
  if (!path.isAbsolutePath)
    return false;
  // DiscIO sniffs the contents/container. ELF, DOL, WAD, URLs and arbitrary files cannot be discs.
  return DiscIO::CreateDisc(std::string(path.UTF8String)) != nullptr;
}

static void ICubeStoreDefaultISO(NSString* path)
{
  NSString* resolved = path.stringByResolvingSymlinksInPath.stringByStandardizingPath;
  NSString* prefix = [ICubeDefaultISOHome() stringByAppendingString:@"/"];
  NSDictionary* record = [resolved hasPrefix:prefix] ?
                             @{@"relativePath" : [resolved substringFromIndex:prefix.length]} :
                             @{@"absolutePath" : resolved};
  [NSUserDefaults.standardUserDefaults setObject:record forKey:ICubeDefaultISOSelectionKey];
}

static bool HasCurrentRunLayer()
{
  return Config::GetLayer(Config::LayerType::CurrentRun) != nullptr;
}

// A game INI, movie or netplay session holds the key: the value belongs to that run, not the
// player.
static bool IsSetByRunningTitle(const Config::Location& location)
{
  for (const auto type : {Config::LayerType::GlobalGame, Config::LayerType::LocalGame,
                          Config::LayerType::Movie, Config::LayerType::Netplay})
  {
    const auto layer = Config::GetLayer(type);
    if (layer && layer->Exists(location))
      return true;
  }
  return false;
}

// The player's own edit, possibly made while a game runs. CurrentRun is cleared when the game ends
// (BootManager::RestoreConfig), and the app can leave copies of these keys there (fast-forward
// speed, a game profile's widescreen), so SetBaseOrCurrent lost the edit. Write Base and drop the
// copy so the edit is live at once; only a title's own value keeps the write to that run.
template <typename T>
static void SetPlayerChoice(const Config::Info<T>& info, const std::common_type_t<T>& value,
                            bool keepRunCopy = false)
{
  if (IsSetByRunningTitle(info.GetLocation()))
  {
    Config::SetCurrent(info, value);
    return;
  }
  Config::SetBase(info, value);
  if (!keepRunCopy && HasCurrentRunLayer())
    Config::DeleteKey(Config::LayerType::CurrentRun, info);
}

@implementation DOLConfigBridge

+ (void)initializeConfigIfNeeded
{
  Config::Init();
}

// iCube settings-sync backbone: one global Config-changed hook that keeps the SwiftUI settings in
// sync with Dolphin's Config (the single source of truth) WITHOUT per-setter plumbing.
//   (a) Debounced auto-save of the Base layer — fixes "settings don't persist between runs"
//       universally: most setters write Base via SetBaseOrCurrent without a per-toggle Save(), so
//       any change is otherwise lost unless something flushes. Skipped during active emulation.
//   (b) Coalesced "DOLConfigChanged" notification — lets open settings screens re-read live Config
//       after a Reset / game-INI load / runtime change so the UI never shows a stale value.
// Idempotent: registers exactly once.
+ (void)startConfigAutoSyncBridge
{
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    [[maybe_unused]] Config::ConfigChangedCallbackID callbackID =
        Config::AddConfigChangedCallback([] {
          // (b) one UI-refresh notification per runloop tick (cheap no-op when no settings view
          // observes).
          if (!s_cfg_notify_pending.exchange(true))
          {
            dispatch_async(dispatch_get_main_queue(), ^{
              s_cfg_notify_pending = false;
              [[NSNotificationCenter defaultCenter]
                  postNotificationName:DOLConfigChangedNotification
                                object:nil];
            });
          }
          // (a) one debounced Base-layer save (skip during emulation; re-check at fire time).
          if (!ICubeEmulationActive() && !s_cfg_save_pending.exchange(true))
          {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                             s_cfg_save_pending = false;
                             if (!ICubeEmulationActive())
                               Config::Save();
                           });
          }
        });
  });
}

+ (NSString*)gfxBackend
{
  const std::string v = Config::Get(Config::MAIN_GFX_BACKEND);
  return [NSString stringWithUTF8String:v.c_str()];
}
+ (void)setGfxBackend:(NSString*)value
{
  Config::SetBaseOrCurrent(Config::MAIN_GFX_BACKEND, std::string(value.UTF8String));
}

+ (BOOL)gfxVSync
{
  return Config::Get(Config::GFX_VSYNC);
}
+ (void)setGfxVSync:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_VSYNC, (bool)enabled);
}

+ (NSInteger)gfxAspectRatio
{
  return (NSInteger)Config::Get(Config::GFX_ASPECT_RATIO);
}
+ (void)setGfxAspectRatio:(NSInteger)value
{
  Config::SetBaseOrCurrent(Config::GFX_ASPECT_RATIO, (AspectMode)value);
}

// Graphics > Settings
// Internal Resolution (EFB Scale)
+ (NSInteger)gfxEfbScale
{
  return (NSInteger)Config::Get(Config::GFX_EFB_SCALE);
}
// MANUAL setter: writes the Base layer unconditionally. Perf-knob resolver step #3 layer
// discipline: manual UI authors Base; game settings and explicit runtime overrides may shadow it.
// Reads (Config::Get) prefer CurrentRun, so an explicit runtime override is effective
// while the user's Base value is preserved underneath and re-exposed when the override clears.
+ (void)setGfxEfbScale:(NSInteger)scale
{
  Config::SetBase(Config::GFX_EFB_SCALE, (int)scale);
}
+ (NSInteger)gfxEfbScaleBase
{
  return (NSInteger)Config::GetBase(Config::GFX_EFB_SCALE);
}
// Resolver step #3 badge: which layer, if not Base, holds the effective value of a perf key. Any
// layer above Base wins over the user's own value: CurrentRun (adaptive clock and explicit runtime
// overrides), and also a game's INI (GlobalGame / LocalGame), e.g. per-game Internal Resolution or
// the shipped RHT / UGP / RDC overclocks.
static DOLConfigOverride OverrideForLayer(Config::LayerType layer)
{
  switch (layer)
  {
  case Config::LayerType::Base:
    return DOLConfigOverrideNone;
  case Config::LayerType::GlobalGame:
  case Config::LayerType::LocalGame:
    return DOLConfigOverrideGame;
  default:
    return DOLConfigOverrideAuto;
  }
}

template <typename T>
static DOLConfigOverride OverrideFor(const Config::Info<T>& info)
{
  return OverrideForLayer(Config::GetActiveLayerForConfig(info));
}

// A clock and its enable key: the first one overridden decides the badge.
static DOLConfigOverride ClockOverride(const Config::Info<float>& clock,
                                       const Config::Info<bool>& enable)
{
  const DOLConfigOverride clockOverride = OverrideFor(clock);
  return clockOverride != DOLConfigOverrideNone ? clockOverride : OverrideFor(enable);
}

namespace
{
// A config layer with nothing on disk behind it: the tests' stand-in for a game INI layer.
class InMemoryLayerLoader final : public Config::ConfigLayerLoader
{
public:
  explicit InMemoryLayerLoader(Config::LayerType layer) : ConfigLayerLoader(layer) {}
  void Load(Config::Layer*) override {}
  void Save(Config::Layer*) override {}
};
}  // namespace

+ (void)addTestGameLayerWithEfbScale:(NSInteger)scale
{
  if (Config::GetLayer(Config::LayerType::LocalGame))
    return;
  Config::AddLayer(std::make_unique<InMemoryLayerLoader>(Config::LayerType::LocalGame));
  Config::Set(Config::LayerType::LocalGame, Config::GFX_EFB_SCALE, (int)scale);
  Config::Set(Config::LayerType::LocalGame, Config::MAIN_OVERCLOCK_ENABLE, true);
}
+ (void)addTestGameLayerWithAudioVolume:(NSInteger)percent
{
  if (Config::GetLayer(Config::LayerType::LocalGame))
    return;
  Config::AddLayer(std::make_unique<InMemoryLayerLoader>(Config::LayerType::LocalGame));
  Config::Set(Config::LayerType::LocalGame, Config::MAIN_AUDIO_VOLUME, (int)percent);
}
+ (void)setMainEmulationSpeedCurrentRunForTesting:(NSInteger)percent
{
  Config::SetCurrent(Config::MAIN_EMULATION_SPEED, percent / 100.0f);
}
+ (void)setAudioMuteOnDisabledSpeedLimitCurrentRunForTesting:(BOOL)enabled
{
  Config::SetCurrent(Config::MAIN_AUDIO_MUTE_ON_DISABLED_SPEED_LIMIT, (bool)enabled);
}
+ (void)endRunForTesting
{
  Config::ClearCurrentRunLayer();
  // Clearing alone leaves cached values in place; BootManager::RestoreConfig goes on to remove
  // layers, which is what invalidates them.
  Config::OnConfigChanged();
}
+ (void)removeTestGameLayer
{
  Config::RemoveLayer(Config::LayerType::LocalGame);
}
+ (void)setEFBPrewarmCurrentRunForTesting:(BOOL)enabled
{
  Config::SetCurrent(Config::GFX_EFB_PREWARM, (bool)enabled);
}
+ (void)setMainCpuCoreCurrentRunForTesting:(NSInteger)core
{
  if (Config::GetLayer(Config::LayerType::CurrentRun))
    Config::Set(Config::LayerType::CurrentRun, Config::MAIN_CPU_CORE, (PowerPC::CPUCore)core);
}

// SetBaseOrCurrent would write an overridden key to the transient run layer.
// Match PerformanceTuningFlag.rawValue so the live pane can disable these edits.
// Clock controls check their own override state. Live cache toggles still need this guard.
+ (NSSet<NSString*>*)overriddenTuningFlags
{
  NSMutableSet<NSString*>* flags = [NSMutableSet set];
  // Pausing enables CPU stepping. IsRunning stays true while GetState reports Paused.
  if (!Core::IsRunning(Core::System::GetInstance()))
    return flags;
  const auto check = [flags](NSString* key, const auto& info) {
    if (OverrideFor(info) != DOLConfigOverrideNone)
      [flags addObject:key];
  };
  check(@"mmu", Config::MAIN_MMU);
  check(@"pauseOnPanic", Config::MAIN_PAUSE_ON_PANIC);
  check(@"writeBackCache", Config::MAIN_ACCURATE_CPU_CACHE);
  check(@"disableICache", Config::MAIN_DISABLE_ICACHE);
  check(@"syncOnSkipIdle", Config::MAIN_SYNC_ON_SKIP_IDLE);
  check(@"stallMetrics", Config::MAIN_STALL_METRICS);
  check(@"frameHitchTiming", Config::MAIN_FRAME_HITCH_TIMING);
  check(@"lowDCBZ", Config::MAIN_LOW_DCBZ_HACK);
  check(@"cachedInterpreterPrefetch", Config::MAIN_CACHED_INTERPRETER_PREFETCH);
  check(@"neonTextureDecode", Config::GFX_HACK_NEON_TEXTURE_DECODE);
  check(@"relaxedIdleDetection", Config::MAIN_RELAXED_IDLE_DETECTION);
  check(@"fastForwardCtrIdle", Config::MAIN_FAST_FORWARD_CTR_IDLE);
  check(@"cirPicLoadStore", Config::MAIN_CIR_PIC_LOADSTORE);
  check(@"cirSpecializedOps", Config::MAIN_CIR_SPECIALIZED_OPS);
  check(@"cirSpecializedOpsValidate", Config::MAIN_CIR_SPECIALIZED_OPS_VALIDATE);
  check(@"cirSpecializedFpLs", Config::MAIN_CIR_SPECIALIZED_FP_LS);
  check(@"cirSpecializedPsq", Config::MAIN_CIR_SPECIALIZED_PSQ);
  check(@"cirSpecializedFpArith", Config::MAIN_CIR_SPECIALIZED_FP_ARITH);
  check(@"cirMicroOpFusion", Config::MAIN_CIR_MICROOP_FUSION);
  check(@"cirMicroOpFusionValidate", Config::MAIN_CIR_MICROOP_FUSION_VALIDATE);
  check(@"cirDeadFlagElim", Config::MAIN_CIR_DEAD_FLAG_ELIM);
  check(@"cirDeadFlagElimValidate", Config::MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE);
  check(@"cirDeadFprfElim", Config::MAIN_CIR_DEAD_FPRF_ELIM);
  check(@"cirDeadFprfElimValidate", Config::MAIN_CIR_DEAD_FPRF_ELIM_VALIDATE);
  check(@"cirPsqFastPath", Config::MAIN_CIR_PSQ_FASTPATH);
  check(@"cirPsqFastPathValidate", Config::MAIN_CIR_PSQ_FASTPATH_VALIDATE);
  check(@"cirStoreLoopFF", Config::MAIN_CIR_STORE_LOOP_FF);
  check(@"cirStoreLoopFFValidate", Config::MAIN_CIR_STORE_LOOP_FF_VALIDATE);
  check(@"cirQuantizedStores", Config::MAIN_CIR_QUANTIZED_STORES);
  check(@"cirQuantizedLoads", Config::MAIN_CIR_QUANTIZED_LOADS);
  check(@"cirPollCounters", Config::MAIN_CIR_POLL_COUNTERS);
  check(@"cirLoadCompareFusion", Config::MAIN_CIR_LOAD_COMPARE_FUSION);
  check(@"cirNarrowLoadFusion", Config::MAIN_CIR_NARROW_LOAD_FUSION);
  check(@"cirCompareReturnFusion", Config::MAIN_CIR_COMPARE_RETURN_FUSION);
  check(@"cirUnsignedLoadFusion", Config::MAIN_CIR_UNSIGNED_LOAD_FUSION);
  check(@"cirIndexedReturnFusion", Config::MAIN_CIR_INDEXED_RETURN_FUSION);
  check(@"cirOrderedLoadFusion", Config::MAIN_CIR_ORDERED_LOAD_FUSION);
  check(@"cirSignedRegisterFusion", Config::MAIN_CIR_SIGNED_REGISTER_FUSION);
  check(@"cirSkipCacheHints", Config::MAIN_CIR_SKIP_CACHE_HINTS);
  check(@"cirPsqAddressFusion", Config::MAIN_CIR_PSQ_ADDRESS_FUSION);
  check(@"cirMatrixLoads", Config::MAIN_CIR_MATRIX_LOADS);
  check(@"cirRegisterBursts", Config::MAIN_CIR_REGISTER_BURSTS);
  check(@"cirCacheLoopFF", Config::MAIN_CIR_CACHE_LOOP_FF);
  check(@"cirCacheLoopFFValidate", Config::MAIN_CIR_CACHE_LOOP_FF_VALIDATE);
  check(@"cirIrConstFusion", Config::MAIN_CIR_IR_CONST_FUSION);
  check(@"cirIrConstFusionValidate", Config::MAIN_CIR_IR_CONST_FUSION_VALIDATE);
  check(@"cirPsNeon", Config::MAIN_CIR_PS_NEON);
  check(@"cirPsNeonValidate", Config::MAIN_CIR_PS_NEON_VALIDATE);
  check(@"cirIrMicroOpFusion", Config::MAIN_CIR_IR_MICROOP_FUSION);
  check(@"cirIrMicroOpFusionValidate", Config::MAIN_CIR_IR_MICROOP_FUSION_VALIDATE);
  check(@"cirIrDeadFlagElim", Config::MAIN_CIR_IR_DEAD_FLAG_ELIM);
  check(@"cirIrDeadFlagElimValidate", Config::MAIN_CIR_IR_DEAD_FLAG_ELIM_VALIDATE);
  check(@"cirIrPicLoadStoreValidate", Config::MAIN_CIR_IR_PIC_LOADSTORE_VALIDATE);
  check(@"cirIrSpecializedOpsValidate", Config::MAIN_CIR_IR_SPECIALIZED_OPS_VALIDATE);
  check(@"cirBlockLinking", Config::MAIN_CIR_BLOCK_LINKING);
  check(@"cirBlockLinkingValidate", Config::MAIN_CIR_BLOCK_LINKING_VALIDATE);
  check(@"cirDynLinking", Config::MAIN_CIR_DYN_LINKING);
  return flags;
}

+ (DOLConfigOverride)efbScaleOverride
{
  return OverrideFor(Config::GFX_EFB_SCALE);
}
+ (DOLConfigOverride)overclockOverride
{
  return ClockOverride(Config::MAIN_OVERCLOCK, Config::MAIN_OVERCLOCK_ENABLE);
}
+ (DOLConfigOverride)viOverclockOverride
{
  return ClockOverride(Config::MAIN_VI_OVERCLOCK, Config::MAIN_VI_OVERCLOCK_ENABLE);
}
// Maximum Internal Resolution supported by backend/device
+ (NSInteger)gfxEfbMaxScale
{
  return (NSInteger)Config::Get(Config::GFX_MAX_EFB_SCALE);
}
// Widescreen Hack
+ (BOOL)gfxWidescreenHack
{
  return Config::Get(Config::GFX_WIDESCREEN_HACK);
}
+ (void)setGfxWidescreenHack:(BOOL)enabled
{
  SetPlayerChoice(Config::GFX_WIDESCREEN_HACK, (bool)enabled);
}
// Disable Fog
+ (BOOL)gfxDisableFog
{
  return Config::Get(Config::GFX_DISABLE_FOG);
}
+ (void)setGfxDisableFog:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_DISABLE_FOG, (bool)enabled);
}
+ (BOOL)gfxEnableGPUTextureDecoding
{
  return Config::Get(Config::GFX_ENABLE_GPU_TEXTURE_DECODING);
}
+ (void)setGfxEnableGPUTextureDecoding:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENABLE_GPU_TEXTURE_DECODING, (bool)enabled);
}

+ (BOOL)gfxAsyncPresent
{
  return Config::Get(Config::GFX_ASYNC_PRESENT);
}
+ (void)setGfxAsyncPresent:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ASYNC_PRESENT, (bool)enabled);
}

+ (NSInteger)gfxShaderCompilationMode
{
  return (NSInteger)Config::Get(Config::GFX_SHADER_COMPILATION_MODE);
}
+ (void)setGfxShaderCompilationMode:(NSInteger)mode
{
  Config::SetBaseOrCurrent(Config::GFX_SHADER_COMPILATION_MODE, (ShaderCompilationMode)mode);
}
+ (BOOL)gfxWaitForShadersBeforeStarting
{
  return Config::Get(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING);
}
+ (void)setGfxWaitForShadersBeforeStarting:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, (bool)enabled);
}
+ (BOOL)gfxEFBPrewarm
{
  return Config::Get(Config::GFX_EFB_PREWARM);
}
+ (void)setGfxEFBPrewarm:(BOOL)enabled
{
  SetPlayerChoice(Config::GFX_EFB_PREWARM, (bool)enabled);
}

// Controllers
+ (BOOL)mainBackgroundInput
{
  return Config::Get(Config::MAIN_INPUT_BACKGROUND_INPUT);
}
+ (void)setMainBackgroundInput:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_INPUT_BACKGROUND_INPUT, (bool)enabled);
}
+ (BOOL)connectWiimotesForControllerInterface
{
  return Config::Get(Config::MAIN_CONNECT_WIIMOTES_FOR_CONTROLLER_INTERFACE);
}
+ (void)setConnectWiimotesForControllerInterface:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CONNECT_WIIMOTES_FOR_CONTROLLER_INTERFACE, (bool)enabled);
}

// Controllers > Types
// NOTE: these accessors take a ONE-based port/index from the UI, but Config::GetInfoForSIDevice /
// GetInfoForWiimoteSource index a ZERO-based static array with NO bounds check. Passing the 1-based
// value straight through read SIDevice[1..4]/Wiimote[1..4] — off by one (e.g. "Wiimote 4" hit the
// Balance Board at index 4) — and for SI (array size 4) port 4 was an OUT-OF-BOUNDS read that
// returned a garbage Info& whose cache mutex was junk → `lock_shared` EINVAL → crash in
// Settings > Controllers. Convert to 0-based + bounds-guard.
+ (NSInteger)gcPortDeviceForPort:(NSInteger)portOneBased
{
  const int ch = (int)portOneBased - 1;  // SIDevice channels are 0..3
  if (ch < 0 || ch > 3)
    return (NSInteger)SerialInterface::SIDEVICE_NONE;
  return (NSInteger)Config::Get(Config::GetInfoForSIDevice(ch));
}
+ (void)setGCPortDeviceForPort:(NSInteger)portOneBased device:(NSInteger)device
{
  const int ch = (int)portOneBased - 1;
  if (ch < 0 || ch > 3)
    return;
  Config::SetBaseOrCurrent(Config::GetInfoForSIDevice(ch), (SerialInterface::SIDevices)device);
}
+ (NSInteger)wiimoteSourceForIndex:(NSInteger)indexOneBased
{
  const int idx = (int)indexOneBased - 1;  // wiimote sources are 0..3 (index 4 = Balance Board)
  if (idx < 0 || idx > 3)
    return 0;  // 0 = WiimoteSource::None
  return (NSInteger)Config::Get(Config::GetInfoForWiimoteSource(idx));
}
+ (void)setWiimoteSourceForIndex:(NSInteger)indexOneBased source:(NSInteger)source
{
  const int idx = (int)indexOneBased - 1;
  if (idx < 0 || idx > 3)
    return;
  Config::SetBaseOrCurrent(Config::GetInfoForWiimoteSource(idx), (WiimoteSource)source);
}

// Debug
+ (BOOL)mainFastmem
{
  return Config::Get(Config::MAIN_FASTMEM);
}
+ (void)setMainFastmem:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_FASTMEM, (bool)enabled);
}
+ (BOOL)mainSyncOnSkipIdle
{
  return Config::Get(Config::MAIN_SYNC_ON_SKIP_IDLE);
}
+ (void)setMainSyncOnSkipIdle:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_SYNC_ON_SKIP_IDLE, (bool)enabled);
}

// Idle loop detection / fast-forward toggles
+ (BOOL)mainRelaxedIdleDetection
{
  return Config::Get(Config::MAIN_RELAXED_IDLE_DETECTION);
}
+ (void)setMainRelaxedIdleDetection:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_RELAXED_IDLE_DETECTION, (bool)enabled);
}
+ (BOOL)mainFastForwardCtrIdle
{
  return Config::Get(Config::MAIN_FAST_FORWARD_CTR_IDLE);
}
+ (void)setMainFastForwardCtrIdle:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_FAST_FORWARD_CTR_IDLE, (bool)enabled);
}

// Config > General
+ (BOOL)mainCpuThread
{
  return Config::Get(Config::MAIN_CPU_THREAD);
}
+ (void)setMainCpuThread:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CPU_THREAD, (bool)enabled);
}
+ (BOOL)mainEnableCheats
{
  return Config::Get(Config::MAIN_ENABLE_CHEATS);
}
+ (void)setMainEnableCheats:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_ENABLE_CHEATS, (bool)enabled);
}
+ (BOOL)mainOverrideRegionSettings
{
  return Config::Get(Config::MAIN_OVERRIDE_REGION_SETTINGS);
}
+ (void)setMainOverrideRegionSettings:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_OVERRIDE_REGION_SETTINGS, (bool)enabled);
}
+ (NSString*)mainDefaultISO
{
  return @(Config::Get(Config::MAIN_DEFAULT_ISO).c_str());
}

+ (NSString*)defaultISOSelectionPath
{
  return ICubeDefaultISOSelectionPath();
}
+ (BOOL)defaultISOSelectionIsAvailable
{
  return ICubeDefaultISOUsable(ICubeDefaultISOSelectionPath());
}

+ (void)migrateLegacyDefaultISO
{
  const std::string legacy = Config::GetBase(Config::MAIN_DEFAULT_ISO);
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  if (![defaults objectForKey:ICubeDefaultISOSelectionKey])
  {
    // One-time migration only. A foreign install's absolute path must never become this device's
    // selection, even if a synced Dolphin.ini later brings it back. Empty records mark completion.
    NSString* path = @(legacy.c_str());
    NSString* resolved = path.stringByResolvingSymlinksInPath.stringByStandardizingPath;
    if ([resolved hasPrefix:[ICubeDefaultISOHome() stringByAppendingString:@"/"]] &&
        ICubeDefaultISOUsable(resolved))
      ICubeStoreDefaultISO(resolved);
    else
      [defaults setObject:@{} forKey:ICubeDefaultISOSelectionKey];
  }
  if (!legacy.empty())
  {
    Config::DeleteKey(Config::LayerType::Base, Config::MAIN_DEFAULT_ISO);
    Config::Save();  // Remove the absolute path before user-data sync starts.
  }
}

+ (BOOL)setMainDefaultISO:(NSString*)path
{
  if (!ICubeDefaultISOUsable(path))
    return NO;  // A failed selection preserves the current choice.
  [self migrateLegacyDefaultISO];
  ICubeStoreDefaultISO(path);
  Config::SetCurrent(Config::MAIN_DEFAULT_ISO,
                     std::string(ICubeDefaultISOSelectionPath().UTF8String));
  return YES;
}

+ (void)clearMainDefaultISO
{
  [NSUserDefaults.standardUserDefaults setObject:@{} forKey:ICubeDefaultISOSelectionKey];
  Config::SetCurrent(Config::MAIN_DEFAULT_ISO, std::string{});
  Config::DeleteKey(Config::LayerType::Base, Config::MAIN_DEFAULT_ISO);
  Config::Save();
}

+ (BOOL)prepareDefaultISOForBoot
{
  [self migrateLegacyDefaultISO];
  NSString* path = ICubeDefaultISOSelectionPath();
  const bool available = path.length == 0 || ICubeDefaultISOUsable(path);
  // Never hand the core an unavailable or imported sandbox-absolute path. Preserve the local
  // choice so Settings can explain its absence and the user can select its new location or clear.
  Config::SetCurrent(Config::MAIN_DEFAULT_ISO, std::string(available ? path.UTF8String : ""));
  return available;
}

+ (BOOL)mainAutoDiscChange
{
  return Config::Get(Config::MAIN_AUTO_DISC_CHANGE);
}
+ (void)setMainAutoDiscChange:(BOOL)enabled
{
  Config::SetBase(Config::MAIN_AUTO_DISC_CHANGE, (bool)enabled);
}
+ (BOOL)mainFastDiscSpeed
{
  return Config::Get(Config::MAIN_FAST_DISC_SPEED);
}
+ (void)setMainFastDiscSpeed:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_FAST_DISC_SPEED, (bool)enabled);
}
+ (BOOL)mainDSPThread
{
  return Config::Get(Config::MAIN_DSP_THREAD);
}
+ (void)setMainDSPThread:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_DSP_THREAD, (bool)enabled);
}
+ (NSInteger)defaultFallbackRegion
{
  return (NSInteger)Config::GetDefaultRegion();
}
+ (NSInteger)mainFallbackRegion
{
  return (NSInteger)Config::Get(Config::MAIN_FALLBACK_REGION);
}
+ (void)setMainFallbackRegion:(NSInteger)regionRaw
{
  Config::SetBaseOrCurrent(Config::MAIN_FALLBACK_REGION, (DiscIO::Region)regionRaw);
}
+ (NSInteger)mainEmulationSpeedPercent
{
  float v = Config::Get(Config::MAIN_EMULATION_SPEED);
  return (NSInteger)lroundf(v * 100.0f);
}
+ (void)setMainEmulationSpeedPercent:(NSInteger)percent
{
  float v = (percent <= 0 ? 0.0f : ((float)percent) / 100.0f);
  // While fast-forwarding, the run's copy is the fast-forward speed: leave it in place.
  SetPlayerChoice(Config::MAIN_EMULATION_SPEED, v, [TVEmulationBridge isFastForwardEnabled]);
}

// Controllers > Touchscreen (iOS)
//
// SetBaseOrCurrent wrote CurrentRun whenever any layer above Base had the key: in game, a per-game
// value made a change vanish at game end without saying so, and after the game (CurrentRun is
// only cleared at the next boot) the leftover copy shadowed the value just written.

// The running title has its own value for the setting: a write then belongs to this game only.
static bool IsGameOverride(const Config::Location& location)
{
  return Core::IsRunning(Core::System::GetInstance()) &&
         Config::GetActiveLayerForConfig(location) != Config::LayerType::Base;
}

+ (float)mainTouchPadOpacity
{
  return Config::Get(Config::MAIN_TOUCH_PAD_OPACITY);
}
+ (void)setMainTouchPadOpacity:(float)opacity
{
  if (IsGameOverride(Config::MAIN_TOUCH_PAD_OPACITY.GetLocation()))
  {
    Config::SetCurrent(Config::MAIN_TOUCH_PAD_OPACITY, opacity);
    return;
  }
  Config::SetBase(Config::MAIN_TOUCH_PAD_OPACITY, opacity);
  if (HasCurrentRunLayer())
    Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_TOUCH_PAD_OPACITY);
}
+ (NSInteger)mainTouchPadIRMode
{
  return (NSInteger)Config::Get(Config::MAIN_TOUCH_PAD_IR_MODE);
}
+ (void)setMainTouchPadIRMode:(NSInteger)mode
{
  if (IsGameOverride(Config::MAIN_TOUCH_PAD_IR_MODE.GetLocation()))
  {
    Config::SetCurrent(Config::MAIN_TOUCH_PAD_IR_MODE, static_cast<int>(mode));
    return;
  }
  Config::SetBase(Config::MAIN_TOUCH_PAD_IR_MODE, static_cast<int>(mode));
  if (HasCurrentRunLayer())
    Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_TOUCH_PAD_IR_MODE);
}
+ (BOOL)isMainTouchPadOpacityGameOverride
{
  return IsGameOverride(Config::MAIN_TOUCH_PAD_OPACITY.GetLocation()) ? YES : NO;
}
+ (BOOL)isMainTouchPadIRModeGameOverride
{
  return IsGameOverride(Config::MAIN_TOUCH_PAD_IR_MODE.GetLocation()) ? YES : NO;
}

// Config > Advanced
+ (NSInteger)mainCpuCore
{
  return (NSInteger)Config::Get(Config::MAIN_CPU_CORE);
}
+ (NSInteger)mainCpuCoreBase
{
  return (NSInteger)Config::GetBase(Config::MAIN_CPU_CORE);
}
+ (void)setMainCpuCore:(NSInteger)core
{
  INFO_LOG_FMT(POWERPC, "DOLConfigBridge.setMainCpuCore({})", (int)core);
  // A jitless boot puts the Cached Interpreter on CurrentRun (EmulationCoordinator) for the whole
  // run. While a game was loaded (pause menu > Performance), SetBaseOrCurrent therefore wrote the
  // choice to CurrentRun: it read back as applied, and it was gone when the game ended. The engine
  // is read only at boot, so the choice always goes to Base. Outside a game any CurrentRun copy
  // goes too, so it cannot shadow the value just written.
  Config::SetBase(Config::MAIN_CPU_CORE, (PowerPC::CPUCore)core);
  if (!Core::IsRunning(Core::System::GetInstance()) && HasCurrentRunLayer())
    Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_CPU_CORE);
  // CPU core is a structural, low-frequency setting and the user A/Bs it often (e.g. the
  // experimental IR core). Persist immediately so the choice survives a relaunch even
  // without a background flush. (See flushSettingsToDisk for the general save-on-background.)
  Config::Save();
}
+ (BOOL)mainMMU
{
  return Config::Get(Config::MAIN_MMU);
}
+ (void)setMainMMU:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_MMU, (bool)enabled);
}
+ (BOOL)mainPauseOnPanic
{
  return Config::Get(Config::MAIN_PAUSE_ON_PANIC);
}
+ (void)setMainPauseOnPanic:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_PAUSE_ON_PANIC, (bool)enabled);
}
+ (BOOL)mainAccurateCpuCache
{
  return Config::Get(Config::MAIN_ACCURATE_CPU_CACHE);
}
+ (void)setMainAccurateCpuCache:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_ACCURATE_CPU_CACHE, (bool)enabled);
}
+ (BOOL)mainDisableICache
{
  return Config::Get(Config::MAIN_DISABLE_ICACHE);
}
+ (void)setMainDisableICache:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_DISABLE_ICACHE, (bool)enabled);
}
// Cached Interpreter: block linking toggle

+ (BOOL)mainLowDCBZHack
{
  return Config::Get(Config::MAIN_LOW_DCBZ_HACK);
}
+ (void)setMainLowDCBZHack:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_LOW_DCBZ_HACK, (bool)enabled);
  // Bug 2: flush Base layer to disk immediately so the toggle round-trips across a
  // full app relaunch (mirrors the DSU setters). When not emulating, SetBaseOrCurrent
  // writes Base; Config::Save() persists Base to the INI. Harmless while emulating
  // (writes CurrentRun, Save() is a no-op for that key).
  Config::Save();
}

// Cached Interpreter: fast FP paths (experimental)
+ (BOOL)mainFpFast
{
  return Config::Get(Config::MAIN_FP_FAST);
}
+ (void)setMainFpFast:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_FP_FAST, (bool)enabled);
  // Bug 2: flush Base layer to disk immediately so the toggle round-trips across a
  // full app relaunch (mirrors the DSU setters). See setMainLowDCBZHack above.
  Config::Save();
}
// Cached Interpreter: Apple-Silicon hot-loop software-prefetch (default on; A/B toggle)
+ (BOOL)mainCachedInterpreterPrefetch
{
  return Config::Get(Config::MAIN_CACHED_INTERPRETER_PREFETCH);
}
+ (void)setMainCachedInterpreterPrefetch:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CACHED_INTERPRETER_PREFETCH, (bool)enabled);
}
+ (BOOL)cirPicLoadStore
{
  return Config::Get(Config::MAIN_CIR_PIC_LOADSTORE);
}
+ (void)setCirPicLoadStore:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_PIC_LOADSTORE, (bool)enabled);
}
+ (BOOL)cirSpecializedOps
{
  return Config::Get(Config::MAIN_CIR_SPECIALIZED_OPS);
}
+ (void)setCirSpecializedOps:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_SPECIALIZED_OPS, (bool)enabled);
}
+ (BOOL)cirSpecializedOpsValidate
{
  return Config::Get(Config::MAIN_CIR_SPECIALIZED_OPS_VALIDATE);
}
+ (void)setCirSpecializedOpsValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_SPECIALIZED_OPS_VALIDATE, (bool)enabled);
}
+ (BOOL)cirSpecializedFpLs
{
  return Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_LS);
}
+ (void)setCirSpecializedFpLs:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_SPECIALIZED_FP_LS, (bool)enabled);
}
+ (BOOL)cirSpecializedFpArith
{
  return Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_ARITH);
}
+ (void)setCirSpecializedFpArith:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_SPECIALIZED_FP_ARITH, (bool)enabled);
}
+ (BOOL)cirSpecializedPsq
{
  return Config::Get(Config::MAIN_CIR_SPECIALIZED_PSQ);
}
+ (void)setCirSpecializedPsq:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_SPECIALIZED_PSQ, (bool)enabled);
}
+ (BOOL)cirMicroOpFusion
{
  return Config::Get(Config::MAIN_CIR_MICROOP_FUSION);
}
+ (void)setCirMicroOpFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_MICROOP_FUSION, (bool)enabled);
}
+ (BOOL)cirMicroOpFusionValidate
{
  return Config::Get(Config::MAIN_CIR_MICROOP_FUSION_VALIDATE);
}
+ (void)setCirMicroOpFusionValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_MICROOP_FUSION_VALIDATE, (bool)enabled);
}
+ (BOOL)cirDeadFlagElim
{
  return Config::Get(Config::MAIN_CIR_DEAD_FLAG_ELIM);
}
+ (void)setCirDeadFlagElim:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_DEAD_FLAG_ELIM, (bool)enabled);
}
+ (BOOL)cirDeadFlagElimValidate
{
  return Config::Get(Config::MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE);
}
+ (void)setCirDeadFlagElimValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE, (bool)enabled);
}
+ (BOOL)cirDeadFprfElim
{
  return Config::Get(Config::MAIN_CIR_DEAD_FPRF_ELIM);
}
+ (void)setCirDeadFprfElim:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_DEAD_FPRF_ELIM, (bool)enabled);
}
+ (BOOL)cirDeadFprfElimValidate
{
  return Config::Get(Config::MAIN_CIR_DEAD_FPRF_ELIM_VALIDATE);
}
+ (void)setCirDeadFprfElimValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_DEAD_FPRF_ELIM_VALIDATE, (bool)enabled);
}
+ (BOOL)cirPsqFastPath
{
  return Config::Get(Config::MAIN_CIR_PSQ_FASTPATH);
}
+ (void)setCirPsqFastPath:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_PSQ_FASTPATH, (bool)enabled);
}
+ (BOOL)cirPsqFastPathValidate
{
  return Config::Get(Config::MAIN_CIR_PSQ_FASTPATH_VALIDATE);
}
+ (void)setCirPsqFastPathValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_PSQ_FASTPATH_VALIDATE, (bool)enabled);
}
+ (BOOL)cirStoreLoopFF
{
  return Config::Get(Config::MAIN_CIR_STORE_LOOP_FF);
}
+ (void)setCirStoreLoopFF:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_STORE_LOOP_FF, (bool)enabled);
}
+ (BOOL)cirStoreLoopFFValidate
{
  return Config::Get(Config::MAIN_CIR_STORE_LOOP_FF_VALIDATE);
}
+ (void)setCirStoreLoopFFValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_STORE_LOOP_FF_VALIDATE, (bool)enabled);
}
+ (BOOL)cirCacheLoopFF
{
  return Config::Get(Config::MAIN_CIR_CACHE_LOOP_FF);
}
+ (void)setCirCacheLoopFF:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_CACHE_LOOP_FF, (bool)enabled);
}
+ (BOOL)cirCacheLoopFFValidate
{
  return Config::Get(Config::MAIN_CIR_CACHE_LOOP_FF_VALIDATE);
}
+ (void)setCirCacheLoopFFValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_CACHE_LOOP_FF_VALIDATE, (bool)enabled);
}
+ (BOOL)cirIrConstFusion
{
  return Config::Get(Config::MAIN_CIR_IR_CONST_FUSION);
}
+ (void)setCirIrConstFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_CONST_FUSION, (bool)enabled);
}
+ (BOOL)cirIrConstFusionValidate
{
  return Config::Get(Config::MAIN_CIR_IR_CONST_FUSION_VALIDATE);
}
+ (void)setCirIrConstFusionValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_CONST_FUSION_VALIDATE, (bool)enabled);
}
+ (BOOL)cirPsNeon
{
  return Config::Get(Config::MAIN_CIR_PS_NEON);
}
+ (void)setCirPsNeon:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_PS_NEON, (bool)enabled);
}
+ (BOOL)cirPsNeonValidate
{
  return Config::Get(Config::MAIN_CIR_PS_NEON_VALIDATE);
}
+ (void)setCirPsNeonValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_PS_NEON_VALIDATE, (bool)enabled);
}
+ (BOOL)cirIrMicroOpFusion
{
  return Config::Get(Config::MAIN_CIR_IR_MICROOP_FUSION);
}
+ (void)setCirIrMicroOpFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_MICROOP_FUSION, (bool)enabled);
}
+ (BOOL)cirIrMicroOpFusionValidate
{
  return Config::Get(Config::MAIN_CIR_IR_MICROOP_FUSION_VALIDATE);
}
+ (void)setCirIrMicroOpFusionValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_MICROOP_FUSION_VALIDATE, (bool)enabled);
}
+ (BOOL)cirIrDeadFlagElim
{
  return Config::Get(Config::MAIN_CIR_IR_DEAD_FLAG_ELIM);
}
+ (void)setCirIrDeadFlagElim:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_DEAD_FLAG_ELIM, (bool)enabled);
}
+ (BOOL)cirIrDeadFlagElimValidate
{
  return Config::Get(Config::MAIN_CIR_IR_DEAD_FLAG_ELIM_VALIDATE);
}
+ (void)setCirIrDeadFlagElimValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_DEAD_FLAG_ELIM_VALIDATE, (bool)enabled);
}
+ (BOOL)cirIrPicLoadStoreValidate
{
  return Config::Get(Config::MAIN_CIR_IR_PIC_LOADSTORE_VALIDATE);
}
+ (void)setCirIrPicLoadStoreValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_PIC_LOADSTORE_VALIDATE, (bool)enabled);
}
+ (BOOL)cirIrSpecializedOpsValidate
{
  return Config::Get(Config::MAIN_CIR_IR_SPECIALIZED_OPS_VALIDATE);
}
+ (void)setCirIrSpecializedOpsValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_IR_SPECIALIZED_OPS_VALIDATE, (bool)enabled);
}
+ (BOOL)cirBlockLinking
{
  return Config::Get(Config::MAIN_CIR_BLOCK_LINKING);
}
+ (void)setCirBlockLinking:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_BLOCK_LINKING, (bool)enabled);
}
+ (BOOL)cirBlockLinkingValidate
{
  return Config::Get(Config::MAIN_CIR_BLOCK_LINKING_VALIDATE);
}
+ (void)setCirBlockLinkingValidate:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_BLOCK_LINKING_VALIDATE, (bool)enabled);
}
+ (BOOL)cirDynLinking
{
  return Config::Get(Config::MAIN_CIR_DYN_LINKING);
}
+ (void)setCirDynLinking:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_DYN_LINKING, (bool)enabled);
}
+ (BOOL)cirMemMicroOps
{
  return Config::Get(Config::MAIN_CIR_MEM_MICROOPS);
}
+ (void)setCirMemMicroOps:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_MEM_MICROOPS, (bool)enabled);
}
+ (BOOL)cirRecordChaining
{
  return Config::Get(Config::MAIN_CIR_RECORD_CHAINING);
}
+ (void)setCirRecordChaining:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_RECORD_CHAINING, (bool)enabled);
}
+ (BOOL)cirLongBlocks
{
  return Config::Get(Config::MAIN_CIR_LONG_BLOCKS);
}
+ (void)setCirLongBlocks:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_LONG_BLOCKS, (bool)enabled);
}
+ (BOOL)cirQuantizedStores
{
  return Config::Get(Config::MAIN_CIR_QUANTIZED_STORES);
}
+ (void)setCirQuantizedStores:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_QUANTIZED_STORES, (bool)enabled);
}
+ (BOOL)cirQuantizedLoads
{
  return Config::Get(Config::MAIN_CIR_QUANTIZED_LOADS);
}
+ (void)setCirQuantizedLoads:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_QUANTIZED_LOADS, (bool)enabled);
}
+ (BOOL)cirPollCounters
{
  return Config::Get(Config::MAIN_CIR_POLL_COUNTERS);
}
+ (void)setCirPollCounters:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_POLL_COUNTERS, (bool)enabled);
}
+ (BOOL)cirLoadCompareFusion
{
  return Config::Get(Config::MAIN_CIR_LOAD_COMPARE_FUSION);
}
+ (void)setCirLoadCompareFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_LOAD_COMPARE_FUSION, (bool)enabled);
}
+ (BOOL)cirNarrowLoadFusion
{
  return Config::Get(Config::MAIN_CIR_NARROW_LOAD_FUSION);
}
+ (void)setCirNarrowLoadFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_NARROW_LOAD_FUSION, (bool)enabled);
}
+ (BOOL)cirCompareReturnFusion
{
  return Config::Get(Config::MAIN_CIR_COMPARE_RETURN_FUSION);
}
+ (void)setCirCompareReturnFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_COMPARE_RETURN_FUSION, (bool)enabled);
}
+ (BOOL)cirUnsignedLoadFusion
{
  return Config::Get(Config::MAIN_CIR_UNSIGNED_LOAD_FUSION);
}
+ (void)setCirUnsignedLoadFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_UNSIGNED_LOAD_FUSION, (bool)enabled);
}
+ (BOOL)cirIndexedReturnFusion
{
  return Config::Get(Config::MAIN_CIR_INDEXED_RETURN_FUSION);
}
+ (void)setCirIndexedReturnFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_INDEXED_RETURN_FUSION, (bool)enabled);
}
+ (BOOL)cirOrderedLoadFusion
{
  return Config::Get(Config::MAIN_CIR_ORDERED_LOAD_FUSION);
}
+ (void)setCirOrderedLoadFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_ORDERED_LOAD_FUSION, (bool)enabled);
}
+ (BOOL)cirSignedRegisterFusion
{
  return Config::Get(Config::MAIN_CIR_SIGNED_REGISTER_FUSION);
}
+ (void)setCirSignedRegisterFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_SIGNED_REGISTER_FUSION, (bool)enabled);
}
+ (BOOL)cirSkipCacheHints
{
  return Config::Get(Config::MAIN_CIR_SKIP_CACHE_HINTS);
}
+ (void)setCirSkipCacheHints:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_SKIP_CACHE_HINTS, (bool)enabled);
}
+ (BOOL)cirPsqAddressFusion
{
  return Config::Get(Config::MAIN_CIR_PSQ_ADDRESS_FUSION);
}
+ (void)setCirPsqAddressFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_PSQ_ADDRESS_FUSION, (bool)enabled);
}
+ (BOOL)cirMatrixLoads
{
  return Config::Get(Config::MAIN_CIR_MATRIX_LOADS);
}
+ (void)setCirMatrixLoads:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_MATRIX_LOADS, (bool)enabled);
}
+ (BOOL)cirRegisterBursts
{
  return Config::Get(Config::MAIN_CIR_REGISTER_BURSTS);
}
+ (void)setCirRegisterBursts:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_REGISTER_BURSTS, (bool)enabled);
}
+ (BOOL)cirMicroPairs
{
  return Config::Get(Config::MAIN_CIR_MICRO_PAIRS);
}
+ (void)setCirMicroPairs:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_MICRO_PAIRS, (bool)enabled);
}
+ (BOOL)cirDynTargetCache
{
  return Config::Get(Config::MAIN_CIR_DYN_TARGET_CACHE);
}
+ (void)setCirDynTargetCache:(BOOL)v
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_DYN_TARGET_CACHE, (bool)v);
}
+ (BOOL)cirGatherPipeCopyFusion
{
  return Config::Get(Config::MAIN_CIR_GP_COPY_FUSION);
}
+ (void)setCirGatherPipeCopyFusion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CIR_GP_COPY_FUSION, (bool)enabled);
}
// Stall instrumentation: measures where the CPU thread waits (default ON; <0.5% overhead).
+ (BOOL)stallMetrics
{
  return Config::Get(Config::MAIN_STALL_METRICS);
}
+ (void)setStallMetrics:(BOOL)enabled
{
  SetPlayerChoice(Config::MAIN_STALL_METRICS, (bool)enabled);
}
+ (BOOL)frameHitchTiming
{
  return Config::Get(Config::MAIN_FRAME_HITCH_TIMING);
}
+ (void)setFrameHitchTiming:(BOOL)enabled
{
  SetPlayerChoice(Config::MAIN_FRAME_HITCH_TIMING, (bool)enabled);
}
// MANUAL CPU/VI clock setters: write the Base layer (resolver step #3 layer discipline). The
// adaptive clock controller writes these same keys on the CurrentRun layer directly via
// Config::SetCurrent (EmulationCoordinator.mm:484-489,584-593), NOT through these bridges, so
// flipping these to SetBase cannot disturb the auto path. With no auto controller active there is
// no CurrentRun entry, so reads return Base = identical to the prior SetBaseOrCurrent behavior.
+ (BOOL)mainOverclockEnable
{
  return Config::Get(Config::MAIN_OVERCLOCK_ENABLE);
}
+ (void)setMainOverclockEnable:(BOOL)enabled
{
  Config::SetBase(Config::MAIN_OVERCLOCK_ENABLE, (bool)enabled);
}
+ (NSInteger)mainOverclockPercent
{
  float v = Config::Get(Config::MAIN_OVERCLOCK);
  return (NSInteger)lroundf(v * 100.0f);
}
+ (void)setMainOverclockPercent:(NSInteger)percent
{
  float v = ((float)percent) / 100.0f;
  Config::SetBase(Config::MAIN_OVERCLOCK, v);
}
+ (BOOL)mainViOverclockEnable
{
  return Config::Get(Config::MAIN_VI_OVERCLOCK_ENABLE);
}
+ (void)setMainViOverclockEnable:(BOOL)enabled
{
  Config::SetBase(Config::MAIN_VI_OVERCLOCK_ENABLE, (bool)enabled);
}
+ (NSInteger)mainViOverclockPercent
{
  float v = Config::Get(Config::MAIN_VI_OVERCLOCK);
  return (NSInteger)lroundf(v * 100.0f);
}
+ (void)setMainViOverclockPercent:(NSInteger)percent
{
  float v = ((float)percent) / 100.0f;
  Config::SetBase(Config::MAIN_VI_OVERCLOCK, v);
}
+ (BOOL)mainOverclockEnableBase
{
  return Config::GetBase(Config::MAIN_OVERCLOCK_ENABLE);
}
+ (NSInteger)mainOverclockPercentBase
{
  return (NSInteger)lroundf(Config::GetBase(Config::MAIN_OVERCLOCK) * 100.0f);
}
+ (BOOL)mainViOverclockEnableBase
{
  return Config::GetBase(Config::MAIN_VI_OVERCLOCK_ENABLE);
}
+ (NSInteger)mainViOverclockPercentBase
{
  return (NSInteger)lroundf(Config::GetBase(Config::MAIN_VI_OVERCLOCK) * 100.0f);
}
+ (BOOL)mainRamOverrideEnable
{
  return Config::Get(Config::MAIN_RAM_OVERRIDE_ENABLE);
}
+ (void)setMainRamOverrideEnable:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_RAM_OVERRIDE_ENABLE, (bool)enabled);
}
+ (NSInteger)mainMem1SizeMB
{
  int bytes = Config::Get(Config::MAIN_MEM1_SIZE);
  return (NSInteger)(bytes / 0x100000);
}
+ (void)setMainMem1SizeMB:(NSInteger)mb
{
  Config::SetBaseOrCurrent(Config::MAIN_MEM1_SIZE, (int)mb * 0x100000);
}
+ (NSInteger)mainMem2SizeMB
{
  int bytes = Config::Get(Config::MAIN_MEM2_SIZE);
  return (NSInteger)(bytes / 0x100000);
}
+ (void)setMainMem2SizeMB:(NSInteger)mb
{
  Config::SetBaseOrCurrent(Config::MAIN_MEM2_SIZE, (int)mb * 0x100000);
}
+ (BOOL)mainCustomRtcEnable
{
  return Config::Get(Config::MAIN_CUSTOM_RTC_ENABLE);
}
+ (void)setMainCustomRtcEnable:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CUSTOM_RTC_ENABLE, (bool)enabled);
}
+ (NSInteger)mainCustomRtcValue
{
  double secs = Config::Get(Config::MAIN_CUSTOM_RTC_VALUE);
  return (NSInteger)llround(secs);
}
+ (void)setMainCustomRtcValue:(NSInteger)unixSeconds
{
  Config::SetBaseOrCurrent(Config::MAIN_CUSTOM_RTC_VALUE, (double)unixSeconds);
}

// Config > Interface
+ (BOOL)mainUseBuiltInTitleDatabase
{
  return Config::Get(Config::MAIN_USE_BUILT_IN_TITLE_DATABASE);
}
+ (void)setMainUseBuiltInTitleDatabase:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_USE_BUILT_IN_TITLE_DATABASE, (bool)enabled);
}
+ (BOOL)mainUseGameCovers
{
  return Config::Get(Config::MAIN_USE_GAME_COVERS);
}
+ (void)setMainUseGameCovers:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_USE_GAME_COVERS, (bool)enabled);
}
+ (BOOL)mainConfirmOnStop
{
  return Config::Get(Config::MAIN_CONFIRM_ON_STOP);
}
+ (void)setMainConfirmOnStop:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_CONFIRM_ON_STOP, (bool)enabled);
}
+ (BOOL)mainUsePanicHandlers
{
  return Config::Get(Config::MAIN_USE_PANIC_HANDLERS);
}
+ (void)setMainUsePanicHandlers:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_USE_PANIC_HANDLERS, (bool)enabled);
}
+ (BOOL)mainOSDMessages
{
  return Config::Get(Config::MAIN_OSD_MESSAGES);
}
+ (void)setMainOSDMessages:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_OSD_MESSAGES, (bool)enabled);
}

// Config > Audio
+ (NSArray<NSString*>*)audioBackends
{
  std::vector<std::string> v = AudioCommon::GetSoundBackends();
  NSMutableArray<NSString*>* arr = [NSMutableArray arrayWithCapacity:v.size()];
  for (const auto& s : v)
  {
    [arr addObject:[NSString stringWithUTF8String:s.c_str()]];
  }
  return arr;
}
+ (NSString*)audioBackend
{
  const std::string v = Config::Get(Config::MAIN_AUDIO_BACKEND);
  return [NSString stringWithUTF8String:v.c_str()];
}
+ (void)setAudioBackend:(NSString*)backend
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_BACKEND, std::string(backend.UTF8String));
}
+ (NSInteger)audioVolume
{
  return (NSInteger)Config::Get(Config::MAIN_AUDIO_VOLUME);
}
+ (void)setAudioVolume:(NSInteger)percent
{
  SetPlayerChoice(Config::MAIN_AUDIO_VOLUME, (int)percent);
  ICubeUpdateAudioVolumeAsync();
}
+ (NSInteger)audioBufferSizeMs
{
  return (NSInteger)Config::Get(Config::MAIN_AUDIO_BUFFER_SIZE);
}
+ (void)setAudioBufferSizeMs:(NSInteger)ms
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_BUFFER_SIZE, (int)ms);
}
+ (BOOL)audioFillGaps
{
  return Config::Get(Config::MAIN_AUDIO_FILL_GAPS);
}
+ (void)setAudioFillGaps:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FILL_GAPS, (bool)enabled);
}
+ (BOOL)audioPreservePitch
{
  return Config::Get(Config::MAIN_AUDIO_PRESERVE_PITCH);
}
+ (void)setAudioPreservePitch:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_PRESERVE_PITCH, (bool)enabled);
}
+ (BOOL)audioMuteOnDisabledSpeedLimit
{
  return Config::Get(Config::MAIN_AUDIO_MUTE_ON_DISABLED_SPEED_LIMIT);
}
+ (void)setAudioMuteOnDisabledSpeedLimit:(BOOL)enabled
{
  SetPlayerChoice(Config::MAIN_AUDIO_MUTE_ON_DISABLED_SPEED_LIMIT, (bool)enabled);
}
+ (BOOL)audioMuteSwitchObey
{
  return Config::Get(Config::MAIN_MUTE_SWITCH_MODE) == AudioMuteSwitchModeObey;
}
+ (void)setAudioMuteSwitchObey:(BOOL)obey
{
  const auto mode = obey ? AudioMuteSwitchModeObey : AudioMuteSwitchModeIgnore;
  Config::SetBaseOrCurrent(Config::MAIN_MUTE_SWITCH_MODE, static_cast<int>(mode));
  // The category is what makes the switch matter; applying it here makes the toggle live.
  [[AudioSessionManager shared] setSessionCategory];
}
+ (BOOL)audioSurround
{
  return Config::Get(Config::MAIN_DPL2_DECODER);
}
+ (void)setAudioSurround:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_DPL2_DECODER, (bool)enabled);
}
+ (NSInteger)audioSurroundQuality
{
  return (NSInteger)Config::Get(Config::MAIN_DPL2_QUALITY);
}
+ (void)setAudioSurroundQuality:(NSInteger)quality
{
  const int clamped = (int)std::clamp<NSInteger>(quality, 0, 3);
  Config::SetBaseOrCurrent(Config::MAIN_DPL2_QUALITY, (AudioCommon::DPL2Quality)clamped);
}
+ (BOOL)audioSpatial
{
  return Config::Get(Config::MAIN_AUDIO_SPATIAL);
}
+ (void)setAudioSpatial:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_SPATIAL, (bool)enabled);
}
+ (BOOL)audioSpatialHeadTracking
{
  return Config::Get(Config::MAIN_AUDIO_SPATIAL_HEAD_TRACKING);
}
+ (void)setAudioSpatialHeadTracking:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_SPATIAL_HEAD_TRACKING, (bool)enabled);
}
+ (BOOL)audioFXDelayEnabled
{
  return Config::Get(Config::MAIN_AUDIO_FX_DELAY_ENABLED);
}
+ (void)setAudioFXDelayEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_DELAY_ENABLED, (bool)enabled);
}
+ (NSInteger)audioFXDelayMs
{
  return (NSInteger)Config::Get(Config::MAIN_AUDIO_FX_DELAY_MS);
}
+ (void)setAudioFXDelayMs:(NSInteger)ms
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_DELAY_MS, (int)ms);
}
+ (double)audioFXDelayFeedback
{
  return (double)Config::Get(Config::MAIN_AUDIO_FX_DELAY_FEEDBACK);
}
+ (void)setAudioFXDelayFeedback:(double)feedback
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_DELAY_FEEDBACK, (float)feedback);
}
+ (BOOL)audioFXCrushEnabled
{
  return Config::Get(Config::MAIN_AUDIO_FX_CRUSH_ENABLED);
}
+ (void)setAudioFXCrushEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_CRUSH_ENABLED, (bool)enabled);
}
+ (NSInteger)audioFXCrushBits
{
  return (NSInteger)Config::Get(Config::MAIN_AUDIO_FX_CRUSH_BITS);
}
+ (void)setAudioFXCrushBits:(NSInteger)bits
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_CRUSH_BITS, (int)bits);
}
+ (NSInteger)audioFXCrushDownsample
{
  return (NSInteger)Config::Get(Config::MAIN_AUDIO_FX_CRUSH_DOWNSAMPLE);
}
+ (void)setAudioFXCrushDownsample:(NSInteger)factor
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_CRUSH_DOWNSAMPLE, (int)factor);
}
+ (BOOL)audioFXEQEnabled
{
  return Config::Get(Config::MAIN_AUDIO_FX_EQ_ENABLED);
}
+ (void)setAudioFXEQEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_EQ_ENABLED, (bool)enabled);
}
+ (double)audioFXEQLowDb
{
  return (double)Config::Get(Config::MAIN_AUDIO_FX_EQ_LOW_DB);
}
+ (void)setAudioFXEQLowDb:(double)db
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_EQ_LOW_DB, (float)db);
}
+ (double)audioFXEQMidDb
{
  return (double)Config::Get(Config::MAIN_AUDIO_FX_EQ_MID_DB);
}
+ (void)setAudioFXEQMidDb:(double)db
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_EQ_MID_DB, (float)db);
}
+ (double)audioFXEQHighDb
{
  return (double)Config::Get(Config::MAIN_AUDIO_FX_EQ_HIGH_DB);
}
+ (void)setAudioFXEQHighDb:(double)db
{
  Config::SetBaseOrCurrent(Config::MAIN_AUDIO_FX_EQ_HIGH_DB, (float)db);
}
+ (void)migrateLegacyAudioEffectDefaults
{
  // The CoreAudio editor used to keep its chain in UserDefaults and replay it from the emulation
  // screen. Both backends now read Config, so move a stored chain over exactly once.
  // Config::SetBase dereferences the Base layer, which only exists after UICommon::Init().
  if (!Config::GetLayer(Config::LayerType::Base))
    return;
  NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
  NSArray<NSString*>* keys = @[
    @"ca_fx_delay_enabled",
    @"ca_fx_delay_ms",
    @"ca_fx_delay_fb",
    @"ca_fx_crush_enabled",
    @"ca_fx_crush_bits",
    @"ca_fx_crush_down",
    @"ca_fx_eq_enabled",
    @"ca_fx_eq_low",
    @"ca_fx_eq_mid",
    @"ca_fx_eq_high",
  ];
  BOOL any = NO;
  for (NSString* k in keys)
  {
    if ([d objectForKey:k] != nil)
    {
      any = YES;
      break;
    }
  }
  if (!any)
    return;
  auto has = [d](NSString* k) { return [d objectForKey:k] != nil; };
  if (has(@"ca_fx_delay_enabled"))
    Config::SetBase(Config::MAIN_AUDIO_FX_DELAY_ENABLED,
                    (bool)[d boolForKey:@"ca_fx_delay_enabled"]);
  if (has(@"ca_fx_delay_ms"))
    Config::SetBase(Config::MAIN_AUDIO_FX_DELAY_MS, (int)[d doubleForKey:@"ca_fx_delay_ms"]);
  if (has(@"ca_fx_delay_fb"))
    Config::SetBase(Config::MAIN_AUDIO_FX_DELAY_FEEDBACK,
                    (float)[d doubleForKey:@"ca_fx_delay_fb"]);
  if (has(@"ca_fx_crush_enabled"))
    Config::SetBase(Config::MAIN_AUDIO_FX_CRUSH_ENABLED,
                    (bool)[d boolForKey:@"ca_fx_crush_enabled"]);
  if (has(@"ca_fx_crush_bits"))
    Config::SetBase(Config::MAIN_AUDIO_FX_CRUSH_BITS, (int)[d integerForKey:@"ca_fx_crush_bits"]);
  if (has(@"ca_fx_crush_down"))
    Config::SetBase(Config::MAIN_AUDIO_FX_CRUSH_DOWNSAMPLE,
                    (int)[d integerForKey:@"ca_fx_crush_down"]);
  if (has(@"ca_fx_eq_enabled"))
    Config::SetBase(Config::MAIN_AUDIO_FX_EQ_ENABLED, (bool)[d boolForKey:@"ca_fx_eq_enabled"]);
  if (has(@"ca_fx_eq_low"))
    Config::SetBase(Config::MAIN_AUDIO_FX_EQ_LOW_DB, (float)[d doubleForKey:@"ca_fx_eq_low"]);
  if (has(@"ca_fx_eq_mid"))
    Config::SetBase(Config::MAIN_AUDIO_FX_EQ_MID_DB, (float)[d doubleForKey:@"ca_fx_eq_mid"]);
  if (has(@"ca_fx_eq_high"))
    Config::SetBase(Config::MAIN_AUDIO_FX_EQ_HIGH_DB, (float)[d doubleForKey:@"ca_fx_eq_high"]);
  Config::Save();
  for (NSString* k in keys)
    [d removeObjectForKey:k];
  INFO_LOG_FMT(AUDIO, "Migrated the CoreAudio effect chain from UserDefaults into Config");
}

// Config > GameCube
+ (BOOL)mainSkipIPL
{
  return Config::Get(Config::MAIN_SKIP_IPL);
}
+ (void)setMainSkipIPL:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_SKIP_IPL, (bool)enabled);
}
+ (NSInteger)mainGCLanguage
{
  return (NSInteger)Config::Get(Config::MAIN_GC_LANGUAGE);
}
+ (void)setMainGCLanguage:(NSInteger)lang
{
  Config::SetBaseOrCurrent(Config::MAIN_GC_LANGUAGE, (int)lang);
  // Bug 6: persist immediately so the selection survives a relaunch and so
  // mainGCLanguageIsSet reports YES afterward (matches DSU/Save idiom).
  Config::Save();
}
+ (BOOL)mainGCLanguageIsSet
{
  // Base layer always exists once config is loaded; Exists() distinguishes an
  // explicitly-stored value from the compiled Info<> default (0).
  std::shared_ptr<Config::Layer> base = Config::GetLayer(Config::LayerType::Base);
  return (base && base->Exists(Config::MAIN_GC_LANGUAGE.GetLocation())) ? YES : NO;
}

+ (BOOL)mainSlotBMicrophone
{
  return Config::Get(Config::MAIN_SLOT_B) == ExpansionInterface::EXIDeviceType::Microphone;
}
+ (void)setMainSlotBMicrophone:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_SLOT_B, enabled ?
                                                    ExpansionInterface::EXIDeviceType::Microphone :
                                                    ExpansionInterface::EXIDeviceType::None);
}

// Config > Wii
+ (BOOL)sysconfPAL60
{
  return Config::Get(Config::SYSCONF_PAL60);
}
+ (void)setSysconfPAL60:(BOOL)enabled
{
  Config::SetBase(Config::SYSCONF_PAL60, (bool)enabled);
}
+ (BOOL)sysconfScreensaver
{
  return Config::Get(Config::SYSCONF_SCREENSAVER);
}
+ (void)setSysconfScreensaver:(BOOL)enabled
{
  Config::SetBase(Config::SYSCONF_SCREENSAVER, (bool)enabled);
}
+ (BOOL)mainWiiKeyboard
{
  return Config::Get(Config::MAIN_WII_KEYBOARD);
}
+ (void)setMainWiiKeyboard:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_WII_KEYBOARD, (bool)enabled);
}
+ (BOOL)mainWiiWiiLinkEnable
{
  return Config::Get(Config::MAIN_WII_WIILINK_ENABLE);
}
+ (void)setMainWiiWiiLinkEnable:(BOOL)enabled
{
  Config::SetBase(Config::MAIN_WII_WIILINK_ENABLE, (bool)enabled);
}
+ (BOOL)mainWiiSDCard
{
  return Config::Get(Config::MAIN_WII_SD_CARD);
}
+ (void)setMainWiiSDCard:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_WII_SD_CARD, (bool)enabled);
}
+ (BOOL)mainAllowSDWrites
{
  return Config::Get(Config::MAIN_ALLOW_SD_WRITES);
}
+ (void)setMainAllowSDWrites:(BOOL)enabled
{
  Config::SetBase(Config::MAIN_ALLOW_SD_WRITES, (bool)enabled);
}
+ (BOOL)mainWiiSDCardEnableFolderSync
{
  return Config::Get(Config::MAIN_WII_SD_CARD_ENABLE_FOLDER_SYNC);
}
+ (void)setMainWiiSDCardEnableFolderSync:(BOOL)enabled
{
  Config::SetBase(Config::MAIN_WII_SD_CARD_ENABLE_FOLDER_SYNC, (bool)enabled);
}
+ (BOOL)sysconfWidescreen
{
  return Config::Get(Config::SYSCONF_WIDESCREEN);
}
+ (void)setSysconfWidescreen:(BOOL)enabled
{
  Config::SetBase(Config::SYSCONF_WIDESCREEN, (bool)enabled);
}
+ (NSInteger)sysconfLanguage
{
  return (NSInteger)Config::Get(Config::SYSCONF_LANGUAGE);
}
+ (void)setSysconfLanguage:(NSInteger)lang
{
  Config::SetBase(Config::SYSCONF_LANGUAGE, (int)lang);
}
+ (NSInteger)sysconfSoundMode
{
  return (NSInteger)Config::Get(Config::SYSCONF_SOUND_MODE);
}
+ (void)setSysconfSoundMode:(NSInteger)mode
{
  Config::SetBase(Config::SYSCONF_SOUND_MODE, (int)mode);
}
+ (NSInteger)sysconfSensorBarPosition
{
  return (NSInteger)Config::Get(Config::SYSCONF_SENSOR_BAR_POSITION);
}
+ (void)setSysconfSensorBarPosition:(NSInteger)pos
{
  Config::SetBase(Config::SYSCONF_SENSOR_BAR_POSITION, (int)pos);
}
+ (NSInteger)sysconfSensorBarSensitivity
{
  return (NSInteger)Config::Get(Config::SYSCONF_SENSOR_BAR_SENSITIVITY);
}
+ (void)setSysconfSensorBarSensitivity:(NSInteger)sens
{
  Config::SetBase(Config::SYSCONF_SENSOR_BAR_SENSITIVITY, (int)sens);
}
+ (void)setCurrentRunGfxWidescreenHack:(BOOL)enabled
{
  Config::SetCurrent(Config::GFX_WIDESCREEN_HACK, (bool)enabled);
}
+ (void)clearCurrentRunGfxWidescreenHack
{
  if (HasCurrentRunLayer())
    Config::DeleteKey(Config::LayerType::CurrentRun, Config::GFX_WIDESCREEN_HACK);
}
+ (void)setCurrentRunMainTouchPadIRMode:(NSInteger)mode
{
  Config::SetCurrent(Config::MAIN_TOUCH_PAD_IR_MODE, (int)mode);
}
+ (void)setCurrentRunMainTouchPadOpacity:(float)opacity
{
  Config::SetCurrent(Config::MAIN_TOUCH_PAD_OPACITY, (float)opacity);
}
+ (void)setCurrentRunSysconfSensorBarSensitivity:(NSInteger)sens
{
  Config::SetCurrent(Config::SYSCONF_SENSOR_BAR_SENSITIVITY, (int)sens);
}
+ (NSInteger)sysconfSpeakerVolume
{
  return (NSInteger)Config::Get(Config::SYSCONF_SPEAKER_VOLUME);
}
+ (void)setSysconfSpeakerVolume:(NSInteger)vol
{
  Config::SetBase(Config::SYSCONF_SPEAKER_VOLUME, (int)vol);
}
+ (BOOL)sysconfWiimoteMotor
{
  return Config::Get(Config::SYSCONF_WIIMOTE_MOTOR);
}
+ (void)setSysconfWiimoteMotor:(BOOL)enabled
{
  Config::SetBase(Config::SYSCONF_WIIMOTE_MOTOR, (bool)enabled);
}

#if USE_RETRO_ACHIEVEMENTS
// RetroAchievements (Config + control)
+ (BOOL)raEnabled
{
  return Config::Get(Config::RA_ENABLED);
}
+ (void)setRaEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::RA_ENABLED, (bool)enabled);
  if (enabled)
    AchievementManager::GetInstance().Init(nullptr);
  else
    AchievementManager::GetInstance().Shutdown();
}
+ (NSString*)raUsername
{
  std::string u = Config::Get(Config::RA_USERNAME);
  return [NSString stringWithUTF8String:u.c_str()];
}
+ (void)setRaUsername:(NSString*)username
{
  Config::SetBaseOrCurrent(Config::RA_USERNAME, username.UTF8String ? username.UTF8String : "");
}
+ (BOOL)raHardcoreEnabled
{
  return Config::Get(Config::RA_HARDCORE_ENABLED);
}
+ (void)setRaHardcoreEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::RA_HARDCORE_ENABLED, (bool)enabled);
}
+ (BOOL)raUnofficialEnabled
{
  return Config::Get(Config::RA_UNOFFICIAL_ENABLED);
}
+ (void)setRaUnofficialEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::RA_UNOFFICIAL_ENABLED, (bool)enabled);
}
+ (BOOL)raEncoreEnabled
{
  return Config::Get(Config::RA_ENCORE_ENABLED);
}
+ (void)setRaEncoreEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::RA_ENCORE_ENABLED, (bool)enabled);
}
+ (BOOL)raSpectatorEnabled
{
  return Config::Get(Config::RA_SPECTATOR_ENABLED);
}
+ (void)setRaSpectatorEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::RA_SPECTATOR_ENABLED, (bool)enabled);
  AchievementManager::GetInstance().SetSpectatorMode();
}
+ (BOOL)raDiscordPresenceEnabled
{
  return Config::Get(Config::RA_DISCORD_PRESENCE_ENABLED);
}
+ (void)setRaDiscordPresenceEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::RA_DISCORD_PRESENCE_ENABLED, (bool)enabled);
}
+ (BOOL)raProgressEnabled
{
  return Config::Get(Config::RA_PROGRESS_ENABLED);
}
+ (void)setRaProgressEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::RA_PROGRESS_ENABLED, (bool)enabled);
}
+ (NSString*)raHostURL
{
  std::string h = Config::Get(Config::RA_HOST_URL);
  return [NSString stringWithUTF8String:h.c_str()];
}
+ (void)setRaHostURL:(NSString*)url
{
  Config::SetBaseOrCurrent(Config::RA_HOST_URL, url.UTF8String ? url.UTF8String : "");
}
+ (BOOL)raHasAPIToken
{
  return AchievementManager::GetInstance().HasAPIToken();
}
+ (void)raInit
{
  AchievementManager::GetInstance().Init(nullptr);
}
+ (void)raShutdown
{
  AchievementManager::GetInstance().Shutdown();
}
+ (void)raLogin:(NSString*)password
{
  AchievementManager::GetInstance().Login(password.UTF8String ? password.UTF8String : "");
}
+ (void)raLogout
{
  AchievementManager::GetInstance().Logout();
}
#endif  // USE_RETRO_ACHIEVEMENTS

// Graphics > Enhancements
+ (BOOL)gfxEnhanceForceTrueColor
{
  return Config::Get(Config::GFX_ENHANCE_FORCE_TRUE_COLOR);
}
+ (void)setGfxEnhanceForceTrueColor:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENHANCE_FORCE_TRUE_COLOR, (bool)enabled);
}
+ (BOOL)gfxEnhanceDisableCopyFilter
{
  return Config::Get(Config::GFX_ENHANCE_DISABLE_COPY_FILTER);
}
+ (void)setGfxEnhanceDisableCopyFilter:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENHANCE_DISABLE_COPY_FILTER, (bool)enabled);
}
+ (NSInteger)gfxEnhanceAnisotropySamples
{
  // stored as exponent x for 1<<x; translate to samples for UI
  int af = (int)Config::Get(Config::GFX_ENHANCE_MAX_ANISOTROPY);
  int samples = 1 << std::clamp(af, 0, 4);
  return samples;
}
+ (void)setGfxEnhanceAnisotropySamples:(NSInteger)samples
{
  int s = (int)samples;
  int x = 0;
  if (s >= 16)
    x = 4;
  else if (s >= 8)
    x = 3;
  else if (s >= 4)
    x = 2;
  else if (s >= 2)
    x = 1;
  else
    x = 0;
  Config::SetBaseOrCurrent(Config::GFX_ENHANCE_MAX_ANISOTROPY,
                           static_cast<AnisotropicFilteringMode>(x));
}

// Additional Enhancements
+ (BOOL)gfxEnhanceArbitraryMipmapDetection
{
  return Config::Get(Config::GFX_ENHANCE_ARBITRARY_MIPMAP_DETECTION);
}
+ (void)setGfxEnhanceArbitraryMipmapDetection:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENHANCE_ARBITRARY_MIPMAP_DETECTION, (bool)enabled);
}
+ (float)gfxEnhanceArbitraryMipmapDetectionThreshold
{
  return Config::Get(Config::GFX_ENHANCE_ARBITRARY_MIPMAP_DETECTION_THRESHOLD);
}
+ (void)setGfxEnhanceArbitraryMipmapDetectionThreshold:(float)threshold
{
  Config::SetBaseOrCurrent(Config::GFX_ENHANCE_ARBITRARY_MIPMAP_DETECTION_THRESHOLD,
                           (float)threshold);
}
+ (BOOL)gfxEnhanceHDROutput
{
  return Config::Get(Config::GFX_ENHANCE_HDR_OUTPUT);
}
+ (void)setGfxEnhanceHDROutput:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENHANCE_HDR_OUTPUT, (bool)enabled);
}
// Anti-aliasing. MSAA is stored as a raw sample count (1/2/4/8). The Metal backend clamps any
// unsupported sample count at runtime, so the UI can offer a fixed ladder without querying AAModes.
+ (NSInteger)gfxMsaa
{
  return (NSInteger)Config::Get(Config::GFX_MSAA);
}
+ (void)setGfxMsaa:(NSInteger)samples
{
  Config::SetBaseOrCurrent(Config::GFX_MSAA, (u32)samples);
}
+ (BOOL)gfxSsaa
{
  return Config::Get(Config::GFX_SSAA);
}
+ (void)setGfxSsaa:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SSAA, (bool)enabled);
}
+ (NSInteger)gfxEnhanceOutputResampling
{
  return (NSInteger)Config::Get(Config::GFX_ENHANCE_OUTPUT_RESAMPLING);
}
+ (void)setGfxEnhanceOutputResampling:(NSInteger)mode
{
  Config::SetBaseOrCurrent(Config::GFX_ENHANCE_OUTPUT_RESAMPLING,
                           static_cast<OutputResamplingMode>((int)mode));
}

+ (BOOL)gfxMetalFXSpatialUpscaleSupported
{
  // The core (PVlibDolphin) links MetalFX on iOS and tvOS devices, weakly on tvOS; the app doesn't
  // link it, so look the class up by name. The class is there only where the core loaded MetalFX,
  // so the simulators (no MetalFX in their SDKs, so no MetalFX in their core) answer NO.
  // tvOS: MetalFX needs tvOS 27.2. Older tvOS can still carry a MetalFX that isn't supported there
  // (iFly IFLY-8: an Apple TV HD on 26.6.1 hung inside it), so the version check comes first and
  // the class lookup alone isn't trusted. Keep the versions in step with
  // Metal::SpatialUpscaler::IsSupported (Source/Core/VideoBackends/Metal/MTLSpatialUpscaler.mm).
  static BOOL supported = [] {
    if (@available(iOS 16.0, tvOS 27.2, *))
    {
      Class descriptor = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
      SEL selector = NSSelectorFromString(@"supportsDevice:");
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();
      if (!descriptor || !device || ![descriptor respondsToSelector:selector])
        return NO;
      return ((BOOL (*)(id, SEL, id<MTLDevice>))[descriptor methodForSelector:selector])(
          descriptor, selector, device);
    }
    return NO;
  }();
  return supported;
}
+ (BOOL)gfxMetalFXSpatialUpscale
{
  return Config::Get(Config::GFX_MTL_METALFX_SPATIAL_UPSCALE);
}
+ (void)setGfxMetalFXSpatialUpscale:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_MTL_METALFX_SPATIAL_UPSCALE, (bool)enabled);
}

// Graphics > Hacks
+ (BOOL)gfxHackEfbAccessEnable
{
  return Config::Get(Config::GFX_HACK_EFB_ACCESS_ENABLE);
}
+ (void)setGfxHackEfbAccessEnable:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_EFB_ACCESS_ENABLE, (bool)enabled);
}
+ (BOOL)gfxHackSkipEfbCopyToRam
{
  return Config::Get(Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM);
}
+ (void)setGfxHackSkipEfbCopyToRam:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM, (bool)enabled);
}
+ (BOOL)gfxHackSkipXfbCopyToRam
{
  return Config::Get(Config::GFX_HACK_SKIP_XFB_COPY_TO_RAM);
}
+ (void)setGfxHackSkipXfbCopyToRam:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_SKIP_XFB_COPY_TO_RAM, (bool)enabled);
}
+ (BOOL)gfxHackImmediateXfb
{
  return Config::Get(Config::GFX_HACK_IMMEDIATE_XFB);
}
+ (void)setGfxHackImmediateXfb:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_IMMEDIATE_XFB, (bool)enabled);
}
+ (BOOL)gfxHackCopyEfbScaled
{
  return Config::Get(Config::GFX_HACK_COPY_EFB_SCALED);
}
+ (void)setGfxHackCopyEfbScaled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_COPY_EFB_SCALED, (bool)enabled);
}
+ (BOOL)gfxHackEfbEmulateFormatChanges
{
  return Config::Get(Config::GFX_HACK_EFB_EMULATE_FORMAT_CHANGES);
}
+ (void)setGfxHackEfbEmulateFormatChanges:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_EFB_EMULATE_FORMAT_CHANGES, (bool)enabled);
}
+ (BOOL)gfxHackVertexRounding
{
  return Config::Get(Config::GFX_HACK_VERTEX_ROUNDING);
}
+ (void)setGfxHackVertexRounding:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_VERTEX_ROUNDING, (bool)enabled);
}
+ (BOOL)gfxHackForceProgressive
{
  return Config::Get(Config::GFX_HACK_FORCE_PROGRESSIVE);
}
+ (void)setGfxHackForceProgressive:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_FORCE_PROGRESSIVE, (bool)enabled);
}
+ (BOOL)gfxHackDeferEfbCopies
{
  return Config::Get(Config::GFX_HACK_DEFER_EFB_COPIES);
}
+ (void)setGfxHackDeferEfbCopies:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_DEFER_EFB_COPIES, (bool)enabled);
}
// iCube: ARM64 NEON texture decoder (default on; A/B toggle)
+ (BOOL)gfxHackNeonTextureDecode
{
  return Config::Get(Config::GFX_HACK_NEON_TEXTURE_DECODE);
}
+ (void)setGfxHackNeonTextureDecode:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_NEON_TEXTURE_DECODE, (bool)enabled);
}
+ (NSInteger)gfxHackViSkipMode
{
  return (NSInteger)Config::Get(Config::GFX_HACK_VI_SKIP_MODE);
}
+ (void)setGfxHackViSkipMode:(NSInteger)mode
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_VI_SKIP_MODE, (TriState)mode);
}
+ (BOOL)gfxHackViDecimateInterlace
{
  return Config::Get(Config::GFX_HACK_VI_DECIMATE_INTERLACE);
}
+ (void)setGfxHackViDecimateInterlace:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_VI_DECIMATE_INTERLACE, (bool)enabled);
}
+ (BOOL)gfxHackFastTextureSampling
{
  return Config::Get(Config::GFX_HACK_FAST_TEXTURE_SAMPLING);
}
+ (void)setGfxHackFastTextureSampling:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_FAST_TEXTURE_SAMPLING, (bool)enabled);
}
+ (BOOL)gfxHackFastMath
{
  return Config::Get(Config::GFX_HACK_FAST_MATH);
}
+ (void)setGfxHackFastMath:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_FAST_MATH, (bool)enabled);
}
+ (BOOL)gfxUseComputeEfbXfb
{
  return Config::Get(Config::GFX_USE_COMPUTE_EFBXFB);
}
+ (void)setGfxUseComputeEfbXfb:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_USE_COMPUTE_EFBXFB, (bool)enabled);
}
+ (BOOL)gfxUseComputeVertexDecode
{
  return Config::Get(Config::GFX_USE_COMPUTE_VERTEX_DECODE);
}
+ (void)setGfxUseComputeVertexDecode:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_USE_COMPUTE_VERTEX_DECODE, (bool)enabled);
}
+ (BOOL)gfxHackNoMipmapping
{
  return Config::Get(Config::GFX_HACK_NO_MIPMAPPING);
}
+ (void)setGfxHackNoMipmapping:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_NO_MIPMAPPING, (bool)enabled);
}
+ (BOOL)gfxHackEarlyXfbOutput
{
  return Config::Get(Config::GFX_HACK_EARLY_XFB_OUTPUT);
}
+ (void)setGfxHackEarlyXfbOutput:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_EARLY_XFB_OUTPUT, (bool)enabled);
}
+ (BOOL)gfxHackSkipDuplicateXFBs
{
  return Config::Get(Config::GFX_HACK_SKIP_DUPLICATE_XFBS);
}
+ (void)setGfxHackSkipDuplicateXFBs:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_SKIP_DUPLICATE_XFBS, (bool)enabled);
}
+ (BOOL)gfxHackBboxEnable
{
  return Config::Get(Config::GFX_HACK_BBOX_ENABLE);
}
+ (void)setGfxHackBboxEnable:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_BBOX_ENABLE, (bool)enabled);
}
+ (NSInteger)gfxBboxSyncMode
{
  return (NSInteger)Config::Get(Config::GFX_BBOX_SYNC_MODE);
}
+ (void)setGfxBboxSyncMode:(NSInteger)mode
{
  Config::SetBaseOrCurrent(Config::GFX_BBOX_SYNC_MODE, (int)mode);
}
+ (BOOL)gfxBackendSupportsBoundingBox
{
  // iCube ships Metal on Apple platforms; MTLUtil sets bSupportsBBox = true.
  const std::string backend = Config::Get(Config::MAIN_GFX_BACKEND);
  return backend.find("Metal") != std::string::npos;
}
+ (NSInteger)gfxSafeTextureCacheColorSamples
{
  return (NSInteger)Config::Get(Config::GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES);
}
+ (void)setGfxSafeTextureCacheColorSamples:(NSInteger)samples
{
  Config::SetBaseOrCurrent(Config::GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES, (int)samples);
}

// Graphics > Advanced
+ (BOOL)gfxFastDepthCalc
{
  return Config::Get(Config::GFX_FAST_DEPTH_CALC);
}
+ (void)setGfxFastDepthCalc:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_FAST_DEPTH_CALC, (bool)enabled);
}
+ (BOOL)gfxEnablePixelLighting
{
  return Config::Get(Config::GFX_ENABLE_PIXEL_LIGHTING);
}
+ (void)setGfxEnablePixelLighting:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENABLE_PIXEL_LIGHTING, (bool)enabled);
}
+ (BOOL)gfxBackendMultithreading
{
  return Config::Get(Config::GFX_BACKEND_MULTITHREADING);
}
+ (void)setGfxBackendMultithreading:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_BACKEND_MULTITHREADING, (bool)enabled);
}
+ (BOOL)gfxShaderCache
{
  return Config::Get(Config::GFX_SHADER_CACHE);
}
+ (void)setGfxShaderCache:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHADER_CACHE, (bool)enabled);
}
+ (BOOL)gfxSaveTextureCacheToState
{
  return Config::Get(Config::GFX_SAVE_TEXTURE_CACHE_TO_STATE);
}
+ (void)setGfxSaveTextureCacheToState:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SAVE_TEXTURE_CACHE_TO_STATE, (bool)enabled);
}
+ (BOOL)gfxPreferVSForLinePointExpansion
{
  return Config::Get(Config::GFX_PREFER_VS_FOR_LINE_POINT_EXPANSION);
}
+ (void)setGfxPreferVSForLinePointExpansion:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_PREFER_VS_FOR_LINE_POINT_EXPANSION, (bool)enabled);
}
+ (BOOL)gfxCpuCull
{
  return Config::Get(Config::GFX_CPU_CULL);
}
+ (void)setGfxCpuCull:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_CPU_CULL, (bool)enabled);
}

// Graphics > Advanced - Performance Statistics
+ (BOOL)gfxShowFPS
{
  return Config::Get(Config::GFX_SHOW_FPS);
}
+ (void)setGfxShowFPS:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHOW_FPS, (bool)enabled);
}
+ (BOOL)gfxShowVPS
{
  return Config::Get(Config::GFX_SHOW_VPS);
}
+ (void)setGfxShowVPS:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHOW_VPS, (bool)enabled);
}
+ (BOOL)gfxShowSpeed
{
  return Config::Get(Config::GFX_SHOW_SPEED);
}
+ (void)setGfxShowSpeed:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHOW_SPEED, (bool)enabled);
}
+ (BOOL)gfxShowFTimes
{
  return Config::Get(Config::GFX_SHOW_FTIMES);
}
+ (void)setGfxShowFTimes:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHOW_FTIMES, (bool)enabled);
}
+ (BOOL)gfxShowVTimes
{
  return Config::Get(Config::GFX_SHOW_VTIMES);
}
+ (void)setGfxShowVTimes:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHOW_VTIMES, (bool)enabled);
}
+ (BOOL)gfxShowGraphs
{
  return Config::Get(Config::GFX_SHOW_GRAPHS);
}
+ (void)setGfxShowGraphs:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHOW_GRAPHS, (bool)enabled);
}
+ (BOOL)gfxLogRenderTimeToFile
{
  return Config::Get(Config::GFX_LOG_RENDER_TIME_TO_FILE);
}
+ (void)setGfxLogRenderTimeToFile:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_LOG_RENDER_TIME_TO_FILE, (bool)enabled);
}
+ (BOOL)gfxShowSpeedColors
{
  return Config::Get(Config::GFX_SHOW_SPEED_COLORS);
}
+ (void)setGfxShowSpeedColors:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_SHOW_SPEED_COLORS, (bool)enabled);
}

// Metal present/upload strategy (TriState). Cast mirrors setGfxHackViSkipMode.
+ (NSInteger)gfxMtlUsePresentDrawable
{
  return (NSInteger)Config::Get(Config::GFX_MTL_USE_PRESENT_DRAWABLE);
}
+ (void)setGfxMtlUsePresentDrawable:(NSInteger)mode
{
  Config::SetBaseOrCurrent(Config::GFX_MTL_USE_PRESENT_DRAWABLE, (TriState)mode);
}
+ (NSInteger)gfxMtlManuallyUploadBuffers
{
  return (NSInteger)Config::Get(Config::GFX_MTL_MANUALLY_UPLOAD_BUFFERS);
}
+ (void)setGfxMtlManuallyUploadBuffers:(NSInteger)mode
{
  Config::SetBaseOrCurrent(Config::GFX_MTL_MANUALLY_UPLOAD_BUFFERS, (TriState)mode);
}

// Debugging
+ (BOOL)gfxOverlayStats
{
  return Config::Get(Config::GFX_OVERLAY_STATS);
}
+ (void)setGfxOverlayStats:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_OVERLAY_STATS, (bool)enabled);
}
+ (BOOL)gfxEnableValidationLayer
{
  return Config::Get(Config::GFX_ENABLE_VALIDATION_LAYER);
}
+ (void)setGfxEnableValidationLayer:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENABLE_VALIDATION_LAYER, (bool)enabled);
}
// Wireframe (debug-only diagnostic)
+ (BOOL)gfxWireframe
{
  return Config::Get(Config::GFX_ENABLE_WIREFRAME);
}
+ (void)setGfxWireframe:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_ENABLE_WIREFRAME, (bool)enabled);
}

// Utility
+ (BOOL)gfxHiresTextures
{
  return Config::Get(Config::GFX_HIRES_TEXTURES);
}
+ (void)setGfxHiresTextures:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HIRES_TEXTURES, (bool)enabled);
}
+ (BOOL)gfxCacheHiresTextures
{
  return Config::Get(Config::GFX_CACHE_HIRES_TEXTURES);
}
+ (void)setGfxCacheHiresTextures:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_CACHE_HIRES_TEXTURES, (bool)enabled);
}
+ (BOOL)gfxHackDisableCopyToVRAM
{
  return Config::Get(Config::GFX_HACK_DISABLE_COPY_TO_VRAM);
}
+ (void)setGfxHackDisableCopyToVRAM:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_DISABLE_COPY_TO_VRAM, (bool)enabled);
}
+ (BOOL)gfxModsEnable
{
  return Config::Get(Config::GFX_MODS_ENABLE);
}
+ (void)setGfxModsEnable:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_MODS_ENABLE, (bool)enabled);
}

// Misc
// 2606: GFX_CROP became GFX_CROP_TO_ASPECT_RATIO (the new crop feature adds custom crop keys).
+ (BOOL)gfxCrop
{
  return Config::Get(Config::GFX_CROP_TO_ASPECT_RATIO);
}
+ (void)setGfxCrop:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_CROP_TO_ASPECT_RATIO, (bool)enabled);
}
+ (BOOL)sysconfProgressiveScan
{
  return Config::Get(Config::SYSCONF_PROGRESSIVE_SCAN);
}
+ (void)setSysconfProgressiveScan:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::SYSCONF_PROGRESSIVE_SCAN, (bool)enabled);
}

// Shader Threads
+ (NSInteger)gfxShaderCompilerThreads
{
  return (NSInteger)Config::Get(Config::GFX_SHADER_COMPILER_THREADS);
}
+ (void)setGfxShaderCompilerThreads:(NSInteger)value
{
  Config::SetBaseOrCurrent(Config::GFX_SHADER_COMPILER_THREADS, (int)value);
}
+ (NSInteger)gfxShaderPrecompilerThreads
{
  return (NSInteger)Config::Get(Config::GFX_SHADER_PRECOMPILER_THREADS);
}
+ (void)setGfxShaderPrecompilerThreads:(NSInteger)value
{
  Config::SetBaseOrCurrent(Config::GFX_SHADER_PRECOMPILER_THREADS, (int)value);
}

// Experimental
+ (BOOL)gfxHackEfbDeferInvalidation
{
  return Config::Get(Config::GFX_HACK_EFB_DEFER_INVALIDATION);
}
+ (void)setGfxHackEfbDeferInvalidation:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::GFX_HACK_EFB_DEFER_INVALIDATION, (bool)enabled);
}

+ (BOOL)mainEmulateSkylanderPortal
{
  return Config::Get(Config::MAIN_EMULATE_SKYLANDER_PORTAL);
}
+ (void)setMainEmulateSkylanderPortal:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_EMULATE_SKYLANDER_PORTAL, (bool)enabled);
}
+ (BOOL)mainEmulateWiiSpeak
{
  return Config::Get(Config::MAIN_EMULATE_WII_SPEAK);
}
+ (void)setMainEmulateWiiSpeak:(BOOL)enabled
{
  Config::SetBaseOrCurrent(Config::MAIN_EMULATE_WII_SPEAK, (bool)enabled);
}
+ (BOOL)mainWiiSpeakMuted
{
  return Config::Get(Config::MAIN_WII_SPEAK_MUTED);
}
+ (void)setMainWiiSpeakMuted:(BOOL)muted
{
  Config::SetBaseOrCurrent(Config::MAIN_WII_SPEAK_MUTED, (bool)muted);
}
+ (NSInteger)mainWiiSpeakVolumeModifier
{
  return (NSInteger)Config::Get(Config::MAIN_WII_SPEAK_VOLUME_MODIFIER);
}
+ (void)setMainWiiSpeakVolumeModifier:(NSInteger)db
{
  Config::SetBaseOrCurrent(Config::MAIN_WII_SPEAK_VOLUME_MODIFIER,
                           (s16)std::clamp<NSInteger>(db, -50, 50));
}

// iCube: gameplay/perf "Reset Settings".
//
// Goal: restore the optimized default config for everything that affects how a
// game plays/performs (video, hacks, resolution, shaders, CPU, audio) WITHOUT
// disturbing identity/custom data (remote-source logins, servers, imported
// library, RetroAchievements credentials, controller device assignments).
//
// Mechanism: the UI writes every gameplay/perf value via SetBaseOrCurrent. With
// no game running that writes to the Base layer. Deleting a key from a layer
// makes Config::Get fall through to the compiled Info<> default (see Layer.h
// Get<>()). PRESERVE keys are simply absent from this list, so they are untouched.
//
// Reset is also reachable from the pause menu, with a game booted. The game's own
// layers are never touched: a key deleted from LocalGame is written out of
// GameSettings/<id>.ini by Config::Save(), and that file syncs, so one tap removed
// the game's saved overrides on every device. GlobalGame holds the shipped per-game
// fixes. CurrentRun is left alone while a game runs because it holds what the boot
// decided for this session (a jitless boot parks its CPU engine fallback there).
+ (void)resetGameplayConfigKeys
{
  // IMPORTANT: Config::DeleteKey(layer, info) dereferences GetLayer(layer) without
  // a null check (Config.h:134), so guard with GetLayer() first. Base always exists.
  std::vector<Config::LayerType> layers{Config::LayerType::Base};
  if (Core::GetState(Core::System::GetInstance()) == Core::State::Uninitialized)
    layers.push_back(Config::LayerType::CurrentRun);
  auto del = [&layers](const auto& info) {
    for (Config::LayerType lt : layers)
    {
      if (Config::GetLayer(lt))
      {
        Config::DeleteKey(lt, info);
      }
    }
  };

  // General boot preferences have no performance launch overrides. Fallback Region returns
  // to Dolphin's locale-derived default; Wii SYSCONF/console identity remains preserved.
  del(Config::MAIN_ENABLE_CHEATS);
  del(Config::MAIN_OVERRIDE_REGION_SETTINGS);
  del(Config::MAIN_AUTO_DISC_CHANGE);
  del(Config::MAIN_FALLBACK_REGION);

  // ---- CPU / core (perf) ----
  del(Config::MAIN_CPU_CORE);
  del(Config::MAIN_CPU_THREAD);
  del(Config::MAIN_MMU);
  del(Config::MAIN_ACCURATE_CPU_CACHE);
  del(Config::MAIN_DISABLE_ICACHE);
  del(Config::MAIN_LOW_DCBZ_HACK);
  del(Config::MAIN_FP_FAST);
  del(Config::MAIN_FASTMEM);
  del(Config::MAIN_SYNC_ON_SKIP_IDLE);
  del(Config::MAIN_FASTMEM_ARENA);
  del(Config::MAIN_SYNC_GPU);
  del(Config::MAIN_ACCURATE_NANS);
  del(Config::MAIN_STALL_METRICS);
  del(Config::MAIN_FRAME_HITCH_TIMING);
  // Every Cached Interpreter knob (optimizations, their Validate twins, the IR engine's, tape and
  // profiler knobs). A hand-kept list here missed the ones added after it (dynamic linking, micro
  // pairs, ...), so Reset left them pinned.
  for (Config::LayerType lt : layers)
    DeleteCirKeys(lt);
  del(Config::MAIN_OVERCLOCK_ENABLE);
  del(Config::MAIN_OVERCLOCK);
  del(Config::MAIN_VI_OVERCLOCK_ENABLE);
  del(Config::MAIN_VI_OVERCLOCK);
  del(Config::MAIN_RAM_OVERRIDE_ENABLE);
  del(Config::MAIN_MEM1_SIZE);
  del(Config::MAIN_MEM2_SIZE);
  del(Config::MAIN_DSP_THREAD);
  del(Config::MAIN_EMULATION_SPEED);
  del(Config::MAIN_FAST_DISC_SPEED);
  del(Config::MAIN_CUSTOM_RTC_ENABLE);
  del(Config::MAIN_CUSTOM_RTC_VALUE);

  // ---- Misc gameplay / boot feature toggles ----
  del(Config::MAIN_SKIP_IPL);                  // boot: GC IPL/BIOS intro skip
  del(Config::MAIN_EMULATE_SKYLANDER_PORTAL);  // peripheral emulation (default off)
  // Slot B also holds memory cards and other custom attachments. Reset the microphone
  // peripheral only; preserve non-microphone assignments in every layer and their fallback.
  for (Config::LayerType lt : layers)
  {
    const auto layer = Config::GetLayer(lt);
    if (layer && layer->Get(Config::MAIN_SLOT_B) == ExpansionInterface::EXIDeviceType::Microphone)
      Config::DeleteKey(lt, Config::MAIN_SLOT_B);
  }

  // ---- Audio ----
  del(Config::MAIN_AUDIO_BACKEND);
  del(Config::MAIN_AUDIO_VOLUME);
  del(Config::MAIN_AUDIO_BUFFER_SIZE);
  del(Config::MAIN_AUDIO_FILL_GAPS);
  del(Config::MAIN_AUDIO_PRESERVE_PITCH);
  del(Config::MAIN_AUDIO_MUTE_ON_DISABLED_SPEED_LIMIT);
  del(Config::MAIN_MUTE_SWITCH_MODE);
  del(Config::MAIN_DPL2_DECODER);
  del(Config::MAIN_DPL2_QUALITY);
  del(Config::MAIN_AUDIO_SPATIAL);
  del(Config::MAIN_AUDIO_SPATIAL_HEAD_TRACKING);
  del(Config::MAIN_AUDIO_FX_DELAY_ENABLED);
  del(Config::MAIN_AUDIO_FX_DELAY_MS);
  del(Config::MAIN_AUDIO_FX_DELAY_FEEDBACK);
  del(Config::MAIN_AUDIO_FX_CRUSH_ENABLED);
  del(Config::MAIN_AUDIO_FX_CRUSH_BITS);
  del(Config::MAIN_AUDIO_FX_CRUSH_DOWNSAMPLE);
  del(Config::MAIN_AUDIO_FX_EQ_ENABLED);
  del(Config::MAIN_AUDIO_FX_EQ_LOW_DB);
  del(Config::MAIN_AUDIO_FX_EQ_MID_DB);
  del(Config::MAIN_AUDIO_FX_EQ_HIGH_DB);
  del(Config::MAIN_AUDIO_AU_CHAIN);
  del(Config::MAIN_EMULATE_WII_SPEAK);  // peripheral emulation (default off)
  del(Config::MAIN_WII_SPEAK_MUTED);
  del(Config::MAIN_WII_SPEAK_VOLUME_MODIFIER);

  // ---- Graphics: general / backend / resolution ----
  del(Config::MAIN_GFX_BACKEND);
  del(Config::GFX_VSYNC);
  del(Config::GFX_ASPECT_RATIO);
  del(Config::GFX_EFB_SCALE);
  del(Config::GFX_WIDESCREEN_HACK);
  del(Config::GFX_DISABLE_FOG);
  del(Config::GFX_ENABLE_GPU_TEXTURE_DECODING);
  del(Config::GFX_ASYNC_PRESENT);
  del(Config::GFX_SHADER_COMPILATION_MODE);
  del(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING);
  del(Config::GFX_EFB_PREWARM);
  del(Config::GFX_SHADER_COMPILER_THREADS);
  del(Config::GFX_SHADER_PRECOMPILER_THREADS);
  del(Config::GFX_CROP_TO_ASPECT_RATIO);

  // ---- Graphics: enhancements ----
  del(Config::GFX_ENHANCE_FORCE_TRUE_COLOR);
  del(Config::GFX_ENHANCE_DISABLE_COPY_FILTER);
  del(Config::GFX_ENHANCE_MAX_ANISOTROPY);
  del(Config::GFX_ENHANCE_ARBITRARY_MIPMAP_DETECTION);
  del(Config::GFX_ENHANCE_ARBITRARY_MIPMAP_DETECTION_THRESHOLD);
  del(Config::GFX_ENHANCE_HDR_OUTPUT);
  del(Config::GFX_ENHANCE_OUTPUT_RESAMPLING);
  del(Config::GFX_MTL_METALFX_SPATIAL_UPSCALE);
  del(Config::GFX_MSAA);
  del(Config::GFX_SSAA);

  // ---- Graphics: hacks (incl. iCube perf) ----
  del(Config::GFX_HACK_BBOX_ENABLE);
  del(Config::GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES);
  del(Config::GFX_HACK_EFB_ACCESS_ENABLE);
  del(Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM);
  del(Config::GFX_HACK_SKIP_XFB_COPY_TO_RAM);
  del(Config::GFX_HACK_IMMEDIATE_XFB);
  del(Config::GFX_HACK_COPY_EFB_SCALED);
  del(Config::GFX_HACK_EFB_EMULATE_FORMAT_CHANGES);
  del(Config::GFX_HACK_VERTEX_ROUNDING);
  del(Config::GFX_HACK_FORCE_PROGRESSIVE);
  del(Config::GFX_HACK_DEFER_EFB_COPIES);
  del(Config::GFX_HACK_NEON_TEXTURE_DECODE);   // default true -> optimized
  del(Config::GFX_HACK_GPU_EFB_PEEK_RESOLVE);  // default false
  del(Config::GFX_HACK_VI_SKIP_MODE);
  del(Config::GFX_HACK_VI_SKIP);
  del(Config::GFX_HACK_VI_DECIMATE_INTERLACE);
  del(Config::GFX_HACK_FAST_TEXTURE_SAMPLING);
  del(Config::GFX_HACK_FAST_MATH);
  del(Config::GFX_USE_COMPUTE_EFBXFB);
  del(Config::GFX_USE_COMPUTE_VERTEX_DECODE);
  del(Config::GFX_HACK_NO_MIPMAPPING);
  del(Config::GFX_HACK_EARLY_XFB_OUTPUT);
  del(Config::GFX_HACK_SKIP_DUPLICATE_XFBS);
  del(Config::GFX_HACK_DISABLE_COPY_TO_VRAM);
  del(Config::GFX_HACK_EFB_DEFER_INVALIDATION);
  del(Config::GFX_BBOX_SYNC_MODE);  // iCube bbox latch; default 0 (Latched)

  // ---- Graphics: advanced/rendering ----
  del(Config::GFX_FAST_DEPTH_CALC);
  del(Config::GFX_MTL_USE_PRESENT_DRAWABLE);     // TriState; default Auto
  del(Config::GFX_MTL_MANUALLY_UPLOAD_BUFFERS);  // TriState; default Auto
  del(Config::GFX_ENABLE_WIREFRAME);             // debug-only; default false
  del(Config::GFX_ENABLE_PIXEL_LIGHTING);
  del(Config::GFX_BACKEND_MULTITHREADING);
  del(Config::GFX_SHADER_CACHE);
  del(Config::GFX_SAVE_TEXTURE_CACHE_TO_STATE);
  del(Config::GFX_PREFER_VS_FOR_LINE_POINT_EXPANSION);
  del(Config::GFX_CPU_CULL);
  del(Config::GFX_HIRES_TEXTURES);
  del(Config::GFX_CACHE_HIRES_TEXTURES);
  del(Config::GFX_MODS_ENABLE);

  // Force performant values whose compiled default is CONSERVATIVE on iOS, so "reset to optimal"
  // actually lands on the fast configuration instead of the slow upstream default.
  //
  // MAIN_CPU_THREAD (dual-core): back to its compiled default, ON since 2026-10-08. It used to be
  // forced OFF here because dual-core hung most games on the CachedInterpreter (6af4263ec3); that
  // hang is gone. (fastmem, EFB-to-texture/XFB-to-texture on, 1x IR, MMU/accurate-cache off all DO
  // compile to the optimal default, so deleting those is correct — but fast-disc, DSP-thread, and
  // immediate-XFB do NOT compile to iCube's value; they're forced just below.)
  del(Config::MAIN_CPU_THREAD);

  // GFX_WAIT_FOR_SHADERS_BEFORE_STARTING defaults FALSE upstream, which gives the awful combo of
  // Synchronous shader compilation WITHOUT precompiling = mid-gameplay stutter. iCube precompiles
  // up front (one-time boot wait, then no stutter), so force it on at reset too — a plain
  // delete-to-default would silently land back on the stuttery upstream default. The mode is
  // deleted above and lands on the compiled iOS/tvOS default, Hybrid Ubershaders
  // (GraphicsSettings.cpp).
  Config::SetBase(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, true);
  // Match DolphinCoreService's speed-first launch default (compiled default is 128).
  Config::SetBase(Config::GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES, 0);

  // fast-disc, DSP-on-thread, and immediate-XFB all compile to the CONSERVATIVE upstream default
  // (false) — the OPPOSITE of what DolphinCoreService applies at launch via SetBaseIfUnspecified.
  // A plain delete-to-default silently lands them on the slow upstream value (the user-visible bug:
  // "reset flips some Generals to the opposite of recommended"), so force iCube's value here too,
  // matching the startup defaults. (GFX_ASYNC_PRESENT already compiles to true on Apple ARM64, so
  // it's correctly covered by the delete above.)
  Config::SetBase(Config::MAIN_FAST_DISC_SPEED, true);
  Config::SetBase(Config::MAIN_DSP_THREAD, true);
  Config::SetBase(Config::GFX_HACK_IMMEDIATE_XFB, true);

  // Fastmem compiles to true, which is wrong on a device without it. Seed both keys the way
  // DolphinCoreService does at launch instead of leaving them on the compiled value until then.
  const bool fastmemAvailable = [FastmemManager shared].fastmemAvailable;
  Config::SetBase(Config::MAIN_FASTMEM, fastmemAvailable);
  Config::SetBase(Config::MAIN_FASTMEM_ARENA, fastmemAvailable);

  // GFX_HACK_VI_SKIP_MODE compiles to TriState::Auto on Apple (GraphicsSettings.cpp). Reset should
  // land on Auto too — Auto is the bounded (4-skip cap) FALLBACK catch-up for the
  // adaptive-clock-OFF case, and when the adaptive clock is ON (the default) the runtime resolver
  // forces VISkip Off anyway. So the plain del(GFX_HACK_VI_SKIP_MODE) above is the correct reset;
  // no forced override here. (Matches the DolphinCoreService launch default, which also
  // SetBaseIfUnspecified's Auto.)

  // NOTE: intentionally NOT reset (identity/custom/non-gameplay):
  //   - DSU servers/enable (ciface DualShockUDPClient::SERVERS / SERVERS_ENABLED)
  //   - RA_USERNAME / RA_HOST_URL / RA_* (RetroAchievements login)
  //   - GetInfoForSIDevice / GetInfoForWiimoteSource (controller assignments)
  //   - MAIN_INPUT_BACKGROUND_INPUT, wiimote scanning/speaker (input prefs)
  //   - SYSCONF_* and MAIN_WII_* region/console identity
  //   - MAIN_GFX/perf stats overlays (cosmetic; left as-is)
}

+ (void)resetCirOptimizationsToDefaults
{
  DeleteCirKeys(Config::LayerType::Base);
  DeleteCirKeys(Config::LayerType::CurrentRun);
  Config::Save();
}

static NSString* BaseLayerKeyName(const Config::Location& location)
{
  const std::string name =
      Config::GetSystemName(location.system) + "." + location.section + "." + location.key;
  return [NSString stringWithUTF8String:name.c_str()];
}

+ (NSDictionary<NSString*, NSString*>*)baseLayerSnapshot
{
  NSMutableDictionary<NSString*, NSString*>* snapshot = [NSMutableDictionary dictionary];
  const std::shared_ptr<Config::Layer> base = Config::GetLayer(Config::LayerType::Base);
  if (!base)
    return snapshot;
  for (const auto& [location, value] : base->GetLayerMap())
  {
    if (value)
      snapshot[BaseLayerKeyName(location)] = [NSString stringWithUTF8String:value->c_str()];
  }
  return snapshot;
}

+ (nullable NSDictionary<NSString*, NSString*>*)savedBaseConfigSnapshot
{
  NSMutableDictionary<NSString*, NSString*>* snapshot = [NSMutableDictionary dictionary];
  // The two files the repair rules cover ("Dolphin.*" and "Graphics.*" keys).
  const std::pair<Config::System, unsigned int> files[] = {
      {Config::System::Main, F_DOLPHINCONFIG_IDX},
      {Config::System::GFX, F_GFXCONFIG_IDX},
  };
  for (const auto& [system, path_index] : files)
  {
    const std::string& path = File::GetUserPath(path_index);
    if (!File::Exists(path))
      continue;
    Common::IniFile ini;
    if (!ini.Load(path))
      return nil;
    for (const auto& section : ini.GetSections())
    {
      for (const auto& [key, value] : section.GetValues())
      {
        const Config::Location location{system, section.GetName(), key};
        snapshot[BaseLayerKeyName(location)] = [NSString stringWithUTF8String:value.c_str()];
      }
    }
  }
  return snapshot;
}

+ (void)restoreBaseLayerSnapshot:(NSDictionary<NSString*, NSString*>*)snapshot
{
  const std::shared_ptr<Config::Layer> base = Config::GetLayer(Config::LayerType::Base);
  if (!base)
    return;
  std::vector<Config::Location> added;
  for (const auto& [location, value] : base->GetLayerMap())
  {
    if (value && snapshot[BaseLayerKeyName(location)] == nil)
      added.push_back(location);
  }
  for (const auto& location : added)
    base->DeleteKey(location);
  for (NSString* name in snapshot)
  {
    // "<system>.<section>.<key>": system and section names hold no dots; a key may.
    NSArray<NSString*>* parts = [name componentsSeparatedByString:@"."];
    if (parts.count < 3)
      continue;
    const std::optional<Config::System> system = Config::GetSystemFromName(parts[0].UTF8String);
    if (!system)
      continue;
    NSString* key =
        [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@"."];
    base->Set(Config::Location{*system, parts[1].UTF8String, key.UTF8String},
              std::string(snapshot[name].UTF8String));
  }
  Config::OnConfigChanged();
}

+ (NSDictionary<NSString*, NSString*>*)deleteBaseLayerKeys:(NSArray<NSString*>*)keys
{
  NSMutableDictionary<NSString*, NSString*>* deleted = [NSMutableDictionary dictionary];
  const std::shared_ptr<Config::Layer> base = Config::GetLayer(Config::LayerType::Base);
  if (!base || keys.count == 0)
    return deleted;
  NSMutableSet<NSString*>* wanted = [NSMutableSet setWithCapacity:keys.count];
  for (NSString* key in keys)
    [wanted addObject:key.lowercaseString];
  std::vector<std::pair<Config::Location, NSString*>> doomed;
  for (const auto& [location, value] : base->GetLayerMap())
  {
    NSString* name = BaseLayerKeyName(location);
    if (value && [wanted containsObject:name.lowercaseString])
    {
      doomed.emplace_back(location, name);
      deleted[name] = [NSString stringWithUTF8String:value->c_str()];
    }
  }
  for (const auto& [location, name] : doomed)
    base->DeleteKey(location);
  if (!doomed.empty())
    Config::OnConfigChanged();
  return deleted;
}

+ (void)resetGameplayUserDefaults
{
  NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
  // Stop the adaptive-clock loop BEFORE clearing its keys. Removing
  // `adaptive_clock_enable` does not cancel an already-armed timer: the loop is
  // guarded by `_adaptiveClockTimer` existing (EmulationCoordinator.mm:695), not by
  // re-reading the preference, so a reset during a running game left the controller
  // alive and still writing CurrentRun clock values underneath the freshly-reset
  // config. Observed as "I reset settings and the CPU clock is still 70%".
  // setAdaptiveClockEnabled:NO cancels the timer and clears the CurrentRun keys the
  // controller owns; the removeObjectForKey below then leaves the preference absent
  // rather than explicitly false, so the app-side default applies again.
  [[EmulationCoordinator shared] setAdaptiveClockEnabled:NO];
  // Removing a key makes the app-side default apply again, e.g. the vertex loader
  // defaults to NEON when icube_vertex_loader_mode is unset (EmulationCoordinator
  // ICubeJitlessVertexLoaderType), and triple-buffering defaults to true.
  NSArray<NSString*>* gameplayKeys = @[
    @"adaptive_clock_enable",
    @"adaptive_clock_frame_feedback",
    @"adaptive_clock_schema_v",
    @"adaptive_clock_speed_threshold",
    @"adaptive_clock_sweep_step",
    @"icube_vertex_loader_mode",
    @"gfx_triple_buffering",
    @"gfx_managed_drawables",
    @"gfx_force_scale_one_non_promo",
    @"icube.presentationQuality",
    @"ui_frame_cap",
    @"icube.renderDiagnostics",
    @"ui_gfx_backend",
    @"fast_forward_speed_percent",
    @"icube.fullSizeRoomLight",
  ];
  for (NSString* k in gameplayKeys)
  {
    [d removeObjectForKey:k];
  }
  // Per-game learned adaptive-clock baselines: prefix-scan exactly like
  // EmulationCoordinator does when reading them back.
  NSDictionary<NSString*, id>* all = [d dictionaryRepresentation];
  for (NSString* key in all)
  {
    if ([key hasPrefix:@"adaptive_clock_cpu_"] || [key hasPrefix:@"adaptive_clock_vi_"])
    {
      [d removeObjectForKey:key];
    }
  }
}

+ (void)resetAllToDefaults
{
  // Reset gameplay/perf settings (video, hacks, resolution, shaders, CPU, audio)
  // to their optimized compiled defaults, WITHOUT touching identity/custom data
  // (remote-source logins, servers, imported library, RetroAchievements creds,
  // controller device assignments). See resetGameplayConfigKeys for the explicit
  // RESET vs PRESERVE split.
  [DOLConfigBridge resetGameplayConfigKeys];
  [DOLConfigBridge resetGameplayUserDefaults];
  // Persist Base layer to disk; defaults remain for the cleared keys.
  Config::Save();
}

+ (void)flushSettingsToDisk
{
  // Persist any in-memory Base config changes to the INI. Most setters write Base via
  // SetBaseOrCurrent without an immediate Save(), so a setting toggled in the menu would
  // otherwise be lost on app termination (it reverts to its compiled/launch default on the
  // next launch — the visible "some toggles forget their value" bug). Called on app
  // background. Safe while emulating: per-game changes live in CurrentRun, and Save() only
  // serializes the Base layer.
  Config::Save();
}

+ (NSInteger)skylanderLoadFromPath:(NSString*)path
{
  std::string p = std::string(path.UTF8String);
  File::IOFile sky_file(p, "r+b");
  if (!sky_file)
    return -1;
  auto& system = Core::System::GetInstance();
  u8 slot = system.GetSkylanderPortal().LoadSkylander(
      std::make_unique<IOS::HLE::USB::SkylanderFigure>(std::move(sky_file)));
  return slot == 0xFF ? -1 : (slot + 1);
}
// A slot that never held a figure has a null `figure`, which RemoveSkylander dereferenced
// (ICUBE-MP). The core guards it now; checking here as well covers a prebuilt core slice that
// predates that guard.
static bool RemoveLoadedSkylander(IOS::HLE::USB::SkylanderPortal& portal, NSInteger index)
{
  if (index < 0 || index >= MAX_SKYLANDERS)
    return false;
  const auto* skylander = portal.GetSkylander((u8)index);
  return skylander && skylander->figure && portal.RemoveSkylander((u8)index);
}

+ (BOOL)skylanderRemoveAtSlot:(NSInteger)slot
{
  auto& system = Core::System::GetInstance();
  return RemoveLoadedSkylander(system.GetSkylanderPortal(), slot - 1) ? YES : NO;
}
+ (void)skylanderClearAll
{
  auto& system = Core::System::GetInstance();
  for (NSInteger i = 0; i < MAX_SKYLANDERS; i++)
    RemoveLoadedSkylander(system.GetSkylanderPortal(), i);
}

// MARK: - DSU Client (Cemuhook DualShock UDP) bridging

+ (BOOL)dsuClientEnabled
{
  return Config::Get(ciface::DualShockUDPClient::Settings::SERVERS_ENABLED);
}

+ (void)setDsuClientEnabled:(BOOL)enabled
{
  Config::SetBaseOrCurrent(ciface::DualShockUDPClient::Settings::SERVERS_ENABLED, (bool)enabled);
  Config::Save();
}

+ (NSString*)dsuServersString
{
  const std::string v = Config::Get(ciface::DualShockUDPClient::Settings::SERVERS);
  return [NSString stringWithUTF8String:v.c_str()];
}

+ (void)setDsuServersString:(NSString*)servers
{
  const char* cstr = servers ? servers.UTF8String : "";
  Config::SetBaseOrCurrent(ciface::DualShockUDPClient::Settings::SERVERS, std::string(cstr));
  Config::Save();
}

+ (NSArray<NSDictionary<NSString*, id>*>*)dsuServersParsed
{
  NSMutableArray* arr = [NSMutableArray array];
  NSString* raw = [self dsuServersString];
  if (raw.length == 0)
    return arr;
  // One-time normalization: strip stray '@' characters introduced by older builds
  if ([raw containsString:@"@"])
  {
    NSString* normalized = [raw stringByReplacingOccurrencesOfString:@"@" withString:@""];
    if (![normalized isEqualToString:raw])
    {
      [self setDsuServersString:normalized];  // also saves
      raw = normalized;
    }
  }
  NSArray<NSString*>* entries = [raw componentsSeparatedByString:@";"];
  for (NSString* e in entries)
  {
    if (e.length == 0)
      continue;
    NSArray<NSString*>* parts = [e componentsSeparatedByString:@":"];
    if (parts.count < 3)
      continue;
    NSString* desc = [parts[0]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString* addr = [parts[1]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSInteger port = (parts[2].integerValue);
    [arr addObject:@{@"description" : desc ?: @"", @"address" : addr ?: @"", @"port" : @(port)}];
  }
  return arr;
}

+ (void)addDsuServer:(NSString*)desc address:(NSString*)address port:(NSInteger)port
{
  if (desc.length == 0)
    desc = @"DS4";
  if (address.length == 0)
    return;
  if (port <= 0 || port >= 65536)
    return;
  // Sanitize address (remove stray '@')
  NSString* addr =
      [address stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSRange at = [addr rangeOfString:@"@"];
  if (at.location != NSNotFound)
  {
    addr = [addr substringToIndex:at.location];
  }
  NSString* raw = [self dsuServersString];
  NSString* entry = [NSString stringWithFormat:@"%@:%@:%ld;", desc, addr, (long)port];
  // Avoid duplicate exact entries
  if (raw && [raw containsString:entry])
    return;
  NSString* updated = raw ? [raw stringByAppendingString:entry] : entry;
  [self setDsuServersString:updated];  // also saves
}

+ (void)removeDsuServerAtIndex:(NSInteger)index
{
  if (index < 0)
    return;
  NSString* raw = [self dsuServersString];
  if (raw.length == 0)
    return;
  NSMutableArray<NSString*>* entries = [[raw componentsSeparatedByString:@";"] mutableCopy];
  // Remove empty tail element if present due to trailing ';'
  if (entries.lastObject.length == 0)
    [entries removeLastObject];
  if (index >= (NSInteger)entries.count)
    return;
  [entries removeObjectAtIndex:index];
  // Rebuild string ensuring trailing ';'
  NSMutableString* rebuilt = [NSMutableString string];
  for (NSString* e in entries)
  {
    if (e.length == 0)
      continue;
    [rebuilt appendString:e];
    [rebuilt appendString:@";"];
  }
  [self setDsuServersString:rebuilt];  // also saves
}

+ (NSUInteger)dsuClientRxCount
{
  return (NSUInteger)ciface::DualShockUDPClient::g_rx_counter.load(std::memory_order_relaxed);
}

@end
