// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import PVContinuity
import UIKit

/// Connects the foreground mirror scheduler to paired Continuity v2 devices and verified imports.
@MainActor
final class NearbyLibraryMirrorService: ObservableObject {
  @Published private(set) var state: NearbyLibraryMirror.State = .disabled
  @Published private(set) var enabledPeerIDs = Set<String>()
  @Published private(set) var progress: PullProgress?
  private static let preferenceKey = "icube.nearbyLibraryMirror.peerIDs"
  /// Files each mirrored entry was placed as, by "peer id|entry key", so an entry the library can't match by game
  /// id isn't downloaded again on every pass.
  private static let copiesKey = "icube.nearbyLibraryMirror.copies"
  private weak var manager: ContinuityManager?
  private let defaults: UserDefaults
  private var scheduler: NearbyLibraryMirror!
  private var active = UIApplication.shared.applicationState == .active
  private var controller: ContinuityLibraryBrowseController?
  private var controllerPeerID: String?
  private var entries: [String: [String: ContinuityLibraryEntry]] = [:]
  private var observation: AnyCancellable?
  private var observers: [NSObjectProtocol] = []
  private var restored = false
  /// Automatic copying is the Plus feature in App Store builds; every other build has it on.
  private var plusActive = SharedPlusEntitlement.shared.access == .active

