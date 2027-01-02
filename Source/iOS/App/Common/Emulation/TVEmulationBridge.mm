// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "TVEmulationBridge.h"
#import "AudioVolumeRuntime.h"

#import <UIKit/UIKit.h>

#import "EmulationBootParameter.h"
#import "EmulationBootType.h"
#import "EmulationCoordinator.h"
#import "HostQueue.h"
#import "ResumeStateStaging.h"
#import "iCube-Swift.h"

#import "TVControllerMappingBridge.h"

// C++ Core host messaging
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <dlfcn.h>
#include <mutex>
#include <optional>
#include <string_view>
#include <sys/stat.h>
#include "Common/Config/Config.h"
#include "Common/FileUtil.h"
#include "Common/HookableEvent.h"
#include "Common/Version.h"
#include "Core/Boot/Boot.h"
#include "Core/Config/GraphicsSettings.h"
#include "Core/Config/MainSettings.h"
#import "Core/Config/WiimoteSettings.h"
#include "Core/ConfigManager.h"
#include "Core/Core.h"
#include "Core/CoreTiming.h"
#include "Core/HW/DVD/DVDInterface.h"
#include "Core/HW/DVD/DVDThread.h"
#import "Core/HW/GCPad.h"
#include "Core/HW/ProcessorInterface.h"
#import "Core/HW/SI/SI_Device.h"
#import "Core/HW/Wiimote.h"
#include "Core/Host.h"
#include "Core/PowerPC/PowerPC.h"
#include "Core/State.h"
#include "Core/System.h"
#include "Core/TimePlayed.h"
#include "DiscIO/VolumeDisc.h"
#import "ICubeLog.h"
#include "InputCommon/ControllerEmu/ControllerEmu.h"
#include "VideoCommon/AsyncRequests.h"
#include "VideoCommon/FrameDumper.h"
#include "VideoCommon/FramebufferManager.h"
#include "VideoCommon/PerformanceMetrics.h"
#include "VideoCommon/PostProcessing.h"
#include "VideoCommon/Present.h"
#include "WiimoteEmu/WiimoteEmu.h"

extern std::unique_ptr<VideoCommon::Presenter> g_presenter;
extern std::unique_ptr<FramebufferManager> g_framebuffer_manager;

// A speed override can exist without fast-forward, and fast-forward can match Base exactly.
// Serialize CurrentRun edits with the synchronous stop hook. Readers in config callbacks must
// be able to query the flag without reentering this lock.
static std::mutex s_fastForwardMutex;
static std::atomic<bool> g_isFastForwarding{false};
static std::optional<float> g_previousRunSpeed;
static NSString* const kFastForwardSpeedPercentDefaultsKey = @"fast_forward_speed_percent";

// Reads the configured fast-forward speed and applies it to the live config.
// 0 = unlimited (throttler disabled). Uses -objectForKey: rather than
// -integerForKey: so an explicit 0 (Unlimited) is distinguishable from the key
// never having been set (which also reads back as 0 from -integerForKey:) —
// otherwise Unlimited could never actually take effect.
static void ApplyConfiguredFastForwardSpeed()
{
  NSNumber* stored =
      [[NSUserDefaults standardUserDefaults] objectForKey:kFastForwardSpeedPercentDefaultsKey];
  NSInteger ffSpeedPercent = stored ? stored.integerValue : 300;  // Default to 3x speed
  if (ffSpeedPercent < 0)
  {
    ffSpeedPercent = 300;
  }

  // CoreTiming treats a zero CurrentRun speed as unlimited. Unlike the process-wide
  // temporary throttler flag, this override expires with the game and never races its CPU.
  Config::SetCurrent(Config::MAIN_EMULATION_SPEED, static_cast<float>(ffSpeedPercent) / 100.0f);
}

// Save-state operations need a running core. Core::IsRunning covers a user pause too: pausing only
// sets the CPU stepping flag. While the core is Starting or Stopping, State::LoadAs/SaveAs run
// their work inline on the calling thread instead of the CPU thread (State's load check accepts
// Starting, SaveAs checks nothing), and the subsystems' DoState assert they are on the CPU thread —
// DVDThread "Condition: Core::IsCPUThread()", Sentry ICUBE-9Y, reached from the Load State menu
// while a game boots. Answering "No" to that dialog crashes the app; "Yes" serializes a core that
// isn't running. Mirrors SaveStateService.resumeDefaultsKey (Swift owns the setting).
static NSString* const kResumeWhereLeftOffDefaultsKey = @"resume_where_left_off";

static bool StateOperationAllowed(Core::System& system, const char* operation)
{
  if (Core::IsRunning(system))
    return true;
  DOLDebugLog(@"[SaveState] Ignoring %s: the core is not running (state %d)", operation,
              static_cast<int>(Core::GetState(system)));
  return false;
}

// Core transitions fire synchronously, before a new boot can reuse the same game ID. App-level
// DidStart notifications run later on main and cannot safely distinguish a pending same-title save.
static std::atomic<uint64_t> s_stateSessionIdentifier{1};
// A Starting notification can arrive after a stop was queued for this same boot.
static std::atomic<uint64_t> s_coreTeardownGeneration{0};
// Session whose boot reached Running (DOLEmulationDidStartNotification); 0 before any did.
static std::atomic<uint64_t> s_startedSessionIdentifier{0};
static std::atomic<NSInteger> s_startedCPUCore{-1};

// GetCPUName reports the instantiated backend, including DOLPHIN_FORCE_CI and
// DOLPHIN_FORCE_CIR_IR. Keep the string conversion at the native boundary.
static constexpr NSInteger StartedEngine(std::string_view name)
{
  using PowerPC::CPUCore;
  if (name == "Cached Interpreter")
    return static_cast<NSInteger>(CPUCore::CachedInterpreter);
  if (name == "Cached Interpreter (IR, experimental)")
    return static_cast<NSInteger>(CPUCore::CachedInterpreterIR);
  if (name == "JITARM64")
    return static_cast<NSInteger>(CPUCore::JITARM64);
  if (name == "JIT64")
    return static_cast<NSInteger>(CPUCore::JIT64);
  if (name == "Interpreter64" || name == "Interpreter32")
    return static_cast<NSInteger>(CPUCore::Interpreter);
  return -1;
}

static_assert(StartedEngine("Cached Interpreter") == 5);
static_assert(StartedEngine("Cached Interpreter (IR, experimental)") == 6);
static_assert(StartedEngine("Interpreter64") == 0);
static_assert(StartedEngine("JITARM64") == 4);
static_assert(StartedEngine("JIT64") == 1);
static_assert(StartedEngine("") == -1);

static uint64_t CurrentStateSessionIdentifier()
{
  static const auto hook = Core::AddOnStateChangedCallback([](Core::State state) {
    if (state != Core::State::Starting && state != Core::State::Stopping &&
        state != Core::State::Uninitialized)
      return;
    // Stop publishes Stopping before dismantling CurrentRun. Drain an in-flight toggle
    // here without dispatching to main, which may itself be waiting for the core.
    std::lock_guard lock(s_fastForwardMutex);
    g_isFastForwarding = false;
    g_previousRunSpeed.reset();
    if (state != Core::State::Starting)
      s_coreTeardownGeneration.fetch_add(1);
    s_stateSessionIdentifier.fetch_add(1);
  });
  (void)hook;
  return s_stateSessionIdentifier.load();
}

