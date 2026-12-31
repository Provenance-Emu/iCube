import Foundation
import PVLibrarySnapshot
#if !os(tvOS)
import CoreSpotlight
import UniformTypeIdentifiers
#endif

/// Indexes snapshot games in Spotlight after every snapshot write (`LibrarySnapshotWriter`, via
/// `EcosystemSurfaceRefresher`). A plain `enum` rather than a member of `SpotlightIndexService`
/// in the app: that class subclasses `UIResponder`, which this SDK annotates `@MainActor` as a whole
/// (every member, including extension members, inherits the isolation) — so anything added there
/// cannot run off the main thread. This indexer only touches `Sendable` snapshot data and
/// `CSSearchableIndex` (thread-safe by design), and its caller already runs off the main thread
/// inside `Task.detached`, so it deliberately isn't main-actor bound.
///
/// Distinct data source from `SpotlightIndexService.indexAllGames()` (which walks
/// `TVLibraryBridge` on launch and library-change notifications) but writes the same
/// `dios.game.<id>` / `dios.games` identifiers, so `scene(_:continue:)` handles items from either.
enum SpotlightSnapshotIndexer {
  static func indexSnapshotGames(_ snapshot: LibrarySnapshot) {
    #if !os(tvOS)
    CSSearchableIndex.default().indexSearchableItems(searchableItems(from: snapshot), completionHandler: nil)
    #endif
  }

  #if !os(tvOS)
  /// Only reconcile this app’s game identifiers against a successfully loaded snapshot.
  static func removedIdentifiers(requested: Set<String>?, in snapshot: LibrarySnapshot) -> [String] {
    guard let requested else { return [] }
    let prefix = "dios.game."
    return requested.compactMap { identifier in
      guard identifier.hasPrefix(prefix), identifier.count > prefix.count else { return nil }
      return snapshot.byGameID[String(identifier.dropFirst(prefix.count))] == nil ? identifier : nil
    }
  }

  /// Pure item construction, split out for unit testing.
  static func searchableItems(from snapshot: LibrarySnapshot) -> [CSSearchableItem] {
    let discType = UTType("me.oatmealdome.dolphinios.generic-software") ?? .data
    return snapshot.byGameID.values.map { item(for: $0, discType: discType) }
  }

  static func item(for game: LibrarySnapshotGame, discType: UTType = UTType("me.oatmealdome.dolphinios.generic-software") ?? .data) -> CSSearchableItem {
    let attr = CSSearchableItemAttributeSet(contentType: discType)
    attr.title = game.title
    var lines: [String] = [game.icubePlatform.displayName]
    if let region = game.region, !region.isEmpty { lines.append(region) }
    if let gametdbID = game.gametdbID, !gametdbID.isEmpty { lines.append(gametdbID) }
    attr.contentDescription = lines.joined(separator: " • ")
    if let coverURL = game.coverURL, let data = try? Data(contentsOf: coverURL) {
      attr.thumbnailData = data
    }
    return CSSearchableItem(uniqueIdentifier: "dios.game.\(game.id)", domainIdentifier: "dios.games", attributeSet: attr)
  }
  #endif
}
