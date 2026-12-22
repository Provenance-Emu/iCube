// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Completed saves and requested loads only. Callers display a nonempty message after awaiting,
/// and retain their own surface/request identity so a dismissed picker never updates a new one.
@MainActor
enum QuickSaveActions {
  enum Outcome: Equatable {
    case saved(URL)
    case savedWithCleanupWarning(URL)
    case savedWithoutDetails(URL)
    case saveFailed
    case loadRequested(URL)
    /// The core was running and the request was admitted, but it rejected or could not read the state.
    case loadFailed(URL)
    case empty
    case incompatible(URL)
    case unavailable
    case keepUpdated
    case keepFailed
    case cancelled

    var message: String {
      switch self {
      case .saved(let url):
        if QuickSaveHistoryPolicy.historyGameID(for: url) != nil { return L("Quick save created") }
        if let slot = Int(url.pathExtension.dropFirst()), url.pathExtension.hasPrefix("s") {
          return QuickSlot.Outcome.saved(slot: slot).message
        }
        return L("Quick save created")
      case .savedWithCleanupWarning: return L("Quick save created; couldn't remove older saves")
      case .savedWithoutDetails: return L("Saved, but couldn't write its details")
      case .saveFailed: return L("Couldn't create save state")
      case .loadRequested: return L("Loading save state")
      case .loadFailed: return L("Couldn't load save state")
      case .empty: return L("No save state available")
      case .incompatible: return L("This save state is incompatible with this build")
      case .unavailable: return L("Game isn't ready to load yet")
      case .keepUpdated: return L("Save updated")
      case .keepFailed: return L("Couldn't update Keep")
      case .cancelled: return ""
      }
    }

    var isSuccess: Bool {
      switch self {
      case .saved, .savedWithCleanupWarning, .savedWithoutDetails, .loadRequested, .keepUpdated: return true
      default: return false
      }
    }
  }

  private struct Session {
    let gameID: String
    let identifier: UInt64
    init(expected: QuickSaveSurfaceSession? = nil) {
      gameID = expected?.gameID ?? TVEmulationBridge.currentGameID()
      identifier = expected?.identifier ?? TVEmulationBridge.currentSessionIdentifier()
    }

    var isCurrent: Bool {
      !gameID.isEmpty && gameID == TVEmulationBridge.currentGameID() &&
        identifier == TVEmulationBridge.currentSessionIdentifier()
    }
  }

  static func savedOutcome(_ url: URL, sidecarFailed: Bool) -> Outcome {
    sidecarFailed ? .savedWithoutDetails(url) : .saved(url)
  }

  static func save(mode: QuickSaveMode, slot: Int) async -> Outcome {
    if effectiveMode(mode, modded: ModdedBoot.isCurrentBootModded) == .slots { return await saveSlot(slot) }
    return await saveHistory()
  }

  struct LoadEnvironment {
    var session: () -> QuickSaveSurfaceSession
    var isCurrent: (QuickSaveSurfaceSession) -> Bool
    var allowed: () -> Bool
    var isModded: () -> Bool
    var states: (String) async -> [SaveStateInfo]
    var slotPath: (Int) -> URL?
    var exists: (URL) -> Bool
    var compatible: (URL) -> Bool
    var request: (URL, QuickSaveSurfaceSession) -> Bool
    var requestCompletion: ((URL, QuickSaveSurfaceSession) async -> Bool)? = nil
    /// Why the state does not fit the running game, or nil, and the player's answer to loading it anyway.
    var mismatch: (URL) -> String? = { _ in nil }
    var confirmMismatch: (String) async -> Bool = { _ in false }
    /// Runs after the core accepted a state.
    var didLoad: (URL, QuickSaveSurfaceSession) -> Void = { _, _ in }

