// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import ContinuityKit
import ContinuityRemoteLibrary
import Foundation
import PVRemoteLibrary
import PVSystems

/// A device on this network that shares its library over Continuity v2: another iCube,
/// or Provenance sharing GameCube and Wii games.
struct ICubeNearbyDevice: Equatable, Sendable {
  let peer: ContinuityV2Bonjour.Peer

  var record: ContinuityV2DiscoveryRecord { peer.advertisement }
  /// One row per device and app, as the protocol asks.
  var id: String { record.app.rawValue + ":" + record.peerID }
  var name: String { peer.name }
  var deviceType: String? { record.deviceType }
  var publicKey: Data? { record.publicKey }
  var isICube: Bool { record.app == .icube }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.name == rhs.name && lhs.publicKey == rhs.publicKey &&
      lhs.record.origins == rhs.record.origins && lhs.record.capabilities == rhs.record.capabilities &&
      lhs.record.catalogueVersionPrefix == rhs.record.catalogueVersionPrefix
  }
}

enum ICubeNearbyLibraryError: LocalizedError, Equatable {
  case pairingRequired
  case unreachable
  case declined
  case notShared
  case busy
  case damaged
  case codeRejected

  var errorDescription: String? {
    switch self {
    case .pairingRequired: return L("That device isn't sharing its library with this one.")
    case .unreachable: return L("That device didn't answer. Check that both devices are on the same Wi-Fi.")
    case .declined: return L("The other device declined the copy.")
    case .notShared: return L("That game isn't shared any more.")
    case .busy: return L("The other device is busy. Try again in a moment.")
    case .damaged: return L("The copy arrived damaged and was discarded. Try again.")
    case .codeRejected: return L("That code didn't match. Check the other device and try again.")
    }
  }
}

/// One nearby library, reached over a connection pinned to the device's advertised key. Browsing and copying go
/// through ContinuityKit's `ContinuityPeerLibrarySource`, the same source every app's library browser uses.
final class ICubeNearbyLibrary: Sendable {
  /// What iCube plays, as catalogue systems.
  static let systems: Set<SystemIdentifier> = [.GameCube, .Wii]
  /// A library browse asks to list titles and to copy them.
  static let scopes: Set<String> = ["browse", "copy"]

  let device: ICubeNearbyDevice
  let source: ContinuityPeerLibrarySource
  /// False when the device lists its titles to anyone on the network but has not let this one copy.
  let canCopy: Bool

  private init(device: ICubeNearbyDevice, source: ContinuityPeerLibrarySource, canCopy: Bool) {
    self.device = device
    self.source = source
    self.canCopy = canCopy
  }

  /// Authorizes with the device and opens its catalogue.
  ///
  /// - `authorize`: ask the device for a token. Off for a device this one has never paired with, unless the
  ///   user opened it: asking can put a prompt on the other device's screen.
  /// - `pin`: reads the code the other device shows. Nil never starts pairing.
  /// - `didPair`: remembers the device after a successful pairing, with the library id an iCube host reports.
  static func connect(
    to device: ICubeNearbyDevice, identity: ContinuityPeerIdentity, authorize: Bool, needsLibraryID: Bool = false,
    pin: (@Sendable () async throws -> String)?,
    didPair: @escaping @Sendable (ContinuityV2AuthPeer, String?) async -> Void
  ) async throws -> ICubeNearbyLibrary {
    let record = device.record
    guard let key = record.publicKey else { throw ICubeNearbyLibraryError.unreachable }
    let remote = ContinuityV2AuthPeer(pid: record.peerID, app: record.app.rawValue, name: device.name, publicKey: key)
    var failure: Error = ICubeNearbyLibraryError.unreachable
    for origin in record.origins {
      try Task.checkCancellation()
      guard let connection = try? ContinuityV2PeerConnection(origin: origin, peer: remote) else { continue }
      do {
        let token = try await grant(connection: connection, remote: remote, record: record, identity: identity,
                                    authorize: authorize || pin != nil, needsLibraryID: needsLibraryID, pin: pin,
                                    didPair: didPair)
        let catalogue: ContinuityV2AnonymousCatalogueClient
        if let token, token.scopes.contains("browse") {
          catalogue = try ContinuityV2AnonymousCatalogueClient(connection: connection, peer: remote, grant: token)
        } else {
          catalogue = ContinuityV2AnonymousCatalogueClient(connection: connection, peer: remote)
        }
        let transfer = token.flatMap { token -> ICubePeerTransfer? in
          token.scopes.contains("copy") ? ICubePeerTransfer(connection: connection, remote: remote, token: token.token) : nil
        }
        let source = ContinuityPeerLibrarySource(record: record, name: device.name, catalogue: catalogue, transfer: transfer)
        // Keep this origin only once it serves the catalogue; another advertised address may.
        _ = try await mapped { try await source.page(CatalogueQuery(systems: systems), after: nil) }
        return ICubeNearbyLibrary(device: device, source: source, canCopy: transfer != nil)
      } catch let error as URLError where Self.isUnreachable(error) {
        failure = error
        continue
      } catch ICubeNearbyLibraryError.unreachable {
        // A server error from this address; another advertised one may answer.
        failure = ICubeNearbyLibraryError.unreachable
        continue
      }
    }
    throw failure is URLError ? ICubeNearbyLibraryError.unreachable : failure
  }

