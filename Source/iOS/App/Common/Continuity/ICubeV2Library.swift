// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import ContinuityKit
import Foundation

/// Translate Dolphin's catalogue to the shared wire. The host exposes game-relative
/// filenames, while Dolphin continues to resolve and validate its own local paths.
struct ICubeV2Library: ContinuityV2CatalogueProviding, ContinuityV2TransferProviding {
  private let library = ICubeLibraryProvider()
  /// Asks the owner before a device that is set to Ask Per Game copies one title. Nil allows every copy.
  private let approveCopy: (@Sendable (ContinuityV2AuthPeer, String) async -> Bool)?

  init(approveCopy: (@Sendable (ContinuityV2AuthPeer, String) async -> Bool)? = nil) {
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
    case .denied: return nil
    case .askPerGame:
      if !grant.verifiedSameAccount {
        guard let approveCopy, await approveCopy(grant.client, entry.identity.title),
              ICubeLibraryGrants.grant(forPeerID: grant.client.pid) != .denied else { return nil }
      }
    }
    let url = try await library.fileURL(for: descriptor)
    let name = url.lastPathComponent
    let file = ContinuityV2TransferManifest.File(path: name, kind: "game", sizeBytes: size, sha256: descriptor.sha256, required: true)
    let manifest = try ContinuityV2TransferManifest(key: key, identity: entry.identity, files: [file])
    return ContinuityV2HostedTransfer(manifest: manifest, files: [name: url])
  }
}