// Accept direct StateSaves children only. Resolve the parent to honor configured root symlinks,
// but reject a file symlink so a selected state cannot redirect reads/writes outside that root.
static NSString* CheckedDirectChildPath(NSString* path, NSString* directory)
{
  if (path.length == 0 || !path.isAbsolutePath || [path.pathComponents containsObject:@".."])
    return nil;
  NSString* root = directory.stringByStandardizingPath.stringByResolvingSymlinksInPath;
  NSString* standardized = path.stringByStandardizingPath;
  NSString* parent = standardized.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath;
  if (root.length == 0 || ![parent isEqualToString:root] ||
      [[NSFileManager defaultManager] destinationOfSymbolicLinkAtPath:standardized
                                                                error:nil] != nil)
    return nil;
  return [parent stringByAppendingPathComponent:standardized.lastPathComponent];
}

static NSString* CheckedStateSavesPath(NSString* path)
{
  return CheckedDirectChildPath(
      path, [NSString stringWithUTF8String:File::GetUserPath(D_STATESAVES_IDX).c_str()]);
}

// A boot-time load also takes a state received by Continuity hand-off, which is kept apart from the
// player's own saves.
static NSString* CheckedBootStatePath(NSString* path)
{
  NSString* user = [NSString stringWithUTF8String:File::GetUserPath(D_USER_IDX).c_str()];
  return CheckedStateSavesPath(path) ?:
             CheckedDirectChildPath(path,
                                    [user stringByAppendingPathComponent:@"Continuity/Received"]);
}

// A failed lookup is not absence. Reject symlinks/directories even when replacement was approved.
static bool ClassicSlotDestinationPermitted(NSString* path, bool allowOverwrite)
{
  struct stat info;
  if (lstat(path.fileSystemRepresentation, &info) == 0)
    return allowOverwrite && S_ISREG(info.st_mode);
  return errno == ENOENT;
}

static bool IsHistoryPathForGame(NSString* path, NSString* gameID)
{
  NSString* name = path.lastPathComponent;
  NSRange marker = [name rangeOfString:@".quick-" options:NSBackwardsSearch];
  if (gameID.length == 0 || [gameID isEqualToString:@"."] || [gameID isEqualToString:@".."] ||
      [gameID rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
      [gameID containsString:@"/"] || [gameID containsString:@"\\"] ||
      marker.location == NSNotFound || ![name hasSuffix:@".s01"] ||
      ![[name substringToIndex:marker.location] isEqualToString:gameID])
    return false;
  NSString* uuid = [[name substringFromIndex:NSMaxRange(marker)] stringByDeletingPathExtension];
  return uuid.length == 36 && [[NSUUID alloc] initWithUUIDString:uuid] != nil;
}

@interface TVSaveStateSnapshot ()
@property(nonatomic, readwrite, copy) NSString* filePath;
@property(nonatomic, readwrite, copy) NSString* gameID;
@property(nonatomic, readwrite) NSInteger playTimeSeconds;
@property(nonatomic, readwrite, copy) NSDate* savedAt;
@property(nonatomic, readwrite) uint64_t sessionIdentifier;
@property(nonatomic, readwrite) NSInteger discRevision;
@property(nonatomic, readwrite, copy, nullable) NSString* modIdentity;
@end

@implementation TVSaveStateSnapshot
@end

@implementation TVEmulationBridge

// Both the BootCore result and watchdog UI are on main. WillStart can replace the
// active screen before the outgoing core finishes, so a reset in Init alone is insufficient.
static NSString* s_shutdownBootID;

+ (void)trackShutdownForBootID:(NSString*)bootID
{
  s_shutdownBootID = bootID;
}

+ (void)recordShutdownStageForBootID:(NSString*)bootID
{
  if (![s_shutdownBootID isEqualToString:bootID])
  {
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageBootPending];
    return;
  }
  // The UI-only scheme can use a pinned framework older than this optional diagnostic.
  // Resolve on the alert path only, with no link-time reference to the new symbol.
  const auto snapshot = reinterpret_cast<decltype(&Core::DOLGetShutdownStageV1)>(
      dlsym(RTLD_DEFAULT, "DOLGetShutdownStageV1"));
  if (!snapshot)
  {
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageSnapshotUnavailable];
    return;
  }
  switch (snapshot())
  {
  case Core::ShutdownStage::CpuLoopPending:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageCpuLoopPending];
    return;
  case Core::ShutdownStage::CpuLoopReturned:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageCpuLoopReturned];
    return;
  case Core::ShutdownStage::FifoDrainStarted:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageFifoDrainStarted];
    return;
  case Core::ShutdownStage::GpuJoinStarted:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageGpuJoinStarted];
    return;
  case Core::ShutdownStage::HardwareShutdownStarted:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageHardwareShutdownStarted];
    return;
  case Core::ShutdownStage::HardwareShutdownFinished:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageHardwareShutdownFinished];
    return;
  case Core::ShutdownStage::UninitializedPublished:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageUninitializedPublished];
    return;
  case Core::ShutdownStage::UninitializedNotified:
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageUninitializedNotified];
    return;
  }
}

+ (void)runWithBootParameter:(EmulationBootParameter*)param
{
  [[EmulationCoordinator shared] runEmulationWithBootParameter:param];
}

+ (void)stop
{
  // Programmatic replacement/debug stops keep their stop-always behavior. User Quit uses the
  // result-bearing entrypoint below so a failed auto-save can be retried or explicitly discarded.
  // Capture only after the boot's requested resume load has settled.
  [self saveResumeStateKeepingGameRunning];
  [self stopWithoutSaving];
}

+ (void)stopWithoutSaving
{
  (void)CurrentStateSessionIdentifier();  // Install the lifecycle hook before capturing the epoch.
  [self queueStopForCoreGeneration:s_coreTeardownGeneration.load()];
}

+ (BOOL)requestStopForSession:(uint64_t)session
{
  const uint64_t generation = s_coreTeardownGeneration.load();
  if (session != CurrentStateSessionIdentifier())
  {
    NSLog(@"[UserStop] refused: session %llu is not current %llu", session,
          CurrentStateSessionIdentifier());
    return NO;
  }
  return [self queueStopForCoreGeneration:generation];
}

