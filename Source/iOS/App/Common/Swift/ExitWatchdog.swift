// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Observation
import os
import SkinKitWidgets
import UIKit

/// The way out of a game that will not stop.
///
/// Leaving a game waits for the core to tear down: the session ends on
/// `DOLEmulationDidEndNotification`. A core whose CPU thread is wedged, typically a boot that hung,
/// never gets there, and Dolphin cannot boot again in the same process. So once the user has asked to
/// leave, `timeout` without the session ending offers to close iCube. It is offered, not forced: a
/// slow save can still finish, and Keep Waiting starts the wait again.
@MainActor
@Observable
final class ExitWatchdog {
  static let shared = ExitWatchdog()

  /// Longer than a normal Save & Quit, shorter than anyone waits before force-quitting.
  static let timeout: Duration = .seconds(8)

  // Controller callbacks can arrive off the main actor. Reject the press before
  // coalescing, even if a failed save disarms us before the UI callback runs.
  private nonisolated static let menuBlock = OSAllocatedUnfairLock(initialState: false)
  nonisolated static var blocksMenuRequest: Bool { menuBlock.withLock { $0 } }

  var isArmed: Bool { pending != nil || alert != nil }
  private var pending: Task<Void, Never>?
  private var alert: UIAlertController?
  private var saveFinishedAt: TimeInterval?
  private var sessionEndToken: UUID?

  /// The user asked to leave the running game. Does nothing when no game session is active.
  func arm() {
    guard EmulationState.shared.isActive else { return }
    Self.menuBlock.withLock { $0 = true }
    if sessionEndToken == nil {
      EmulationState.shared.onBootReplacement = { [weak self] in self?.disarm() }
      sessionEndToken = EmulationState.shared.addTransitionHandler { [weak self] active in
        guard !active, let self else { return }
        if let saved = self.saveFinishedAt {
          NSLog("[UserStop] save complete to session end %.0f ms", (ProcessInfo.processInfo.systemUptime - saved) * 1000)
        }
        self.disarm()
      }
    }
    pending?.cancel()
    pending = Task { [weak self] in
      try? await Task.sleep(for: Self.timeout)
      guard !Task.isCancelled else { return }
      self?.offerToClose()
    }
    DOLSentryTelemetryBridge.recordExitStage(.watchdogArmed)
  }

  /// Includes resume-file finalization, host queue wait and core teardown.
  func didSave(at uptime: TimeInterval) {
    guard isArmed else { return }
    saveFinishedAt = uptime
  }

  /// The game ended, or a prompt handed the decision back to the user.
  func disarm() {
    Self.menuBlock.withLock { $0 = false }
    saveFinishedAt = nil
    pending?.cancel()
    pending = nil
    alert?.dismiss(animated: true)
    alert = nil
  }

  private func offerToClose() {
    defer {
      if !isArmed { Self.menuBlock.withLock { $0 = false } }
    }
    pending = nil
    guard EmulationState.shared.isActive, alert == nil else { return }
    // A scene transition can temporarily leave us without a presenter. Keep a
    // single timer alive so a queued stop cannot strand the user behind the lock.
    guard let host = Self.topViewController(), host.viewIfLoaded?.window != nil,
          !host.isBeingDismissed, host.presentedViewController == nil else {
      arm()
      return
    }
    NSLog("[UserStop] the game did not stop within %d s; offering to close iCube",
          Int(Self.timeout.components.seconds))
    let bootID = EmulationState.shared.bootID
    let sampleShutdown = {
      guard EmulationState.shared.bootID == bootID else { return }
      TVEmulationBridge.recordShutdownStage(forBootID: bootID)
    }
    let alert = UIAlertController(
      title: L("Game Not Responding"),
      message: L("The game didn't stop. Close iCube to get back to your library. Nothing more will be saved."),
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: L("Keep Waiting"), style: .cancel) { [weak self] _ in
      DOLSentryTelemetryBridge.recordExitStage(.keepWaiting)
      self?.alert = nil
      self?.arm()
    })
    alert.addAction(UIAlertAction(title: L("Close iCube"), style: .destructive) { _ in
      sampleShutdown()
      DOLSentryTelemetryBridge.recordExitStage(.closeSelected)
      NSLog("[UserStop] closing iCube: the game never stopped")
      // exit() runs ExitWithoutStaticDestructors (DolphinCoreService), which gives the final writes a
      // deadline and then _exits, so a wedged core cannot hold the process open.
      exit(0)
    })
    alert.applyConsoleTint(ConsoleStyle(preference: UserDefaults.standard.string(forKey: PauseTileStyle.key) ?? ""))
    host.present(alert, animated: true) {
      sampleShutdown()
      DOLSentryTelemetryBridge.recordExitStage(.timeoutPresented)
    }
    self.alert = alert
  }

  private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    guard let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first,
          var top = window.rootViewController else { return nil }
    while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
    return top
  }
}
