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
    let games = load.snapshot.byGameID.values
    let rows = games.filter { ids?.contains("dios.game.\($0.id)") ?? true }
    // Limit in-flight metadata and artwork while rebuilding a large library.
    Task {
      defer { done() }
      for start in stride(from: 0, to: rows.count, by: 32) {
        let end = min(start + 32, rows.count)
        let items = rows[start ..< end].map { SpotlightSnapshotIndexer.item(for: $0) }
        do {
          try await index.indexSearchableItems(items)
        } catch {
          // Retry once, then continue so a failed batch cannot starve later games.
          do {
            try await index.indexSearchableItems(items)
          } catch {
            Logger().error("Spotlight reindex skipped batch at offset \(start), error code \((error as NSError).code)")
          }
        }
      }
    }
  }
}
