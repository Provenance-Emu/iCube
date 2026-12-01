import Foundation
import UIKit

@MainActor
final class SaveStatesViewModel: ObservableObject {
  @Published var states: [SaveStateInfo] = []
  @Published var grouped: [(gameID: String, states: [SaveStateInfo])] = []
  @Published var thumbnails: [UUID: UIImage] = [:]

  @Published private(set) var editError: String?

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
    thumbnails.removeAll()
  }

  func thumbnail(for state: SaveStateInfo) async -> UIImage? {
    await provider.thumbnail(for: state)
  }

  func delete(state: SaveStateInfo, inGameID: String? = nil) {
    editError = nil
    do {
      try provider.delete(state: state)
      let deleted = states.filter { $0.path == state.path }
        + grouped.flatMap { $0.states.filter { $0.path == state.path } }
      for item in deleted { thumbnails[item.id] = nil }
      thumbnails[state.id] = nil
      states.removeAll { $0.path == state.path }
      for index in grouped.indices {
        grouped[index].states.removeAll { $0.path == state.path }
      }
    } catch {
      editError = String(format: L("Could not delete “%@”. %@"), state.displayName, error.localizedDescription)
    }
  }

  func beginRename() {
    editError = nil
  }

  func rename(state: SaveStateInfo, to title: String, inGameID gameID: String?) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    editError = nil
    guard !trimmed.isEmpty else { return }
    do {
      try provider.rename(state: state, to: trimmed)
    } catch {
      editError = String(format: L("Could not rename “%@”. %@"), state.displayName, error.localizedDescription)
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
      if let image, states.contains(where: { $0.id == item.id }) ||
        grouped.contains(where: { $0.states.contains(where: { $0.id == item.id }) }) {
        thumbnails[item.id] = image
      }
    }
  }
}
