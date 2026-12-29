// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "DolphinCoreService.h"
#import "DOLConfigBridge.h"

#import "Core/Config/GraphicsSettings.h"
#import "Core/Config/MainSettings.h"
#import "Core/Config/UISettings.h"
#import "Core/Core.h"
#import "Core/DolphinAnalytics.h"
#import "Core/HW/GCPad.h"
#import "Core/HW/Wiimote.h"
#import "Core/System.h"
#import "VideoBackends/Metal/VideoBackend.h"
#import "VideoCommon/VideoConfig.h"  // Defines TriState enum (GraphicsSettings.h only forward-declares it)
#ifdef USE_RETRO_ACHIEVEMENTS
#import "Core/AchievementManager.h"
#endif

#import "Common/FileUtil.h"
#import "Common/Logging/LogManager.h"
#import "Common/MsgHandler.h"

#import "InputCommon/ControllerInterface/ControllerInterface.h"
#import "InputCommon/InputConfig.h"

#import "UICommon/UICommon.h"

#include "Common/Config/Config.h"
#import "EmulationCoordinator.h"
#import "FastmemManager.h"
#import "FoundationStringUtil.h"
#import "HostQueue.h"
#import "LocalizationUtil.h"
#import "MsgAlertManager.h"
#import "Swift.h"
#import "TerminationDrain.h"

#import "PGOFlush.h"
#import "PipelineArchiveBackgroundSave.h"
#import "TVEmulationBridge.h"

#import <os/log.h>

#include <atomic>
#include <chrono>
#include <cstdlib>
#include <thread>
#include <unistd.h>
#import "ICubeLog.h"

namespace
{
/// One shared deadline for normal shutdown and the SIGTERM fallback. Leave room
/// in the five-second watchdog window for UIKit and other services.
constexpr auto kTerminateBudget = std::chrono::milliseconds(1500);
/// True from entering the background until the app is active again.
std::atomic<bool> s_appBackgrounded{false};
std::chrono::steady_clock::time_point TerminationDeadline()
{
  static const auto deadline = std::chrono::steady_clock::now() + kTerminateBudget;
  return deadline;
}

dispatch_group_t StartFinalWrites()
{
  static dispatch_group_t writes = dispatch_group_create();
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    const auto deadline = TerminationDeadline();
    auto queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_async(writes, queue, ^{
      // Give the Metal object-cache destructor the remaining budget to save dirty pipelines.
      // Never serialize a live renderer (ICUBE-XF), even when teardown misses the deadline.
      if (!DOLDrainForTermination(
              deadline,
              ^{
                return Core::GetState(Core::System::GetInstance());
              },
              ^{
                Core::Stop(Core::System::GetInstance());
              },
              ^{
                Config::Save();
              }))
        os_log_error(OS_LOG_DEFAULT, "iCube shutdown timed out before final config save");
    });
    dispatch_group_async(writes, queue, ^{
      ICubePGOFlush();
    });
  });
  return writes;
}

/// Ends the process before C++ static destruction, with fallback writes when UIKit skips
/// willTerminate.
///
/// exit() is reached two ways, both while other threads still run: after willTerminate (the user
/// swiping the app away), and straight from UIKit's SIGTERM handler, which skips willTerminate and
/// can land mid-game. The static destructors that follow destroy Config's layers and mutexes; a
/// dirty Base layer saving itself from its destructor, or any thread still calling Config::Get,
/// then locks a destroyed mutex and throws "mutex lock failed: Invalid argument" (Sentry ICUBE-G
/// from willTerminate, ICUBE-FJ from SIGTERM). atexit handlers run in reverse registration order,
/// so registering this after UICommon::Init (and again in willTerminate) runs it before them.
void ExitWithoutStaticDestructors()
{
  const auto writes = StartFinalWrites();
  const auto remaining = TerminationDeadline() - std::chrono::steady_clock::now();
  const auto timeout = std::chrono::duration_cast<std::chrono::nanoseconds>(remaining).count();
  if (dispatch_group_wait(writes, dispatch_time(DISPATCH_TIME_NOW, timeout)) != 0)
    os_log_error(OS_LOG_DEFAULT, "iCube final writes exceeded the termination deadline");
  _exit(0);
}

