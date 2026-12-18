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

  static func launch(gameID: String) {
    guard !gameID.isEmpty else { return }
    pending?.cancel()
    guard EmulationState.shared.isActive || TVEmulationBridge.isRunning() else {
      post(gameID)
      return
    }
    let replacingStartup = !canStopForReplacement
    pending = Task { @MainActor in
      var startupDeadline: Date?
      var stopDeadline: Date?
      while EmulationState.shared.isActive || TVEmulationBridge.isRunning() {
        guard !Task.isCancelled else { return }
        // Only a boot still in Starting counts, timed from when Starting is first seen; boot
        // preparation before it and a shutdown already under way keep waiting.
        if stopDeadline == nil, TVEmulationBridge.isRunning(), !canStopForReplacement {
          if let startupDeadline {
            if Date() >= startupDeadline {
              fileLog.error("[Launch] session did not finish starting within \(Double(startupTimeout), format: .fixed(precision: 0))s")
              return
            }
          } else {
            startupDeadline = Date().addingTimeInterval(startupTimeout)
          }
        }
        if let stopDeadline, Date() >= stopDeadline {
          fileLog.error("[Launch] session did not end within \(Double(stopTimeout), format: .fixed(precision: 0))s")
          return
        }
        if stopDeadline == nil, canStopForReplacement {
          stopDeadline = Date().addingTimeInterval(stopTimeout)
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
  let item: TVGameItem
  var waitsForStartup: Bool
  var sessionEnded = false

  func destination(outgoingScreenPresented: Bool) -> TVGameItem? {
    sessionEnded && !outgoingScreenPresented ? item : nil
  }
}
