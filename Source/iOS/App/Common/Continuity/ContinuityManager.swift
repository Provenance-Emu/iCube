// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CloudKit
import Combine
import struct ContinuityKit.ContinuityV2AuthPeer
import enum ContinuityKit.ContinuityV2Bonjour
import class ContinuityKit.ContinuityV2PeerConnection
import struct ContinuityKit.ContinuityV2Session
import Foundation
import PVContinuity
import UIKit


/// The app-side owner of everything continuity: this device's pairing identity,
/// the trust stores and library grants, the Continuity v2 listener (handoff,
/// saves, library browse and copy) and the browser other devices are found with.
///
/// ## Transport security — surfaced, not buried
///
/// Continuity moves save states, memory cards, Wii saves and disc images over
/// **plain HTTP on the local network**. There is no TLS. Pairing proves *who*
/// a peer is; it does not encrypt anything, so everything transferred is
/// readable by any other device on the same Wi-Fi.
///
/// `transportSecurityNotice` is the user-facing sentence for that, and both the
/// pairing prompt and the settings surface are required to show it. It is a
/// deliberate tradeoff, carried over from iFly; it is not acceptable for a user
/// to find out by accident.
@MainActor
final class ContinuityManager: ObservableObject {
  static let shared = ContinuityManager()

  /// The sentence every continuity surface must show. One definition, so it
  /// cannot be softened in one place and not another.
  nonisolated static let transportSecurityNotice = L(
    "Transfers are not encrypted. Save data and games are sent over your local network in the clear, "
      + "so use this only on a network you trust."
  )

  // MARK: - Published state

  /// A pairing request waiting for this user's answer, with the code to read
  /// out. nil when nothing is pending.
  @Published private(set) var pendingPairing: PendingPairingPrompt?
  /// The live outbound session, when this device is offering a game.
  @Published private(set) var activeSession: ContinuityV2Session?
  /// Paired devices, refreshed whenever trust changes.
  @Published private(set) var trustedPeers: [TrustedPeer] = []
  @Published private(set) var handoffTrustedPeers: [TrustedPeer] = []
  var pairedDevices: [TrustedPeer] {
    var keys = Set<Data>()
    return (trustedPeers + handoffTrustedPeers).filter { keys.insert($0.publicKey).inserted }
  }

  private(set) var hasLoadedTrustedPeers = false
  lazy var libraryMirror = NearbyLibraryMirrorService(manager: self)
  /// The last thing that went wrong on the serving side, for the handoff
  /// sheet to show. Nil clears it.
  @Published private(set) var lastError: String?
  /// Whether this device offers its library to paired peers. Off until the
  /// user opts in — a host that has not opted in serves nothing, not even an
  /// auth challenge.
  @Published private(set) var sharesLibrary: Bool = UserDefaults.standard
    .bool(forKey: ContinuityDefaultsKeys.sharesLibrary)
  @Published private(set) var allowsLANBrowse = UserDefaults.standard.bool(forKey: ContinuityDefaultsKeys.lanBrowse)
  /// A peer waiting to be told whether it may copy a game, with the answer
  /// the owner gives. nil when nothing is pending.
  @Published private(set) var pendingLibraryPull: PendingLibraryPullPrompt?
  /// Every remembered per-peer library decision, for the review-and-revoke
  /// list. Refreshed whenever grants change.
  @Published private(set) var libraryGrants: [String: ICubeLibraryGrant] = [:]

  struct PendingPairingPrompt: Identifiable {
    let id: UUID
    let peerName: String
    let code: String
    var informational = false
    let respond: (Bool) -> Void
  }

  /// A peer asking to copy one game off this device.
  ///
  /// This — not the browse — is `.askPerGame`'s control point. Re-asking on
  /// every browse would train the owner to dismiss the prompt reflexively,
  /// which is exactly what would make this one worthless.
  struct PendingLibraryPullPrompt: Identifiable {
    let id: UUID
    let peerName: String
    let gameName: String
    let saveStates: Bool
    let respond: (ContinuityLibraryPullDecision) -> Void
  }

  // MARK: - Owned components

  private(set) var identity: ContinuityPeerIdentity
  let handoffTrustStore: FileTrustStore
  let trustStore: FileTrustStore

