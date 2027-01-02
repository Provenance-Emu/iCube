// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

@class EmulationBootParameter;
@class UIView;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, TVDiscChangeResult) {
  TVDiscChangeResultScheduled,
  TVDiscChangeResultFileUnavailable,
  TVDiscChangeResultInvalidDisc,
  TVDiscChangeResultIncompatibleSystem,
  TVDiscChangeResultNoRunningGame,
  TVDiscChangeResultPendingInsertion,
};

/// Identity captured with the serialized state, returned only after its file has been committed.
@interface TVSaveStateSnapshot : NSObject
@property(nonatomic, readonly, copy) NSString* filePath;
@property(nonatomic, readonly, copy) NSString* gameID;
@property(nonatomic, readonly) NSInteger playTimeSeconds;
@property(nonatomic, readonly, copy) NSDate* savedAt;
@property(nonatomic, readonly) uint64_t sessionIdentifier;
/// Disc revision and mod (`ModdedBoot.currentModIdentity`) the state was taken from.
@property(nonatomic, readonly) NSInteger discRevision;
@property(nonatomic, readonly, copy, nullable) NSString* modIdentity;
@end

@interface TVEmulationBridge : NSObject

+ (void)runWithBootParameter:(EmulationBootParameter*)param;
+ (void)stop;
/// Main-thread diagnostics only. The boot ID is never included in telemetry.
+ (void)trackShutdownForBootID:(nullable NSString*)bootID;
+ (void)recordShutdownStageForBootID:(nullable NSString*)bootID
    NS_SWIFT_NAME(recordShutdownStage(forBootID:));
/// User Quit: a failed enabled auto-save leaves the session running and returns NO.
/// A nonnil path must come from a successful save snapshot; it is copied to auto instead of
/// serialized twice.
+ (BOOL)stopForUserWithSavedStatePath:(nullable NSString*)savedStatePath
    NS_SWIFT_NAME(stopForUser(savedStatePath:));
+ (BOOL)stopForUserWithSavedStatePath:(nullable NSString*)savedStatePath
                       expectedGameID:(nullable NSString*)expectedGameID
    NS_SWIFT_NAME(stopForUser(savedStatePath:expectedGameID:));
+ (BOOL)stopForUserWithSavedStatePath:(nullable NSString*)savedStatePath
                       expectedGameID:(nullable NSString*)expectedGameID
            expectedSessionIdentifier:(uint64_t)session
    NS_SWIFT_NAME(stopForUser(savedStatePath:expectedGameID:expectedSessionIdentifier:));
+ (uint64_t)currentSessionIdentifier;
+ (uint64_t)currentMediumGeneration;
+ (nullable NSNumber*)handoffMediumForGame:(NSString*)gameID
                                  filePath:(NSString*)filePath
                                  platform:(NSInteger)platform
                                discNumber:(NSInteger)discNumber
                                  revision:(NSInteger)revision
    NS_SWIFT_NAME(handoffMedium(gameID:filePath:platform:discNumber:revision:));
+ (uint32_t)saveStateFormatVersion;
/// Run a synchronous slot removal while the current core session is guarded.
+ (BOOL)withCurrentSaveSessionGameID:(NSString*)gameID
                          identifier:(uint64_t)session
                           statePath:(NSString*)path
                           operation:(BOOL(NS_NOESCAPE ^)(void))operation
    NS_SWIFT_NAME(withCurrentSaveSession(gameID:identifier:statePath:operation:));
/// Explicit user recovery, or programmatic stop after its own save policy has run.
+ (void)stopWithoutSaving;
+ (BOOL)stopWithoutSavingForUserExpectedSessionIdentifier:(uint64_t)session
    NS_SWIFT_NAME(stopWithoutSavingForUser(expectedSessionIdentifier:));