template <typename T>
static inline void SetBaseIfUnspecified(const Config::Info<T>& info, const T& value)
{
  // Seed the default ONLY when the key has never been written to the persisted Base layer.
  // The old check (active layer == Base) re-applied the default on EVERY launch and clobbered
  // the user's own UI changes, which also persist to Base — so any toggle the user flipped
  // (Immediate XFB, EFB-copy hacks, etc.) silently reset to this default on the next boot.
  // Checking Base-layer presence instead means: seed on genuine first-run, then respect whatever
  // the user sets. A higher-priority layer (game ini, current-run) still wins at read time.
  if (!Config::GetLayer(Config::LayerType::Base)->Exists(info.GetLocation()))
    Config::SetBase(info, value);
}
}  // namespace

@implementation DolphinCoreService

+ (void)seedLaunchDefaultsWithFastmemAvailable:(BOOL)fastmemAvailable
{
  SetBaseIfUnspecified(Config::MAIN_USE_GAME_COVERS, true);

  const bool fastmem = fastmemAvailable;
  SetBaseIfUnspecified(Config::MAIN_FASTMEM, fastmem);
  SetBaseIfUnspecified(Config::MAIN_FASTMEM_ARENA, fastmem);
  SetBaseIfUnspecified(Config::MAIN_FAST_DISC_SPEED, true);
  SetBaseIfUnspecified(Config::MAIN_DSP_THREAD, true);
  // Dual-core: intentionally NOT set here. DEFAULT_CPU_THREAD (MainSettings.cpp) is the default,
  // ON since 2026-10-08, so no explicit seed is needed. An earlier
  // SetBaseIfUnspecified(false) was redundant AND made the dual-core toggle appear to force-reset
  // back to off — removing it lets the user's toggle persist normally. (Dual-core ON deadlocks
  // most games on the lean CachedInterpreter, so single-core is the right default — but that IS
  // the upstream default; let the user opt in if they want it.)
  // Speed-first video/CPU defaults
  SetBaseIfUnspecified(Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM, true);
  SetBaseIfUnspecified(Config::GFX_HACK_SKIP_XFB_COPY_TO_RAM, true);
  SetBaseIfUnspecified(Config::GFX_HACK_IMMEDIATE_XFB, true);
  // Texture Cache Accuracy: Fast (0 samples) instead of the fork's Medium (128).
  SetBaseIfUnspecified(Config::GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES, 0);
  // "Ignore Format Changes" off: emulate EFB format changes.
  SetBaseIfUnspecified(Config::GFX_HACK_EFB_EMULATE_FORMAT_CHANGES, true);
  // GFX_HACK_VI_SKIP: do NOT default ON on this rebaseline. VISkip lets the throttle DROP VI
  // interrupts (VideoInterface.cpp:987 early-returns before asserting IR_INT) whenever the core
  // lags >~20ms, as a catch-up. On HEAD's lean CachedInterpreter, CPU-heavy titles run
  // CHRONICALLY >20ms behind realtime, so VISkip pins PERMANENTLY on and starves the game of
  // vblank IRQs -> the main loop stalls. That is the "boot lockup": HUD freezes; pause/continue
  // fires ResetThrottle (CoreTiming.cpp:113) which clears the lag flag and unsticks it for a few
  // seconds until it drifts back past the 20ms threshold and re-wedges. Manual downclocking
  // (or the adaptive clock) fixes it by keeping the core inside the 20ms window. NOTE: the good
  // icube-testflight branch ALSO defaults this ON, but its faster custom CIR stays within the
  // window so it never wedges — so this is a lean-CIR-speed limitation, not a wrong default per se.
  SetBaseIfUnspecified(Config::GFX_HACK_VI_SKIP, false);
  // The legacy GFX_HACK_VI_SKIP bool above is NOT what the runtime reads.
  // CoreTimingManager::GetVISkip (CoreTiming.cpp:502-522) consults the tri-state
  // GFX_HACK_VI_SKIP_MODE, which "supersedes the legacy bool" (CoreTiming.cpp:507). Default it to
  // Auto: Auto is the FALLBACK catch-up for when the adaptive clock is OFF (it really helps on some
  // games). When the adaptive clock is ON (the default), the resolver forces VISkip Off at runtime
  // anyway (CoreTiming GetVISkip), so this default only takes effect in the adaptive-off case. The
  // bounded-Auto (4-skip cap) prevents hard-pinning, so it no longer permanently starves vblank
  // IRQs even on the lean CachedInterpreter.
  SetBaseIfUnspecified(Config::GFX_HACK_VI_SKIP_MODE, TriState::Auto);
  SetBaseIfUnspecified(Config::MAIN_ACCURATE_NANS, false);
  SetBaseIfUnspecified(Config::MAIN_SYNC_GPU, false);

  // Enforce safe shader compiler limits
  const int hw = (int)[[NSProcessInfo processInfo] processorCount];
  const int threads = std::max(1, std::min(2, hw - 1));
  SetBaseIfUnspecified(Config::GFX_SHADER_COMPILER_THREADS, threads);
  SetBaseIfUnspecified(Config::GFX_SHADER_PRECOMPILER_THREADS, threads);

  // Precompile known shaders during boot to reduce first-use stutter on the JIT-less path.
  SetBaseIfUnspecified(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, true);

  // Prefer asynchronous present on iOS/tvOS by default (can be toggled in UI)
  SetBaseIfUnspecified(Config::GFX_ASYNC_PRESENT, true);

  // Prefer predictable performance on JIT-less installs. Auto fit-window may raise
  // internal resolution several steps on high-density screens; keep it opt-in.
  // SetBaseIfUnspecified preserves the user's explicit resolution selection.
  SetBaseIfUnspecified(Config::GFX_EFB_SCALE, 1);

  // WiiConnect24 through WiiLink is on unless the user turned it off. The compiled default is
  // off; a stored choice, either way, is already in the Base layer and is left alone.
  SetBaseIfUnspecified(Config::MAIN_WII_WIILINK_ENABLE, true);
}

