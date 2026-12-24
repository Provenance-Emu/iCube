// Copyright 2024 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
#if os(iOS)
import UIKit
#endif

/// Process permission persists after a debugger leaves. TXM also needs a live broker
/// at boot until the region has been authorized for the lifetime of this process.
enum JITReadiness: String {
  case unavailable, notAcquired, blocked, needsDebugger, pendingBoot, ready

  init(supported: Bool, acquired: Bool, txm: Bool, authorized: Bool, attached: Bool, blocked: Bool) {
    if !supported { self = .unavailable }
    else if txm, !authorized, blocked { self = .blocked }
    else if !acquired { self = .notAcquired }
    else if !txm || authorized { self = .ready }
    else { self = attached ? .pendingBoot : .needsDebugger }
  }
}

/// Only foreground observations spend the five-second attachment budget.
struct StikDebugVerification {
  enum Result: Equatable { case waiting, unconfirmed, blocked, pendingBoot, ready }

  private var remainingSamples = 11 // Immediate read plus ten half-second intervals.

  mutating func sample(_ status: JITReadiness?) -> Result {
    switch status {
    case .ready: return .ready
    case .pendingBoot: return .pendingBoot
    case .blocked: return .blocked
    case .unavailable, .notAcquired, .needsDebugger: remainingSamples -= 1
    case nil: break // Inactive. Do not spend the foreground budget.
    }
    return remainingSamples <= 0 ? .unconfirmed : .waiting
  }
}

/// A request targets this running process and selects StikDebug's own universal.js.
enum StikDebugLauncher {
  /// Host hint for guidance and diagnostics only. Never collect the path or infer permissions.
  static var isLiveContainer: Bool {
    #if os(iOS) && !targetEnvironment(macCatalyst)
    return getenv("LC_HOME_PATH") != nil
    #else
    return false
    #endif
  }

  static let handoffFinished = Notification.Name("ICubeStikDebugHandoffFinished")

  /// StikDebug's primary custom URL scheme. The app also registers the legacy `stikjit` scheme.
  private static let scheme = "stikdebug"

  /// StikDebug's own bundled TXM broker script. Not ours: see makeEnableJITURL for why we stopped
  /// shipping `icube.js` through the URL.
  private static let brokerScript = "universal.js"

  /// True when StikDebug is installed and reachable via its URL scheme. Always false on tvOS.
  static var isStikDebugInstalled: Bool {
    #if os(iOS)
    guard let url = URL(string: "\(scheme)://") else { return false }
    return UIApplication.shared.canOpenURL(url)
    #else
    return false
    #endif
  }