+ (BOOL)queueStopForCoreGeneration:(uint64_t)generation
{
  auto& system = Core::System::GetInstance();
  const Core::State state = Core::GetState(system);
  NSLog(@"[UserStop] queue stop: core state %d, generation %llu", static_cast<int>(state),
        generation);
  if (state == Core::State::Stopping)
    return YES;
  if (![self isRunning])
  {
    NSLog(@"[UserStop] refused: core not running");
    return NO;
  }
  // A quit while a boot-time load is still running, or after it froze the game, proves nothing.
  [BootWatchdog clearOnStop];
  // The released core can stop during Starting. Its generic WMUserStop handler only
  // admits raw Running (which includes paused). Dispatch the session-checked job directly.
  // Another launch may already have requested admission while the outgoing core is live.
  Core::QueueHostJob([generation](Core::System& running_system) {
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageHostJobRunning];
    const bool current = generation == s_coreTeardownGeneration.load();
    NSLog(@"[UserStop] stop job ran: core state %d, %s",
          static_cast<int>(Core::GetState(running_system)),
          current ? "stopping" : "skipped (generation moved on)");
    if (current)
    {
      Core::Stop(running_system);
      [DOLSentryTelemetryBridge recordExitStage:DOLExitStageHostStopReturned];
    }
    else
    {
      [DOLSentryTelemetryBridge recordExitStage:DOLExitStageHostJobSuperseded];
    }
  });
  return YES;
}

+ (BOOL)stopWithoutSavingForUserExpectedSessionIdentifier:(uint64_t)session
{
  // No CPUThreadGuard: this runs on the UI thread, and the guard waits for the CPU thread with no
  // limit. A game wedged mid-boot never lets it through, so leaving would hang the app. The session
  // check is atomic and the queued stop re-checks its teardown generation.
  NSLog(@"[UserStop] quit without saving: session %llu", session);
  [DOLSentryTelemetryBridge recordExitStage:DOLExitStageDiscardRequested];
  const BOOL accepted = [self requestStopForSession:session];
  [DOLSentryTelemetryBridge
      recordExitStage:accepted ? DOLExitStageStopAccepted : DOLExitStageStopRefused];
  return accepted;
}

+ (uint64_t)presentedFrameCount
{
  return PerformanceMetrics::GetTotalPresentCount();
}

+ (uint64_t)emulatedTicks
{
  // Read off the CPU thread, so the value can be a slice old. Callers only compare reads.
  const s64 ticks = Core::System::GetInstance().GetCoreTiming().GetGlobals().global_timer;
  return ticks > 0 ? static_cast<uint64_t>(ticks) : 0;
}

+ (BOOL)markCurrentSessionStarted
{
  // Capture once on the emulation host, never from a menu render. A shutdown
  // can arrive while the host is waiting to access the CPU implementation.
  const auto session = CurrentStateSessionIdentifier();
  auto& system = Core::System::GetInstance();
  if (!Core::IsRunning(system))
    return NO;
  const Core::CPUThreadGuard guard(system);
  if (!Core::IsRunning(system) || CurrentStateSessionIdentifier() != session)
    return NO;
  s_startedCPUCore.store(StartedEngine(system.GetPowerPC().GetCPUName()));
  s_startedSessionIdentifier.store(session);
  return YES;
}

+ (NSInteger)startedCPUCore
{
  const auto session = CurrentStateSessionIdentifier();
  if (![self hasSessionStarted:session])
    return -1;
  const auto engine = s_startedCPUCore.load();
  return CurrentStateSessionIdentifier() == session ? engine : -1;
}

+ (BOOL)hasSessionStarted:(uint64_t)session
{
  return session != 0 && s_startedSessionIdentifier.load() == session;
}

+ (BOOL)stopForUserWithSavedStatePath:(NSString*)savedStatePath
{
  return [self stopForUserWithSavedStatePath:savedStatePath expectedGameID:nil];
}

+ (BOOL)stopForUserWithSavedStatePath:(NSString*)savedStatePath
                       expectedGameID:(NSString*)expectedGameID
{
  return [self stopForUserWithSavedStatePath:savedStatePath
                              expectedGameID:expectedGameID
                   expectedSessionIdentifier:CurrentStateSessionIdentifier()];
}

+ (uint32_t)saveStateFormatVersion
{
  return State::GetVersion();
}

+ (uint64_t)currentMediumGeneration
{
  return Core::System::GetInstance().GetDVDThread().GetMediumGeneration();
}

+ (NSNumber*)handoffMediumForGame:(NSString*)gameID
                         filePath:(NSString*)filePath
                         platform:(NSInteger)platform
                       discNumber:(NSInteger)discNumber
                         revision:(NSInteger)revision
{
  auto& system = Core::System::GetInstance();
  if (!Core::IsRunning(system))
    return nil;
  const Core::CPUThreadGuard guard(system);
  if (!Core::IsRunning(system) || ![[self currentGameID] isEqualToString:gameID])
    return nil;
  auto& dvd = system.GetDVDThread();
  const char* path = filePath.fileSystemRepresentation;
  if (!path || revision < 0 || revision > UINT16_MAX)
    return nil;
  if (platform == static_cast<NSInteger>(DiscIO::Platform::WiiWAD))
  {
    if (!CBoot::MatchesBootedWAD(guard, path, revision))
      return nil;
  }
  else if (system.GetDVDInterface().HasPendingDiscChange(guard) || discNumber < 0 ||
           discNumber > UINT8_MAX ||
           !dvd.MatchesDisc(path, gameID.UTF8String, discNumber, revision))
  {
    return nil;
  }
  return @(dvd.GetMediumGeneration());
}

+ (uint64_t)currentSessionIdentifier
{
  return CurrentStateSessionIdentifier();
}