- (BOOL)application:(UIApplication*)application
    didFinishLaunchingWithOptions:(NSDictionary<UIApplicationLaunchOptionsKey, id>*)launchOptions
{
  Core::DeclareAsHostThread();

  UICommon::SetUserDirectory(FoundationToCppString([UserFolderUtil getUserFolder]));
  UICommon::CreateDirectories();

  // Ensure Logger.ini is present in user folder
  NSURL* loggerIniPath = [[NSBundle mainBundle] URLForResource:@"Logger" withExtension:@"ini"];
  if (loggerIniPath)
  {
    std::string loggerIniCppPath = FoundationToCppString([loggerIniPath path]);
    File::Copy(loggerIniCppPath, File::GetUserPath(F_LOGGERCONFIG_IDX));
  }
  // The copy above never overwrites, so an install made under the old all-types-on default keeps
  // it. Move it to the quiet default before the rewrite below and LogManager's init read it.
  [ICubeLoggerIniMigration
      runAtLaunchWithIniPath:CppToFoundationString(File::GetUserPath(F_LOGGERCONFIG_IDX))];

  // Configure libcurl to use bundled CA bundle for SSL
  NSString* caPath = [[NSBundle mainBundle] pathForResource:@"cacert" ofType:@"pem"];
  if (caPath.length > 0)
  {
    setenv("CURL_CA_BUNDLE", [caPath UTF8String], 1);
  }

  // Apply UI overrides for console logging and verbosity before logging init
  BOOL logsEnabled = [[NSUserDefaults standardUserDefaults] boolForKey:@"logger_console_enabled"];
  NSInteger verbosity =
      [[NSUserDefaults standardUserDefaults] integerForKey:@"logger_console_verbosity"];
  if (verbosity <= 0)
    verbosity = ICubeLoggerIniMigration.defaultVerbosity;
  {
    // [Options] keys only (a comment or another section holding the same text is not touched).
    // No window listener exists when LogManager initializes; the debug bench registers and enables
    // its own at runtime, so WriteToWindow stays off: a True here (an old default, or a saved bench
    // run) would make every enabled log line count as having a listener.
    [ICubeLoggerIniMigration
        applyLaunchOptionsToIniPath:CppToFoundationString(File::GetUserPath(F_LOGGERCONFIG_IDX))
                     consoleEnabled:logsEnabled
                          verbosity:verbosity];
  }

  UICommon::Init();
  // MainActor launch dispatch completes this migration/save before CloudSync starts its task.
  [DOLConfigBridge migrateLegacyDefaultISO];

  // Console logging is the diagnostic mode: every log type, at the verbosity chosen above. The
  // file default keeps only the types worth a warning, so widen at runtime (not in the file, which
  // would stay widened once logging is turned off again).
  if (logsEnabled)
  {
    if (auto* logManager = Common::Log::LogManager::GetInstance())
    {
      for (int type = 0; type < static_cast<int>(Common::Log::LogType::NUMBER_OF_LOGS); ++type)
        logManager->SetEnable(static_cast<Common::Log::LogType>(type), true);
    }
  }

#if TARGET_OS_IOS
  // Sweep `.importing` files left by an import that iOS killed mid-copy (see DOLImportStaging).
  [DOLImportStaging removeStaleStagedImportsInFolder:[UserFolderUtil getSoftwareFolder]];
#endif

  // Sweep what an interrupted disc patch left behind (expanded ISOs, half-written copies).
  [DOLDiscPatchSweep sweep];
  // Single-play mod descriptors (Cache/ModRuns) outlive their game only if the app was killed
  // mid-play.
  [DOLModDescriptorStore sweepRuns];
  // Temporary files a save left behind when the app was killed mid-write. Runs off this thread.
  [DOLStateTempSweeper sweepAtLaunch];

  [[MsgAlertManager shared] registerHandler];

  Common::RegisterStringTranslator([](const char* text) {
    return FoundationToCppString(DOLCoreLocalizedString(CToFoundationString(text)));
  });

  // Default the adaptive clock ON for never-set installs. The adaptive loop in
  // EmulationCoordinator.mm gates on this NSUserDefault (EmulationCoordinator.mm:360) which
  // otherwise defaults false, so the catch-up clock never engaged out of the box. registerDefaults
  // does NOT override a user's explicit choice — only the never-set case — so this is safe for both
  // fresh and existing installs.
  [[NSUserDefaults standardUserDefaults] registerDefaults:@{
    @"adaptive_clock_enable" : @YES,
    @"adaptive_clock_frame_feedback" : @YES,
  }];

  // One-time repair of settings older builds saved by mistake (SettingsRepair.swift). Before the
  // seeds below, so a key it deletes is seeded again where the launch has a value for it.
  const bool fastmemAvailable = [FastmemManager shared].fastmemAvailable;
  [ICubeSettingsRepair runAtLaunchWithFastmemAvailable:fastmemAvailable];

  // Move the old CoreAudio effect chain from UserDefaults into Config. Needs the Base layer, which
  // UICommon::Init() creates above; run from AppDelegate it crashed every launch (ICUBE-FS).
  [DOLConfigBridge migrateLegacyAudioEffectDefaults];

  [DolphinCoreService seedLaunchDefaultsWithFastmemAvailable:fastmemAvailable];

  WindowSystemInfo wsi;
  wsi.type = WindowSystemType::iOS;

  UICommon::InitControllers(wsi);

  // This technically doesn't send any reports since we disabled analytics...
  // However, it initializes DolphinAnalytics, which we need to do before starting any Wii games.
  DolphinAnalytics::Instance().ReportDolphinStart("ios");

#ifdef USE_RETRO_ACHIEVEMENTS
  AchievementManager::GetInstance().Init(nullptr);
  // 2512: SetUpdateCallback became a HookableEvent; the hook must outlive registration.
  static Common::EventHook s_raUpdateHook = AchievementManager::GetInstance().update_event.Register(
      [](const AchievementManager::UpdatedItems& items) {
        if (items.failed_login_code != 0)
        {
          [[NSNotificationCenter defaultCenter]
              postNotificationName:@"DOLRAFailedLogin"
                            object:nil
                          userInfo:@{@"code" : @(items.failed_login_code)}];
        }
      });
#endif

  // PGO (Profile-Guided Optimization) profile capture. Only active when the linked core was
  // built with DOL_PGO=generate (the weak __llvm_profile_* symbols resolved); a normal shipping
  // build returns 0 from ICubePGOAvailable() and this whole block is skipped. Point the
  // instrumented runtime at <Software>/pgo/icube-%m.profraw — the Software folder is what the
  // in-app web server already serves for download, and %m gives a cross-run merged profile.
  if (ICubePGOAvailable())
  {
    NSString* pgoDir = [[UserFolderUtil getSoftwareFolder] stringByAppendingPathComponent:@"pgo"];
    NSError* dirErr = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:pgoDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:&dirErr];
    if (dirErr)
    {
      NSLog(@"[PGO] failed to create profile dir %@: %@", pgoDir, dirErr);
    }
    else
    {
      NSString* pgoPath = [pgoDir stringByAppendingPathComponent:@"icube-%m.profraw"];
      ICubePGOSetPath([pgoPath UTF8String]);
      DOLDebugLog(@"[PGO] instrumented core detected; profiles -> %@", pgoPath);
    }
  }

  // After UICommon::Init created Config's layers, so this runs before their destructors when a
  // SIGTERM sends UIKit straight to exit() mid-game (ICUBE-FJ). See ExitWithoutStaticDestructors.
  std::atexit(ExitWithoutStaticDestructors);

  return YES;
}