  let liveHandoff = ICubeLiveHandoff()
  private var savedStateRetry: Task<Void, Never>?
  private var savedStateGeneration: UUID?
  private var savedStateHost: ICubeHandoffHost? {
    didSet { if savedStateHost == nil { savedStateGeneration = nil } }
  }

  private func ownsSecureHost(_ generation: UUID) -> Bool {
    generation == handoffGeneration || generation == savedStateGeneration
  }

  private var securePeers: [ContinuityV2Bonjour.Peer] = []
  private var handoffHost: ICubeHandoffHost?
  private var handoffGeneration = UUID()
  private var handoffPINPeerID: String?
  private var accountObserver: NSObjectProtocol?
  private var saveServer: NearbySaveServer?
  /// Devices sharing a library with GameCube or Wii games, one per device and app.
  @Published private(set) var browsePeers: [ICubeNearbyDevice] = []
  @Published private(set) var handoffPeers: [ContinuityV2Bonjour.Peer] = []
  private var handoffBrowseTask: Task<Void, Never>?
  private var manualBrowsing = false
  private var mirrorBrowsing = false
  /// The library screen lists nearby libraries while it is on screen.
  private var libraryBrowsing = false

  private init() {
    let storeDirectory = ContinuityPaths.userRoot.appendingPathComponent("Continuity", isDirectory: true)
    self.handoffTrustStore = FileTrustStore(fileURL: storeDirectory.appendingPathComponent("handoff-peers.json"))
    self.trustStore = FileTrustStore(fileURL: storeDirectory.appendingPathComponent("trusted-peers.json"))
    self.identity = ContinuityIdentityStore.loadOrCreate(displayName: Self.deviceName())
    EmulationState.shared.addTransitionHandler { [weak self] active in
      guard let self, !active, self.activeSession != nil else { return }
      let ended = self.handoffGeneration
      Task { @MainActor in
        guard self.handoffGeneration == ended else { return }
        await self.endHandoff()
      }
    }
    accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        let generation = self.handoffGeneration
        let host = self.savedStateHost
        self.savedStateHost = nil
        await self.saveServer?.forgetAllPeers()
        await host?.stop()
        guard self.handoffGeneration == generation else { return }
        await self.endHandoff()
      }
    }
  }

  // MARK: - Setup

  /// Starts library sharing at launch when the owner opted in, so this device is findable before it hands a
  /// game off.
  func start() {
    let saveServer = NearbySaveServer(manager: self)
    self.saveServer = saveServer
    Task {
      await self.refreshTrustedPeers()
      await self.migrateLegacyLibraryGrants()
      self.refreshLibraryGrants()
      await self.refreshLibraryAdvertising()
    }
  }

  /// Carries each device's decision from the pre-2.0 grant file over to its v2 peer id, once. A decision already
  /// made under 2.0 wins; the old file is left in place.
  private func migrateLegacyLibraryGrants() async {
    let migratedKey = "icube.library.v2.legacyGrantsMigrated"
    guard !UserDefaults.standard.bool(forKey: migratedKey) else { return }
    let file = ContinuityPaths.userRoot.appendingPathComponent("Continuity", isDirectory: true)
      .appendingPathComponent("library-grants.json")
    if FileManager.default.fileExists(atPath: file.path) {
      for (id, legacy) in await FileLibraryGrantStore(fileURL: file).allGrants() {
        let pid = v2PeerID(forStoredID: id)
        guard ICubeLibraryGrants.explicitGrant(forPeerID: pid) == nil,
              let grant = ICubeLibraryGrant(rawValue: legacy.rawValue) else { continue }
        ICubeLibraryGrants.set(grant, forPeerID: pid)
      }
    }
    UserDefaults.standard.set(true, forKey: migratedKey)
  }

  // MARK: - Serving a handoff

  func beginHandoff(game: TVGameItem) async {
    guard activeSession == nil else { return }
    guard !ModdedBoot.isModdedPath(game.filePath), TVEmulationBridge.currentGameID() == game.gameID,
          let session = ICubeLiveHandoff.session(for: game) else {
      lastError = L("This game cannot be offered to nearby devices.")
      return
    }
    let boot = TVEmulationBridge.currentSessionIdentifier()
    guard let medium = TVEmulationBridge.handoffMedium(gameID: game.gameID, filePath: game.filePath, platform: game.platform,
                                                       discNumber: game.discNumber, revision: game.revision) else {
      lastError = L("This game cannot be offered to nearby devices.")
      return
    }
    let generation = UUID()
    handoffGeneration = generation
    let previous = savedStateHost
    savedStateHost = nil
    activeSession = session
    await previous?.stop()
    guard generation == handoffGeneration else { return }
    lastError = nil
    do {
      let disc = URL(fileURLWithPath: game.filePath)
      let digest = try await Task.detached(priority: .utility) {
        try ContinuityFileDigestCache.shared.digest(at: disc)
      }.value
      guard generation == handoffGeneration else { return }
      guard medium == TVEmulationBridge.handoffMedium(gameID: game.gameID, filePath: game.filePath, platform: game.platform,
                                                      discNumber: game.discNumber, revision: game.revision),
        boot == TVEmulationBridge.currentSessionIdentifier() else {
        lastError = L("This game cannot be offered to nearby devices.")
        await endHandoff()
        return
      }
      await liveHandoff.begin(session, boot: boot, medium: medium.uint64Value, disc: disc, digest: digest,
                              wadRevision: game.platform == 3 ? game.revision : nil)
      guard generation == handoffGeneration else { return }
      let host = try makeSecureHost(generation: generation)
      handoffHost = host
      try await host.start(session: session, device: Self.deviceTypeCode())
      if handoffGeneration != generation { await host.stop() }
    } catch {
      guard handoffGeneration == generation else { return }
      lastError = error.localizedDescription
      await endHandoff()
    }
  }

  private func makeSecureHost(generation: UUID) throws -> ICubeHandoffHost {
    return try ICubeHandoffHost(
      identity: .init(id: identity.id, name: identity.name, privateKeyData: identity.privateKeyData), sessions: liveHandoff,
      policy: { ICubeHandoffGrants.policy($0) },
      approve: { [weak self] peer in await self?.awaitPairingApproval(peerName: peer.name, code: "") ?? false },
      showPIN: { [weak self] peer, pin in await self?.showHandoffPIN(peer: peer, pin: pin, generation: generation) },
      save: { [weak self] peer in
        guard let self else { throw CancellationError() }
        try await self.rememberHandoffPeer(peer, generation: generation)
      },
      allowsLANBrowse: { ICubeLibraryGrants.sharesLibrary && UserDefaults.standard.bool(forKey: ContinuityDefaultsKeys.lanBrowse) },
      approveCopy: { [weak self] peer, title, timeout in
        // The listener keeps the request open while the owner decides; an unanswered prompt is a no.
        await withTaskGroup(of: Bool?.self) { group in
          group.addTask { await self?.approveLibraryCopy(peerID: peer.pid, peerName: peer.name, gameName: title) }
          group.addTask {
            try? await Task.sleep(for: .seconds(timeout))
            return nil
          }
          let first = await group.next() ?? nil
          group.cancelAll()
          return first ?? false
        }
      },
      savedStates: { [weak saveServer] request in
        guard let saveServer else { return .error(404, "not sharing") }
        return await saveServer.handle(request)
      },
      stopped: { [weak self] in Task { @MainActor in
        guard let self else { return }
        if self.savedStateGeneration == generation {
          self.savedStateHost = nil
          self.scheduleSavedStateRetry()
        } else if self.handoffGeneration == generation {
          await self.endHandoff()
        }
      } }
    )
  }

  func savedStateClient() throws -> NearbySaveClient {
    try NearbySaveClient(identity: .init(id: identity.id, name: identity.name, privateKeyData: identity.privateKeyData))
  }

  /// Called after PIN pairing, using the legacy UUID returned over that peer's pinned TLS connection.
  func rememberHandoffHost(_ peer: ContinuityV2AuthPeer, libraryID: String) async throws {
    guard UUID(uuidString: libraryID) != nil, libraryID != identity.id,
          peer.pid == ContinuityV2AuthPeer.peerID(for: peer.publicKey),
          peer.publicKey != identity.publicKeyData else { throw SaveTransferError.invalid }
    let libraryPeer = await trustStore.peer(withId: libraryID)
    let handoffPeer = await handoffTrustStore.peer(withId: libraryID)
    if [libraryPeer, handoffPeer].compactMap({ $0 }).contains(where: { $0.publicKey != peer.publicKey }) {
      throw SaveTransferError.invalid
    }
    await handoffTrustStore.add(.init(id: libraryID, name: peer.name, publicKey: peer.publicKey))
    await refreshTrustedPeers()
  }

  func savedStateConnection(for peerID: String) async throws -> (ContinuityV2PeerConnection, ContinuityV2AuthPeer) {
    let libraryPeer = await trustStore.peer(withId: peerID)
    let handoffPeer = await handoffTrustStore.peer(withId: peerID)
    guard let paired = libraryPeer ?? handoffPeer,
          let peer = securePeers.first(where: { $0.advertisement.app == .icube && $0.advertisement.publicKey == paired.publicKey }) else {
      throw SaveTransferError.unsupported
    }
    let remote = ContinuityV2AuthPeer(pid: peer.advertisement.peerID, app: "icube", name: peer.name, publicKey: paired.publicKey)
    for origin in peer.advertisement.origins {
      if let connection = try? ContinuityV2PeerConnection(origin: origin, peer: remote) { return (connection, remote) }
    }
    throw SaveTransferError.unsupported
  }

  private func showHandoffPIN(peer: ContinuityV2AuthPeer, pin: String, generation: UUID) async {
    let deadline = ContinuousClock.now + .seconds(60)
    while pendingPairing != nil {
      guard ownsSecureHost(generation), ContinuousClock.now < deadline else { return }
      do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
    }
    guard !Task.isCancelled, ownsSecureHost(generation) else { return }
    handoffPINPeerID = peer.pid
    let id = UUID()
    pendingPairing = .init(id: id, peerName: peer.name, code: pin, informational: true, respond: { [weak self] _ in
      guard self?.pendingPairing?.id == id else { return }
      self?.handoffPINPeerID = nil
      self?.pendingPairing = nil
    })
  }

  private func rememberHandoffPeer(_ peer: ContinuityV2AuthPeer, generation: UUID) async throws {
    guard !Task.isCancelled, ownsSecureHost(generation),
          peer.pid == ContinuityV2AuthPeer.peerID(for: peer.publicKey) else { throw CancellationError() }
    if let existing = await handoffTrustStore.peer(withId: peer.pid), existing.publicKey != peer.publicKey {
      throw URLError(.userAuthenticationRequired)
    }
    guard !Task.isCancelled, ownsSecureHost(generation) else { throw CancellationError() }
    ICubeHandoffGrants.remember(peer)
    if handoffPINPeerID == peer.pid, pendingPairing?.informational == true { pendingPairing?.respond(true) }
    await handoffTrustStore.add(.init(id: peer.pid, name: peer.name, publicKey: peer.publicKey))
    await refreshTrustedPeers()
  }

  func endHandoff() async {
    guard activeSession != nil || handoffHost != nil else {
      await refreshLibraryAdvertising()
      return
    }
    handoffGeneration = UUID()
    let host = handoffHost
    handoffHost = nil
    if activeSession != nil { pendingPairing?.respond(false) }
    activeSession = nil
    await liveHandoff.end()
    await host?.stop()
    await refreshLibraryAdvertising()
  }

  func stopServing() async {
    savedStateRetry?.cancel()
    savedStateRetry = nil
    handoffGeneration = UUID()
    let active = handoffHost
    let saved = savedStateHost
    activeSession = nil
    handoffHost = nil
    savedStateHost = nil
    pendingPairing?.respond(false)
    await active?.stop()
    await saved?.stop()
    await liveHandoff.end()
    await saveServer?.forgetAllPeers()
  }

  // MARK: - Nearby library sharing

  /// Turns library sharing on or off.
  ///
  /// Persisted immediately and read live by the library server, so switching
  /// it off stops serving on a peer's very next request — there is no cached
  /// copy to go stale.
  func setSharesLibrary(_ shares: Bool) async {
    guard shares != sharesLibrary else { return }
    sharesLibrary = shares
    UserDefaults.standard.set(shares, forKey: ContinuityDefaultsKeys.sharesLibrary)
    updateSecureAdvertisement()
    if !shares {
      // Nothing is being served any more, so no token should still be
      // able to ask. Library routes read the switch live; dropping the
      // save grants and the issued v2 tokens stops what is already running.
      await saveServer?.forgetAllPeers()
      for peer in libraryPeers {
        await handoffHost?.access.authorization.revoke(peerID: peer.id)
        await savedStateHost?.access.authorization.revoke(peerID: peer.id)
      }
    }
    await refreshLibraryAdvertising()
  }

  func setAllowsLANBrowse(_ allowed: Bool) {
    allowsLANBrowse = allowed
    UserDefaults.standard.set(allowed, forKey: ContinuityDefaultsKeys.lanBrowse)
    updateSecureAdvertisement()
  }

  private func updateSecureAdvertisement() {
    do { try (handoffHost ?? savedStateHost)?.updateAdvertisement(session: activeSession, device: Self.deviceTypeCode()) }
    catch { lastError = error.localizedDescription }
  }

  func refreshLibraryGrants() {
    libraryGrants = ICubeLibraryGrants.all()
  }

  /// Records (or changes) what one peer may do with this device's library.
  ///
  /// The listener reads grants live, so `.denied` stops the device's next
  /// request; it also drops the device's save grants.
  func setLibraryGrant(_ grant: ICubeLibraryGrant, forPeerId peerId: String) async {
    ICubeLibraryGrants.set(grant, forPeerID: peerId)
    if grant == .denied {
      await saveServer?.forgetPeer(peerId)
      // Issued tokens carry browse and copy; the device re-authorizes with only what it is still granted.
      await handoffHost?.access.authorization.revoke(peerID: peerId)
      await savedStateHost?.access.authorization.revoke(peerID: peerId)
    }
    refreshLibraryGrants()
  }

  /// Forgets a remembered decision, putting the peer back to the default
  /// (`.askPerGame`). This is the undo for a mis-tapped "Don't Share" — a
  /// persisted no with no way to reverse it would kill the feature for that
  /// peer with no recovery short of reinstalling.
  func clearLibraryGrant(forPeerId peerId: String) async {
    ICubeLibraryGrants.remove(forPeerID: peerId)
    await saveServer?.forgetPeer(peerId)
    refreshLibraryGrants()
  }

  /// Display name for a peer id, for the grant review list. Falls back to the
  /// raw id for a grant whose peer has since been forgotten — which is
  /// exactly the row a user needs to see in order to clear it.
  func displayName(forPeerId peerId: String) -> String {
    libraryPeers.first { $0.id == peerId }?.name ?? peerId
  }

  /// Paired devices as library grants see them: one row per signing key, keyed by its Continuity v2 peer id.
  var libraryPeers: [TrustedPeer] {
    var seen = Set<String>()
    return pairedDevices.compactMap { peer in
      let pid = ContinuityV2AuthPeer.peerID(for: peer.publicKey)
      guard seen.insert(pid).inserted else { return nil }
      return TrustedPeer(id: pid, name: peer.name, publicKey: peer.publicKey, addedAt: peer.addedAt)
    }
  }

  /// The owner's answer to one copy from a device set to Ask Per Game. "Always" answers are remembered.
  func approveLibraryCopy(peerID: String, peerName: String, gameName: String) async -> Bool {
    switch await awaitLibraryPullApproval(peerName: peerName, gameName: gameName) {
    case .allowOnce:
      return true
    case .allowAlways:
      await setLibraryGrant(.everything, forPeerId: peerID)
      return true
    case .denyAlways:
      await setLibraryGrant(.denied, forPeerId: peerID)
      return false
    case .denyOnce:
      return false
    }
  }

  // MARK: - Library advertising

  /// Starts or stops the Continuity v2 listener that advertises this library.
  ///
  /// While a game is offered, the handoff listener carries the library too; this
  /// one runs only between handoffs.
  private func refreshLibraryAdvertising() async {
    if sharesLibrary {
      guard savedStateHost == nil, activeSession == nil else { return }
      let generation = UUID()
      savedStateGeneration = generation
      do {
        let host = try makeSecureHost(generation: generation)
        savedStateHost = host
        try await host.start(session: nil, device: Self.deviceTypeCode())
        if savedStateHost !== host { await host.stop() }
      } catch {
        if savedStateGeneration == generation {
          savedStateHost = nil
          lastError = error.localizedDescription
          scheduleSavedStateRetry()
        }
      }
    } else {
      savedStateRetry?.cancel()
      savedStateRetry = nil
      let host = savedStateHost
      savedStateHost = nil
      await host?.stop()
    }
  }

  private func scheduleSavedStateRetry() {
    guard savedStateRetry == nil, sharesLibrary, activeSession == nil else { return }
    savedStateRetry = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.savedStateRetry = nil
      guard self.sharesLibrary, self.activeSession == nil, self.savedStateHost == nil else { return }
      await self.refreshLibraryAdvertising()
    }
  }

  // MARK: - Browsing

  func startBrowsing() {
    manualBrowsing = true
    reconcileBrowsing()
  }

  func setMirrorBrowsingRequired(_ required: Bool) {
    guard mirrorBrowsing != required else { return }
    mirrorBrowsing = required
    reconcileBrowsing()
  }

  /// Held by `NearbyLibrariesModel` while the library is visible. Separate
  /// from `startBrowsing`/`stopBrowsing`: leaving Settings' Nearby screen
  /// must not stop discovery the library still shows.
  func setLibraryBrowsingRequired(_ required: Bool) {
    guard libraryBrowsing != required else { return }
    libraryBrowsing = required
    reconcileBrowsing()
  }

  private func reconcileBrowsing() {
    let wantsPeers = manualBrowsing || libraryBrowsing || mirrorBrowsing
    if wantsPeers, handoffBrowseTask == nil {
      let local = ContinuityV2AuthPeer.peerID(for: identity.publicKeyData)
      handoffBrowseTask = Task {
        defer { if !Task.isCancelled { handoffBrowseTask = nil } }
        while !Task.isCancelled {
          do {
            for try await peers in ContinuityV2Bonjour.peers(excluding: local) {
              guard !Task.isCancelled else { return }
              securePeers = peers.filter { $0.advertisement.capabilities.contains(.saves) }
              var seenLibraries = Set<String>()
              browsePeers = peers.filter { peer in
                let record = peer.advertisement
                return record.capabilities.contains(.library) && record.publicKey != nil &&
                  !Set(record.systems).isDisjoint(with: ["gamecube", "wii"]) &&
                  seenLibraries.insert(record.app.rawValue + ":" + record.peerID).inserted
              }.map(ICubeNearbyDevice.init(peer:))
              libraryMirror.environmentChanged()
              var seen = Set<String>()
              handoffPeers = peers.filter { peer in
                guard let game = peer.advertisement.runningGame, ["gamecube", "wii"].contains(game.system),
                      peer.advertisement.publicKey != nil else { return false }
                return seen.insert(peer.advertisement.app.rawValue + ":" + peer.advertisement.peerID).inserted
              }
            }
          } catch {}
          guard !Task.isCancelled else { return }
          handoffPeers = []
          browsePeers = []
          securePeers = []
          do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
      }
    } else if !wantsPeers {
      securePeers = []
      handoffBrowseTask?.cancel()
      handoffBrowseTask = nil
      handoffPeers = []
      browsePeers = []
    }
  }

  func stopBrowsing() {
    manualBrowsing = false
    reconcileBrowsing()
  }

  // MARK: - Trust

  func refreshTrustedPeers() async {
    trustedPeers = await trustStore.allPeers()
    handoffTrustedPeers = await handoffTrustStore.allPeers()
    hasLoadedTrustedPeers = true
    libraryMirror.environmentChanged()
  }

  /// Revokes a peer. Takes effect on that peer's very next request — the
  /// pairing server reads the store live rather than caching it.
  func revokeTrust(peerId: String) async {
    let peers = await trustStore.allPeers() + handoffTrustStore.allPeers()
    let key = peers.first { $0.id == peerId }?.publicKey
    var ids: Set<String> = [peerId]
    if let key {
      ids.insert(ContinuityV2AuthPeer.peerID(for: key))
      ids.formUnion(peers.filter { $0.publicKey == key }.map(\.id))
    }
    for id in ids {
      ICubeHandoffGrants.forget(id)
      await handoffHost?.access.authorization.revoke(peerID: id)
      await savedStateHost?.access.authorization.revoke(peerID: id)
      libraryMirror.setEnabled(false, for: id)
      await handoffTrustStore.removePeer(withId: id)
      await trustStore.removePeer(withId: id)
      ICubeLibraryGrants.remove(forPeerID: id)
      await saveServer?.forgetPeer(id)
    }
    await refreshTrustedPeers()
    refreshLibraryGrants()
  }

  func revokeAllTrust() async {
    await handoffHost?.access.reset()
    await savedStateHost?.access.reset()
    for peer in await trustStore.allPeers() + handoffTrustStore.allPeers() {
      ICubeHandoffGrants.forget(ContinuityV2AuthPeer.peerID(for: peer.publicKey))
    }
    await handoffTrustStore.removeAll()
    libraryMirror.disableAll()
    await trustStore.removeAll()
    ICubeLibraryGrants.removeAll()
    await saveServer?.forgetAllPeers()
    await refreshTrustedPeers()
    refreshLibraryGrants()
  }

  // MARK: - Pairing prompt plumbing

  /// Presents the pairing prompt and suspends until the user answers.
  ///
  /// The server races this against the pairing lifetime, so a prompt that is
  /// never answered resolves as a decline rather than wedging the seam.
  fileprivate func awaitPairingApproval(peerName: String, code: String) async -> Bool {
    // Do not replace a code the owner is already reading.
    guard !Task.isCancelled, pendingPairing == nil else { return false }
    let approval = ContinuityApprovalRequest(cancellationValue: false) { [weak self] id in
      guard self?.pendingPairing?.id == id else { return }
      self?.pendingPairing = nil
    }
    pendingPairing = PendingPairingPrompt(
      id: approval.id, peerName: peerName, code: code,
      respond: { approval.resolve($0) }
    )
    return await approval.wait()
  }

  /// Presents the per-pull approval prompt and suspends until the user
  /// answers. The library server races this against its own timeout, so an
  /// unanswered prompt resolves as a decline rather than wedging the seam.
  func awaitLibraryPullApproval(
    peerName: String, gameName: String, saveStates: Bool = false
  ) async -> ContinuityLibraryPullDecision {
    guard !Task.isCancelled, pendingLibraryPull == nil else { return .denyOnce }
    let approval = ContinuityApprovalRequest<ContinuityLibraryPullDecision>(
      cancellationValue: .denyOnce
    ) { [weak self] id in
      guard self?.pendingLibraryPull?.id == id else { return }
      self?.pendingLibraryPull = nil
    }
    pendingLibraryPull = PendingLibraryPullPrompt(
      id: approval.id, peerName: peerName, gameName: gameName, saveStates: saveStates,
      respond: { approval.resolve($0) }
    )
    let decision = await approval.wait()
    if decision == .allowAlways || decision == .denyAlways {
      refreshLibraryGrants()
    }
    return decision
  }

  // MARK: - Device description

  private static func deviceName() -> String {
    ICubeDeviceName.current()
  }

  /// Device-type code for the browse list's glyph.
  static func deviceTypeCode() -> String {
    #if os(tvOS)
    return "tv"
    #else
    return UIDevice.current.userInterfaceIdiom == .pad ? "pd" : "ip"
    #endif
  }

}

