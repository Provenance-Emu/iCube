// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import PVContinuity
import PVRemoteLibrary

/// Drives browsing another library: a nearby device over Continuity v2 (pair, list its games, copy one), or an
/// Emulation Server or RomM server.
@MainActor
final class ContinuityLibraryBrowseController: ObservableObject {
  enum Phase: Equatable {
    case idle
    case loading
    case awaitingPairing
    case browsing([ContinuityLibraryEntry])
    /// Copying one title. `entry` is what the progress line names.
    case copying(entry: ContinuityLibraryEntry, progress: PullProgress?)
    case copied(ContinuityLibraryEntry)
    case failed(String)
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var serverNeedsAuthorization = false
  /// The server's catalog is still being read: the first page is on screen and the rest follows on its own,
  /// so scrolling never waits for a page (as iFly does).
  @Published private(set) var isPreloadingServerGames = false
  /// The server's last page has been read, so counts taken from `serverEntries` are the whole catalog's.
  @Published private(set) var isServerCatalogComplete = false
  /// The server's own count of the catalog, when it gives one; the rows read so far may be fewer.
  @Published private(set) var serverGameTotal: Int?
  /// Every server game read so far, by name. It keeps growing while a copy runs, when `phase` is not browsing.
  @Published private(set) var serverEntries: [ContinuityLibraryEntry] = []
  /// Why the rest of the catalog could not be read while a copy held the status line; the games read so far
  /// stay listed, and loading again reads the rest.
  @Published private(set) var serverCatalogFailure: String?
  /// Verified primary file registered by the last successful copy, including
  /// a matching file already on disk. Cleared before the next operation.
  private(set) var copiedFileURLs: [URL] = []
  var copiedFileURL: URL? { copiedFileURLs.first }
  /// Cover art, keyed by catalog key. Fetched lazily per visible row.
  @Published private(set) var artwork: [String: Data] = [:]

  private let covers: RemoteCoverCache
  private var serverLibrary: (any RemoteGameCatalog)?
  private var serverEntryKeys = Set<String>()
  /// Reads the server's remaining pages after the first; separate from `operation`, so a copy does not stop it.
  private var preload: Task<Void, Never>?
  /// A catalog that never stops sending pages is broken; reading stops here.
  private static let maximumPreloadPages = 1000
  /// The nearby device being browsed, once it answered.
  private var nearby: ICubeNearbyLibrary?
  private var pinRequest: ContinuityApprovalRequest<String?>?
  private var operation: Task<Void, Never>?
  private var operationID = UUID()

  init(covers: RemoteCoverCache = RemoteCovers.shared) {
    self.covers = covers
  }

  /// False while a nearby device lists its titles to the network but has not let this one copy.
  var canCopy: Bool { serverLibrary != nil || nearby?.canCopy == true }

  // MARK: - Browsing

  /// Lists a nearby device's games. `allowsPairing` false never starts pairing and asks an unpaired device for
  /// nothing but its public titles, because asking can put a prompt on the other device's screen.
  func load(device: ICubeNearbyDevice, allowsPairing: Bool = true) async {
    serverLibrary = nil
    resetServerCatalog()
    await runOperation { await self.loadDevice(device, allowsPairing: allowsPairing) }
  }

  func load(peer: NearbyLibrariesModel.Peer, allowsPairing: Bool = true, search: String = "") async {
    if let device = peer.device {
      await load(device: device, allowsPairing: allowsPairing)
      return
    }
    guard let library = peer.remoteCatalog() else {
      phase = .failed(L("The server denied access. Check your access token and library permissions."))
      return
    }
    await load(catalog: library, search: search)
  }

  func load(catalog library: any RemoteGameCatalog, search: String = "") async {
    await runOperation {
      self.nearby = nil
      self.serverLibrary = library
      self.resetServerCatalog()
      self.phase = .loading
      do {
        let page = try await library.openCatalog(search: search)
        try Task.checkCancellation()
        self.serverNeedsAuthorization = false
        self.isServerCatalogComplete = !page.hasMore
        self.showServerPage(page)
        if page.hasMore { self.preloadServerCatalog(library) }
      } catch {
        self.showServerFailure(error, from: library)
      }
    }
  }

  /// Reads the rest of the catalog in the background, adding each page as it arrives.
  private func preloadServerCatalog(_ library: any RemoteGameCatalog) {
    preload?.cancel()
    isPreloadingServerGames = true
    preload = Task { [weak self] in
      await self?.readRemainingPages(of: library)
    }
  }