/// Frames presented since the app launched (unique and repeated). Monotonic: callers diff reads.
+ (uint64_t)presentedFrameCount;
/// Emulated CPU ticks of the running game. It stands still only while the core itself is frozen or
/// paused: a loading screen that presents nothing still advances it.
+ (uint64_t)emulatedTicks;
/// Only announce a start when the same running session survived CPU acquisition.
+ (BOOL)markCurrentSessionStarted;
/// CPU selected when the current session started. Returns -1 outside a started session.
+ (NSInteger)startedCPUCore NS_SWIFT_NAME(startedCPUCore());
/// Whether `session`'s boot reached Running. False for a boot still starting or stuck before it.
+ (BOOL)hasSessionStarted:(uint64_t)session NS_SWIFT_NAME(hasSessionStarted(_:));
+ (BOOL)isRunning;
+ (void)pause;
+ (void)resume;
/// Non-blocking pause/resume for the app-inactive transition (PauseArbiter only): the SetState runs
/// on the host queue, so the main thread never waits for the CPU thread there. A pause or resume
/// made after the request supersedes it if it has not run yet.
+ (void)pauseAsync;
+ (void)resumeAsync;
+ (BOOL)isPaused;
/// True while a `pauseAsync` / `resumeAsync` is still waiting on the host queue or inside its state
/// change.
+ (BOOL)hasQueuedPauseRequest;
/// The console's reset button: the running game restarts from power-on. Resumes a paused core,
/// because a reset only takes effect while the CPU runs. No-op when nothing is running.
+ (void)resetSystem;
/// Validates a local disc and queues the console's eject/insert events without rebooting.
/// Keeps a paused core paused; insertion completes after the caller resumes through PauseArbiter.
+ (BOOL)isAvailableDiscFileAtPath:(NSString*)path NS_SWIFT_NAME(isAvailableDiscFile(atPath:));
+ (TVDiscChangeResult)changeDiscAtPath:(NSString*)path NS_SWIFT_NAME(changeDisc(atPath:));

// Convenience wrappers for Swift
// Launch a game file at path; sensible defaults applied.
// Path should point to a GameCube/Wii image supported by Dolphin.
// Returns immediately; emulation runs on background thread.
+ (void)launchGameAtPath:(NSString*)path;
// Register the main display UIView that will host the Metal surface.
+ (void)registerMainDisplayView:(UIView*)view;