  private static func grant(
    connection: ContinuityV2PeerConnection, remote: ContinuityV2AuthPeer, record: ContinuityV2DiscoveryRecord,
    identity: ContinuityPeerIdentity, authorize: Bool, needsLibraryID: Bool, pin: (@Sendable () async throws -> String)?,
    didPair: @Sendable (ContinuityV2AuthPeer, String?) async -> Void
  ) async throws -> ContinuityV2HostAuthorization.Token? {
    guard authorize else { return nil }
    let client = ContinuityV2AccessClient(connection: ICubeApprovalConnection(connection: connection, peer: remote),
                                          identity: identity, app: .icube, remote: record)
    let token: ContinuityV2HostAuthorization.Token
    do {
      token = try await mapped { try await client.authorize(peer: remote, scopes: scopes, accountProof: ICubeHandoffHost.accountProof()) }
    } catch ICubeNearbyLibraryError.pairingRequired {
      // A device that lists its titles to the network can still be browsed without pairing.
      guard let pin else { return nil }
      do {
        _ = try await client.pair { _ in try await pin() }
      } catch let error as URLError {
        throw error
      } catch is CancellationError {
        throw CancellationError()
      } catch ContinuityV2AccessClient.Failure.httpStatus(let status) {
        throw status == 429 ? ICubeNearbyLibraryError.busy : ICubeNearbyLibraryError.pairingRequired
      } catch {
        throw ICubeNearbyLibraryError.codeRejected
      }
      // The host has saved the pairing, so remember it here too even if the authorize below fails.
      await didPair(remote, await libraryID(of: remote, over: connection))
      return try await mapped { try await client.authorize(peer: remote, scopes: scopes) }
    }
    // A pairing whose library id lookup failed gets it now, so save transfers can name the host.
    if needsLibraryID, let libraryID = await libraryID(of: remote, over: connection) {
      await didPair(remote, libraryID)
    }
    return token
  }

  /// The id an iCube host's save transfers use, or nil for another app or when the host doesn't answer.
  private static func libraryID(of remote: ContinuityV2AuthPeer, over connection: ContinuityV2PeerConnection) async -> String? {
    guard remote.app == "icube" else { return nil }
    for _ in 0 ..< 2 {
      let response = try? await connection.sendAuthenticated(
        .init(method: "GET", path: "/continuity/v2/icube/library-identity"), peer: remote)
      if response?.status == 200, let body = response?.body, let id = String(data: body, encoding: .utf8),
         UUID(uuidString: id) != nil {
        return id
      }
    }
    return nil
  }

  /// Runs a request, turning the peer's HTTP refusals into the errors the browser explains.
  private static func mapped<T>(_ body: () async throws -> T) async throws -> T {
    do {
      return try await body()
    } catch ContinuityV2AccessClient.Failure.pairingRequired {
      throw ICubeNearbyLibraryError.pairingRequired
    } catch ContinuityV2AccessClient.Failure.httpStatus(let status) {
      throw failure(status)
    }
  }

  private static func isUnreachable(_ error: URLError) -> Bool {
    [.cannotConnectToHost, .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost].contains(error.code)
  }

  /// Every GameCube and Wii title the device shares, in the order it sends them.
  func allGames() async throws -> [LibraryGame] {
    var games: [LibraryGame] = []
    var cursor: CatalogueCursor?
    var seen = Set<String>()
    var cursors = Set<CatalogueCursor>()
    for _ in 0 ..< Self.maximumPages {
      try Task.checkCancellation()
      let page = try await Self.mapped { try await source.page(CatalogueQuery(systems: Self.systems), after: cursor) }
      games.append(contentsOf: page.games.filter { seen.insert($0.sourceGameID).inserted })
      guard let next = page.next, cursors.insert(next).inserted, games.count < Self.maximumGames else { break }
      cursor = next
    }
    return games
  }

  /// Bounds a catalogue that keeps handing out cursors.
  private static let maximumGames = 20000
  /// Bounds a catalogue that keeps handing out new cursors with nothing on them.
  private static let maximumPages = 500

