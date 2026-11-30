// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation

/// Shared, main-thread thermal warnings and a debounced recovery signal for expensive effects.
@MainActor
final class ThermalPressureMonitor: ObservableObject {
  static let shared = ThermalPressureMonitor()

  @Published private(set) var state: ProcessInfo.ThermalState
  @Published private(set) var reduceEffects = false

  private let cooldown: Duration
  private let readState: () -> ProcessInfo.ThermalState
  private var observer: AnyCancellable?
  private var recovery: Task<Void, Never>?

  init(center: NotificationCenter = .default, cooldown: Duration = .seconds(30),
       readState: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
    self.cooldown = cooldown
    self.readState = readState
    state = readState()
    observer = center.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.update(readState()) }
    update(readState())
  }

  private func update(_ current: ProcessInfo.ThermalState) {
    if current != state { state = current }
    switch current {
    case .fair, .nominal:
      guard reduceEffects, recovery == nil else { return }
      recovery = Task { [weak self, cooldown] in
        do { try await Task.sleep(for: cooldown) } catch { return }
        guard let self else { return }
        recovery = nil
        // Recheck the OS before restoring, including when waking from suspension.
        let latest = readState()
        if latest == .fair || latest == .nominal { reduceEffects = false }
        update(latest)
      }
    default:
      recovery?.cancel()
      recovery = nil
      if !reduceEffects { reduceEffects = true }
    }
  }
}