// Savestates
// Returns YES only after the state worker committed this save. `wait` remains for source
// compatibility.
+ (BOOL)saveStateToSlot:(NSInteger)slot wait:(BOOL)wait;
+ (nullable TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
    NS_SWIFT_NAME(saveStateSnapshot(toSlot:));
+ (nullable TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
                                          expectedGameID:(nullable NSString*)expectedGameID
    NS_SWIFT_NAME(saveStateSnapshot(toSlot:expectedGameID:));
+ (nullable TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
                                          expectedGameID:(nullable NSString*)expectedGameID
                               expectedSessionIdentifier:(uint64_t)session
    NS_SWIFT_NAME(saveStateSnapshot(toSlot:expectedGameID:expectedSessionIdentifier:));
/// UI slot consent: rechecks captured path and actual occupancy under the core guard. Nil path is
/// legacy overwrite.
+ (nullable TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot
                                          expectedGameID:(nullable NSString*)expectedGameID
                               expectedSessionIdentifier:(uint64_t)session
                                            expectedPath:(nullable NSString*)expectedPath
                                          allowOverwrite:(BOOL)allowOverwrite
    NS_SWIFT_NAME(saveStateSnapshot(toSlot:expectedGameID:expectedSessionIdentifier:expectedPath:allowOverwrite:));
/// Unique history paths only; validates identity and StateSaves containment under the core guard.
+ (nullable TVSaveStateSnapshot*)saveStateSnapshotToPath:(NSString*)path
                                          expectedGameID:(NSString*)expectedGameID
                               expectedSessionIdentifier:(uint64_t)session
    NS_SWIFT_NAME(saveStateSnapshot(toPath:expectedGameID:expectedSessionIdentifier:));
// YES while the core can take a save or load (running, including a user pause).
+ (BOOL)isStateOperationAllowed;
+ (void)loadStateFromSlot:(NSInteger)slot;

// Save-state identity / paths.
// Authoritative values from the core, used by the Swift save-manager to name
// metadata/thumbnail sidecars consistently with the files Core/State.cpp writes.
// currentGameID is the running title's ID ("" if nothing is running).
// stateFilePathForSlot mirrors Core/State.cpp MakeStateFilename ("{dir}{GameID}.s{NN}");
// returns nil when no game is running.
+ (NSString*)currentGameID;
+ (NSInteger)currentDiscRevision;
+ (nullable NSString*)stateFilePathForSlot:(NSInteger)slot;

// Running title's cumulative play time (TimePlayed.ini via Core/TimePlayed.h),
// in whole seconds. The core's "Play Time Tracker" thread (CPUManager, gated
// by Config::MAIN_TIME_TRACKING, default on) flushes to the ini in <= 30s
// increments while running, so this can lag the true elapsed time by up to
// ~30s. 0 when nothing is running or tracking is disabled. Used to stamp
// SaveStateMetadata.playTimeSeconds at save time (see SaveStateService).
+ (NSInteger)currentGamePlayTimeSeconds;

// Resume / auto-state. A dedicated "{StateSavesDir}{GameID}.auto" file, separate
// from the numbered slots, used by "resume where I left off". Uses State::SaveAs/
// LoadAs directly so it never collides with the slot scheme. autoStateFilePath
// returns nil when no game is running, and for a boot of a GameMod descriptor
// (a patched game shares the vanilla game's id, so it never resumes).
+ (nullable NSString*)autoStateFilePath;
+ (BOOL)saveStateToPath:(NSString*)path wait:(BOOL)wait;
/// Writes the running game's resume state and leaves the game as it was (running or paused).
/// For the moment the app goes to the background: the system may end the process there without
/// another callback, and a state saved only at Quit lost everything since the last Quit.
/// YES only when the state file was committed; NO when "Resume Where I Left Off" is off, no game
/// is running, the boot is modded, this boot's resume has not been applied yet (see below), or
/// the write failed (the previous state is kept).
/// Takes the CPU lock and waits for the disk, so never call it on the main thread.
+ (BOOL)saveResumeStateKeepingGameRunning;
/// Whether the player has "Resume Where I Left Off" on.
+ (BOOL)isResumeWhereLeftOffEnabled;
/// Call once per boot, after the boot's resume decision was made and any state load it needs was
/// requested. Until the core has worked through those requests, saveResumeStateKeepingGameRunning
/// refuses: a save taken between boot and the resume load would replace the state about to be
/// loaded with a freshly booted game.
+ (void)markResumeSettledAfterRequestedLoads;
/// Keeps the resume state untouched for the current session: a boot-time load is pending or failed,
/// and writing `.auto` now would replace a state that may still be loadable.
+ (void)holdResumeState;
+ (void)releaseResumeStateForSession:(uint64_t)session NS_SWIFT_NAME(releaseResumeState(session:));
+ (BOOL)isResumeStateHeld;
/// Checked load for a boot-time state: a StateSaves file, or a received Continuity hand-off.
+ (void)loadBootStateFromPath:(NSString*)path
               expectedGameID:(NSString*)expectedGameID
    expectedSessionIdentifier:(uint64_t)session
                   completion:(void (^)(BOOL loaded))completion
    NS_SWIFT_NAME(loadBootState(fromPath:expectedGameID:expectedSessionIdentifier:completion:));
/// Whether a boot-time load would accept the file's location.
+ (BOOL)isBootStatePathAllowed:(NSString*)path NS_SWIFT_NAME(isBootStatePathAllowed(_:));
/// YES means requested, not completed. The queued job rechecks identity before loading.
+ (BOOL)loadStateFromPath:(NSString*)path
               expectedGameID:(NSString*)expectedGameID
    expectedSessionIdentifier:(uint64_t)session
    NS_SWIFT_NAME(loadState(fromPath:expectedGameID:expectedSessionIdentifier:));
// Completion reports actual load success, after the CPU guard restores the previous pause state.
+ (void)loadStateFromPath:(NSString*)path
               expectedGameID:(NSString*)expectedGameID
    expectedSessionIdentifier:(uint64_t)session
                   completion:(void (^)(BOOL loaded))completion
    NS_SWIFT_NAME(loadState(fromPath:expectedGameID:expectedSessionIdentifier:completion:));

// Returns YES if the state file at path was written by a build whose save format
// matches the running build (header SCM revision == current). Conservative: a
// genuinely-loadable cross-revision state may report NO. NO if the file is missing
// or its header can't be read.
+ (BOOL)stateFileIsCompatibleAtPath:(NSString*)path;

// Request a screenshot PNG be written to path. Backend-agnostic (goes through
// Dolphin's FrameDumper, not the Metal layer). ASYNCHRONOUS and non-blocking:
// the capture lands on the next presented frame, so if emulation is paused or
// stopping there may be no frame and no file is written (callers must tolerate a
// missing thumbnail).
+ (void)captureScreenshotToPath:(NSString*)path;
// Internal thumbnails should not announce a temporary path over the game on resume.
+ (void)captureScreenshotToPath:(NSString*)path
               showNotification:(BOOL)showNotification
    NS_SWIFT_NAME(captureScreenshot(toPath:showNotification:));

// Overscan compensation (external display on iOS, main TV on tvOS)
+ (BOOL)isOverscanCompensationApplicable;
+ (BOOL)overscanFullscreenEnabled;
+ (void)setOverscanFullscreenEnabled:(BOOL)enabled;

// Display / Orientation
+ (void)resizeSurfaceNow;
+ (void)redrawPausedFrame;
+ (void)reloadShadersNow;
// Speed / Fast-forward
// Toggle the current game's speed override. Ignore requests outside a running or paused game.
+ (BOOL)toggleFastForward;
/// Exercise the same config and audio path in an idle test host. Refuses a live game.
+ (BOOL)toggleFastForwardForTesting;
+ (BOOL)isFastForwardEnabled;
// Persists `percent` under the shared "fast_forward_speed_percent" UserDefaults key
// (0 = unlimited) and, if fast-forward is already running, re-applies it live so a
// speed change does not require toggling off and back on. Does not itself enable
// fast-forward; call -toggleFastForward for that when -isFastForwardEnabled is NO.
+ (void)setFastForwardSpeedPercent:(NSInteger)percent;

// Pause-menu quick settings. Both read/write Dolphin's current-run config layer, so they apply live
// (EFB scale on the next frame) and are not persisted by themselves.
// Internal resolution: Config::GFX_EFB_SCALE (0 = auto, 1 = native, 2 = 2x, ...).
+ (NSInteger)internalResolution;
+ (void)setInternalResolution:(NSInteger)scale;
// Audio volume as a 0...100 percentage: Config::MAIN_AUDIO_VOLUME.
+ (NSInteger)audioVolumePercent;
+ (void)setAudioVolumePercent:(NSInteger)percent;

// System Detection
+ (BOOL)isCurrentSystemWii;
/// A Triforce arcade title is running (its Test, Service and Coin switches come from the GC pad).
+ (BOOL)isCurrentSystemTriforce;
+ (float)currentDrawAspectRatio;
/// The game picture's rectangle inside the frame the core draws, in frame pixels (origin top left),
/// or CGRectNull with no game running. The frame is the size of the render view, so on a view that
/// is wider or taller than the picture it has bars beside this rectangle. Read on the video thread
/// while presenting.
+ (CGRect)currentPictureRectInFrame;
// Enables/disables the emulated Wiimote's own IMUPoint group so it stops fighting with the
// app's own touch/gyro IR. `wiimote` is the zero-based Wii Remote slot (0-3). Callers acting
// for the on-screen overlay pass `ControllerManager.shared.touchscreenSlot(system: .wii)` and
// do nothing when it is nil: falling back to 0 would switch a physical Wii Remote 1's pointer
// off. Enabling is refused on a slot bound to the Touchscreen (the group stays off there).
+ (void)setWiiIMUPointEnabled:(BOOL)enabled forWiimote:(NSInteger)wiimote;

// Video Geometry
// Returns the current video content rect in the coordinate space of the registered main display
// view.
+ (CGRect)currentVideoContentRect;

@end

NS_ASSUME_NONNULL_END
