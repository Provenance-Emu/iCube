// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SkinKitWidgets
import UIKit

/// "Load anyway?" for a state from another disc revision or mod. Presented from whatever is on top, so
/// every load surface asks the same way. Anything but choosing to load answers no.
@MainActor
enum SaveStateMismatchPrompt {
  static func confirm(_ message: String) async -> Bool {
    guard let presenter = await presenter() else { return false }
    return await withCheckedContinuation { continuation in
      let answer = Answer(continuation)
      let alert = UIAlertController(title: L("Load this save state?"), message: message, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: L("Cancel"), style: .cancel) { _ in answer.give(false) })
      alert.addAction(UIAlertAction(title: L("Load Anyway"), style: .destructive) { _ in answer.give(true) })
      alert.applyConsoleTint(ConsoleStyle(preference: UserDefaults.standard.string(forKey: PauseTileStyle.key) ?? ""))
      presenter.present(alert, animated: true)
    }
  }

  /// Answers once. Only the alert's actions hold it, so an alert torn down with the screen under it
  /// releases it unanswered, which answers no.
  private final class Answer {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func give(_ load: Bool) {
      continuation?.resume(returning: load)
      continuation = nil
    }

    deinit { continuation?.resume(returning: false) }
  }

  /// The top view controller, once a sheet that is closing under the load has gone.
  private static func presenter() async -> UIViewController? {
    for _ in 0 ..< 30 {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      let active = scenes.first { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) }
      if var top = active?.windows.first(where: \.isKeyWindow)?.rootViewController {
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        if top.presentedViewController == nil, !top.isBeingPresented { return top }
      }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return nil
  }
}
