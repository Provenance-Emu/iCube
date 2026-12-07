// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import ContinuityKit
import Foundation

/// Translate Dolphin's catalogue to the shared wire. The host exposes game-relative
/// filenames, while Dolphin continues to resolve and validate its own local paths.
struct ICubeV2Library: ContinuityV2CatalogueProviding, ContinuityV2TransferProviding {
  private let library = ICubeLibraryProvider()
  /// Asks the owner before a device that is set to Ask Per Game copies one title. Nil allows every copy.
  /// Asks the owner about one copy: the device, the game's title and how long the answer may take.
  private let approveCopy: (@Sendable (ContinuityV2AuthPeer, String, Double) async -> Bool)?

  /// True while a request is answered through iCube's polling route, which may wait the full approval time.
  /// Other clients hold one request open, which ContinuityKit drops after 30 idle seconds.
  @TaskLocal static var approvalIsPolled = false
  static let polledApprovalTimeout: Double = 120
  static let directApprovalTimeout: Double = 25
  private static var approvalTimeout: Double { approvalIsPolled ? polledApprovalTimeout : directApprovalTimeout }

  /// Set when this request's copy was refused by the owner, so the host can answer 403 instead of
  /// ContinuityKit's 404, which the asking device would show as the game no longer being shared.
  final class Refusal: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var refused: Bool {
      get { lock.withLock { value } }
      set { lock.withLock { value = newValue } }
    }
  }

  @TaskLocal static var refusal: Refusal?

  /// Answers a manifest request, turning an owner's refusal into 403.
  static func manifest(_ handle: () async -> ContinuityV2Response) async -> ContinuityV2Response {
    let refusal = Refusal()
    let response = await $refusal.withValue(refusal) { await handle() }
    return response.status == 404 && refusal.refused ? .error(403, "copy declined") : response
  }

  init(approveCopy: (@Sendable (ContinuityV2AuthPeer, String, Double) async -> Bool)? = nil) {
    self.approveCopy = approveCopy
  }

  func catalogue() async throws -> (version: String, entries: [ContinuityV2CatalogueEntry]) {
    var entries = [ContinuityV2CatalogueEntry]()
    for entry in await library.allEntries() {
      guard await isShared(key: entry.key), let value = Self.convert(entry) else { continue }
      entries.append(value)
    }
    entries.sort { $0.key < $1.key }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return (ContinuityHash.sha256Hex(of: try encoder.encode(entries)), entries)
  }

  func artwork(for key: String) async throws -> (data: Data, contentType: String)? {
    guard await isShared(key: key), let image = await library.artworkPNG(forKey: key) else { return nil }
    return (image, "image/png")
  }

  func isShared(key: String) async -> Bool {
    await !library.isExcludedFromSharing(key: key)
  }

  func transfer(key: String, include: Set<String>, grant: ContinuityV2HostAuthorization.Grant) async throws -> ContinuityV2HostedTransfer? {
    guard await isShared(key: key),
          let game = await library.allEntries().first(where: { $0.key == key }),
          let entry = Self.convert(game), let descriptor = await library.gameFileDescriptor(forKey: key),
          let size = UInt64(exactly: descriptor.size) else { return nil }
    // Don't Share holds for every device. The owner's own devices, proven through iCloud, are never asked.
    switch ICubeLibraryGrants.grant(forPeerID: grant.client.pid) {
    case .everything: break
    case .denied:
      Self.refusal?.refused = true
      return nil
    case .askPerGame:
      if !grant.verifiedSameAccount {
        guard let approveCopy, await approveCopy(grant.client, entry.identity.title, Self.approvalTimeout),
              ICubeLibraryGrants.sharesLibrary, ICubeLibraryGrants.grant(forPeerID: grant.client.pid) != .denied else {
          Self.refusal?.refused = true
          return nil
        }
      }
    }
    let url = try await library.fileURL(for: descriptor)
    let name = url.lastPathComponent
    let file = ContinuityV2TransferManifest.File(path: name, kind: "game", sizeBytes: size, sha256: descriptor.sha256, required: true)
    let manifest = try ContinuityV2TransferManifest(key: key, identity: entry.identity, files: [file])
    return ContinuityV2HostedTransfer(manifest: manifest, files: [name: url])
  }
}