+ (BOOL)stopForUserWithSavedStatePath:(NSString*)savedStatePath
                       expectedGameID:(NSString*)expectedGameID
            expectedSessionIdentifier:(uint64_t)session
{
  auto& system = Core::System::GetInstance();
  // A plain Quit of a game that never reached Running has nothing worth resuming, and saving it
  // would need the CPU thread a stuck boot never releases.
  if (savedStatePath.length == 0 && ![self hasSessionStarted:session])
  {
    [DOLSentryTelemetryBridge recordExitStage:DOLExitStageResumeSkippedDuringBoot];
    NSLog(@"[UserStop] quit before the game started: skipping the resume save");
    return [self requestStopForSession:session];
  }
  NSString* autoPath = nil;
  NSString* autoGameID = nil;
  NSInteger autoRevision = 0;
  NSInteger autoPlayTime = 0;
  std::future<bool> completion;
  {
    const Core::CPUThreadGuard guard(system);
    if (session != CurrentStateSessionIdentifier() ||
        (expectedGameID.length > 0 && ![[self currentGameID] isEqualToString:expectedGameID]))
      return NO;
    // Held: skip both the save and the copy below, and still quit.
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kResumeWhereLeftOffDefaultsKey] &&
        Core::IsRunning(system) && ![self isResumeStateHeld])
    {
      autoPath = [self autoStateFilePath];
      autoGameID = [self currentGameID];
      autoRevision = [self currentDiscRevision];
      autoPlayTime = [self currentGamePlayTimeSeconds];
      if (autoPath.length > 0 && savedStatePath.length == 0)
        completion =
            State::SaveAsWithResult(system, std::string(autoPath.fileSystemRepresentation));
    }
  }  // The CPU is free while the worker commits or a confirmed snapshot is copied.
  // Only a plain Quit writes the resume state (Save & Quit already saved). Plain Quit promises
  // nothing is kept, so a failed resume save is logged and the game still quits.
  if (completion.valid())
  {
    const bool saved = completion.get();
    [DOLSentryTelemetryBridge
        recordExitStage:saved ? DOLExitStageResumeSaved : DOLExitStageResumeFailed];
    if (saved)
      [DOLResumeStateRecorder recordStateFile:autoPath
                                       gameID:autoGameID
                                 discRevision:autoRevision
                              playTimeSeconds:autoPlayTime];
    else
      NSLog(@"[UserStop] resume-state save failed, quitting anyway: %@", autoPath);
  }
  NSString* temporary = nil;
  if (autoPath.length > 0 && savedStatePath.length > 0 &&
      ![savedStatePath isEqualToString:autoPath])
  {
    temporary = [autoPath stringByAppendingFormat:@".%@.tmp", NSUUID.UUID.UUIDString];
    if (!DOLStageResumeState(savedStatePath.fileSystemRepresentation,
                             temporary.fileSystemRepresentation))
      return NO;
  }
  const Core::CPUThreadGuard guard(system);
  if (session != CurrentStateSessionIdentifier() ||
      (expectedGameID.length > 0 && ![[self currentGameID] isEqualToString:expectedGameID]))
  {
    if (temporary && File::Exists(temporary.fileSystemRepresentation))
      File::Delete(temporary.fileSystemRepresentation);
    return NO;
  }
  if (temporary &&
      !File::Rename(temporary.fileSystemRepresentation, autoPath.fileSystemRepresentation))
  {
    File::Delete(temporary.fileSystemRepresentation);
    return NO;
  }
  if (temporary)
    [DOLResumeStateRecorder recordStateFile:autoPath
                                     gameID:autoGameID
                               discRevision:autoRevision
                            playTimeSeconds:autoPlayTime];
  return [self requestStopForSession:session];
}

// Generation of the newest pause/resume request. An async job runs only if it is still the newest,
// so a request made later (a claim's pause, a release's resume) supersedes one still waiting on a
// busy host queue.
//
// The async entry points bump the generation lock-free: they run on main at resign/become-active
// and must never wait behind a job that is inside SetState (which waits for the CPU thread, and for
// an alert main has to answer). The mutex only orders a job's "compare, then SetState" against a
// SYNC pause/resume's "bump, then SetState", and the sync path already waits on Core's own locks
// behind an in-flight SetState.
static std::atomic<uint64_t> s_pauseRequestGeneration{0};
// Newest generation whose request has been applied or dropped. Behind s_pauseRequestGeneration
// while an async job is still waiting on the host queue (or inside its SetState).
static std::atomic<uint64_t> s_pauseSettledGeneration{0};
static std::mutex s_pauseRequestMutex;

static void SettlePauseGeneration(uint64_t generation)
{
  uint64_t settled = s_pauseSettledGeneration.load();
  while (settled < generation &&
         !s_pauseSettledGeneration.compare_exchange_weak(settled, generation))
  {
  }
}

// The caller applies the request itself right after this returns, which supersedes every queued
// job.
static void BumpPauseGenerationSync()
{
  std::lock_guard<std::mutex> lock(s_pauseRequestMutex);
  SettlePauseGeneration(s_pauseRequestGeneration.fetch_add(1) + 1);
}

static void RunPauseRequestAsync(Core::State from, Core::State to)
{
  const uint64_t generation = s_pauseRequestGeneration.fetch_add(1) + 1;
  DOLHostQueueRunAsync(^{
    std::lock_guard<std::mutex> lock(s_pauseRequestMutex);
    auto& system = Core::System::GetInstance();
    if (generation == s_pauseRequestGeneration.load() && Core::GetState(system) == from)
    {
      Core::SetState(system, to);
    }
    SettlePauseGeneration(generation);
  });
}

+ (void)pause
{
  BumpPauseGenerationSync();
  Core::SetState(Core::System::GetInstance(), Core::State::Paused);
}

+ (void)resume
{
  BumpPauseGenerationSync();
  Core::SetState(Core::System::GetInstance(), Core::State::Running);
}

+ (void)pauseAsync
{
  RunPauseRequestAsync(Core::State::Running, Core::State::Paused);
}

+ (void)resumeAsync
{
  RunPauseRequestAsync(Core::State::Paused, Core::State::Running);
}

+ (void)resetSystem
{
  auto& system = Core::System::GetInstance();
  // A game can be booted but Paused (e.g. from the pause menu), not just Running.
  // Guard on "no game booted at all" instead of "not currently Running", otherwise
  // Reset System silently no-ops whenever it's invoked from the pause menu.
  if (Core::IsUninitialized(system))
    return;
  system.GetProcessorInterface().ResetButton_Tap();
  BumpPauseGenerationSync();
  Core::SetState(system, Core::State::Running);
}

+ (BOOL)isPaused
{
  return Core::GetState(Core::System::GetInstance()) == Core::State::Paused;
}

// stat follows links to regular disc images without opening special files such as FIFOs.
+ (BOOL)isAvailableDiscFileAtPath:(NSString*)path
{
  struct stat info;
  return path.isAbsolutePath && stat(path.fileSystemRepresentation, &info) == 0 &&
         S_ISREG(info.st_mode) && [NSFileManager.defaultManager isReadableFileAtPath:path];
}

+ (TVDiscChangeResult)changeDiscAtPath:(NSString*)path
{
  // Never eject before validating: stale library entries and non-disc launchers must leave the
  // current disc untouched. The Swift picker filters first; this is the authoritative recheck.
  if (![self isAvailableDiscFileAtPath:path])
  {
    return TVDiscChangeResultFileUnavailable;
  }
  const std::string disc_path(path.fileSystemRepresentation);
  const auto disc = DiscIO::CreateDisc(disc_path);
  if (!disc || (disc->GetVolumeType() != DiscIO::Platform::GameCubeDisc &&
                disc->GetVolumeType() != DiscIO::Platform::WiiDisc))
  {
    return TVDiscChangeResultInvalidDisc;
  }

  auto& system = Core::System::GetInstance();
  if (!Core::IsRunning(system))
    return TVDiscChangeResultNoRunningGame;

  // Upstream's Qt frontend uses this guard too. It locks the CPU/core, temporarily assumes CPU
  // thread ownership and restores the prior stepping state; it does not resume behind the menu.
  const Core::CPUThreadGuard guard(system);
  if (!Core::IsRunning(system))
    return TVDiscChangeResultNoRunningGame;
  if ((disc->GetVolumeType() == DiscIO::Platform::WiiDisc) != system.IsWii())
    return TVDiscChangeResultIncompatibleSystem;

  auto& dvd = system.GetDVDInterface();
  if (dvd.HasPendingDiscChange(guard))
    return TVDiscChangeResultPendingInsertion;

  // The string overload retains the core's auto-disc list/index when this is one of its discs,
  // and follows upstream's normal invalidation when manually inserting a different title.
  dvd.ChangeDisc(guard, disc_path);
  return TVDiscChangeResultScheduled;
}