  init(manager: ContinuityManager, defaults: UserDefaults = .standard) {
    self.manager = manager
    self.defaults = defaults
    scheduler = NearbyLibraryMirror(
      catalog: { [weak self] peer in try await self?.catalog(peer) ?? [] },
      copy: { [weak self] peer, entry in
        guard let self else { throw CancellationError() }
        try await self.copy(peer, entry: entry)
      },
      cancel: { [weak self] in self?.controller?.cancel() },
      isTrusted: { [weak manager] id in manager?.libraryPeers.contains { $0.id == id } == true },
      isDiscovered: { [weak self] id in self?.device(for: id) != nil },
      isActive: { [weak self] in self?.active == true },
      isEmulating: { EmulationState.shared.isActive || SyncLocalIOGate.shared.isEmulating },
      isPresent: { [weak self] peer, entry in self?.isInLibrary(peer: peer, entry: entry) == true },
      isEntitled: { SharedPlusEntitlement.shared.access == .active }
    )
    scheduler.onChange = { [weak self] in self?.publish() }
    for (name, foreground) in [(UIApplication.didBecomeActiveNotification, true),
                               (UIApplication.willResignActiveNotification, false)] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.active = foreground
          self?.environmentChanged()
        }
      })
    }
    observers.append(NotificationCenter.default.addObserver(
      forName: .sharedPlusEntitlementDidChange, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        // The notification also fires on a timer, so act only on a real change.
        let active = SharedPlusEntitlement.shared.access == .active
        guard let self, active != self.plusActive else { return }
        self.plusActive = active
        self.environmentChanged()
      }
    })
    EmulationState.shared.addTransitionHandler { [weak self] _ in self?.environmentChanged() }
    environmentChanged()
  }

  deinit {
    for token in observers { NotificationCenter.default.removeObserver(token) }
  }

  func setEnabled(_ enabled: Bool, for peerID: String) {
    scheduler.setEnabled(enabled, for: peerID)
  }

  func retry() { scheduler.retry() }

  func disableAll() {
    for id in scheduler.enabledPeerIDs { scheduler.setEnabled(false, for: id) }
  }

  func environmentChanged() {
    guard let manager, manager.hasLoadedTrustedPeers else { return }
    if !restored {
      restored = true
      for id in defaults.stringArray(forKey: Self.preferenceKey) ?? [] {
        scheduler.setEnabled(true, for: manager.v2PeerID(forStoredID: id))
      }
    }
    scheduler.environmentChanged()
    publish()
  }

  func peerName(_ id: String) -> String {
    device(for: id)?.name ?? manager?.libraryPeers.first { $0.id == id }?.name ?? id
  }

  func entryName(peer: String, entry: String) -> String {
    entries[peer]?[entry]?.game.displayName ?? entry
  }

  private func publish() {
    state = scheduler.state
    enabledPeerIDs = scheduler.enabledPeerIDs
    defaults.set(enabledPeerIDs.sorted(), forKey: Self.preferenceKey)
    manager?.setMirrorBrowsingRequired(
      !enabledPeerIDs.isEmpty && active && SharedPlusEntitlement.shared.access == .active)
    if case .copying = state {} else { progress = nil }
  }

  /// Mirror sources are paired devices, by Continuity v2 peer id; iCube's own library wins over another app's.
  private func device(for peerID: String) -> ICubeNearbyDevice? {
    let devices = manager?.browsePeers.filter { $0.record.peerID == peerID } ?? []
    return devices.first(where: \.isICube) ?? devices.first
  }

  private func catalog(_ peerID: String) async throws -> [NearbyLibraryMirror.Entry] {
    guard let device = device(for: peerID) else { throw CancellationError() }
    // This instance is separate from a user's manual browse/copy operation.
    let browser = ContinuityLibraryBrowseController()
    controller = browser
    controllerPeerID = peerID
    observation = browser.$phase.sink { [weak self] phase in
      MainActor.assumeIsolated {
        if case .copying(_, let progress) = phase { self?.progress = progress }
      }
    }
    await browser.load(device: device, allowsPairing: false)
    try Task.checkCancellation()
    guard case .browsing(let catalog) = browser.phase, browser.canCopy else {
      let phase = browser.phase
      browser.cancel()
      throw failure(for: phase)
    }
    entries[peerID] = Dictionary(catalog.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    return catalog.map { .init(id: $0.key) }
  }

  private func copy(_ peerID: String, entry: NearbyLibraryMirror.Entry) async throws {
    guard controllerPeerID == peerID, let controller, let item = entries[peerID]?[entry.id] else {
      throw CancellationError()
    }
    await controller.copy(item)
    try Task.checkCancellation()
    guard case .copied = controller.phase, !controller.copiedFileURLs.isEmpty else {
      throw failure(for: controller.phase)
    }
    var copies = defaults.dictionary(forKey: Self.copiesKey) as? [String: [String]] ?? [:]
    copies[Self.copyKey(peer: peerID, entry: entry.id)] = controller.copiedFileURLs.map(Self.storedPath)
    defaults.set(copies, forKey: Self.copiesKey)
  }

  private static func copyKey(peer: String, entry: String) -> String { peer + "|" + entry }

  /// Paths under the user root are stored relative to it: iOS can move the app's container on an update.
  private static func storedPath(_ url: URL) -> String {
    let root = ContinuityPaths.userRoot.standardizedFileURL.path + "/"
    let path = url.standardizedFileURL.path
    return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
  }

  private static func resolvedPath(_ stored: String) -> String {
    stored.hasPrefix("/") ? stored : ContinuityPaths.userRoot.appendingPathComponent(stored).path
  }

  /// True while every file a mirror copy placed is still on disk.
  private func wasCopied(peer: String, entry: String) -> Bool {
    let copies = defaults.dictionary(forKey: Self.copiesKey) as? [String: [String]] ?? [:]
    guard let paths = copies[Self.copyKey(peer: peer, entry: entry)], !paths.isEmpty else { return false }
    return paths.allSatisfy { FileManager.default.fileExists(atPath: Self.resolvedPath($0)) }
  }

  /// A game counts as present when this mirror's earlier copy is still on disk, or when the library has the same
  /// disc: game id, disc number and revision.
  private func isInLibrary(peer: String, entry: NearbyLibraryMirror.Entry) -> Bool {
    if wasCopied(peer: peer, entry: entry.id) { return true }
    guard let game = entries[peer]?[entry.id]?.game, let gameID = game.gameID?.uppercased(), !gameID.isEmpty else { return false }
    return TVLibraryBridge.currentGames().contains { item in
      !item.isDemoItem && item.gameID.uppercased() == gameID && item.discNumber == (game.discNumber ?? 0) &&
        item.revision == (game.revision ?? 0) && item.existsLocally
    }
  }

  private func failure(for phase: ContinuityLibraryBrowseController.Phase) -> Error {
    let message: String
    switch phase {
    case .failed(let reason): message = reason
    case .awaitingPairing: message = L("Pair this device again in Nearby before enabling automatic copying.")
    case .browsing: message = L("This device lists its games but hasn't allowed this one to copy them.")
    default: message = L("The game could not be verified and added to this library.")
    }
    return NSError(domain: "iCube.NearbyLibraryMirror", code: 1,
                   userInfo: [NSLocalizedDescriptionKey: message])
  }
}

extension TVGameItem {
  /// True when the game's file is still on disk; a cached library entry can outlive its file.
  var existsLocally: Bool {
    if filePath.hasPrefix("/") { return FileManager.default.fileExists(atPath: filePath) }
    guard let url = URL(string: filePath), url.isFileURL else { return false }
    return FileManager.default.fileExists(atPath: url.path)
  }
}
