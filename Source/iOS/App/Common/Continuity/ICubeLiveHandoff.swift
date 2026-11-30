// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import ContinuityKit
import Foundation

/// Binds each request to the precise Dolphin boot that the owner offered.
actor ICubeLiveHandoff: ContinuityV2SessionProviding {
  private struct Offer {
    let session: ContinuityV2ActiveSession
    let boot: UInt64
    let disc: URL
  }

  private var offer: Offer?

  func begin(_ session: ContinuityV2Session, boot: UInt64, disc: URL) {
    offer = Offer(session: .init(description: session), boot: boot, disc: disc)
  }

  func end() { offer = nil }

  func currentSession() async -> ContinuityV2ActiveSession? {
    guard let current = offer,
          await MainActor.run(body: { TVEmulationBridge.currentSessionIdentifier() }) == current.boot,
          offer?.session.id == current.session.id else { return nil }
    return current.session
  }

  func mint(_ session: ContinuityV2ActiveSession, grant: ContinuityV2HostAuthorization.Grant) async throws -> ContinuityV2HostedTransfer? {
    guard let current = offer, current.session.id == session.id, await currentSession()?.id == session.id else { return nil }
    let identity = session.description.identity
    let disc = try ContinuityFileDigestCache.shared.digest(at: current.disc)
    guard UInt64(exactly: disc.fingerprint.size) == identity.sizeBytes else { return nil }
    let name = current.disc.lastPathComponent
    var files = [ContinuityV2TransferManifest.File(path: name, kind: "game", sizeBytes: identity.sizeBytes, sha256: disc.sha256, required: true)]
    var urls = [name: current.disc]
    let stateKind = "save.state.dolphin.\(TVEmulationBridge.saveStateFormatVersion())"
    var temporary: URL?
    var retained = false
    defer { if !retained, let temporary { try? FileManager.default.removeItem(at: temporary) } }

    if grant.scopes.contains("saves"), grant.saveFormats.contains(stateKind) {
      guard let snapshot = await SaveStateService.saveSlotSnapshotAsync(
              ICubeSaveStateMinter.handoffSlot, expectedGameID: identity.gameId, expectedSessionIdentifier: current.boot),
        snapshot.sessionIdentifier == current.boot, snapshot.gameID == identity.gameId else { return nil }
      let source = URL(fileURLWithPath: snapshot.filePath)
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      temporary = folder
      let staged = folder.appendingPathComponent("state")
      try FileManager.default.copyItem(at: source, to: staged)
      let digest = try ContinuityFileDigestCache.shared.digest(at: staged)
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
