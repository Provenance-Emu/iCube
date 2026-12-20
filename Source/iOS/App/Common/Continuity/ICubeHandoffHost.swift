// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CloudKit
import ContinuityKit
import Darwin
import Foundation

/// A listener belongs to one explicit Offer action and can serve only that boot.
final class ICubeHandoffHost: Sendable {
  let access: ContinuityV2AccessRoutes
  @MainActor private var publishedPort: UInt16?
  private let allowsLANBrowse: @Sendable () -> Bool
  private let approvals: ICubePendingApprovals
  let listener: ContinuityV2LANListener
  let identity: ContinuityPeerIdentity
  static let scopes: Set<String> = ["continue", "saves"]

  /// What a trusted device may do right now. Library scopes follow the sharing switch and the device's grant.
  static func grantedScopes(for pid: String) -> Set<String> {
    guard ICubeLibraryGrants.sharesLibrary, ICubeLibraryGrants.grant(forPeerID: pid) != .denied else { return Self.scopes }
    return Self.scopes.union(ICubeNearbyLibrary.scopes)
  }

  init(identity: ContinuityPeerIdentity, sessions: ICubeLiveHandoff,
       policy: @escaping @Sendable (ContinuityV2AuthPeer) -> ContinuityV2HostAuthorization.Policy,
       approve: @escaping @Sendable (ContinuityV2AuthPeer) async -> Bool,
       showPIN: @escaping @Sendable (ContinuityV2AuthPeer, String) async -> Void,
       save: @escaping @Sendable (ContinuityV2AuthPeer) async throws -> Void,
       allowsLANBrowse: @escaping @Sendable () -> Bool,
       approveCopy: @escaping @Sendable (ContinuityV2AuthPeer, String, Double) async -> Bool,
       savedStates: @escaping ContinuityV2RequestHandler,
       stopped: @escaping @Sendable () -> Void) throws {
    self.identity = identity
    self.allowsLANBrowse = allowsLANBrowse
    let access = ContinuityV2AccessRoutes(identity: identity, app: "icube", sharingEnabled: { true }, policy: policy,
                                          approvePairing: approve, displayPIN: showPIN, savePeer: save,
                                          accountProof: Self.accountProof(),
                                          accountScopes: { ICubeLibraryGrants.sharesLibrary ? Self.scopes.union(ICubeNearbyLibrary.scopes) : Self.scopes })
    self.access = access
    let library = ICubeV2Library(approveCopy: approveCopy)
    // Paired devices browse and copy while sharing is on; anyone on the network may read titles only when
    // the owner also allowed that.
    let catalogue = ContinuityV2CatalogueRoutes(provider: library, authorization: access.authorization,
                                                sharingEnabled: { ICubeLibraryGrants.sharesLibrary }, allowsAnonymousBrowse: allowsLANBrowse)
    let transfers = ContinuityV2TransferRoutes(provider: library, authorization: access.authorization,
                                               sharingEnabled: { ICubeLibraryGrants.sharesLibrary },
                                               sessions: sessions, sessionSharingEnabled: { true })
    let approvals = ICubePendingApprovals()
    self.approvals = approvals
    listener = try ContinuityV2LANListener(name: "iCube Handoff", identityProvider: { try ContinuityV2PeerTLS.listenerIdentity(for: identity, app: .icube) },
                                           allowsAnonymousBrowse: allowsLANBrowse, onUnexpectedStop: stopped) { request in
      if request.method == "GET", request.path == ICubePendingApprovals.path {
        return await approvals.poll(request)
      }
      // A copy may wait on the owner's per-game answer, which can outlast one request.
      if request.method == "GET", request.path == ICubeApprovalConnection.manifestPath, request.header("Prefer") == "respond-async" {
        return await approvals.start(source: request.remoteAddress) {
          await ICubeV2Library.$approvalIsPolled.withValue(true) { await ICubeV2Library.manifest(request) { await transfers.handle(request) } }
        }
      }
      if request.method == "POST", request.header("Prefer") == "respond-async" {
        if request.path == "/continuity/v2/pair/start" {
          return await approvals.start(source: request.remoteAddress) { await access.handle(request) }
        }
        if request.path == "/continuity/v2/icube/states" {
          return await approvals.start(source: request.remoteAddress) { await savedStates(request) }
        }
      }
      if request.path == "/continuity/v2/icube/states" || (request.path == "/continuity/v2/file" && request.query["key"]?.hasPrefix("icube.saved:") == true) {
        return await savedStates(request)
      }
      if request.method == "GET", request.path == "/continuity/v2/icube/library-identity" {
        return .init(status: 200, headers: ["Content-Type": "text/plain", "Cache-Control": "no-store"], body: .data(Data(identity.id.utf8)))
      }
      switch request.path {
      case "/continuity/v2/catalog", "/continuity/v2/art":
        // Don't Share is read live here, so a device set to it stops browsing without losing the token
        // a running handoff still uses. The owner's own devices keep the list, as the setting says.
        if let header = request.header("Authorization"), header.hasPrefix("Bearer "),
           let grant = await access.authorization.authorize(token: String(header.dropFirst(7)), requiring: "browse"),
           !grant.verifiedSameAccount, ICubeLibraryGrants.grant(forPeerID: grant.client.pid) == .denied {
          return .error(403, "access revoked")
        }
        return await catalogue.handle(request)
      case "/continuity/v2/pair/start", "/continuity/v2/pair/complete", "/continuity/v2/auth/start", "/continuity/v2/auth/complete":
        return await access.handle(request)
      case ICubeApprovalConnection.manifestPath:
        return await ICubeV2Library.manifest(request) { await transfers.handle(request) }
      case "/continuity/v2/file":
        guard await ICubeV2Library.fileAllowed(request, authorization: access.authorization) else { return .error(403, "access revoked") }
        return await transfers.handle(request)
      case "/continuity/v2/session", "/continuity/v2/session/mint":
        return await transfers.handle(request)
      default: return .error(404, "unknown route")
      }
    }
  }