  /// A true return means a request was submitted. Neither canOpenURL nor open verifies JIT.
  @MainActor
  @discardableResult
  static func enableJIT() -> Bool {
    #if os(iOS)
    guard verification == nil else {
      // The Settings action can be tapped again before the first check completes.
      // This is progress, not a second handoffFinished event.
      NotificationCenter.default.post(name: Notification.Name("DOLShowSnackbar"), object: nil,
                                      userInfo: ["text": checkingMessage])
      return false
    }
    let manager = JitManager.shared()
    if manager.deviceHasTxm, !manager.txmAuthorized, manager.txmHandshakeBlocked {
      finish("blocked", message: L("Use Retry JIT Authorization in Debug settings before starting a game."))
      return false
    }
    guard manager.jitSupported, let bundleID = Bundle.main.bundleIdentifier,
          let url = makeEnableJITURL(bundleID: bundleID),
          UIApplication.shared.canOpenURL(url) else {
      finish("unavailable", message: L("StikDebug is unavailable."))
      return false
    }
    SentryTelemetryService.recordJitStep(
      "StikDebug hand-off", data: ["cookie_was_set": manager.txmHandshakeBlocked, "livecontainer": isLiveContainer])
    verification = Task {
      defer { verification = nil }
      guard await UIApplication.shared.open(url, options: [:]) else {
        finish("open_failed", message: L("Could not open StikDebug."))
        return
      }
      // Allow late attachment on return. Only observe the process, never start a game or
      // clear the interrupted-handshake marker from an asynchronous callback.
      var check = StikDebugVerification()
      while !Task.isCancelled {
        var status: JITReadiness?
        if UIApplication.shared.applicationState == .active {
          manager.recheckIfJitIsAcquired()
          status = JITReadiness(supported: manager.jitSupported, acquired: manager.acquiredJit,
                                txm: manager.deviceHasTxm, authorized: manager.txmAuthorized,
                                attached: manager.debuggerAttached, blocked: manager.txmHandshakeBlocked)
        }
        // A user may spend minutes in StikDebug. Suspend polling until UIKit reactivates us.
        if status == nil {
          for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) { break }
          continue
        }
        switch check.sample(status) {
        case .waiting:
          do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
        case .blocked:
          return finish("blocked", message: L("Use Retry JIT Authorization in Debug settings before starting a game."))
        case .pendingBoot:
          return finish("pendingBoot", message: L("Debugger attached. Open a game to authorize JIT."))
        case .ready:
          return finish("ready", message: L("JIT acquired."))
        case .unconfirmed:
          return finish("unconfirmed", message: isLiveContainer
            ? L("JIT unconfirmed. Check Launch with JIT in LiveContainer.")
            : L("JIT unconfirmed. Check StikDebug and try again."))
        }
      }
    }
    return true
    #else
    return false
    #endif
  }

  #if os(iOS)
  @MainActor private static var verification: Task<Void, Never>?

  static var checkingMessage: String { String(format: L("Checking %@…"), "StikDebug") }

  /// UIKit dismisses an alert on any enabled action. Keep the pending game prompt
  /// interactive without letting a second tap discard the boot during verification.
  @MainActor
  static func protectGamePrompt(_ alert: UIAlertController, action: UIAlertAction) {
    guard let verification else { return }
    showProgress(on: alert, action: action, until: verification)
  }

  @MainActor
  @discardableResult
  static func showProgress(on alert: UIAlertController, action: UIAlertAction,
                           until pending: Task<Void, Never>) -> Task<Void, Never> {
    let original = alert.message
    alert.message = checkingMessage
    action.isEnabled = false
    return Task { [weak alert, weak action] in
      await pending.value
      alert?.message = original
      action?.isEnabled = true
    }
  }

  @MainActor
  private static func finish(_ result: String, message: String) {
    SentryTelemetryService.recordJitStep("StikDebug result", data: ["result": result])
    NotificationCenter.default.post(name: handoffFinished, object: nil)
    NotificationCenter.default.post(name: Notification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": message])
  }
  #endif

  /// Builds `stikdebug://enable-jit?bundle-id=…&pid=…&script-name=universal.js`.
  ///
  /// `pid` is REQUIRED and its absence is not a soft failure. StikDebug's integration guide says
  /// to always send the bundle id together with the current pid: with a pid it calls
  /// `debugApp(withPID:)` and attaches to the process that is already running, and without one it
  /// falls back to `debugApp(withBundleID:)`, which goes through `process_control_launch_app()`
  /// and expects an integer pid back in the launch response. For an app that is ALREADY running --
  /// which iCube always is, since it is the thing opening the URL -- that path fails with
  /// `UnexpectedResponse("expected integer PID in launch app response")`.
  /// Same fix as intraducine/iridium#29.
  ///
  /// We ask for StikDebug's OWN bundled `universal.js` rather than shipping `icube.js` inline.
  /// Handing over a custom script meant base64-ing ~3.5 KB of JavaScript into a URL and hoping
  /// every layer between here and StikDebug's parser preserved it: the URL length, the encoding
  /// (their guide specifies standard base64, this shipped base64url), and StikDebug's own
  /// double-decode. Measured on an iPhone 16 Pro Max, iOS 26.6.2, that hand-off silently attached
  /// nothing -- iCube went away for ~65 s and came back with `debugger_attached = false` -- with
  /// no error the user could see. `universal.js` removes the entire transport: the URL is a few
  /// dozen bytes and the script is one StikDebug already trusts.
  ///
  /// It is protocol-compatible with us. `MemoryUtil_iOS_LuckTXM.cpp` leads with `brk #0x69`,
  /// which `universal.js` cleanly REJECTS by overwriting x0 without preparing the region (x0
  /// comes back as `0xcccccccc690000e0`, not the `0xE0000069` the script documents; see
  /// `TxmLegacyRejected`), and we then migrate to `brk #0xf00d` with x16 = 1 (CMD_PREPARE_REGION)
  /// and x16 = 0 (CMD_DETACH), which is exactly what that script implements.
  static func makeEnableJITURL(bundleID: String) -> URL? {
    let allowed = CharacterSet(charactersIn:
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
    let safeBundleID = bundleID.addingPercentEncoding(withAllowedCharacters: allowed) ?? bundleID
    return URL(string:
      "\(scheme)://enable-jit?bundle-id=\(safeBundleID)&pid=\(getpid())"
        + "&script-name=\(brokerScript)")
  }
}
