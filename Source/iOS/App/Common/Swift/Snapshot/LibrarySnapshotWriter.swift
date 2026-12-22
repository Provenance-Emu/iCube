// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import PVLibrarySnapshot
import UIKit

private let fileLog = ICubeLog.logger("LibrarySnapshotWriter")

#if os(tvOS)
import TVServices

#endif

/// Projects the core's game list into the App Group snapshot. Reads each item's own values on
/// the main actor (TVGameItem is main-thread); everything that touches a file, from the custom
/// metadata lookups to the encode and the cover mirror, runs on a utility task.
@MainActor
enum LibrarySnapshotWriter {
  /// `completion` runs on the main actor once the snapshot is saved (`true`) or the save failed
  /// (`false`), before the ecosystem surfaces are refreshed: the callers that care, the scheduler's
  /// held-write bookkeeping and its background task, need durability, not the refresh.
  static func writeNow(completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
    let sources = TVLibraryBridge.currentGames().filter { !$0.isDemoItem }.map(source(for:))
    let lastPlayed = LastPlayedStore.all()

    // The widget's Continue list. iOS only: tvOS has no widget.
    #if os(tvOS)
    let stateSavesURL: URL? = nil
    #else
    let stateSavesURL = DolphinPaths.stateSavesURL()
    #endif

    Task.detached(priority: .utility) {
      let projected = LibrarySnapshotProjection.project(sources, lastPlayed: lastPlayed, lookups: liveLookups())
      let games = projected.rows.map(game(for:))
      CoverMirror.mirror(projected.covers.map { CoverJob(gameID: $0.gameID, image: $0.cover) })
      let snapshot = LibrarySnapshot.build(from: games)
      if let stateSavesURL {
        // Before the snapshot, so the widget reload that follows the save reads both.
        let continues = ContinuesList.select(saves: SaveStateContinuesScanner.scan(root: stateSavesURL),
                                             knownGameIDs: Set(snapshot.byGameID.keys))
        ContinuesList.save(continues, to: ICubeSnapshot.appGroup.defaults)
      }
      let saved = LibrarySnapshotStore().save(snapshot)
      let counts = (games: snapshot.byGameID.count, recent: snapshot.recentlyPlayed.count, favorites: snapshot.favorites.count)
      fileLog.debug("[Snapshot] wrote \(counts.games) games (\(counts.recent) recent, \(counts.favorites) favorites) saved=\(saved)")
      if !saved { fileLog.error("[Snapshot] save failed") }
      if let completion { await completion(saved) }
      guard saved else { return }
      #if os(tvOS)
      TVTopShelfContentProvider.topShelfContentDidChange()
      #else
      await EcosystemSurfaceRefresher.refresh(with: snapshot)
      #endif
    }
  }

  /// No file I/O: `originalTitle`, `hasOriginalCoverArt` and `originalCoverImage` are the item's
  /// own values, where `title`, `hasCoverArt` and `coverImage` consult the metadata store.
  private static func source(for item: TVGameItem) -> LibrarySnapshotSource<UIImage> {
    LibrarySnapshotSource(
      gameID: item.gameID,
      originalTitle: item.originalTitle,
      filePath: item.filePath,
      platform: item.platform,
      discNumber: item.discNumber,
      revision: item.revision,
      gametdbID: item.gametdbID,
      countryName: item.countryName,
      isFavorite: item.isFavorite,
      hasOriginalCover: item.hasOriginalCoverArt,
      originalCover: item.originalCoverImage)
  }

  /// The lookups `TVGameItem.title`, `hasCoverArt` and `coverImage` make, by value so they can run
  /// off the main actor, and one read of the recorded import dates for the whole pass.
  private nonisolated static func liveLookups() -> LibrarySnapshotLookups<UIImage> {
    func key(_ source: LibrarySnapshotSource<UIImage>) -> LibraryMetadataService.ItemKey {
      LibraryMetadataService.ItemKey(gameID: source.gameID, discNumber: source.discNumber, revision: source.revision,
                                     platform: source.platform, filePath: source.filePath)
    }
    let addedDates = LibraryAddedDateStore.Resolver()
    return LibrarySnapshotLookups(
      customTitle: { LibraryMetadataService.customTitle(for: key($0)) },
      customCover: { LibraryMetadataService.customCover(for: key($0)) },
      addedDate: { addedDates.resolvedAddedDate(forPath: $0) })
  }

  private nonisolated static func game(for row: LibrarySnapshotRow) -> LibrarySnapshotGame {
    LibrarySnapshotGame(
      id: row.gameID,
      title: row.title,
      filePath: row.filePath,
      platform: LibraryPlatform(discIOPlatform: row.platform),
      gametdbID: row.gametdbID.isEmpty ? nil : row.gametdbID,
      region: row.countryName.isEmpty ? nil : row.countryName,
      lastPlayed: row.lastPlayed,
      isFavorite: row.isFavorite,
      dateAdded: row.dateAdded,
      coverFilename: row.hasCover ? LibrarySnapshotAppGroup.coverFilename(gameID: row.gameID) : nil)
  }
}
