@preconcurrency import CoreSpotlight
import Foundation
import OSLog
import PVLibrarySnapshot

final class IndexRequestHandler: CSIndexExtensionRequestHandler {
  override func searchableIndex(_ index: CSSearchableIndex, reindexAllSearchableItemsWithAcknowledgementHandler done: @escaping () -> Void) {
    rebuild(index, ids: nil, done: done)
  }

  override func searchableIndex(_ index: CSSearchableIndex, reindexSearchableItemsWithIdentifiers identifiers: [String], acknowledgementHandler done: @escaping () -> Void) {
    rebuild(index, ids: Set(identifiers), done: done)
  }

  private func rebuild(_ index: CSSearchableIndex, ids: Set<String>?, done: @escaping () -> Void) {
    let load = LibrarySnapshotStore().loadWithOutcome()
    guard !load.outcome.isFailure else {
      Logger().error("Spotlight snapshot unavailable: \(String(describing: load.outcome), privacy: .public)")
      return done()
    }
    guard load.outcome == .loaded else { return done() }
    Task {
      // Core Spotlight requires one acknowledgement even when a write fails.
      defer { done() }
      let failed = await Self.submit(load.snapshot, to: index, ids: ids, removed: [])
      // The host may have replaced its snapshot during an asynchronous batch.
      // Reconcile once, without looping indefinitely during an active import.
      let current = LibrarySnapshotStore().loadWithOutcome()
      guard current.outcome == .loaded else {
        Logger().error("Spotlight could not verify the snapshot after indexing")
        return
      }
      let changed = current.snapshot.updatedAt != load.snapshot.updatedAt
      guard changed || !failed.isEmpty else { return }
      let retryIDs = changed ? ids : failed
      var removed = Set<String>()
      if changed, ids == nil {
        for key in load.snapshot.byGameID.keys where current.snapshot.byGameID[key] == nil {
          removed.insert("dios.game.\(key)")
        }
      }
      let remaining = await Self.submit(current.snapshot, to: index, ids: retryIDs, removed: removed)
      if !remaining.isEmpty {
        Logger().error("Spotlight reconciliation incomplete for \(remaining.count) games")
      }
    }
  }

  private static func submit(_ snapshot: LibrarySnapshot, to index: CSSearchableIndex, ids: Set<String>?, removed: Set<String>) async -> Set<String> {
    let rows = snapshot.byGameID.values.filter { ids?.contains("dios.game.\($0.id)") ?? true }
    let stale = removed.union(SpotlightSnapshotIndexer.removedIdentifiers(requested: ids, in: snapshot))
    var failed = Set<String>()
    if !stale.isEmpty {
      do {
        try await index.deleteSearchableItems(withIdentifiers: Array(stale))
      } catch {
        failed.formUnion(stale)
        Logger().error("Spotlight could not clear removed games, error code \((error as NSError).code)")
      }
    }
    // Limit in-flight metadata and artwork while rebuilding a large library.
    for start in stride(from: 0, to: rows.count, by: 32) {
      let end = min(start + 32, rows.count)
      let items = rows[start ..< end].map { SpotlightSnapshotIndexer.item(for: $0) }
      do {
        try await index.indexSearchableItems(items)
      } catch {
        failed.formUnion(items.map(\.uniqueIdentifier))
        Logger().error("Spotlight reindex failed at offset \(start), error code \((error as NSError).code)")
      }
    }
    return failed
  }
}
