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

  /// Library copies this host issued, by token and game key, so their file requests can recheck Don't Share.
  /// ContinuityKit's file route rechecks the sharing switch but not iCube's per-device grant.
  private actor IssuedCopies {
    private var keys = Set<String>()
    private static let limit = 256

    func insert(_ key: String) {
      if keys.count >= Self.limit { keys.removeAll() }
      keys.insert(key)
    }

    func contains(_ key: String) -> Bool { keys.contains(key) }
  }

  private static let issuedCopies = IssuedCopies()

  private static func copyKey(_ request: ContinuityV2Request) -> String? {
    guard let header = request.header("Authorization"), header.hasPrefix("Bearer "), let game = request.query["key"] else { return nil }
    return ContinuityHash.sha256Hex(of: Data(header.dropFirst(7).utf8)) + "|" + game
  }

  /// Answers a manifest request, turning an owner's refusal into 403.
  static func manifest(_ request: ContinuityV2Request, _ handle: () async -> ContinuityV2Response) async -> ContinuityV2Response {
    let refusal = Refusal()
    let response = await $refusal.withValue(refusal) { await handle() }
    if response.status == 200, let key = copyKey(request) { await issuedCopies.insert(key) }
    return response.status == 404 && refusal.refused ? .error(403, "copy declined") : response
  }

  /// False when a file request belongs to a library copy whose device has since been set to Don't Share.
  static func fileAllowed(_ request: ContinuityV2Request, authorization: ContinuityV2HostAuthorization) async -> Bool {
    guard request.query["source"] != "session", let key = copyKey(request), await issuedCopies.contains(key),
          let header = request.header("Authorization"),
          let grant = await authorization.authorize(token: String(header.dropFirst(7)), requiring: "copy") else { return true }
    return ICubeLibraryGrants.grant(forPeerID: grant.client.pid) != .denied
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
