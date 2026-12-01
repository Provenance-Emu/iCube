// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import ContinuityKit
import Foundation

/// Binds each request to the precise Dolphin boot that the owner offered.
actor ICubeLiveHandoff: ContinuityV2SessionProviding {
  private struct Offer {
    let session: ContinuityV2ActiveSession
    let medium: UInt64
    let boot: UInt64
    let disc: URL
    let digest: ContinuityFileDigestCache.Digest
    let wadRevision: Int?
  }

  private var offer: Offer?

  @MainActor static func session(for game: TVGameItem) -> ContinuityV2Session? {
    guard !game.isDemoItem, !game.gameID.isEmpty, [0, 2, 3].contains(game.platform),
          let size = UInt64(exactly: game.fileSize), size > 0 else { return nil }
    let identity = ContinuityV2GameIdentity(system: game.platform == 0 ? "com.provenance.gamecube" : "com.provenance.wii",
                                            title: game.title, sizeBytes: size, gameId: game.gameID,
                                            discNumber: UInt(exactly: game.discNumber), revision: UInt(exactly: game.revision))
    // A stale advertisement cannot resume a later offer, even for the same disc.
    return .init(key: UUID().uuidString, identity: identity)
  }

  func begin(_ session: ContinuityV2Session, boot: UInt64, medium: UInt64, disc: URL, digest: ContinuityFileDigestCache.Digest,
             wadRevision: Int? = nil) {
    offer = Offer(session: .init(description: session), medium: medium, boot: boot, disc: disc, digest: digest, wadRevision: wadRevision)
  }

  func end() { offer = nil }

  func currentSession() async -> ContinuityV2ActiveSession? {
    guard let current = offer,
          await MainActor.run(body: {
            if let revision = current.wadRevision {
              guard let gameID = current.session.description.identity.gameId,
                    let medium = TVEmulationBridge.handoffMedium(gameID: gameID, filePath: current.disc.path,
                                                                 platform: 3, discNumber: 0, revision: revision),
                    medium.uint64Value == current.medium else { return false }
            } else if TVEmulationBridge.currentMediumGeneration() != current.medium {
              return false
            }
            return TVEmulationBridge.currentSessionIdentifier() == current.boot
          }),
          offer?.session.id == current.session.id else { return nil }
    return current.session
  }

  func mint(_ session: ContinuityV2ActiveSession, grant: ContinuityV2HostAuthorization.Grant) async throws -> ContinuityV2HostedTransfer? {
    guard let current = offer, current.session.id == session.id, await currentSession()?.id == session.id else { return nil }
    let identity = session.description.identity
    let disc = current.digest
    guard try ContinuityFileDigestCache.fingerprint(at: current.disc) == disc.fingerprint else { return nil }
    guard UInt64(exactly: disc.fingerprint.size) == identity.sizeBytes else { return nil }
    let name = current.disc.lastPathComponent
    var files = [ContinuityV2TransferManifest.File(path: name, kind: "game", sizeBytes: identity.sizeBytes, sha256: disc.sha256, required: true)]
    var urls = [name: current.disc]
    let stateKind = "save.state.dolphin.\(TVEmulationBridge.saveStateFormatVersion())"
    var temporary: URL?
    var retained = false
    defer { if !retained, let temporary { try? FileManager.default.removeItem(at: temporary) } }

    if grant.scopes.contains("saves"), grant.saveFormats.contains(stateKind),
       let source = await ICubeSaveStateMinter().snapshot(gameID: identity.gameId, boot: current.boot) {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      temporary = folder
      let staged = folder.appendingPathComponent("state")
      try FileManager.default.copyItem(at: source, to: staged)
      let digest = try ContinuityFileDigestCache().digest(at: staged)
      guard let size = UInt64(exactly: digest.fingerprint.size), size > 0 else { return nil }
      let path = "states/" + source.lastPathComponent
      files.append(.init(path: path, kind: stateKind, sizeBytes: size, sha256: digest.sha256, required: false))
      urls[path] = staged
    }
    guard await currentSession()?.id == session.id else { return nil }
    let manifest = try ContinuityV2TransferManifest(key: session.description.key, identity: identity, files: files)
    retained = true
    return ContinuityV2HostedTransfer(manifest: manifest, files: urls) { [temporary] in
      if let temporary { try? FileManager.default.removeItem(at: temporary) }
    }
  }
}
