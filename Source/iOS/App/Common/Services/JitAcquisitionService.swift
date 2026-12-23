// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

class JitAcquisitionService: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    LaunchSurvivalReporter.markPhase(.jit)
    let manager = JitManager.shared()

    manager.recheckIfJitIsAcquired()

    if !manager.acquiredJit {
      // ptrace cannot deliver JIT without get-task-allow (recheckIfJitIsAcquired returns early when !jitSupported),
      // so a normal store install never calls the private SecTask functions behind it.
      if manager.jitSupported {
        manager.acquireJitByPTrace()
      }

      #if NONJAILBROKEN || APPSTORE
      manager.acquireJitByAltServer()
      #endif
    }

    if StikDebugLauncher.isLiveContainer {
      SentryTelemetryService.recordJitStep("LiveContainer launch", data: [
        "supported": manager.jitSupported, "acquired": manager.acquiredJit,
        "attached": manager.debuggerAttached, "txm": manager.deviceHasTxm,
        "blocked": manager.txmHandshakeBlocked,
      ])
    }
    LaunchSurvivalReporter.markPhase(.afterJit)
    return true
  }

  /// StikDebug (and other enablers) attach after launch, via the URL hand-off or on
  /// their own; a fresh read keeps Settings and the boot-time prompt truthful.
  func applicationDidBecomeActive(_ application: UIApplication) {
    LaunchSurvivalReporter.markPhase(.active)
    JitManager.shared().recheckIfJitIsAcquired()
  }
}
