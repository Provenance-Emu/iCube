// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import ContinuityKit
import Foundation

/// The Continuity v2 side of the manager, in its own file because ContinuityKit and PVContinuity both
/// declare `ContinuityPeerIdentity`.
extension ContinuityManager {
  /// This device's signing identity, in the form ContinuityKit's clients take.
  func v2Identity() throws -> ContinuityPeerIdentity {
    try ContinuityPeerIdentity(id: identity.id, name: identity.name, privateKeyData: identity.privateKeyData)
  }

  /// True when this device has paired with the device's signing key, from either side.
  func isPaired(_ device: ICubeNearbyDevice) -> Bool {
    guard let key = device.publicKey else { return false }
    return pairedDevices.contains { $0.publicKey == key }
  }

  /// Remembers a device this one paired with to browse its library. An iCube host reports the id its save
  /// transfers use; any other app is remembered by its Continuity v2 peer id.
  func rememberLibraryHost(_ peer: ContinuityV2AuthPeer, libraryID: String?) async {
    if let libraryID, (try? await rememberHandoffHost(peer, libraryID: libraryID)) != nil { return }
    guard peer.pid == ContinuityV2AuthPeer.peerID(for: peer.publicKey) else { return }
    await handoffTrustStore.add(.init(id: peer.pid, name: peer.name, publicKey: peer.publicKey))
    await refreshTrustedPeers()
  }

  /// The id save transfers use for a paired iCube device, or nil when it has none.
  func savedStatePeerID(for device: ICubeNearbyDevice) -> String? {
    guard device.isICube, let key = device.publicKey else { return nil }
    // Every trust record, not just one per key: the UUID record can sit beside a v2-id one for the same device.
    return (trustedPeers + handoffTrustedPeers).first { $0.publicKey == key && UUID(uuidString: $0.id) != nil }?.id
  }

  /// The Continuity v2 peer id for an id stored before 2.0, which may be a paired device's legacy UUID.
  /// Ids already in v2 form, and ids no paired device carries, come back unchanged.
  func v2PeerID(forStoredID id: String) -> String {
    guard let peer = pairedDevices.first(where: { $0.id == id }) else { return id }
    return ContinuityV2AuthPeer.peerID(for: peer.publicKey)
  }
}