  private static let containerID = "iCloud.org.provenance-emu.provenance"
  private static let allowsAccountProof = SignedCloudKitEntitlements.allowsCloudKit(identifier: containerID)

  static func accountProof() -> ContinuityV2PrivateAccountProof? {
    #if targetEnvironment(macCatalyst)
    return nil
    #else
    guard allowsAccountProof else { return nil }
    return .init(container: CKContainer(identifier: containerID))
    #endif
  }

  @MainActor func start(session: ContinuityV2Session?, device: String) async throws {
    publishedPort = try await listener.start()
    do {
      try updateAdvertisement(session: session, device: device)
    } catch {
      publishedPort = nil
      listener.stop()
      throw error
    }
  }

  // ProcessInfo.hostName can block the main thread in NSHost while resolving DNS
  // on Catalyst (ICUBE-189, ICUBE-18A). Read the kernel name for the optional
  // Bonjour origin. LANFilter still validates it and advertises interface IPs.
  private static func advertisementHostName() -> String? {
    #if targetEnvironment(macCatalyst)
    var bytes = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
    guard gethostname(&bytes, bytes.count) == 0, let end = bytes.firstIndex(of: 0), end > 0 else { return nil }
    return String(bytes: bytes[..<end].map { UInt8(bitPattern: $0) }, encoding: .utf8)
    #else
    return ProcessInfo.processInfo.hostName
    #endif
  }

  @MainActor func updateAdvertisement(session: ContinuityV2Session?, device: String) throws {
    guard let port = publishedPort else { return }
    let origins = LANFilter.baseURLs(port: port, hostName: Self.advertisementHostName(), useTLS: true)
    let running = session.map { current in
      ContinuityV2DiscoveryRecord.RunningGame(system: String(current.identity.system.dropFirst("com.provenance.".count)),
                                              key: current.key, title: current.identity.title)
    }
    var capabilities: Set<ContinuityV2DiscoveryRecord.Capability> = running == nil ? [.saves] : [.handoff, .saves]
    if ICubeLibraryGrants.sharesLibrary { capabilities.insert(.library) }
    guard !origins.isEmpty, let record = ContinuityV2DiscoveryRecord(
      app: .icube, peerID: ContinuityV2AuthPeer.peerID(for: identity.publicKeyData), publicKey: identity.publicKeyData,
      deviceType: device, capabilities: capabilities,
      systems: ["gamecube", "wii"], origins: origins, runningGame: running
    ) else { throw URLError(.cannotConnectToHost) }
    try listener.advertise(record, serviceName: identity.name)
  }

  @MainActor func stop() async {
    publishedPort = nil
    listener.stop()
    await approvals.stop()
    await access.reset()
  }
}

/// A PIN grants handoff access for the selected app. Forgetting a device clears
/// all of its remembered app grants. The key hash is public discovery metadata.
enum ICubeHandoffGrants {
  private static func key(_ pid: String, _ app: String) -> String {
    "icube.handoff.v2.\(pid).\(app)"
  }