// Pause and resume on resign/become-active belong to PauseArbiter (MainDisplaySceneDelegate): a
// second resume path here ran the game behind the pause menu or Settings after an app switch.
- (void)applicationWillResignActive:(UIApplication*)application
{
  DOLHostQueueRunAsync(^{
    // Write out the configuration in case we don't get a chance later
    Config::Save();
  });
}

- (void)applicationDidBecomeActive:(UIApplication*)application
{
  s_appBackgrounded.store(false);
}

- (void)applicationDidEnterBackground:(UIApplication*)application
{
  s_appBackgrounded.store(true);

  // Kill-safe PGO flush point. A long-running emulator force-killed by iOS while backgrounded
  // never runs willTerminate/atexit, so background is the reliable place to persist counters.
  // ICubePGOAvailable() reads the symbol lookup cached at launch, so a non-instrumented (shipping)
  // core pays nothing here on the main thread (ICUBE-CM).
  if (ICubePGOAvailable())
    ICubePGOFlush();

  // "Resume Where I Left Off" used to save only at a clean Quit, so a game the system ended in the
  // background (memory pressure, swipe-away, low battery) resumed from the last Quit or not at all.
  // Save here, where the process is still guaranteed time. Off the main thread: the save takes the
  // CPU lock, and main must stay free to answer a core alert. The background task keeps the
  // process alive until the file is committed; if it expires first, the write is cut short and the
  // previous state file stays in place (states are written to a temporary file and renamed).
  //
  // The Metal pipeline archive follows in the same task, after the state is committed, so the
  // serialize fault that some devices hit (ICUBE-XF from here, ICUBE-XK at teardown) cannot cost
  // the session. It is skipped unless the game is paused, enough of the allowance is left, and an
  // opted-in player's resume state was committed.
  if (!Core::IsRunning(Core::System::GetInstance()))
    return;
  __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
  void (^endTask)(void) = ^{
    dispatch_async(dispatch_get_main_queue(), ^{
      if (task == UIBackgroundTaskInvalid)
        return;
      [application endBackgroundTask:task];
      task = UIBackgroundTaskInvalid;
    });
  };
  task = [application beginBackgroundTaskWithName:@"Persist game session"
                                expirationHandler:endTask];
  // Read on main, with the task held: the allowance the saves below share.
  const auto backgroundDeadline =
      DOLBackgroundDeadline(std::chrono::steady_clock::now(), application.backgroundTimeRemaining);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    // Read first: the save below reports NO for an opted-out player too.
    const bool resumes = [TVEmulationBridge isResumeWhereLeftOffEnabled];
    const bool committed = [TVEmulationBridge saveResumeStateKeepingGameRunning];
    const bool sessionIsSafe = committed || !resumes;
    const Core::State state = DOLCoreStateAfterPauseSettles(
        ^{
          return Core::GetState(Core::System::GetInstance());
        },
        ^{
          std::this_thread::sleep_for(kDOLPauseSettleInterval);
        });
    const auto now = std::chrono::steady_clock::now();
    const bool backgrounded = s_appBackgrounded.load();
    if (DOLShouldSavePipelineArchiveInBackground(state, sessionIsSafe, backgrounded, now,
                                                 backgroundDeadline))
    {
      Metal::FlushPipelineArchive();
    }
    else
    {
      os_log_info(OS_LOG_DEFAULT,
                  "iCube skipped the background pipeline archive save: core state %d, session "
                  "safe %d, backgrounded %d, %.1f s left",
                  static_cast<int>(state), static_cast<int>(sessionIsSafe),
                  static_cast<int>(backgrounded),
                  std::chrono::duration<double>(backgroundDeadline - now).count());
    }
    endTask();
  });
}

- (void)applicationWillTerminate:(UIApplication*)application
{
  // Let the remaining services run concurrently with final writes. The exit
  // handler joins the same group using only the time remaining on this deadline.
  TerminationDeadline();
  StartFinalWrites();

  // Every other service's willTerminate and Sentry's termination bookkeeping still run: they come
  // after this method returns. Registered last, this handler is the first to run inside exit(),
  // so the process ends before any C++ static destructor can race a live thread. The next launch
  // is a cold start either way.
  std::atexit(ExitWithoutStaticDestructors);
}

@end
