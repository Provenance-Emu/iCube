// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

private let fileLog = ICubeLog.logger("GameLaunchRequest")

/// Boots a game by id from outside the library UI (Top Shelf, URL). If a game is
/// running it is stopped first; the library remounts and its
/// `DOLLaunchGameByGameID` observer performs the actual boot.
@MainActor
enum GameLaunchRequest {
  private static let pollInterval: TimeInterval = 0.25
  private static let stopTimeout: TimeInterval = 10
  /// How long a boot may stay in Starting before the replacement gives up.
  private static let startupTimeout: TimeInterval = 30
  private static let remountDelay: TimeInterval = 0.5

  private static var pending: Task<Void, Never>?

  // isRunning() also includes Starting, before CPU initialization can safely accept a stop.
  static var canStopForReplacement: Bool {
    TVEmulationBridge.hasSessionStarted(TVEmulationBridge.currentSessionIdentifier())
  }

  /// Wait through preparation and teardown. Only time the interval the core spends in Starting.
  static func waitForReplacementStartup() async -> Bool {
    var deadline: ContinuousClock.Instant?
    while !canStopForReplacement {
      guard !Task.isCancelled else { return false }
      if TVEmulationBridge.isRunning() {
        let limit = deadline ?? .now.advanced(by: .seconds(startupTimeout))
        deadline = limit
        if ContinuousClock.now >= limit {
          fileLog.error("[Launch] session did not finish starting within \(Double(startupTimeout), format: .fixed(precision: 0))s")
          return false
        }
      } else {
        if !EmulationState.shared.isActive { break }
        deadline = nil
      }
      try? await Task.sleep(for: .seconds(pollInterval))
    }
    return !Task.isCancelled
  }

  static func launch(gameID: String) {
    guard !gameID.isEmpty else { return }
    pending?.cancel()
    guard EmulationState.shared.isActive || TVEmulationBridge.isRunning() else {
      post(gameID)
      return
    }
    let replacingStartup = !canStopForReplacement
    pending = Task { @MainActor in
      guard await waitForReplacementStartup() else { return }
      if canStopForReplacement {
        if replacingStartup {
          TVEmulationBridge.stopWithoutSaving()
        } else {
          TVEmulationBridge.stop()
        }
      }
      let stopDeadline = ContinuousClock.now.advanced(by: .seconds(stopTimeout))
      while EmulationState.shared.isActive || TVEmulationBridge.isRunning() {
        guard !Task.isCancelled else { return }
        if ContinuousClock.now >= stopDeadline {
          fileLog.error("[Launch] session did not end within \(Double(stopTimeout), format: .fixed(precision: 0))s")
          return
        }
        try? await Task.sleep(for: .seconds(pollInterval))
      }
      try? await Task.sleep(for: .seconds(remountDelay))
      guard !Task.isCancelled else { return }
      post(gameID)
    }
  }

  static let launchByGameIDName = NSNotification.Name("DOLLaunchGameByGameID")

  /// Boots the game once a newly opened window's library is listening.
  static func launchWhenLibraryAppears(gameID: String) {
    guard !gameID.isEmpty else { return }
    LibraryObserverQueue.enqueue(launchByGameIDName, userInfo: ["gameID": gameID])
  }

  private static func post(_ gameID: String) {
    NotificationCenter.default.post(name: launchByGameIDName, object: nil, userInfo: ["gameID": gameID])
  }
}

/// Library notifications asked for while no window shows the library, such as Open Recent or
/// Import Game from the Mac menu bar with every window closed. The library delivers them once its
/// observers are registered, instead of the caller guessing how long a new window takes to mount.
@MainActor
enum LibraryObserverQueue {
  /// A request older than this is dropped, so a window that never came up cannot fire it much later.
  static let expiry: TimeInterval = 15

  private struct Request {
    let name: Notification.Name
    let userInfo: [AnyHashable: Any]?
    let requestedAt: Date
  }

  private static var queued: [Request] = []

  static func enqueue(_ name: Notification.Name, userInfo: [AnyHashable: Any]? = nil, now: Date = Date()) {
    queued.append(Request(name: name, userInfo: userInfo, requestedAt: now))
  }

  /// Called by the library after it registers its observers. Returns the names it posted.
  @discardableResult
  static func flush(now: Date = Date(), center: NotificationCenter = .default) -> [Notification.Name] {
    let ready = queued.filter { now.timeIntervalSince($0.requestedAt) < expiry }
    queued.removeAll()
    for request in ready {
      center.post(name: request.name, object: nil, userInfo: request.userInfo)
    }
    return ready.map(\.name)
  }
}

/// A replacement belongs to the exact selected file (two variants can share a game ID).
/// The previous core and its navigation destination can finish in either order.
struct PendingGameReplacement {
  let id = UUID()
  let item: TVGameItem
  var waitsForStartup: Bool
  var sessionEnded = false

  var startupRequestID: UUID? { waitsForStartup ? id : nil }

  func destination(outgoingScreenPresented: Bool) -> TVGameItem? {
    sessionEnded && !outgoingScreenPresented ? item : nil
  }
}
