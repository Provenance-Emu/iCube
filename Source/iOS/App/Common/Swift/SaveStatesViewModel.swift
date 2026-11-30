import Foundation
import UIKit

@MainActor
final class SaveStatesViewModel: ObservableObject {
  @Published var states: [SaveStateInfo] = []
  @Published var grouped: [(gameID: String, states: [SaveStateInfo])] = []
  @Published var thumbnails: [UUID: UIImage] = [:]

  private var refreshGeneration = 0
  private let provider: SaveStateProviding
  private let isCurrentBootModded: () -> Bool

  init(provider: SaveStateProviding? = FilesystemSaveStateProvider(),
       isCurrentBootModded: @escaping () -> Bool = { ModdedBoot.isCurrentBootModded }) {
    self.provider = provider ?? FilesystemSaveStateProvider()
    self.isCurrentBootModded = isCurrentBootModded
  }

  /// A modded boot shares its base game's ID, and so its `{GameID}.auto`, but must never load or offer it
  /// (see `ModdedBoot`), so the "Continue" state is left out of the lists while one is running.
  private func visible(_ items: [SaveStateInfo]) -> [SaveStateInfo] {
    isCurrentBootModded() ? items.filter { !$0.isAuto } : items
  }

  func load(gameID: String) async {
    refreshGeneration += 1
    let generation = refreshGeneration
    let items = visible(await provider.states(for: gameID))
    guard generation == refreshGeneration, !Task.isCancelled else { return }
    states = items
    await preloadThumbnails(for: items, generation: generation)
  }

  func loadAll() async {
    refreshGeneration += 1
    let generation = refreshGeneration
    let dict = await provider.statesGroupedByGame().mapValues(visible)
    guard generation == refreshGeneration, !Task.isCancelled else { return }
    // Sort groups by most recent state date
    let sorted = dict.map { key, value in (key, value) }.sorted { a, b in
      let ad = a.1.first?.modifiedAt ?? a.1.first?.createdAt ?? .distantPast
      let bd = b.1.first?.modifiedAt ?? b.1.first?.createdAt ?? .distantPast
      return ad > bd
    }
    grouped = sorted
    // Optionally preload a few thumbnails from each group
    let top = sorted.flatMap { $0.1.prefix(3) }
    await preloadThumbnails(for: Array(top), generation: generation)
  }

  func delete(state: SaveStateInfo, inGameID: String? = nil) {
    do {
      try provider.delete(state: state)
      // Update single-game list if applicable
      if let gid = inGameID {
        states.removeAll { $0.id == state.id }
        thumbnails[state.id] = nil
        // Also update grouped cache for that game if it exists
        if let idx = grouped.firstIndex(where: { $0.gameID == gid }) {
          var arr = grouped[idx].states
          arr.removeAll { $0.id == state.id }
          grouped[idx].states = arr
        }
      } else {
        // Update grouped list
        for i in grouped.indices {
          grouped[i].states.removeAll { $0.id == state.id }
        }
      }
    } catch {
      // TODO: surface error to UI if needed
    }
  }

  func rename(state: SaveStateInfo, to title: String, inGameID gameID: String?) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    do {
      try provider.rename(state: state, to: trimmed)
    } catch {
      return
    }
    // Reload so the new label is reflected (SaveStateInfo fields are immutable).
    if let gameID {
      await load(gameID: gameID)
    } else {
      await loadAll()
    }
  }

  private func preloadThumbnails(for items: [SaveStateInfo], generation: Int) async {
    // A filesystem scan creates fresh state IDs. Release the previous scan's decoded images.
    guard generation == refreshGeneration, !Task.isCancelled else { return }
    thumbnails.removeAll()
    for item in items {
      let image = await provider.thumbnail(for: item)
      guard generation == refreshGeneration, !Task.isCancelled else { return }
      if let image { thumbnails[item.id] = image }
    }
  }
}
