// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Facade over the save-state bridge that writes a metadata sidecar alongside
/// every save, so saves are self-describing (title, timestamp, game).
///
/// Call sites should prefer this over calling `TVEmulationBridge.saveState`
/// directly. The save-manager UI phase migrates the existing in-game Save
/// buttons onto these entry points.
public enum SaveStateService {
  private static let saveQueue = DispatchQueue(label: "org.icube.completed-state-saves", qos: .userInitiated)
  private static let classicSaveExecutor = ClassicSlotSaveExecutor(queue: saveQueue)
  /// On-disk identity captured during the slot scan.
  struct SlotFileIdentity: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modified: Date

    init?(at url: URL) {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let device = attributes[.systemNumber] as? NSNumber,
            let inode = attributes[.systemFileNumber] as? NSNumber,
            let size = attributes[.size] as? NSNumber,
            let modified = attributes[.modificationDate] as? Date else { return nil }
      self.device = device.uint64Value
      self.inode = inode.uint64Value
      self.size = size.int64Value
      self.modified = modified
    }
  }

  /// Check the confirmed file and remove it in the same turn on the slot writer's queue.
  static func deleteSlotAsync(_ state: SaveStateInfo, identity: SlotFileIdentity,
                              session: QuickSaveSurfaceSession) async -> Bool {
    await withCheckedContinuation { continuation in
      saveQueue.async {
        let deleted = TVEmulationBridge.withCurrentSaveSession(
          gameID: session.gameID, identifier: session.identifier, statePath: state.path.path
        ) {
          deleteConfirmedSlot(state, identity: identity, gameID: session.gameID,
                              provider: FilesystemSaveStateProvider())
        }
        continuation.resume(returning: deleted)
      }
    }
  }

  /// Called inside the session guard, after queued slot writes finish.
  static func deleteConfirmedSlot(_ state: SaveStateInfo, identity: SlotFileIdentity, gameID: String,
                                  provider: FilesystemSaveStateProvider) -> Bool {
    guard provider.matchesSlot(state, gameID: gameID),
          SlotFileIdentity(at: state.path) == identity else { return false }
    do {
      try provider.delete(state: state)
      return true
    } catch {
      return false
    }
  }

  /// Game ID of the running title (authoritative, from the core), or nil when
  /// nothing is running.
  public static var currentGameID: String? {
    let gid = TVEmulationBridge.currentGameID()
    return gid.isEmpty ? nil : gid
  }

  /// Save to a numbered slot and write/refresh its metadata sidecar.
  ///
  /// `wait` blocks until the state file has been written so the sidecar is
  /// consistent with the file on disk. Returns false if the core refused the save
  /// (not running), the path could not be resolved, or the write failed.
  @discardableResult
  public static func saveSlot(_ slot: Int,
                              title: String? = nil,
                              gameTitle: String? = nil,
                              wait: Bool = true) -> Bool {
    saveSlotSnapshot(slot, title: title, gameTitle: gameTitle, wait: wait) != nil
  }

  /// Synchronous compatibility for non-UI callers. UI saves use the consent-bearing async overload.
  static func saveSlotSnapshot(_ slot: Int, title: String? = nil, gameTitle: String? = nil,
                               wait: Bool = true) -> SaveStateCompletedSnapshot? {
    _ = wait
    return saveQueue.sync { performSaveSlot(slot, title: title, gameTitle: gameTitle, expectedGameID: nil, expectedSessionIdentifier: nil) }
  }

  /// Explicit compatibility overwrite. Live save UI must use the consent-bearing overload.
  @MainActor
  static func saveSlotAsync(_ slot: Int, title: String? = nil, gameTitle: String? = nil,
                            expectedGameID: String? = nil, expectedSessionIdentifier: UInt64? = nil) async -> Bool {
    await saveSlotSnapshotAsync(slot, title: title, gameTitle: gameTitle, expectedGameID: expectedGameID, expectedSessionIdentifier: expectedSessionIdentifier) != nil
  }

  /// Explicit compatibility overwrite; this overload deliberately preserves its historical policy.
  @MainActor
  static func saveSlotSnapshotAsync(_ slot: Int, title: String? = nil, gameTitle: String? = nil,
                                    expectedGameID: String? = nil, expectedSessionIdentifier: UInt64? = nil) async -> SaveStateCompletedSnapshot? {
    let expected = expectedGameID ?? TVEmulationBridge.currentGameID()
    guard !expected.isEmpty else { return nil }
    let session = expectedSessionIdentifier ?? TVEmulationBridge.currentSessionIdentifier()
    return await withCheckedContinuation { continuation in
      saveQueue.async {
        continuation.resume(returning: performSaveSlot(slot, title: title, gameTitle: gameTitle, expectedGameID: expected, expectedSessionIdentifier: session))
      }
    }
  }

  /// UI saves carry the exact destination and replacement choice through the existing serialized queue.
  @MainActor
  static func saveSlotSnapshotAsync(_ consent: ClassicSlotSaveConsent) async -> SaveStateCompletedSnapshot? {
    await withCheckedContinuation { continuation in
      classicSaveExecutor.enqueue(consent,
                                  currentSession: { .init(gameID: TVEmulationBridge.currentGameID(), identifier: TVEmulationBridge.currentSessionIdentifier()) },
                                  destination: { TVEmulationBridge.stateFilePath(forSlot: $0).map { URL(fileURLWithPath: $0) } },
                                  write: { consent in
                                    let request = consent.request
                                    return performSaveSlot(request.slot, title: nil, gameTitle: nil,
                                                           expectedGameID: request.session.gameID, expectedSessionIdentifier: request.session.identifier, consent: consent)
                                  }, completion: { continuation.resume(returning: $0) })
    }
  }

  @MainActor
  static func stopForUserAsync(savedStatePath: String? = nil, expectedGameID: String, expectedSessionIdentifier: UInt64? = nil) async -> Bool {
    let session = expectedSessionIdentifier ?? TVEmulationBridge.currentSessionIdentifier()
    DOLSentryTelemetryBridge.recordExitStage(savedStatePath == nil ? .quitRequested : .retryRequested)
    return await withCheckedContinuation { continuation in
      saveQueue.async {
        continuation.resume(returning: finalizeQuit(savedStatePath, expectedGameID, session))
      }
    }
  }

  @MainActor
  static func saveHistorySnapshotAsync(gameTitle: String? = nil, expectedGameID: String,
                                       expectedSessionIdentifier: UInt64) async -> SaveStateCompletedSnapshot? {
    await saveHistoryResultAsync(gameTitle: gameTitle, expectedGameID: expectedGameID,
                                 expectedSessionIdentifier: expectedSessionIdentifier).snapshot
  }

  @MainActor
  static func saveHistoryResultAsync(gameTitle: String? = nil, expectedGameID: String,
                                     expectedSessionIdentifier: UInt64) async -> QuickSaveHistoryPersistence.Result {
    guard !ModdedBoot.isCurrentBootModded else { return .init() }
    return await withCheckedContinuation { continuation in
      saveQueue.async {
        guard let store = historyStore(gameID: expectedGameID, session: expectedSessionIdentifier) else {
          continuation.resume(returning: .init())
          return
        }
        let result = store.save(gameID: expectedGameID, sessionIdentifier: expectedSessionIdentifier, gameTitle: gameTitle)
        if let snapshot = result.snapshot {
          captureThumbnail(forStateFile: URL(fileURLWithPath: snapshot.filePath), sessionIdentifier: snapshot.sessionIdentifier)
        }
        continuation.resume(returning: result)
      }
    }
  }

  @MainActor
  static func setHistoryKeptAsync(_ kept: Bool, state: SaveStateInfo, expectedSessionIdentifier: UInt64) async -> Bool {
    let gameID = state.gameID
    let path = state.path
    return await withCheckedContinuation { continuation in
      saveQueue.async {
        let updated = historyStore(gameID: gameID, session: expectedSessionIdentifier)?
          .setKept(kept, at: path, gameID: gameID) ?? false
        continuation.resume(returning: updated)
      }
    }
  }

  private static func historyStore(gameID: String, session: UInt64) -> QuickSaveHistoryPersistence? {
    guard let root = DolphinPaths.stateSavesURL() else { return nil }
    return QuickSaveHistoryPersistence(root: root, writeSnapshot: { url in
      guard let snapshot = TVEmulationBridge.saveStateSnapshot(toPath: url.path, expectedGameID: gameID,
                                                               expectedSessionIdentifier: session) else { return nil }
      return SaveStateCompletedSnapshot(snapshot)
    }, isCurrentSession: {
      TVEmulationBridge.currentGameID() == gameID && TVEmulationBridge.currentSessionIdentifier() == session &&
        TVEmulationBridge.isStateOperationAllowed()
    })
  }

  /// Saving the snapshot (a history state, or `slot` in slots mode) and copying it to auto/queuing
  /// stop are one serialized request. A different queued save cannot replace this path between its
  /// completion and auto-state reuse.
  static func reportQuitSave(_ outcome: UserQuitAttemptResult, sidecarFailed: Bool, report: (String) -> Void) {
    guard sidecarFailed, case .stopped = outcome else { return }
    report(L("Saved, but couldn't write its details"))
  }

  @MainActor
  static func saveAndStopForUserAsync(_ slot: Int, mode: QuickSaveMode, expectedGameID: String,
                                      expectedSessionIdentifier: UInt64? = nil) async -> UserQuitAttemptResult {
    let session = expectedSessionIdentifier ?? TVEmulationBridge.currentSessionIdentifier()
    let effectiveMode = QuickSaveActions.effectiveMode(mode, modded: ModdedBoot.isCurrentBootModded)
    let requested = ProcessInfo.processInfo.systemUptime
    DOLSentryTelemetryBridge.recordExitStage(.saveRequested)
    return await withCheckedContinuation { continuation in
      saveQueue.async {
        let started = ProcessInfo.processInfo.systemUptime
        DOLSentryTelemetryBridge.recordExitStage(.saveStarted)
        var outcome = UserQuitAttemptResult.failed(.savingState)
        var sidecarFailed = false
        UserStopRequest.saveAndQuit(save: {
          UserStopRequest.quitSavePath(mode: effectiveMode, history: {
            guard let snapshot = historyStore(gameID: expectedGameID, session: session)?
              .save(gameID: expectedGameID, sessionIdentifier: session).snapshot else { return nil }
            captureThumbnail(forStateFile: URL(fileURLWithPath: snapshot.filePath), sessionIdentifier: snapshot.sessionIdentifier)
            return snapshot.filePath
          }, slot: {
            let saved = performSaveSlot(slot, title: nil, gameTitle: nil, expectedGameID: expectedGameID, expectedSessionIdentifier: session)
            sidecarFailed = saved?.sidecarFailed == true
            return saved?.filePath
          })
        }, quit: { path in
          let saved = ProcessInfo.processInfo.systemUptime
          DispatchQueue.main.async { ExitWatchdog.shared.didSave(at: saved) }
          DOLSentryTelemetryBridge.recordExitStage(.saveCommitted)
          outcome = finalizeQuit(path, expectedGameID, session)
            ? .stopped : .failed(.finalizing(savedStatePath: path))
          NSLog("[UserStop] queue %.0f ms, save %.0f ms, finalize and enqueue %.0f ms",
                (started - requested) * 1000, (saved - started) * 1000,
                (ProcessInfo.processInfo.systemUptime - saved) * 1000)
        }, failed: { DOLSentryTelemetryBridge.recordExitStage(.saveFailed) })
        let result = outcome, warn = sidecarFailed
        DispatchQueue.main.async {
          reportQuitSave(result, sidecarFailed: warn) {
            NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": $0])
          }
        }
        continuation.resume(returning: outcome)
      }
    }
  }

  // Record the bridge result after its CPU guards have been released. A fast host
  // can run the queued stop before the caller sees acceptance.
  private static func finalizeQuit(_ path: String?, _ gameID: String, _ session: UInt64) -> Bool {
    DOLSentryTelemetryBridge.recordExitStage(.finalizeStarted)
    let accepted = TVEmulationBridge.stopForUser(savedStatePath: path, expectedGameID: gameID, expectedSessionIdentifier: session)
    DOLSentryTelemetryBridge.recordExitStage(accepted ? .stopAccepted : .stopRefused)
    return accepted
  }

  private static func performSaveSlot(_ slot: Int, title: String?, gameTitle: String?,
                                      expectedGameID: String?, expectedSessionIdentifier: UInt64?,
                                      consent: ClassicSlotSaveConsent? = nil) -> SaveStateCompletedSnapshot? {
    let session = expectedSessionIdentifier ?? TVEmulationBridge.currentSessionIdentifier()
    let snapshot: TVSaveStateSnapshot?
    if let consent {
      snapshot = TVEmulationBridge.saveStateSnapshot(toSlot: slot, expectedGameID: expectedGameID,
                                                     expectedSessionIdentifier: session, expectedPath: consent.request.path.path, allowOverwrite: consent.allowsOverwrite)
    } else {
      // Intentional compatibility/non-UI callers retain their existing explicit overwrite contract.
      snapshot = TVEmulationBridge.saveStateSnapshot(toSlot: slot, expectedGameID: expectedGameID, expectedSessionIdentifier: session)
    }
    guard let snapshot, snapshot.sessionIdentifier == TVEmulationBridge.currentSessionIdentifier() else { return nil }
    let completed = SaveStateCompletedSnapshot(snapshot)
    let metadata = slotMetadata(slot, title: title, gameTitle: gameTitle, for: completed)
    let recorded = recordSidecar(metadata, for: completed)
    captureThumbnail(forStateFile: URL(fileURLWithPath: recorded.filePath), sessionIdentifier: recorded.sessionIdentifier)
    return recorded
  }

  static func slotMetadata(_ slot: Int, title: String?, gameTitle: String?,
                           for completed: SaveStateCompletedSnapshot) -> SaveStateMetadata {
    SaveStateMetadata(
      title: title ?? defaultTitle(slot: slot, date: completed.savedAt),
      gameID: completed.gameID, gameTitle: gameTitle, savedAt: completed.savedAt,
      playTimeSeconds: Double(completed.playTimeSeconds), isAuto: false, bootIdentity: completed.bootIdentity)
  }

  /// The sidecar step that follows a committed state file. The save already happened, so a failure
  /// here is a warning on it. The replaced state's sidecar would describe the wrong bytes: remove it.
  static func recordSidecar(_ metadata: SaveStateMetadata, for completed: SaveStateCompletedSnapshot,
                            write: (SaveStateMetadata, URL) -> Bool = { SaveStateMetadataStore.write($0, forStateFile: $1) })
    -> SaveStateCompletedSnapshot {
    let stateURL = URL(fileURLWithPath: completed.filePath)
    var recorded = completed
    if !write(metadata, stateURL) {
      SaveStateMetadataStore.delete(forStateFile: stateURL)
      recorded.sidecarFailed = true
    }
    return recorded
  }

  // MARK: - Thumbnails

  private static let previewSessionLock = NSLock()
  private static var previewSessionIdentifier: UInt64?
  /// When this game session's first capture was asked for. A file older than that is a leftover of an
  /// earlier game. Later captures of the same session do not move it: the write is asynchronous and
  /// never lands while the core is paused, and the frame an earlier capture wrote is still this game's.
  private static var previewRequestedAt: Date?
  /// File times and `Date()` can disagree by a tick; a file this much older than the request still counts.
  static let previewClockSlack: TimeInterval = 1

  /// Stable scratch path for the "last frame before the pause menu opened" preview.
  public static var pausePreviewURL: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("icube_pause_preview.png")
  }

  /// Grab the current frame into the pause preview. Call this as the pause menu
  /// opens, while frames are still in flight — so a save made while paused still
  /// has a thumbnail (the live capture below can't fire once presenting stops).
  public static func capturePausePreview() {
    previewSessionLock.lock()
    let session = TVEmulationBridge.currentSessionIdentifier()
    previewRequestedAt = sessionFirstRequest(known: previewRequestedAt, knownSession: previewSessionIdentifier, session: session, now: Date())
    previewSessionIdentifier = session
    previewSessionLock.unlock()
    TVEmulationBridge.captureScreenshot(toPath: pausePreviewURL.path, showNotification: false)
  }

  /// The pause preview's file and when it was written, when it is a frame of the game now running
  /// (`ShaderPreviewFrame.isCurrent`); nil for a leftover of an earlier game, or before any capture.
  public static func currentPausePreview() -> (url: URL, modified: Date)? {
    previewSessionLock.lock()
    let captureSession = previewSessionIdentifier
    let requestedAt = previewRequestedAt
    previewSessionLock.unlock()
    let url = pausePreviewURL
    let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    guard let modified, isPreviewFile(modified: modified, fromCaptureRequestedAt: requestedAt), ShaderPreviewFrame.isCurrent(
      captureSession: captureSession, runningSession: TVEmulationBridge.currentSessionIdentifier(), fileExists: true)
    else { return nil }
    return (url, modified)
  }

  /// The time a session's first capture was asked for: kept across later captures of the same session.
  static func sessionFirstRequest(known: Date?, knownSession: UInt64?, session: UInt64, now: Date) -> Date {
    if let known, knownSession == session { return known }
    return now
  }

  /// Whether a preview file written at `modified` was written since the session's first capture request.
  static func isPreviewFile(modified: Date, fromCaptureRequestedAt requestedAt: Date?) -> Bool {
    guard let requestedAt else { return false }
    return modified >= requestedAt.addingTimeInterval(-previewClockSlack)
  }

  /// Produce a thumbnail next to the state file. Adopts the fresh pause preview
  /// (covers saves made while paused), then requests a live capture that overwrites
  /// it with the current frame when emulation is still running. Both are best-effort;
  /// a missing thumbnail degrades to a placeholder in the UI.
  private static func captureThumbnail(forStateFile stateURL: URL, sessionIdentifier: UInt64) {
    let thumbURL = stateURL.appendingPathExtension("png")
    adoptPausePreviewIfFresh(into: thumbURL, sessionIdentifier: sessionIdentifier)
    DispatchQueue.main.async {
      guard TVEmulationBridge.currentSessionIdentifier() == sessionIdentifier else { return }
      TVEmulationBridge.captureScreenshot(toPath: thumbURL.path, showNotification: false)
    }
  }

  private static func adoptPausePreviewIfFresh(into thumbURL: URL, sessionIdentifier: UInt64) {
    previewSessionLock.lock()
    let previewSession = previewSessionIdentifier
    previewSessionLock.unlock()
    guard previewSession == sessionIdentifier, TVEmulationBridge.currentSessionIdentifier() == sessionIdentifier else { return }
    let fm = FileManager.default
    let preview = pausePreviewURL
    guard let attrs = try? fm.attributesOfItem(atPath: preview.path),
          let modified = attrs[.modificationDate] as? Date,
          Date().timeIntervalSince(modified) < 60 else { return }
    try? fm.removeItem(at: thumbURL)
    try? fm.copyItem(at: preview, to: thumbURL)
  }

  /// A reasonable default label for an unlabeled save, e.g. "Slot 1 — Jun 3, 2026 at 4:12 PM".
  public static func defaultTitle(slot: Int, date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return "Slot \(slot) — \(formatter.string(from: date))"
  }

  // MARK: - Resume where I left off

  /// NSUserDefault key for the "resume where I left off" toggle. Kept as a default
  /// (not a Dolphin Config key) because it is pure frontend behavior — the core
  /// never reads it, so a Config key would be flagged dangling by icube_config_lint.
  public static let resumeDefaultsKey = "resume_where_left_off"

  public static var resumeEnabled: Bool {
    UserDefaults.standard.bool(forKey: resumeDefaultsKey)
  }

  /// Path to the running title's dedicated auto-state, or nil if nothing is running.
  public static var autoStateURL: URL? {
    guard let path = TVEmulationBridge.autoStateFilePath() else { return nil }
    return URL(fileURLWithPath: path)
  }

  /// True when a resume auto-state exists on disk for the running title.
  public static var hasAutoState: Bool {
    guard let url = autoStateURL else { return false }
    return FileManager.default.fileExists(atPath: url.path)
  }

  /// One-shot: the next boot starts fresh even though an auto-state exists. Set by the library's
  /// "Start Fresh" action: a bad auto-state would otherwise be reloaded on every single launch, with
  /// no way back into the game. Main thread only, like everything else here.
  public static var skipResumeOnce = false

  // MARK: - Boot into a chosen save state

  /// Path to a save state that should be loaded immediately after the next boot,
  /// in place of the ordinary auto-resume. Set by "boot into a chosen save
  /// state" entry points (the save-state browser's Load action, when reached
  /// from the library rather than the pause menu of an already-running game)
  /// right before launching the game. Consumed once by
  /// `resumeOrBootIntoPendingState()`, which always clears it so a stale request
  /// can never leak into a later, unrelated boot.
  public static var pendingBootStatePath: String?

  /// Pure outcome of `resumeDecision(...)` — no I/O, so the decision table is
  /// unit-testable without touching `TVEmulationBridge` or `UserDefaults`.
  enum ResumeDecision: Equatable {
    /// The previous boot armed the watchdog and never confirmed it survived;
    /// decline everything and tell the user.
    case declineWatchdog
    /// A specific save state was requested (library "boot into a state" or a
    /// Continuity handoff); load it.
    case loadPending(path: String)
    /// "Start Fresh (Skip Resume)" was requested for this boot; load nothing.
    case skipOnce
    /// Resume-where-left-off is on and an auto-state exists; load it.
    case loadAuto(path: String)
    /// Nothing to do (resume disabled, no auto-state, or a requested state
    /// vanished from disk).
    case none
  }

  /// Decides what a boot should do with no side effects, given a snapshot of
  /// the flags/files `resumeOrBootIntoPendingState()` would otherwise read
  /// and mutate live. Kept free of `TVEmulationBridge`/`UserDefaults` so the
  /// precedence rules (a requested state beats resume, "Start Fresh" beats
  /// resume, the watchdog beats everything) can be tested directly — see
  /// `SaveStateServiceResumeDecisionTests`.
  static func resumeDecision(
    watchdogArmed: Bool,
    pendingBootStatePath: String?,
    pendingStateExists: Bool,
    skipResumeOnce: Bool,
    resumeEnabled: Bool,
    autoStatePath: String?,
    autoStateExists: Bool
  ) -> ResumeDecision {
    if watchdogArmed { return .declineWatchdog }
    if let path = pendingBootStatePath {
      return pendingStateExists ? .loadPending(path: path) : .none
    }
    if skipResumeOnce { return .skipOnce }
    guard resumeEnabled, let auto = autoStatePath, autoStateExists else { return .none }
    return .loadAuto(path: auto)
  }

  /// A modded boot has no auto-state (see `ModdedBoot`), so a requested `{GameID}.auto`, which is the vanilla game's
  /// resume state, is dropped for it. Manual slots stay shared and are kept.
  static func droppingAutoState(_ path: String?, bootIsModded: Bool) -> String? {
    guard bootIsModded, let path, URL(fileURLWithPath: path).pathExtension.lowercased() == "auto" else { return path }
    return nil
  }

  /// If resume is enabled and an auto-state exists for the running title (or a
  /// specific save state was requested via `pendingBootStatePath`), load it.
  /// Returns true if a load was issued. Safe to call right after the game boots
  /// (the save side runs when the user quits, in `TVEmulationBridge.stop`, and each time the app
  /// goes to the background, in `DolphinCoreService`; a crash in the foreground still loses what
  /// came after the last of those). Driven by a single app-lifetime observer (`installDidStartObserver()`)
  /// rather than per-`EmulationScreen`-instance observers: two observers alive for
  /// the same `DOLEmulationDidStartNotification` — e.g. an outgoing screen's observer
  /// not yet torn down while an incoming one's is already registered — let the first
  /// call consume `skipResumeOnce` and the second see it already cleared, loading the
  /// auto-state right on top of a "Start Fresh" request. A requested boot state takes
  /// precedence over resume when both are set, and whichever load actually happens is
  /// wrapped with the boot watchdog, so a previous attempt that never got past this
  /// same step is declined instead of repeated.
  @discardableResult
  public static func resumeOrBootIntoPendingState() -> Bool {
    applyBootChoice(takeBootChoice())
  }

  private struct BootChoice {
    let path: String?
    let skip: Bool
  }

  private static func takeBootChoice() -> BootChoice {
    let choice = BootChoice(path: pendingBootStatePath, skip: skipResumeOnce)
    pendingBootStatePath = nil
    skipResumeOnce = false
    return choice
  }

  private static func applyBootChoice(_ choice: BootChoice) -> Bool {
    defer { TVEmulationBridge.markResumeSettledAfterRequestedLoads() }
    let requestedPath = droppingAutoState(choice.path, bootIsModded: ModdedBoot.isCurrentBootModded)
    let requestedExists = requestedPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
    let autoURL = autoStateURL
    let autoExists = autoURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

    let decision = resumeDecision(
      watchdogArmed: BootWatchdog.previousBootNeverCompleted,
      pendingBootStatePath: requestedPath,
      pendingStateExists: requestedExists,
      skipResumeOnce: choice.skip,
      resumeEnabled: resumeEnabled,
      autoStatePath: autoURL?.path,
      autoStateExists: autoExists
    )

    switch decision {
    case .declineWatchdog:
      // A previous launch armed the watchdog around this exact step and nothing
      // ever cleared it - the state (or the auto-state) that step was about to
      // load never let the app come back up. Don't try it again automatically.
      BootWatchdog.clear()
      NotificationCenter.default.post(
        name: NSNotification.Name("DOLShowSnackbar"), object: nil,
        userInfo: ["text": L("Skipped resuming — the last attempt didn't finish loading.")]
      )
      return false

    case .loadPending(let path):
      BootWatchdog.armBeforeBoot()
      loadBootState(path: path)
      return true

    case .skipOnce:
      return false

    case .loadAuto(let path):
      BootWatchdog.armBeforeBoot()
      loadBootState(path: path)
      return true

    case .none:
      // Matches the old behavior of clearing a requested-but-missing state
      // path unconditionally; a no-op when it was already nil.
      return false
    }
  }

  /// What a boot-time load touches, so its failure handling can be tested without a core.
  struct BootLoadEnvironment {
    var session: () -> QuickSaveSurfaceSession
    var holdResumeState: () -> Void
    var releaseResumeState: (UInt64) -> Void
    var load: (String, QuickSaveSurfaceSession, @escaping (Bool) -> Void) -> Void
    var report: (String) -> Void
    /// Why the state at a path does not fit the running game, or nil.
    var mismatch: (String) -> String? = { _ in nil }
    /// Reports whether the game runs after a load that returned success.
    var watch: (QuickSaveSurfaceSession, @escaping (Bool) -> Void) -> Void = { _, done in done(true) }
    var watchdog: (BootWatchdog.BootLoadEvent) -> Void = { _ in }

    static var live: Self {
      var environment = Self(session: { .init(gameID: TVEmulationBridge.currentGameID(), identifier: TVEmulationBridge.currentSessionIdentifier()) },
                             holdResumeState: { TVEmulationBridge.holdResumeState() },
                             releaseResumeState: { TVEmulationBridge.releaseResumeState(session: $0) },
                             load: { path, session, completion in
                               TVEmulationBridge.loadBootState(fromPath: path, expectedGameID: session.gameID,
                                                               expectedSessionIdentifier: session.identifier, completion: completion)
                             },
                             report: { text in
                               NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": text])
                             })
      environment.mismatch = { SaveStateBootIdentity.warning(forStateAt: URL(fileURLWithPath: $0), current: .running) }
      environment.watch = { BootLoadWatch(session: $0, done: $1).schedule() }
      environment.watchdog = { BootWatchdog.note($0) }
      return environment
    }
  }

  /// The checked load, with the resume state held from before the request until the game is seen
  /// running on the loaded state: a quit or a background save in between, after a failure, or from a
  /// game the load froze, must not replace `.auto`. "Start Fresh (Skip Resume)" loads nothing and so
  /// holds nothing. The boot watchdog stays armed over the same span, so a load that never returns
  /// or freezes the game is declined on the next boot instead of repeated.
  static func loadBootState(path: String, environment: BootLoadEnvironment = .live) {
    let session = environment.session()
    environment.holdResumeState()
    // No one is there to ask at boot: leave it, and the resume state, for the pause menu.
    if environment.mismatch(path) != nil {
      environment.watchdog(.notLoaded)
      environment.report(L("This save state was made with a different disc revision or mod, so it wasn't loaded."))
      return
    }
    environment.load(path, session) { loaded in
      guard loaded else {
        environment.watchdog(.notLoaded)
        if environment.session() == session {
          environment.report(L("Couldn't resume"))
        }
        return
      }
      environment.watchdog(.finished)
      environment.watch(session) { alive in
        if alive {
          environment.watchdog(.alive)
          environment.releaseResumeState(session.identifier)
        } else {
          environment.watchdog(.stuck)
          environment.report(L("The game stopped responding after resuming. Quit it; the next start skips the resume."))
        }
      }
    }
  }

  /// Samples emulated time once a second after a boot-time load, until the game is seen running or
  /// frozen. It stops without a verdict when the game ends first.
  private final class BootLoadWatch {
    private var liveness = BootLoadLiveness(baseline: TVEmulationBridge.emulatedTicks())
    private let session: QuickSaveSurfaceSession
    private let done: (Bool) -> Void

    init(session: QuickSaveSurfaceSession, done: @escaping (Bool) -> Void) {
      self.session = session
      self.done = done
    }

    func schedule() {
      DispatchQueue.main.asyncAfter(deadline: .now() + BootLoadLiveness.sampleInterval) { [self] in
        guard TVEmulationBridge.currentSessionIdentifier() == session.identifier else { return }
        let paused = MainActor.assumeIsolated { PauseArbiter.shared.isHeld }
        switch liveness.sample(ticks: TVEmulationBridge.emulatedTicks(), paused: paused) {
        case .waiting:
          schedule()
        case .alive:
          done(true)
        case .stuck:
          NSLog("[StateLoad] the game is frozen after a boot-time load (session %llu)", session.identifier)
          DOLSentryTelemetryBridge.recordCoreBreadcrumb(category: "savestate", message: "frozen after boot-time load")
          done(false)
        }
      }
    }
  }

  // MARK: - App-lifetime resume observer

  /// Installed exactly once (the `static let` initializer runs at most once no
  /// matter how many times `installDidStartObserver()` is called) so exactly
  /// one listener ever resolves the resume/boot-into-state decision, instead of
  /// one per `EmulationScreen` appearance. See `resumeOrBootIntoPendingState()`
  /// for why a per-view observer is the wrong lifetime for this specific step.
  private static var startingChoice: (id: String, path: String?, choice: BootChoice)?
  private static var failedChoice: (path: String, choice: BootChoice)?
  private static let willStartObserverToken = NotificationCenter.default.addObserver(
    forName: EmulationState.willStartName, object: nil, queue: .main
  ) { note in
    guard let id = note.userInfo?["bootID"] as? String else { return }
    let path = note.userInfo?["path"] as? String
    var choice = takeBootChoice()
    if choice.path == nil, !choice.skip, let path {
      if let previous = startingChoice, previous.path == path {
        choice = previous.choice
      } else if let retry = failedChoice, retry.path == path {
        choice = retry.choice
      }
    }
    failedChoice = nil
    startingChoice = (id, path, choice)
  }

  private static let failedBootObserverToken = NotificationCenter.default.addObserver(
    forName: EmulationState.didEndName, object: nil, queue: .main
  ) { note in
    guard let id = note.userInfo?["bootID"] as? String, let starting = startingChoice,
          starting.id == id, let path = starting.path else { return }
    // A successfully admitted boot stopped before DidStart was abandoned by the user.
    failedChoice = (note.userInfo?["bootAccepted"] as? Bool == true) ? nil : (path, starting.choice)
    startingChoice = nil
  }

  private static let didStartObserverToken: NSObjectProtocol = {
    NotificationCenter.default.addObserver(
      forName: Notification.Name("DOLEmulationDidStartNotification"),
      object: nil, queue: .main
    ) { note in
      guard let id = note.userInfo?["bootID"] as? String, let starting = startingChoice, starting.id == id else { return }
      startingChoice = nil
      _ = applyBootChoice(starting.choice)
    }
  }()

  /// Call once at app startup. Idempotent: repeat calls just re-touch the
  /// already-initialized `static let` and register nothing further.
  public static func installDidStartObserver() {
    _ = willStartObserverToken
    _ = failedBootObserverToken
    _ = didStartObserverToken
  }
}

