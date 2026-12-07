// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import UIKit

/// Starts library sharing at launch when the owner opted in, and starts the NFC tag-support check.
///
/// Continuity v2 runs its own listener, so this has no ordering dependency on the
/// web server.
final class ContinuityService: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    MainActor.assumeIsolated {
      ContinuityManager.shared.start()
    }
    // Tap-to-play tags: learn whether this device reads NFC before the library
    // asks, off the main thread (see `GameTagCenter.isAvailable`).
    GameTagCenter.resolveAvailability()
    return true
  }

  /// Close any live session on the way out. A session that outlives the app
  /// would leave a Bonjour record advertising a device that answers nothing.
  func applicationWillTerminate(_ application: UIApplication) {
    MainActor.assumeIsolated {
      _ = Task { await ContinuityManager.shared.stopServing() }
    }
  }
}