+ (BOOL)hasQueuedPauseRequest
{
  return s_pauseSettledGeneration.load() < s_pauseRequestGeneration.load();
}

+ (void)registerMainDisplayView:(UIView*)view
{
  [[EmulationCoordinator shared] registerMainDisplayView:view];
}

+ (void)launchGameAtPath:(NSString*)path
{
  if (path.length == 0)
    return;
  EmulationBootParameter* p = [EmulationBootParameter new];
  p.bootType = EmulationBootTypeFile;
  p.path = path;
  NSString* lower = path.lowercaseString;
  p.isNKit = [lower hasSuffix:@".nkit.iso"] || [lower hasSuffix:@".nkit.gcz"] ||
             [lower hasSuffix:@".nkit"];  // best-effort
  [[EmulationCoordinator shared] runEmulationWithBootParameter:p];
}

+ (BOOL)isRunning
{
  Core::State s = Core::GetState(Core::System::GetInstance());
  return s == Core::State::Running || s == Core::State::Paused || s == Core::State::Starting;
}

+ (BOOL)saveStateToSlot:(NSInteger)slot wait:(BOOL)wait
{
  (void)wait;  // Success always means committed, including callers of the old wait:NO API.
  return [self saveStateSnapshotToSlot:slot] != nil;
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
{
  return [self saveStateSnapshotToSlot:slot expectedGameID:nil];
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
                                 expectedGameID:(NSString*)expectedGameID
{
  return [self saveStateSnapshotToSlot:slot
                        expectedGameID:expectedGameID
             expectedSessionIdentifier:CurrentStateSessionIdentifier()];
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
                                 expectedGameID:(NSString*)expectedGameID
                      expectedSessionIdentifier:(uint64_t)session
{
  return [self saveStateSnapshotToSlot:slot
                        expectedGameID:expectedGameID
             expectedSessionIdentifier:session
                          expectedPath:nil
                        allowOverwrite:YES];
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
                                 expectedGameID:(NSString*)expectedGameID
                      expectedSessionIdentifier:(uint64_t)session
                                   expectedPath:(NSString*)expectedPath
                                 allowOverwrite:(BOOL)allowOverwrite
{
  auto& system = Core::System::GetInstance();
  if (slot <= 0 || static_cast<uint64_t>(slot) > UINT32_MAX ||
      !StateOperationAllowed(system, "slot save"))
    return nil;
  TVSaveStateSnapshot* snapshot = nil;
  std::future<bool> completion;
  {
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "slot save"))
      return nil;
    NSString* gameID = [self currentGameID];
    if (session != CurrentStateSessionIdentifier() ||
        (expectedGameID.length > 0 && ![gameID isEqualToString:expectedGameID]))
      return nil;
    NSString* path = [self stateFilePathForSlot:slot];
    if (path.length == 0 || gameID.length == 0)
      return nil;
    if (expectedPath && (![path isEqualToString:expectedPath] ||
                         !ClassicSlotDestinationPermitted(path, allowOverwrite)))
      return nil;
    snapshot = [TVSaveStateSnapshot new];
    snapshot.filePath = path;
    snapshot.gameID = gameID;
    snapshot.savedAt = NSDate.date;
    snapshot.sessionIdentifier = session;
    snapshot.playTimeSeconds = [self currentGamePlayTimeSeconds];
    snapshot.discRevision = [self currentDiscRevision];
    snapshot.modIdentity = [DOLModdedBoot currentModIdentity];
    completion = State::SaveAsWithResult(system, std::string(path.fileSystemRepresentation));
  }  // Metadata capture and serialization were atomic; waiting for disk never holds the CPU lock.
  return completion.get() ? snapshot : nil;
}

+ (BOOL)isStateOperationAllowed
{
  return Core::IsRunning(Core::System::GetInstance());
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToPath:(NSString*)path
                                 expectedGameID:(NSString*)expectedGameID
                      expectedSessionIdentifier:(uint64_t)session
{
  auto& system = Core::System::GetInstance();
  NSString* checkedPath = CheckedStateSavesPath(path);
  if (!checkedPath || !IsHistoryPathForGame(checkedPath, expectedGameID) ||
      [DOLModdedBoot isCurrentBootModded] || !StateOperationAllowed(system, "history save"))
    return nil;
  TVSaveStateSnapshot* snapshot = nil;
  std::future<bool> completion;
  {
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "history save") ||
        session != CurrentStateSessionIdentifier() ||
        ![[self currentGameID] isEqualToString:expectedGameID] ||
        [[NSFileManager defaultManager] fileExistsAtPath:checkedPath] ||
        ![CheckedStateSavesPath(checkedPath) isEqualToString:checkedPath])
      return nil;
    snapshot = [TVSaveStateSnapshot new];
    snapshot.filePath = checkedPath;
    snapshot.gameID = expectedGameID;
    snapshot.savedAt = NSDate.date;
    snapshot.sessionIdentifier = session;
    snapshot.playTimeSeconds = [self currentGamePlayTimeSeconds];
    snapshot.discRevision = [self currentDiscRevision];
    snapshot.modIdentity = [DOLModdedBoot currentModIdentity];
    completion = State::SaveAsWithResult(system, std::string(checkedPath.fileSystemRepresentation));
  }
  return completion.get() ? snapshot : nil;
}

+ (void)loadStateFromSlot:(NSInteger)slot
{
  int s = (int)slot;
  Core::QueueHostJob([s](Core::System& system) {
    // Checked when the job runs, not when it is queued: the core may still be booting then.
    if (StateOperationAllowed(system, "slot load"))
      State::Load(system, s);
  });
}

+ (BOOL)withCurrentSaveSessionGameID:(NSString*)gameID
                          identifier:(uint64_t)session
                           statePath:(NSString*)path
                           operation:(BOOL(NS_NOESCAPE ^)(void))operation
{
  auto& system = Core::System::GetInstance();
  if (gameID.length == 0)
    return NO;
  const Core::CPUThreadGuard guard(system);
  const auto state = Core::GetState(system);
  if ((state != Core::State::Running && state != Core::State::Paused) ||
      session != CurrentStateSessionIdentifier() ||
      ![[self currentGameID] isEqualToString:gameID] || !CheckedStateSavesPath(path))
    return NO;
  return operation();
}

+ (NSString*)currentGameID
{
  const std::string game_id = SConfig::GetInstance().GetGameID();
  return [NSString stringWithUTF8String:game_id.c_str()];
}

+ (NSInteger)currentDiscRevision
{
  return SConfig::GetInstance().GetRevision();
}

+ (nullable NSString*)stateFilePathForSlot:(NSInteger)slot
{
  const std::string game_id = SConfig::GetInstance().GetGameID();
  if (game_id.empty())
    return nil;
  // Mirror Core/State.cpp MakeStateFilename: "{StateSavesDir}{GameID}.s{NN}".
  NSString* dir = [NSString stringWithUTF8String:File::GetUserPath(D_STATESAVES_IDX).c_str()];
  NSString* gid = [NSString stringWithUTF8String:game_id.c_str()];
  return [NSString stringWithFormat:@"%@%@.s%02ld", dir, gid, (long)slot];
}

+ (NSInteger)currentGamePlayTimeSeconds
{
  const std::string game_id = SConfig::GetInstance().GetGameID();
  if (game_id.empty())
    return 0;
  const std::chrono::milliseconds ms = TimePlayed().GetTimePlayed(game_id);
  return static_cast<NSInteger>(ms.count() / 1000);
}

+ (nullable NSString*)autoStateFilePath
{
  // A modded disc shares its base game's ID, so it must neither load nor overwrite the vanilla
  // game's resume state (see ModdedBoot). nil skips both the save in `stop` and the load on boot.
  if ([DOLModdedBoot isCurrentBootModded])
    return nil;
  const std::string game_id = SConfig::GetInstance().GetGameID();
  if (game_id.empty())
    return nil;
  NSString* dir = [NSString stringWithUTF8String:File::GetUserPath(D_STATESAVES_IDX).c_str()];
  NSString* gid = [NSString stringWithUTF8String:game_id.c_str()];
  return [NSString stringWithFormat:@"%@%@.auto", dir, gid];
}

+ (BOOL)saveStateToPath:(NSString*)path wait:(BOOL)wait
{
  (void)wait;
  if (path.length == 0 || !StateOperationAllowed(Core::System::GetInstance(), "path save"))
    return NO;
  return State::SaveAsAndWait(Core::System::GetInstance(),
                              std::string(path.fileSystemRepresentation));
}

// The state session whose boot-time resume has been applied. 0 matches no session.
static std::atomic<uint64_t> s_resumeSettledSession{0};

+ (void)markResumeSettledAfterRequestedLoads
{
  // Host jobs queued from one thread run in order, so this runs after a load requested just
  // before it, and State::LoadAs has finished by the time its job returns.
  Core::QueueHostJob([](Core::System& system) {
    if (Core::IsRunning(system))
      s_resumeSettledSession.store(CurrentStateSessionIdentifier());
  });
}

+ (BOOL)isResumeWhereLeftOffEnabled
{
  return [[NSUserDefaults standardUserDefaults] boolForKey:kResumeWhereLeftOffDefaultsKey];
}

+ (BOOL)saveResumeStateKeepingGameRunning
{
  auto& system = Core::System::GetInstance();
  // Checked before the CPU lock too: with no game, backgrounding the library must cost nothing.
  if (![[NSUserDefaults standardUserDefaults] boolForKey:kResumeWhereLeftOffDefaultsKey] ||
      !Core::IsRunning(system))
    return NO;
  std::future<bool> completion;
  NSString* autoPath = nil;
  NSString* gameID = nil;
  NSInteger revision = 0;
  NSInteger playTime = 0;
  {
    const Core::CPUThreadGuard guard(system);
    if (!Core::IsRunning(system) ||
        s_resumeSettledSession.load() != CurrentStateSessionIdentifier() ||
        [self isResumeStateHeld])
      return NO;
    autoPath = [self autoStateFilePath];
    if (autoPath.length == 0)
      return NO;
    gameID = [self currentGameID];
    revision = [self currentDiscRevision];
    playTime = [self currentGamePlayTimeSeconds];
    completion = State::SaveAsWithResult(system, std::string(autoPath.fileSystemRepresentation));
  }  // The snapshot is captured; waiting for the disk never holds the CPU lock.
  if (!completion.get())
    return NO;
  [DOLResumeStateRecorder recordStateFile:autoPath
                                   gameID:gameID
                             discRevision:revision
                          playTimeSeconds:playTime];
  return YES;
}

// The session whose resume state must not be written; 0 matches none.
static std::atomic<uint64_t> s_resumeHeldSession{0};

+ (void)holdResumeState
{
  s_resumeHeldSession.store(CurrentStateSessionIdentifier());
}

+ (void)releaseResumeStateForSession:(uint64_t)session
{
  s_resumeHeldSession.compare_exchange_strong(session, 0);
}

+ (BOOL)isResumeStateHeld
{
  return s_resumeHeldSession.load() == CurrentStateSessionIdentifier();
}

+ (void)loadBootStateFromPath:(NSString*)path
               expectedGameID:(NSString*)expectedGameID
    expectedSessionIdentifier:(uint64_t)session
                   completion:(void (^)(BOOL loaded))completion
{
  [self loadCheckedPath:path
                       resolver:CheckedBootStatePath
                 expectedGameID:expectedGameID
      expectedSessionIdentifier:session
                     completion:completion];
}

+ (BOOL)isBootStatePathAllowed:(NSString*)path
{
  return CheckedBootStatePath(path) != nil;
}

+ (BOOL)loadStateFromPath:(NSString*)path
               expectedGameID:(NSString*)expectedGameID
    expectedSessionIdentifier:(uint64_t)session
{
  NSString* checkedPath = CheckedStateSavesPath(path);
  if (!checkedPath || expectedGameID.length == 0 || ![self isStateOperationAllowed] ||
      session != CurrentStateSessionIdentifier() ||
      ![[self currentGameID] isEqualToString:expectedGameID] ||
      ![[NSFileManager defaultManager] fileExistsAtPath:checkedPath])
    return NO;
  std::string filename(checkedPath.fileSystemRepresentation);
  std::string expected(expectedGameID.UTF8String);
  Core::QueueHostJob([filename, expected, session](Core::System& system) {
    // Check before the guard: Starting Wii boots can hold the CPU lock for a long time.
    if (!StateOperationAllowed(system, "checked path load"))
      return;
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "checked path load") ||
        session != CurrentStateSessionIdentifier() ||
        SConfig::GetInstance().GetGameID() != expected)
      return;
    NSString* pathNow = [NSString stringWithUTF8String:filename.c_str()];
    if (![CheckedStateSavesPath(pathNow) isEqualToString:pathNow] ||
        ![TVEmulationBridge stateFileIsCompatibleAtPath:pathNow])
      return;
    State::LoadAs(system, filename);
  });
  return YES;
}

