// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import ContinuityKit
import Foundation

@MainActor
final class ICubeHandoffReceiver: ObservableObject {
  enum Phase: Equatable {
    case idle, connecting, pin, receiving, finished
    case gameOnly(URL)
    case failed(String)
  }

  @Published private(set) var phase: Phase = .idle
  private var operation: Task<Void, Never>?
  private var prompt: ContinuityApprovalRequest<String?>?

  func begin(_ peer: ContinuityV2Bonjour.Peer, localID: String, localName: String, privateKey: Data) {
    guard let identity = try? ContinuityPeerIdentity(id: localID, name: localName, privateKeyData: privateKey) else {
      phase = .failed(L("Could not load the local pairing identity."))
      return
    }
    guard operation == nil else { return }
    phase = .connecting
    operation = Task {
      defer { operation = nil }
      do {
        let (game, state) = try await receive(peer, identity: identity)
        try Task.checkCancellation()
        if let state {
          launch(game, state: state)
        } else {
          phase = .gameOnly(game)
        }
      } catch {
        phase = Task.isCancelled ? .idle : .failed(error.localizedDescription)
      }
    }
  }

  func submit(_ pin: String) { prompt?.resolve(pin) }
  func cancel() { operation?.cancel() }

  func startWithoutRemoteState() {
    guard case .gameOnly(let game) = phase else { return }
    launch(game, state: nil)
  }

  private func launch(_ game: URL, state: URL?) {
    SaveStateService.skipResumeOnce = state == nil
    SaveStateService.pendingBootStatePath = state?.path
    phase = .finished
    TVEmulationBridge.launchGame(atPath: game.path)
  }

  private func enterPIN() async throws -> String {
    let pending = ContinuityApprovalRequest<String?>(cancellationValue: nil) { [weak self] _ in self?.prompt = nil }
    prompt = pending
    phase = .pin
    guard let value = await pending.wait() else { throw CancellationError() }
    phase = .connecting
    return value
  }

  private func receive(_ peer: ContinuityV2Bonjour.Peer, identity: ContinuityPeerIdentity) async throws -> (URL, URL?) {
    let record = peer.advertisement
    guard let key = record.publicKey, let game = record.runningGame, ["gamecube", "wii"].contains(game.system) else {
      throw URLError(.unsupportedURL)
    }
    let remote = ContinuityV2AuthPeer(pid: record.peerID, app: record.app.rawValue, name: peer.name, publicKey: key)
    let kind = "save.state.dolphin.\(TVEmulationBridge.saveStateFormatVersion())"
    for origin in record.origins {
      try Task.checkCancellation()
      guard let connection = try? ContinuityV2PeerConnection(origin: origin, peer: remote) else { continue }
      do {
        let client = ContinuityV2AccessClient(connection: ICubeApprovalConnection(connection: connection, peer: remote), identity: identity, app: .icube, remote: record)
        let grant: ContinuityV2HostAuthorization.Token
        do {
          grant = try await client.authorize(peer: remote, scopes: ICubeHandoffHost.scopes, saveFormats: [kind],
                                             accountProof: ICubeHandoffHost.accountProof())
        } catch ContinuityV2AccessClient.Failure.pairingRequired {
          _ = try await client.pair { [weak self] _ in
            guard let self else { throw CancellationError() }
            return try await self.enterPIN()
          }
          grant = try await client.authorize(peer: remote, scopes: ICubeHandoffHost.scopes, saveFormats: [kind])
          if remote.app == "icube" {
            let response = try await connection.sendAuthenticated(.init(method: "GET", path: "/continuity/v2/icube/library-identity"), peer: remote)
            if response.status == 200, let id = String(data: response.body, encoding: .utf8) {
              try await ContinuityManager.shared.rememberHandoffHost(remote, libraryID: id)
            }
          }
        } catch let error as URLError where [.cannotConnectToHost, .timedOut, .networkConnectionLost].contains(error.code) {
          continue
        }
        phase = .receiving
        let session = try await connection.currentSession(token: grant.token)
        guard session.key == game.key, session.identity.system == "com.provenance." + game.system else { throw URLError(.badServerResponse) }
        let manifest = try await connection.mint(session, token: grant.token)
        let files = try manifest.filesForTransfer(supportedKinds: ["game", kind], caseSensitive: false)
        guard let disc = files.first, disc.kind == "game", files.filter({ $0.kind == "game" }).count == 1,
              files.filter({ $0.kind == kind }).count <= 1 else { throw URLError(.cannotDecodeContentData) }
        let name = URL(fileURLWithPath: disc.path).lastPathComponent.lowercased()
        let ext = ["nkit.iso", "nkit.gcz"].first { name.hasSuffix("." + $0) } ?? URL(fileURLWithPath: name).pathExtension
        guard ["iso", "gcm", "rvz", "gcz", "wia", "wbfs", "ciso", "tgc", "wad", "nkit", "nkit.iso", "nkit.gcz"].contains(ext) else { throw URLError(.unsupportedURL) }
        let local = TVLibraryBridge.currentGames().first {
          !$0.isDemoItem && $0.gameID == session.identity.gameId && UInt(exactly: $0.discNumber) == session.identity.discNumber &&
            UInt(exactly: $0.revision) == session.identity.revision && UInt64(exactly: $0.fileSize) == disc.sizeBytes &&
            ($0.platform == 0) == (game.system == "gamecube")
        }.map { URL(fileURLWithPath: $0.filePath) }
        let result = try await ContinuityTransferGate.shared.withPermit {
          let boot: URL
          if let local, await Self.matches(local, sha256: disc.sha256) {
            boot = local
          } else {
            boot = try await Self.fetch(disc, ext: ext, connection: connection, key: session.key, token: grant.token)
          }
          // The verified disc is already in Software, even if the player skips boot.
          if boot != local { TVLibraryBridge.rescanLocalAndFetchMetadata {} }
          var state: URL?
          if let descriptor = files.first(where: { $0.kind == kind }) {
            do {
              let snapshot = try await Self.fetch(descriptor, ext: "s99", connection: connection, key: session.key, token: grant.token)
              Self.pruneReceivedStates(keeping: snapshot, pendingPath: SaveStateService.pendingBootStatePath)
              state = snapshot
            } catch {
              try Task.checkCancellation()
              if descriptor.required { throw error }
              // The verified game stays available through the game-only confirmation.
            }
          }
          return (boot, state)
        }
        try Task.checkCancellation()
        return result
      } catch let error as URLError where [.cannotConnectToHost, .timedOut, .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
        continue
      }
    }
    throw URLError(.cannotConnectToHost)
  }

