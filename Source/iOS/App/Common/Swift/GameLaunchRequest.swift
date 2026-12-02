// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Boots a game by id from outside the library UI (Top Shelf, URL). If a game is
/// running it is stopped first; the library remounts and its
/// `DOLLaunchGameByGameID` observer performs the actual boot.
@MainActor
enum GameLaunchRequest {
  private static let pollInterval: TimeInterval = 0.25
  private static let stopTimeout: TimeInterval = 10
  private static let remountDelay: TimeInterval = 0.5

  private static var pending: Task<Void, Never>?

  static func launch(gameID: String) {
    guard !gameID.isEmpty else { return }
    pending?.cancel()
    guard EmulationState.shared.isActive || TVEmulationBridge.isRunning() else {
      post(gameID)
      return
    }
    let replacingStartup = !TVEmulationBridge.isRunning()
    pending = Task { @MainActor in
      let deadline = Date().addingTimeInterval(stopTimeout)
      var requestedStop = false
      while EmulationState.shared.isActive || TVEmulationBridge.isRunning() {
        guard !Task.isCancelled else { return }
        guard Date() < deadline else {
          NSLog("[Launch] session did not end within %.0fs", stopTimeout)
          return
        }
        if !requestedStop, TVEmulationBridge.isRunning() {
          requestedStop = true
          if replacingStartup {
            TVEmulationBridge.stopWithoutSaving()
          } else {
            TVEmulationBridge.stop()
          }
        }
        try? await Task.sleep(for: .seconds(pollInterval))
      }
      try? await Task.sleep(for: .seconds(remountDelay))
      guard !Task.isCancelled else { return }
      post(gameID)
    }
  }

  private static func post(_ gameID: String) {
    NotificationCenter.default.post(name: NSNotification.Name("DOLLaunchGameByGameID"), object: nil, userInfo: ["gameID": gameID])
  }
}

/// A replacement belongs to the exact selected file (two variants can share a game ID).
/// The previous core and its navigation destination can finish in either order.
struct PendingGameReplacement {
  let item: TVGameItem
  var waitsForStartup: Bool
  var sessionEnded = false

  func destination(outgoingScreenPresented: Bool) -> TVGameItem? {
    sessionEnded && !outgoingScreenPresented ? item : nil
  }
}