  private func readRemainingPages(of library: any RemoteGameCatalog) async {
    defer {
      if serverLibrary === library { isPreloadingServerGames = false }
    }
    for _ in 0 ..< Self.maximumPreloadPages {
      do {
        let page = try await library.continueCatalog()
        guard !Task.isCancelled, serverLibrary === library else { return }
        isServerCatalogComplete = !page.hasMore
        showServerPage(page)
        guard page.hasMore else { return }
      } catch {
        guard !Task.isCancelled, serverLibrary === library else { return }
        if isShowingCatalog {
          // The games read so far stay on screen under the failure and its Try Again.
          showServerFailure(error, from: library)
        } else {
          // A copy keeps its status line, so the failure shows beside the list instead.
          serverCatalogFailure = library.isAccessDenied(error)
            ? L("The server denied access. Check your access token and library permissions.")
            : error.localizedDescription
        }
        return
      }
    }
    // The page limit was reached: the catalog is not presented as whole.
    guard !Task.isCancelled, serverLibrary === library else { return }
    serverCatalogFailure = L("Only part of this library could be read.")
  }

  /// The catalog itself is on screen, not a copy or a pairing.
  private var isShowingCatalog: Bool {
    switch phase {
    case .idle, .loading, .browsing: return true
    default: return false
    }
  }

  private func showServerFailure(_ error: any Error, from library: any RemoteGameCatalog) {
    guard !Task.isCancelled else { return }
    if library.isAccessDenied(error) {
      serverNeedsAuthorization = true
      phase = .failed(L("The server denied access. Check your access token and library permissions."))
    } else {
      phase = .failed(error.localizedDescription)
    }
  }

  private func resetServerCatalog() {
    preload?.cancel()
    preload = nil
    serverEntries = []
    serverEntryKeys.removeAll()
    isPreloadingServerGames = false
    serverGameTotal = nil
    serverCatalogFailure = nil
    isServerCatalogComplete = false
  }

  private func showServerPage(_ page: RemoteCatalogPage) {
    if let total = page.total { serverGameTotal = total }
    // Each page is sorted and merged in, so a large catalog is not re-sorted whole for every page.
    let added = page.entries.filter { serverEntryKeys.insert($0.key).inserted }.sorted(by: Self.byName)
    let entries = Self.merged(serverEntries, added)
    serverEntries = entries
    // A copy in progress keeps its status; the grid reads `serverEntries`.
    if isShowingCatalog { phase = .browsing(entries) }
  }

  private static func byName(_ lhs: ContinuityLibraryEntry, _ rhs: ContinuityLibraryEntry) -> Bool {
    lhs.game.displayName.localizedStandardCompare(rhs.game.displayName) == .orderedAscending
  }

  /// Two lists already in name order, as one.
  private static func merged(_ lhs: [ContinuityLibraryEntry], _ rhs: [ContinuityLibraryEntry]) -> [ContinuityLibraryEntry] {
    guard !lhs.isEmpty, !rhs.isEmpty else { return lhs.isEmpty ? rhs : lhs }
    var result: [ContinuityLibraryEntry] = []
    result.reserveCapacity(lhs.count + rhs.count)
    var left = 0
    var right = 0
    while left < lhs.count, right < rhs.count {
      if byName(rhs[right], lhs[left]) {
        result.append(rhs[right])
        right += 1
      } else {
        result.append(lhs[left])
        left += 1
      }
    }
    result += lhs[left...]
    result += rhs[right...]
    return result
  }

  private func loadDevice(_ device: ICubeNearbyDevice, allowsPairing: Bool) async {
    copiedFileURLs = []
    nearby = nil
    phase = .loading
    let manager = ContinuityManager.shared
    var pin: (@Sendable () async throws -> String)?
    if allowsPairing {
      pin = { [weak self] in
        guard let self else { throw CancellationError() }
        return try await self.requestPairingCode()
      }
    }
    do {
      let identity = try manager.v2Identity()
      let library = try await ICubeNearbyLibrary.connect(
        to: device, identity: identity, authorize: manager.isPaired(device),
        needsLibraryID: device.isICube && manager.isPaired(device) && manager.savedStatePeerID(for: device) == nil, pin: pin,
        didPair: { peer, libraryID in await manager.rememberLibraryHost(peer, libraryID: libraryID) })
      try Task.checkCancellation()
      phase = .loading
      let games = try await library.allGames()
      try Task.checkCancellation()
      nearby = library
      phase = .browsing(games.map(ContinuityLibraryEntry.init(game:)))
    } catch {
      guard !Task.isCancelled else { return }
      phase = .failed(Self.describe(error))
    }
  }

  /// Shows the code entry and waits for the code the other device displays.
  private func requestPairingCode() async throws -> String {
    pinRequest?.resolve(nil)
    let request = ContinuityApprovalRequest<String?>(cancellationValue: nil) { [weak self] _ in self?.pinRequest = nil }
    pinRequest = request
    phase = .awaitingPairing
    guard let code = await request.wait() else { throw CancellationError() }
    phase = .loading
    return code
  }

  /// Hands the code to the pairing in progress. A wrong code fails the pairing, which says so.
  func submitPairingCode(_ code: String) async {
    pinRequest?.resolve(code)
  }