// MARK: - Notifications

extension Notification.Name {
  /// Posted when a continuity session opens. Observed by
  /// `WebServerLifecycleService`, which must keep the server reachable for as
  /// long as one is live even though a game is running.
  static let continuitySessionDidBegin = Notification.Name(ContinuityNotificationNames.sessionDidBegin)
  /// Posted when the last continuity session closes.
  static let continuitySessionDidEnd = Notification.Name(ContinuityNotificationNames.sessionDidEnd)
}

/// The single definition of each notification string, so posters and observers
/// cannot drift (see the "no magic strings" convention in CLAUDE.md).
enum ContinuityNotificationNames {
  static let sessionDidBegin = "DOLContinuitySessionDidBeginNotification"
  static let sessionDidEnd = "DOLContinuitySessionDidEndNotification"
}

/// `UserDefaults` keys continuity owns. One definition each, for the same
/// reason the notification names have one (see CLAUDE.md's no-magic-strings
/// convention): a key mistyped at one of two call sites is a setting that
/// silently never takes effect.
enum ContinuityDefaultsKeys {
  /// Bool. Absent is false — sharing is opt-in, so an upgrading user who has
  /// never seen the switch shares nothing.
  static let lanBrowse = "continuity_allow_lan_browse"
  static let sharesLibrary = "continuity_shares_library"
}