  /// Retain the incoming snapshot and one previous snapshot for the queued boot loader.
  /// The transfer gate serializes this cleanup with subsequent handoff writes.
  private nonisolated static func pruneReceivedStates(keeping snapshot: URL, pendingPath: String?) {
    let manager = FileManager.default
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
    guard let files = try? manager.contentsOfDirectory(at: snapshot.deletingLastPathComponent(), includingPropertiesForKeys: Array(keys)) else { return }
    let pending = pendingPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    let previous = files.compactMap { file -> (url: URL, date: Date)? in
      guard file.lastPathComponent != snapshot.lastPathComponent, file.pathExtension == "s99",
            file.deletingPathExtension().lastPathComponent.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
            let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
      return (file, values.contentModificationDate ?? .distantPast)
    }.sorted { $0.date > $1.date }
    for entry in previous.dropFirst() where entry.url.resolvingSymlinksInPath().path != pending {
      try? manager.removeItem(at: entry.url)
    }
    // A verified cache hit is also the most recently used snapshot.
    try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: snapshot.path)
  }

  private nonisolated static func matches(_ url: URL, sha256: String) async -> Bool {
    (try? ContinuityFileDigestCache.shared.digest(at: url).sha256) == sha256
  }

  private nonisolated static func fetch(_ file: ContinuityV2TransferManifest.File, ext: String, connection: ContinuityV2PeerConnection,
                                        key: String, token: String) async throws -> URL {
    let folder = file.kind == "game" ? "Software" : "Continuity/Received"
    let base = folder + "/" + file.sha256
    let final = try ContinuityPaths.validatedURL(forRelativePath: base + "." + ext)
    if await matches(final, sha256: file.sha256) { return final }
    let staging = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("HandoffStaging", isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    let partial = staging.appendingPathComponent(file.sha256 + ".part")
    defer { try? FileManager.default.removeItem(at: partial) }
    try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
    try await connection.download(file, key: key, token: token, staging: partial)
    try Task.checkCancellation()
    let verified = try ContinuityFileDigestCache.shared.digest(at: partial)
    guard UInt64(exactly: verified.fingerprint.size) == file.sizeBytes, verified.sha256 == file.sha256 else {
      throw URLError(.cannotDecodeContentData)
    }
    try Task.checkCancellation()
    if FileManager.default.fileExists(atPath: final.path) {
      guard try final.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
        throw CocoaError(.fileWriteFileExists)
      }
      _ = try FileManager.default.replaceItemAt(final, withItemAt: partial)
    } else {
      try FileManager.default.moveItem(at: partial, to: final)
    }
    return final
  }
}