+ (void)loadStateFromPath:(NSString*)path
               expectedGameID:(NSString*)expectedGameID
    expectedSessionIdentifier:(uint64_t)session
                   completion:(void (^)(BOOL loaded))completion
{
  [self loadCheckedPath:path
                       resolver:CheckedStateSavesPath
                 expectedGameID:expectedGameID
      expectedSessionIdentifier:session
                     completion:completion];
}

+ (void)loadCheckedPath:(NSString*)path
                     resolver:(NSString* (*)(NSString*))resolve
               expectedGameID:(NSString*)expectedGameID
    expectedSessionIdentifier:(uint64_t)session
                   completion:(void (^)(BOOL loaded))completion
{
  void (^callback)(BOOL) = [completion copy];
  auto finish = [callback](bool loaded) {
    dispatch_async(dispatch_get_main_queue(), ^{
      callback(loaded);
    });
  };
  NSString* checkedPath = resolve(path);
  if (!checkedPath || expectedGameID.length == 0 || ![self isStateOperationAllowed] ||
      session != CurrentStateSessionIdentifier() ||
      ![[self currentGameID] isEqualToString:expectedGameID] ||
      ![[NSFileManager defaultManager] fileExistsAtPath:checkedPath])
  {
    finish(false);
    return;
  }
  std::string filename(checkedPath.fileSystemRepresentation);
  std::string expected(expectedGameID.UTF8String);
  // One line per stage, so a load that freezes the game shows in the device log where it stopped:
  // waiting for the host queue, waiting for the CPU thread, inside the core's load, or after it.
  const CFAbsoluteTime queued = CFAbsoluteTimeGetCurrent();
  const auto elapsed = [queued] {
    return static_cast<long>((CFAbsoluteTimeGetCurrent() - queued) * 1000);
  };
  NSLog(@"[StateLoad] queued %@ (session %llu, core state %d, dual core %d)",
        checkedPath.lastPathComponent, session,
        static_cast<int>(Core::GetState(Core::System::GetInstance())),
        Core::System::GetInstance().IsDualCoreMode() ? 1 : 0);
  Core::QueueHostJob(
      [filename, expected, session, finish, resolve, elapsed](Core::System& system) {
        bool loaded = false;
        NSLog(@"[StateLoad] job started after %ld ms (core state %d)", elapsed(),
              static_cast<int>(Core::GetState(system)));
        if (StateOperationAllowed(system, "completed path load"))
        {
          {
            const Core::CPUThreadGuard guard(system);
            NSLog(@"[StateLoad] CPU thread held after %ld ms", elapsed());
            if (StateOperationAllowed(system, "completed path load") &&
                session == CurrentStateSessionIdentifier() &&
                SConfig::GetInstance().GetGameID() == expected)
            {
              NSString* pathNow = [NSString stringWithUTF8String:filename.c_str()];
              if ([resolve(pathNow) isEqualToString:pathNow] &&
                  [TVEmulationBridge stateFileIsCompatibleAtPath:pathNow])
              {
                // The same .auto file can also be loaded manually during play.
                const bool boot_resume =
                    resolve == CheckedBootStatePath && s_resumeSettledSession.load() != session &&
                    [pathNow isEqualToString:CheckedStateSavesPath(
                                                 [TVEmulationBridge autoStateFilePath])];
                loaded = boot_resume ? State::LoadBootResumeAndWait(system, filename) :
                                       State::LoadAsAndWait(system, filename);
              }
              else
                NSLog(@"[StateLoad] refused: the file moved or was made by another core version");
            }
            else
            {
              NSLog(@"[StateLoad] refused: the game or session changed");
            }
            NSLog(@"[StateLoad] core load returned %d after %ld ms", loaded ? 1 : 0, elapsed());
          }
        }
        // Queue completion only after CPUThreadGuard restored the pre-load pause state.
        NSLog(@"[StateLoad] CPU thread released after %ld ms (core state %d)", elapsed(),
              static_cast<int>(Core::GetState(system)));
        finish(loaded);
      },
      true);
}