  func cancel() {
    preload?.cancel()
    preload = nil
    isPreloadingServerGames = false
    operation?.cancel()
    operation = nil
    operationID = UUID()
    pinRequest?.resolve(nil)
    copiedFileURLs = []
    phase = .failed(L("Cancelled."))
  }

  private func runOperation(_ body: @escaping @MainActor () async -> Void) async {
    operation?.cancel()
    let id = UUID()
    operationID = id
    let task = Task {
      guard !Task.isCancelled else { return }
      await body()
    }
    operation = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    if operationID == id { operation = nil }
  }

  /// Fetches one cover, once. A missing cover is a placeholder, never an
  /// error the user sees. The shared cover cache keeps it on disk, for a
  /// server and for a nearby device alike.
  func loadArtwork(for entry: ContinuityLibraryEntry) async {
    guard entry.hasArtwork, artwork[entry.key] == nil, let source = librarySource else { return }
    let game = LibraryGame(entry: entry, source: source.info.id)
    if let data = await covers.cover(for: game, from: source) {
      artwork[entry.key] = data
    }
  }

  /// The library being browsed, as the shared library model sees it.
  private var librarySource: (any SharedLibrarySource)? {
    if let serverLibrary { return RemoteCatalogSource(catalog: serverLibrary) }
    return nearby?.source
  }

  // MARK: - Copying

  func copy(_ entry: ContinuityLibraryEntry, temporaryFolder: URL? = nil) async {
    await runOperation {
      if let serverLibrary = self.serverLibrary {
        await self.copyServerEntry(entry, from: serverLibrary, temporaryFolder: temporaryFolder)
      } else {
        await self.copyDeviceEntry(entry, temporaryFolder: temporaryFolder)
      }
    }
  }

  private func copyServerEntry(
    _ entry: ContinuityLibraryEntry, from library: any RemoteGameCatalog, temporaryFolder: URL?
  ) async {
    copiedFileURLs = []
    let id = operationID
    phase = .copying(entry: entry, progress: nil)
    do {
      let report: @MainActor @Sendable (PullProgress) -> Void = { [weak self] progress in
        guard let self, self.operationID == id, case .copying = self.phase else { return }
        self.phase = .copying(entry: entry, progress: progress)
      }
      let urls: [URL]
      if let temporaryFolder {
        urls = try await ContinuityTransferGate.shared.withPermit {
          try await library.copyTemporarily(entry, into: temporaryFolder) { progress in
            Task { @MainActor in report(progress) }
          }
        }
      } else {
        // Join a permanent copy that a relaunch is already finishing.
        urls = try await RemoteGameDownloads.shared.copy(entry, from: library, progress: report)
      }
      try Task.checkCancellation()
      if temporaryFolder == nil {
        TVLibraryBridge.updateLibrary(withRemotePaths: urls.map(\.path), fetchMetadata: true)
      }
      guard !Task.isCancelled else { return }
      copiedFileURLs = urls
      phase = .copied(entry)
    } catch {
      guard !Task.isCancelled else { return }
      phase = .failed(error.localizedDescription)
    }
  }

  private func copyDeviceEntry(_ entry: ContinuityLibraryEntry, temporaryFolder: URL?) async {
    guard let nearby else { return }
    let id = operationID
    copiedFileURLs = []
    phase = .copying(entry: entry, progress: nil)
    let total = max(entry.sizeBytes, 1)
    let file = FileDescriptor(kind: .gameFile, relativePath: entry.game.displayName, sha256: "", size: entry.sizeBytes)
    do {
      let game = LibraryGame(entry: entry, source: nearby.source.info.id)
      let urls = try await ContinuityTransferGate.shared.withPermit {
        try await nearby.copy(game, into: temporaryFolder) { fraction in
          let progress = PullProgress(currentFile: file, completedFiles: 0, totalFiles: 1,
                                      bytesTransferred: Int64(Double(total) * fraction), totalBytes: total)
          Task { @MainActor [weak self] in
            guard let self, self.operationID == id, case .copying = self.phase else { return }
            self.phase = .copying(entry: entry, progress: progress)
          }
        }
      }
      try Task.checkCancellation()
      // A freshly copied disc is not in the library cache yet; without this it would be on disk and invisible.
      if temporaryFolder == nil {
        TVLibraryBridge.updateLibrary(withRemotePaths: urls.map(\.path), fetchMetadata: true)
      }
      copiedFileURLs = urls
      phase = .copied(entry)
    } catch {
      guard !Task.isCancelled else { return }
      phase = .failed(Self.describe(error))
    }
  }

  // MARK: - Messages

  /// Every failure gets a sentence a user can act on. A shrug is not an
  /// option: the whole point of this feature's error handling is that a
  /// transfer that did not happen says so.
  private static func describe(_ error: Error) -> String {
    if error is CancellationError { return L("Cancelled.") }
    if let failure = error as? ICubeNearbyLibraryError { return failure.localizedDescription }
    return error.localizedDescription
  }
}