  static func policy(_ peer: ContinuityV2AuthPeer) -> ContinuityV2HostAuthorization.Policy {
    UserDefaults.standard.bool(forKey: key(peer.pid, peer.app)) ? .grant(ICubeHandoffHost.grantedScopes(for: peer.pid)) : .ask
  }

  static func remember(_ peer: ContinuityV2AuthPeer) {
    UserDefaults.standard.set(true, forKey: key(peer.pid, peer.app))
  }

  static func forget(_ pid: String) {
    for app in ["icube", "ifly", "provenance"] { UserDefaults.standard.removeObject(forKey: key(pid, app)) }
  }
}

// ContinuityKit limits each idle HTTP request to 30 seconds. A PIN approval or
// save snapshot may take longer. Poll over the same pinned connection without
// resubmitting the signed request or repeating the host's approval prompt.
actor ICubePendingApprovals {
  static let path = "/continuity/v2/icube/approval"
  private struct Entry {
    let source: String
    let created: ContinuousClock.Instant
    let task: Task<Void, Never>
    var expiry: Task<Void, Never>
    var result: ContinuityV2Response?
  }

  private var entries: [String: Entry] = [:]
  private var stopped = false

  func start(source: String?, _ operation: @escaping @Sendable () async -> ContinuityV2Response) -> ContinuityV2Response {
    guard !stopped, let source, !source.isEmpty else { return .error(429, "Try again later.") }
    // One caller cannot occupy every approval ticket, even by abandoning its polls.
    if let prior = entries.first(where: { $0.value.source == source }) {
      guard prior.value.result != nil else { return .error(429, "Approval already pending.") }
      expire(prior.key)
    }
    if entries.count >= 16 {
      guard let completed = entries.filter({ $0.value.result != nil }).min(by: { $0.value.created < $1.value.created }) else {
        return .error(429, "Try again later.")
      }
      expire(completed.key)
    }
    let ticket = UUID().uuidString
    let task = Task {
      let response = await operation()
      guard var entry = entries[ticket] else { return }
      entry.expiry.cancel()
      entry.result = response
      entry.expiry = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(15)) } catch { return }
        await self?.expire(ticket)
      }
      entries[ticket] = entry
    }
    let expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(180)) } catch { return }
      await self?.expire(ticket)
    }
    entries[ticket] = Entry(source: source, created: .now, task: task, expiry: expiry)
    return .init(status: 202, headers: ["Cache-Control": "no-store"], body: .data(Data(ticket.utf8)))
  }

  func poll(_ request: ContinuityV2Request) -> ContinuityV2Response {
    guard let ticket = request.header("Authorization"), let entry = entries[ticket] else {
      return .error(404, "Request expired.")
    }
    guard let response = entry.result else { return .init(status: 202) }
    entry.expiry.cancel()
    entries[ticket] = nil
    return response
  }

  private func expire(_ ticket: String) {
    guard let entry = entries.removeValue(forKey: ticket) else { return }
    entry.task.cancel()
    entry.expiry.cancel()
  }

  func stop() {
    stopped = true
    for entry in entries.values {
      entry.task.cancel()
      entry.expiry.cancel()
    }
    entries.removeAll()
  }
}

struct ICubeApprovalConnection: ContinuityV2AccessClient.Connection {
  static let manifestPath = "/continuity/v2/manifest"
  let connection: ContinuityV2PeerConnection
  let peer: ContinuityV2AuthPeer

  func sendPairing(_ request: ContinuityV2Request) async throws -> ContinuityResponse {
    try await sendAuthenticated(request, peer: peer)
  }

  func sendAuthenticated(_ request: ContinuityV2Request, peer: ContinuityV2AuthPeer) async throws -> ContinuityResponse {
    var start = request
    if [Self.manifestPath, "/continuity/v2/pair/start", "/continuity/v2/icube/states"].contains(request.path) {
      start.headers["prefer"] = "respond-async"
    }
    let response = try await connection.sendAuthenticated(start, peer: peer)
    guard response.status == 202, start.header("Prefer") == "respond-async" else { return response }
    guard let ticket = String(data: response.body, encoding: .utf8), UUID(uuidString: ticket) != nil else {
      throw URLError(.badServerResponse)
    }
    let poll = ContinuityV2Request(method: "GET", path: ICubePendingApprovals.path, headers: ["Authorization": ticket])
    let deadline = ContinuousClock.now + .seconds(180)
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .seconds(1))
      let next = try await connection.sendAuthenticated(poll, peer: peer)
      if next.status != 202 { return next }
    }
    throw URLError(.timedOut)
  }
}