    static var live: Self {
      var environment = Self(session: { .init(gameID: TVEmulationBridge.currentGameID(), identifier: TVEmulationBridge.currentSessionIdentifier()) },
                             isCurrent: { TVEmulationBridge.currentGameID() == $0.gameID && TVEmulationBridge.currentSessionIdentifier() == $0.identifier },
                             allowed: { TVEmulationBridge.isStateOperationAllowed() }, isModded: { ModdedBoot.isCurrentBootModded },
                             states: { await FilesystemSaveStateProvider().states(for: $0) },
                             slotPath: { TVEmulationBridge.stateFilePath(forSlot: $0).map { URL(fileURLWithPath: $0) } },
                             exists: { FileManager.default.fileExists(atPath: $0.path) },
                             compatible: { TVEmulationBridge.stateFileIsCompatible(atPath: $0.path) },
                             request: { TVEmulationBridge.loadState(fromPath: $0.path, expectedGameID: $1.gameID, expectedSessionIdentifier: $1.identifier) }, requestCompletion: { url, session in
                               await completedLoad(url, session: session)
                             })
      environment.mismatch = { SaveStateBootIdentity.warning(forStateAt: $0, current: .running) }
      environment.confirmMismatch = { await SaveStateMismatchPrompt.confirm($0) }
      // A boot load that failed or was skipped holds `.auto`. Once it is in memory, saving over it is safe.
      environment.didLoad = { url, session in
        if isResumeState(url, autoStatePath: TVEmulationBridge.autoStateFilePath()) {
          TVEmulationBridge.releaseResumeState(session: session.identifier)
        }
      }
      return environment
    }
  }

  static func load(mode: QuickSaveMode, slot: Int, expectedSession: QuickSaveSurfaceSession? = nil, environment: LoadEnvironment? = nil) async -> Outcome {
    let environment = environment ?? .live
    let session = expectedSession ?? environment.session()
    guard !session.gameID.isEmpty, environment.isCurrent(session), environment.allowed() else { return .unavailable }
    let url: URL
    if effectiveMode(mode, modded: environment.isModded()) == .slots {
      guard let path = environment.slotPath(slot) else { return .empty }
      url = path
    } else {
      let states = await environment.states(session.gameID)
      guard environment.isCurrent(session) else { return .cancelled }
      switch QuickSaveHistoryPolicy.loadTarget(states: states, modded: environment.isModded()) {
      case .manual(let path), .automatic(let path): url = path
      case .incompatible(let path): return .incompatible(path)
      case .unavailable: return .empty
      }
    }
    guard environment.isCurrent(session) else { return .cancelled }
    guard environment.exists(url) else { return .empty }
    guard environment.compatible(url) else { return .incompatible(url) }
    if let warning = environment.mismatch(url) {
      guard await environment.confirmMismatch(warning), environment.isCurrent(session) else { return .cancelled }
    }
    let loaded: Bool
    if let completed = environment.requestCompletion { loaded = await completed(url, session) }
    else { loaded = environment.request(url, session) }
    if loaded { environment.didLoad(url, session) }
    guard environment.isCurrent(session) else { return .cancelled }
    return loadOutcome(url, loaded: loaded, allowed: environment.allowed())
  }

  nonisolated static func isResumeState(_ url: URL, autoStatePath: String?) -> Bool {
    guard let autoStatePath else { return false }
    func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
    return resolved(url) == resolved(URL(fileURLWithPath: autoStatePath))
  }

  /// A refused load is "not ready" only when the core could not take state operations at all. When it was
  /// running and the session is unchanged, the core read the file and rejected it (truncated, corrupt,
  /// another game's state, Netplay or hardcore mode), which the user must not be told to retry later.
  static func loadOutcome(_ url: URL, loaded: Bool, allowed: Bool) -> Outcome {
    if loaded { return .loadRequested(url) }
    return allowed ? .loadFailed(url) : .unavailable
  }

  static func effectiveMode(_ mode: QuickSaveMode, modded: Bool) -> QuickSaveMode {
    modded ? .slots : mode
  }

  static func saveHistory(expectedSession: QuickSaveSurfaceSession? = nil) async -> Outcome {
    let session = Session(expected: expectedSession)
    guard session.isCurrent, !ModdedBoot.isCurrentBootModded,
          TVEmulationBridge.isStateOperationAllowed() else { return .unavailable }
    let result = await SaveStateService.saveHistoryResultAsync(expectedGameID: session.gameID,
                                                               expectedSessionIdentifier: session.identifier)
    guard session.isCurrent, !result.cancelled else { return .cancelled }
    guard let snapshot = result.snapshot else { return .saveFailed }
    let url = URL(fileURLWithPath: snapshot.filePath)
    return result.cleanupFailed ? .savedWithCleanupWarning(url) : .saved(url)
  }