/// Safe to return from the serialized save worker to a UI task.
struct SaveStateCompletedSnapshot: Sendable {
  let filePath: String
  let gameID: String
  let playTimeSeconds: Int
  let savedAt: Date
  let sessionIdentifier: UInt64
  var bootIdentity: SaveStateBootIdentity? = nil
  /// The state is committed, but its details could not be written next to it.
  var sidecarFailed = false
}

extension SaveStateCompletedSnapshot {
  init(_ snapshot: TVSaveStateSnapshot) {
    self.init(filePath: snapshot.filePath, gameID: snapshot.gameID, playTimeSeconds: snapshot.playTimeSeconds,
              savedAt: snapshot.savedAt, sessionIdentifier: snapshot.sessionIdentifier,
              bootIdentity: .init(discRevision: snapshot.discRevision, mod: snapshot.modIdentity))
  }
}

/// The resume state has no sidecar of its own writer; the bridge calls this after committing `.auto`.
@objc(DOLResumeStateRecorder)
final class ResumeStateRecorder: NSObject {
  @objc(recordStateFile:gameID:discRevision:playTimeSeconds:)
  static func record(stateFile: String, gameID: String, discRevision: Int, playTimeSeconds: Int) {
    let url = URL(fileURLWithPath: stateFile)
    // A modded boot has no resume state, so this one is always the unmodified game's.
    let metadata = SaveStateMetadata(title: "Continue", gameID: gameID, playTimeSeconds: Double(playTimeSeconds),
                                     isAuto: true, bootIdentity: .init(discRevision: discRevision))
    if !SaveStateMetadataStore.write(metadata, forStateFile: url) {
      SaveStateMetadataStore.delete(forStateFile: url)
    }
  }
}
