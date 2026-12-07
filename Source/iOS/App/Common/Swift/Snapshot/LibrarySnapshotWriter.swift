// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import PVLibrarySnapshot

private let fileLog = ICubeLog.logger("LibrarySnapshotWriter")

#if os(tvOS)
import TVServices

#endif

/// Projects the core's game list into the App Group snapshot. Collects on the main
/// actor (TVGameItem is main-thread), encodes and mirrors on a utility task.
@MainActor
enum LibrarySnapshotWriter {
  /// `completion` runs on the main actor once the snapshot is saved (`true`) or the save failed
  /// (`false`), before the ecosystem surfaces are refreshed: the callers that care, the scheduler's
  /// held-write bookkeeping and its background task, need durability, not the refresh.
  static func writeNow(completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
    let items = TVLibraryBridge.currentGames().filter { !$0.isDemoItem }
    let lastPlayed = LastPlayedStore.all()
    var games: [LibrarySnapshotGame] = []
    var jobs: [CoverJob] = []
    games.reserveCapacity(items.count)

    for item in items {
      let gameID = item.gameID
      guard !gameID.isEmpty else { continue }
      let hasCover = item.hasCoverArt
      games.append(LibrarySnapshotGame(
        id: gameID,
        title: item.title,
        filePath: item.filePath,
        platform: LibraryPlatform(discIOPlatform: item.platform),
        gametdbID: item.gametdbID.isEmpty ? nil : item.gametdbID,
        region: item.countryName.isEmpty ? nil : item.countryName,
        lastPlayed: lastPlayed[gameID],
        isFavorite: item.isFavorite,
        dateAdded: LibraryAddedDateStore.resolvedAddedDate(forPath: item.filePath),
        coverFilename: hasCover ? LibrarySnapshotAppGroup.coverFilename(gameID: gameID) : nil))
      if hasCover { jobs.append(CoverJob(gameID: gameID, image: item.coverImage)) }
    }

    // The widget's Continue list. iOS only: tvOS has no widget.
    #if os(tvOS)
    let stateSavesURL: URL? = nil
    #else
    let stateSavesURL = DolphinPaths.stateSavesURL()
    #endif

    Task.detached(priority: .utility) {
      CoverMirror.mirror(jobs)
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
}