  /// Unconfirmed callers can create only an empty captured slot. UI replacement consent uses the overload below.
  static func saveSlot(_ slot: Int) async -> Outcome {
    let session = QuickSaveSurfaceSession(gameID: TVEmulationBridge.currentGameID(), identifier: TVEmulationBridge.currentSessionIdentifier())
    guard let path = TVEmulationBridge.stateFilePath(forSlot: slot) else { return .saveFailed }
    let request = QuickSaveSlotSaveRequest(session: session, slot: slot, path: URL(fileURLWithPath: path))
    return await saveSlot(ClassicSlotSaveConsent(request: request, allowsOverwrite: false))
  }

  static func saveSlot(_ consent: ClassicSlotSaveConsent) async -> Outcome {
    let request = consent.request
    guard TVEmulationBridge.currentGameID() == request.session.gameID,
          TVEmulationBridge.currentSessionIdentifier() == request.session.identifier,
          TVEmulationBridge.isStateOperationAllowed() else { return .unavailable }
    let snapshot = await SaveStateService.saveSlotSnapshotAsync(consent)
    guard TVEmulationBridge.currentGameID() == request.session.gameID,
          TVEmulationBridge.currentSessionIdentifier() == request.session.identifier else { return .cancelled }
    guard let snapshot else { return .saveFailed }
    return savedOutcome(URL(fileURLWithPath: snapshot.filePath), sidecarFailed: snapshot.sidecarFailed)
  }

  static func loadSelected(_ state: SaveStateInfo, expectedSession: QuickSaveSurfaceSession? = nil) async -> Outcome {
    let session = Session(expected: expectedSession)
    guard session.isCurrent, state.gameID == session.gameID,
          TVEmulationBridge.isStateOperationAllowed() else { return .unavailable }
    // Mods deliberately use the explicit classic slot; shared vanilla history and auto are unsafe.
    guard !ModdedBoot.isCurrentBootModded || state.isExplicitSlot else { return .unavailable }
    guard FileManager.default.fileExists(atPath: state.path.path) else { return .empty }
    guard state.isCompatible else { return .incompatible(state.path) }
    if let warning = SaveStateBootIdentity.warning(forStateAt: state.path, current: .running) {
      guard await SaveStateMismatchPrompt.confirm(warning) else { return .cancelled }
    }
    let outcome = await requestLoad(state.path, session: session)
    if case .loadRequested = outcome {
      LoadEnvironment.live.didLoad(state.path, .init(gameID: session.gameID, identifier: session.identifier))
    }
    return outcome
  }

  static func setKept(_ kept: Bool, for state: SaveStateInfo, expectedSession: QuickSaveSurfaceSession? = nil) async -> Outcome {
    let session = Session(expected: expectedSession)
    guard session.isCurrent, state.gameID == session.gameID, state.isQuickSave else { return .keepFailed }
    let updated = await SaveStateService.setHistoryKeptAsync(kept, state: state,
                                                             expectedSessionIdentifier: session.identifier)
    guard session.isCurrent else { return .cancelled }
    return updated ? .keepUpdated : .keepFailed
  }

  private static func requestLoad(_ url: URL, session: Session) async -> Outcome {
    guard session.isCurrent else { return .cancelled }
    guard FileManager.default.fileExists(atPath: url.path) else { return .empty }
    guard TVEmulationBridge.stateFileIsCompatible(atPath: url.path) else { return .incompatible(url) }
    let loaded = await completedLoad(url, session: .init(gameID: session.gameID, identifier: session.identifier))
    guard session.isCurrent else { return .cancelled }
    return loadOutcome(url, loaded: loaded, allowed: TVEmulationBridge.isStateOperationAllowed())
  }

  private static func completedLoad(_ url: URL, session: QuickSaveSurfaceSession) async -> Bool {
    await withCheckedContinuation { continuation in
      TVEmulationBridge.loadState(fromPath: url.path, expectedGameID: session.gameID,
                                  expectedSessionIdentifier: session.identifier, completion: { continuation.resume(returning: $0) })
    }
  }
}