+ (BOOL)stateFileIsCompatibleAtPath:(NSString*)path
{
  if (path.length == 0)
    return NO;
  // 2603 made State::ReadHeader file-local. Only the two fixed-size header structs at the start
  // of the file are needed here, so read them directly instead of carrying a fork patch on State.
  State::StateHeader header;
  {
    FILE* f = fopen(path.UTF8String, "rb");
    if (!f)
      return NO;
    const bool ok = fread(&header.legacy_header, sizeof(header.legacy_header), 1, f) == 1 &&
                    fread(&header.version_header, sizeof(header.version_header), 1, f) == 1;
    fclose(f);
    if (!ok)
      return NO;
  }
  // Match the loader's ACTUAL acceptance test (State.cpp ValidateHeaders): a state loads iff its
  // version cookie decodes to the current STATE_VERSION. The old SCM-revision-string compare was
  // far stricter than the loader — the rev string churns on every rebaseline build, so every prior
  // save read as "Incompatible" even though it loads fine. COOKIE_BASE (0xBAADBABE) is the loader's
  // fixed magic base (State.cpp, file-local), mirrored here since the bridge can't see the
  // constant.
  static constexpr uint32_t kCookieBase = 0xBAADBABEu;
  const uint32_t loadedVersion = header.version_header.version_cookie - kCookieBase;
  return loadedVersion == State::GetVersion() ? YES : NO;
}

+ (void)captureScreenshotToPath:(NSString*)path
{
  [self captureScreenshotToPath:path showNotification:YES];
}

+ (void)captureScreenshotToPath:(NSString*)path showNotification:(BOOL)showNotification
{
  if (path.length == 0)
    return;
  // Non-blocking request; FrameDumper writes the PNG on the next presented frame.
  if (g_frame_dumper)
    g_frame_dumper->SaveScreenshot(std::string(path.UTF8String), showNotification);
}

+ (BOOL)isOverscanCompensationApplicable
{
  return [[EmulationCoordinator shared] isOverscanCompensationApplicable];
}

+ (BOOL)overscanFullscreenEnabled
{
  return [[EmulationCoordinator shared] overscanFullscreenEnabled];
}

+ (void)setOverscanFullscreenEnabled:(BOOL)enabled
{
  [[EmulationCoordinator shared] setOverscanFullscreenEnabled:enabled];
}

// Display / Orientation helpers
+ (void)resizeSurfaceNow
{
  if (g_presenter)
  {
    g_presenter->ResizeSurface();
  }
}

+ (void)redrawPausedFrame
{
  if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
    return;
  DOLHostQueueRunAsync(^{
    auto& system = Core::System::GetInstance();
    const auto state = Core::GetState(system);
    if (state == Core::State::Running)
    {
      // Older pinned cores accept the existing Host_Message symbol and ignore the new message.
      Host_Message(HostMessageID::WMUserRefreshGamePicture);
    }
    if (state != Core::State::Paused)
      return;
    Core::RunOnCPUThread(system, [] {
      AsyncRequests::GetInstance()->PushEvent([] {
        if (g_presenter && Core::GetState(Core::System::GetInstance()) == Core::State::Paused)
          g_presenter->Present();
      });
    });
  });
}

+ (void)reloadShadersNow
{
  if (g_framebuffer_manager)
  {
    g_framebuffer_manager->RecompileShaders();
  }
}

+ (NSInteger)internalResolution
{
  return Config::Get(Config::GFX_EFB_SCALE);
}

+ (void)setInternalResolution:(NSInteger)scale
{
  Config::SetCurrent(Config::GFX_EFB_SCALE, static_cast<int>(std::max<NSInteger>(scale, 0)));
}

+ (NSInteger)audioVolumePercent
{
  return Config::Get(Config::MAIN_AUDIO_VOLUME);
}

+ (void)setAudioVolumePercent:(NSInteger)percent
{
  Config::SetCurrent(Config::MAIN_AUDIO_VOLUME,
                     static_cast<int>(std::clamp<NSInteger>(percent, 0, 100)));
  ICubeUpdateAudioVolumeAsync();
}