  /// Copies one game. The files land in `folder`, or in Software when it is nil; a file already there with the
  /// same contents is reused rather than copied twice.
  func copy(_ game: LibraryGame, into folder: URL?, progress: @escaping @Sendable (Double) -> Void) async throws -> [URL] {
    guard canCopy else { throw ICubeNearbyLibraryError.pairingRequired }
    let manager = FileManager.default
    Self.pruneStaging()
    let staging = try Self.stagingFolder()
    let fetched: FetchedGame
    do {
      fetched = try await source.fetch(game, into: staging) { update in
        if case .downloading(let fraction) = update { progress(fraction) }
      }
    } catch ContinuityV2AccessClient.Failure.httpStatus(let status) {
      throw Self.failure(status)
    } catch let error as URLError where error.code == .cannotDecodeContentData {
      throw ICubeNearbyLibraryError.damaged
    }
    defer { try? manager.removeItem(at: fetched.directory) }
    var placed: [URL] = []
    var moved: [URL] = []
    do {
      for file in fetched.files {
        try Task.checkCancellation()
        let result = try Self.place(file, in: folder)
        placed.append(result.url)
        if result.moved { moved.append(result.url) }
      }
    } catch {
      // A game arrives whole or not at all; files that were already here stay.
      for url in moved { try? manager.removeItem(at: url) }
      throw error
    }
    return placed
  }

  private static func failure(_ status: Int) -> ICubeNearbyLibraryError {
    switch status {
    case 401: return .pairingRequired
    case 403: return .declined
    case 404, 410: return .notShared
    case 429: return .busy
    default: return .unreachable
    }
  }

  /// Partial downloads, kept so a copy can resume. Excluded from backups; leftovers are pruned after a few days.
  static func stagingFolder() throws -> URL {
    var folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("NearbyLibraryStaging", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
    return folder
  }

  /// Removes partial downloads nobody resumed within `stagingLifetime`.
  static func pruneStaging(now: Date = Date()) {
    guard let folder = try? stagingFolder(),
          let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
    for item in items {
      let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
      if now.timeIntervalSince(modified) > stagingLifetime { try? FileManager.default.removeItem(at: item) }
    }
  }

  private static let stagingLifetime: TimeInterval = 3 * 24 * 60 * 60

  /// Moves a verified file to its place without overwriting a different file of the same name.
  private static func place(_ file: URL, in folder: URL?) throws -> (url: URL, moved: Bool) {
    let manager = FileManager.default
    let name = file.lastPathComponent
    let directory = try folder ?? ContinuityPaths.validatedURL(forRelativePath: "Software/" + name).deletingLastPathComponent()
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    let stem = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    for attempt in 1 ... Self.maximumNameAttempts {
      let candidate = attempt == 1 ? name : "\(stem) (\(attempt))" + (ext.isEmpty ? "" : "." + ext)
      let destination = directory.appendingPathComponent(candidate, isDirectory: false)
      guard manager.fileExists(atPath: destination.path) else {
        try manager.moveItem(at: file, to: destination)
        return (destination, true)
      }
      if try ContinuityFileDigestCache.shared.digest(at: destination).sha256 == ContinuityFileDigestCache.shared.digest(at: file).sha256 {
        try manager.removeItem(at: file)
        return (destination, false)
      }
    }
    throw CocoaError(.fileWriteFileExists)
  }

  private static let maximumNameAttempts = 50
}

/// Copies with the token the device granted. Two things beyond ContinuityKit's own transfer: an iCube host may
/// ask its owner before sending a game, which can outlast one request, so the manifest is polled; and partial
/// files are kept by content hash, so a copy that dies resumes where it stopped.
struct ICubePeerTransfer: ContinuityPeerTransfer {
  let connection: ContinuityV2PeerConnection
  let remote: ContinuityV2AuthPeer
  let token: String

  func manifest(for entry: ContinuityV2CatalogueEntry) async throws -> ContinuityV2TransferManifest {
    let request = ContinuityV2Request(method: "GET", path: ICubeApprovalConnection.manifestPath, query: ["key": entry.key],
                                      headers: ["Authorization": "Bearer " + token])
    let response = try await ICubeApprovalConnection(connection: connection, peer: remote).sendAuthenticated(request, peer: remote)
    guard response.status == 200 else { throw ContinuityV2AccessClient.Failure.httpStatus(response.status) }
    let manifest = try JSONDecoder().decode(ContinuityV2TransferManifest.self, from: response.body)
    guard manifest.key == entry.key, manifest.identity == entry.identity else { throw URLError(.badServerResponse) }
    return manifest
  }

  func download(_ file: ContinuityV2TransferManifest.File, key: String, to staging: URL,
                progress: @escaping @Sendable (UInt64) -> Void) async throws {
    // The digest names a file on this device, so it must be a digest and nothing else.
    let digest = file.sha256.lowercased()
    guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else { throw URLError(.badServerResponse) }
    let partial = try ICubeNearbyLibrary.stagingFolder().appendingPathComponent(digest + ".part")
    try await connection.download(file, key: key, token: token, staging: partial, source: .library, progress: progress)
    try FileManager.default.moveItem(at: partial, to: staging)
  }
}
