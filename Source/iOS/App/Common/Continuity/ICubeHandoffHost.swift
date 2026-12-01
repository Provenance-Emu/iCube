// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CloudKit
import ContinuityKit
import Foundation

/// A listener belongs to one explicit Offer action and can serve only that boot.
final class ICubeHandoffHost: Sendable {
  let access: ContinuityV2AccessRoutes
  let listener: ContinuityV2LANListener
  let identity: ContinuityPeerIdentity
  static let scopes: Set<String> = ["continue", "saves"]

  init(identity: ContinuityPeerIdentity, sessions: ICubeLiveHandoff,
       policy: @escaping @Sendable (ContinuityV2AuthPeer) -> ContinuityV2HostAuthorization.Policy,
       approve: @escaping @Sendable (ContinuityV2AuthPeer) async -> Bool,
       showPIN: @escaping @Sendable (ContinuityV2AuthPeer, String) async -> Void,
       save: @escaping @Sendable (ContinuityV2AuthPeer) async throws -> Void,
       savedStates: @escaping ContinuityV2RequestHandler,
       stopped: @escaping @Sendable () -> Void) throws {
    self.identity = identity
    let access = ContinuityV2AccessRoutes(identity: identity, app: "icube", sharingEnabled: { true }, policy: policy,
                                          approvePairing: approve, displayPIN: showPIN, savePeer: save,
                                          accountProof: Self.accountProof(), accountScopes: { Self.scopes })
    self.access = access
    let transfers = ContinuityV2TransferRoutes(provider: ICubeV2Library(), authorization: access.authorization,
                                               sharingEnabled: { false }, sessions: sessions)
    listener = try ContinuityV2LANListener(name: "iCube Handoff", tlsIdentity: ContinuityV2PeerTLS.listenerIdentity(for: identity, app: .icube),
                                           onUnexpectedStop: stopped) { request in
      if request.path == "/continuity/v2/icube/states" || (request.path == "/continuity/v2/file" && request.query["key"]?.hasPrefix("icube.saved:") == true) {
        return await savedStates(request)
      }
      if request.method == "GET", request.path == "/continuity/v2/icube/library-identity" {
        return .init(status: 200, headers: ["Content-Type": "text/plain", "Cache-Control": "no-store"], body: .data(Data(identity.id.utf8)))
      }
      switch request.path {
      case "/continuity/v2/pair/start", "/continuity/v2/pair/complete", "/continuity/v2/auth/start", "/continuity/v2/auth/complete":
        return await access.handle(request)
      case "/continuity/v2/session", "/continuity/v2/session/mint", "/continuity/v2/file":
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

  func start(session: ContinuityV2Session?, device: String) async throws {
    let port = try await listener.start()
    do {
      let origins = LANFilter.baseURLs(port: port, hostName: nil).compactMap { url -> URL? in
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.scheme = "https"
        return parts?.url
      }
      let running = session.map { current in
        ContinuityV2DiscoveryRecord.RunningGame(system: String(current.identity.system.dropFirst("com.provenance.".count)),
                                                key: current.key, title: current.identity.title)
      }
      guard !origins.isEmpty, let record = ContinuityV2DiscoveryRecord(
        app: .icube, peerID: ContinuityV2AuthPeer.peerID(for: identity.publicKeyData), publicKey: identity.publicKeyData,
        deviceType: device, capabilities: running == nil ? [.saves] : [.handoff, .saves],
        systems: running.map { [$0.system] } ?? ["gamecube", "wii"], origins: origins, runningGame: running
      ) else { throw URLError(.cannotConnectToHost) }
      try listener.advertise(record, serviceName: identity.name)
    } catch {
      listener.stop()
      throw error
    }
  }

  func stop() async {
    listener.stop()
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
    UserDefaults.standard.bool(forKey: key(peer.pid, peer.app)) ? .grant(ICubeHandoffHost.scopes) : .ask
  }

  static func remember(_ peer: ContinuityV2AuthPeer) {
    UserDefaults.standard.set(true, forKey: key(peer.pid, peer.app))
  }

  static func forget(_ pid: String) {
    for app in ["icube", "ifly", "provenance"] { UserDefaults.standard.removeObject(forKey: key(pid, app)) }
  }
}