static BOOL ToggleFastForward(bool idleFixture)
{
  // Register before locking: registration and state delivery share the core event lock.
  const auto session = CurrentStateSessionIdentifier();
  std::unique_lock lock(s_fastForwardMutex);
  auto& system = Core::System::GetInstance();
  if (session != s_stateSessionIdentifier.load() ||
      !(idleFixture ? Core::IsUninitialized(system) : Core::IsRunning(system)))
    return NO;

  if (!g_isFastForwarding)
  {
    // Save only a pre-existing run override. Base or game settings can change during fast-forward.
    g_previousRunSpeed = Config::GetLayer(Config::LayerType::CurrentRun)
                             ->Get<float>(Config::MAIN_EMULATION_SPEED.GetLocation());
    ApplyConfiguredFastForwardSpeed();

    // Mute audio if configured
    if (!Config::Get(Config::MAIN_AUDIO_MUTED) &&
        Config::Get(Config::MAIN_AUDIO_MUTE_ON_DISABLED_SPEED_LIMIT))
    {
      Config::SetCurrent(Config::MAIN_AUDIO_MUTED, true);
    }

    g_isFastForwarding = true;
  }
  else
  {
    // Restore the exact speed override that preceded fast-forward.
    if (g_previousRunSpeed)
      Config::SetCurrent(Config::MAIN_EMULATION_SPEED, *g_previousRunSpeed);
    else
      Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_EMULATION_SPEED);

    // Unmute audio if we muted it
    if (Config::Get(Config::MAIN_AUDIO_MUTED) &&
        Config::GetActiveLayerForConfig(Config::MAIN_AUDIO_MUTED) == Config::LayerType::CurrentRun)
    {
      Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_AUDIO_MUTED);
    }

    g_previousRunSpeed.reset();
    g_isFastForwarding = false;
  }

  const BOOL enabled = g_isFastForwarding.load();
  lock.unlock();
  // Fast-forward may add/remove the runtime mute override; apply its effective
  // gain as well as the Config flag so normal playback becomes audible again.
  ICubeUpdateAudioVolumeAsync();

  dispatch_async(dispatch_get_main_queue(), ^{
    if (session != s_stateSessionIdentifier.load() || enabled != g_isFastForwarding.load())
      return;
    [[NSNotificationCenter defaultCenter] postNotificationName:@"DOLFastForwardToggled"
                                                        object:nil
                                                      userInfo:@{
                                                        @"enabled" : @(enabled)
                                                      }];
  });
  return enabled;
}

+ (BOOL)toggleFastForward
{
  return ToggleFastForward(false);
}

+ (BOOL)toggleFastForwardForTesting
{
  return ToggleFastForward(true);
}

+ (BOOL)isFastForwardEnabled
{
  return g_isFastForwarding.load();
}

+ (void)setFastForwardSpeedPercent:(NSInteger)percent
{
  const auto session = CurrentStateSessionIdentifier();
  [[NSUserDefaults standardUserDefaults] setInteger:percent
                                             forKey:kFastForwardSpeedPercentDefaultsKey];
  std::lock_guard lock(s_fastForwardMutex);
  if (session == s_stateSessionIdentifier.load() && g_isFastForwarding)
  {
    ApplyConfiguredFastForwardSpeed();
  }
}

+ (BOOL)isCurrentSystemWii
{
  return Core::System::GetInstance().IsWii();
}

+ (BOOL)isCurrentSystemTriforce
{
  return Core::System::GetInstance().IsTriforce();
}

+ (float)currentDrawAspectRatio
{
  if (g_presenter)
    return (float)g_presenter->CalculateDrawAspectRatio();
  return 4.0f / 3.0f;
}

+ (CGRect)currentPictureRectInFrame
{
  if (!g_presenter)
    return CGRectNull;
  const MathUtil::Rectangle<int>& rc = g_presenter->GetTargetRectangle();
  return CGRectMake(rc.left, rc.top, rc.GetWidth(), rc.GetHeight());
}

+ (void)setWiiIMUPointEnabled:(BOOL)enabled forWiimote:(NSInteger)wiimote
{
  // Enable/disable Wiimote IMUPoint group to avoid fighting with touch IR.
  //
  // This used to be Core::RunOnCPUThread(..., wait_for_completion = true) and was
  // the only blocking CPU-thread call in the app layer. It runs on the MAIN thread
  // from SwiftUI (.onAppear/.onDisappear of the Wii touch pads, and again at
  // emulation-screen setup), so on every Wii boot the UI thread sat in
  // PauseAndLock waiting for the CPU thread to acknowledge Stepping. When that
  // acknowledgement never came the app was exactly as reported: emulation kept
  // rendering and playing audio, every native control was dead, force-quit only.
  // GameCube titles never call this, which is why only Wii games hung.
  //
  // Pausing the core was never needed: emulated-controller settings are guarded
  // by the ControllerEmu state lock, which is how DolphinQt's mapping UI flips
  // the same groups from its own UI thread. Take the lock, set, return.
  //
  // `wiimote` is zero-based (0-3) and must match whichever emulated Wii Remote
  // the on-screen overlay is currently bound to (ControllerManager.touchscreenSlot),
  // not always slot 0 -- otherwise a port-aware overlay bound to Wii Remote 2-4
  // leaves that pad's own IMU pointer fighting the app's IR while slot 0's pointer
  // (which nothing is driving) gets silenced instead.
  if (wiimote < 0 || wiimote > 3)
    return;
  // Never ON for a slot bound to the Touchscreen: the app writes that slot's IR, and the motion it
  // feeds into the IMU axes would aim the camera off-screen as soon as the phone is held upright.
  // Only a physical motion controller owns the core's IMU pointer.
  if (enabled && [TVControllerMappingBridge wiimoteUsesTouchscreen:wiimote + 1])
    enabled = NO;
  const auto lock = ControllerEmu::EmulatedController::GetStateLock();
  auto* group = Wiimote::GetWiimoteGroup((int)wiimote, WiimoteEmu::WiimoteGroup::IMUPoint);
  if (group)
    group->enabled.SetValue(enabled);
}

+ (CGRect)currentVideoContentRect
{
  UIView* view = [[EmulationCoordinator shared] mainDisplayView];
  if (!view)
    return CGRectZero;
  const CGFloat w = view.bounds.size.width;
  const CGFloat h = view.bounds.size.height;
  if (w <= 0 || h <= 0)
    return CGRectZero;
  const CGRect bezel = [DOLShaderPostProcessor shared].bezelPictureInViewport;
  if (!CGRectIsNull(bezel))
    return CGRectMake(bezel.origin.x * w, bezel.origin.y * h, bezel.size.width * w,
                      bezel.size.height * h);
  const CGFloat ar = (CGFloat)[self currentDrawAspectRatio];
  // Aspect-fit the video inside view.bounds
  CGFloat contentW = w;
  CGFloat contentH = w / ar;
  if (contentH > h)
  {
    contentH = h;
    contentW = h * ar;
  }
  const CGFloat x = (w - contentW) * 0.5;
  const CGFloat y = (h - contentH) * 0.5;
  return CGRectMake(x, y, contentW, contentH);
}

@end
