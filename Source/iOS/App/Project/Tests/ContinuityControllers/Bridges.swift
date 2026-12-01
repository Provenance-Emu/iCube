import struct ContinuityKit.ContinuityV2AuthPeer
import Foundation
import PVContinuity

// Host-only substitutes for UIKit/ObjC application bridges. Protocol, crypto,
// HTTP-client, manifest, planning and file-transfer code comes from pinned PVContinuity.
@MainActor enum TVLibraryBridge {
  static func currentGames() -> [TVGameItem] { [] }
  static var registered: [String] = []
  static func rescanLocalAndFetchMetadata(_ completion: () -> Void) { completion() }
  static func updateLibrary(withRemotePaths paths: [String], fetchMetadata: Bool) { registered += paths }
}

@MainActor enum TVEmulationBridge {
  static func currentMediumGeneration() -> UInt64 { 1 }
  static func handoffMedium(gameID: String, filePath: String, platform: Int, discNumber: Int, revision: Int) -> NSNumber? { nil }
  static func currentSessionIdentifier() -> UInt64 { 1 }
  nonisolated static func saveStateFormatVersion() -> UInt32 { 193 }
  static var launched: [String] = []
  static func launchGame(atPath path: String) { launched.append(path) }
}

struct SaveStateCompletedSnapshot: Sendable {
  let filePath: String
  let gameID: String
  let sessionIdentifier: UInt64
}

@MainActor enum SaveStateService {
  static func saveSlotSnapshotAsync(_ slot: Int, expectedGameID: String?, expectedSessionIdentifier: UInt64?) async -> SaveStateCompletedSnapshot? { nil }

  static var pendingBootStatePath: String?
  static var skipResumeOnce = false
}

enum UserFolderUtil {
  nonisolated(unsafe) static var root = FileManager.default.temporaryDirectory
  static func getUserFolder() -> String { root.path }
}

func L(_ key: String) -> String { key }
@MainActor final class ContinuityManager {
  static let shared = ContinuityManager()
  func rememberHandoffHost(_ peer: ContinuityV2AuthPeer, libraryID: String) async throws {}
  var recordedHosts: [ContinuityPairingClient.PairingHandle] = []
  func rememberPairedHost(_ handle: ContinuityPairingClient.PairingHandle) async {
    recordedHosts.append(handle)
  }
}

struct TVGameItem {
  var isDemoItem = false
  var fileSize: UInt64 = 0
  var filePath = ""
  var gameID = "GALE01"
  var title = "Example"
  var platform = 0
  var discNumber = 0
  var revision = 0
}

struct ICubeLibraryQuery: LibraryQuerying {
  func resolveLocalGame(_ identity: GameIdentity) async -> LocalGameMatch? { nil }
}

// The catalog and controller logic run against an empty Dolphin library on macOS.
struct ICubeLibraryProvider: Sendable {
  func allEntries() async -> [ContinuityLibraryEntry] { [] }
  func artworkPNG(forKey key: String) async -> Data? { nil }
  func isExcludedFromSharing(key: String) async -> Bool { false }
  func gameFileDescriptor(forKey key: String) async -> FileDescriptor? { nil }
  func fileURL(for descriptor: FileDescriptor) async throws -> URL {
    try ContinuityPaths.validatedURL(forRelativePath: descriptor.relativePath)
  }
}

enum NearbyLibrariesModel {
  struct Peer {
    let advertisement: ContinuityAdvertisement?
    let catalog: (any RemoteGameCatalog)?
    func remoteCatalog() -> (any RemoteGameCatalog)? { catalog }
  }
}

@MainActor final class RemoteGameDownloads {
  static let shared = RemoteGameDownloads()
  func copy(_ entry: ContinuityLibraryEntry, from library: any RemoteGameCatalog,
            progress: @escaping @MainActor @Sendable (PullProgress) -> Void) async throws -> [URL] {
    try await library.copy(entry) { value in Task { @MainActor in progress(value) } }
  }
}
