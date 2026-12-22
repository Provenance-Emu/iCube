// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

private let fileLog = ICubeLog.logger("BrokenPipeSignal")

/// Ignores SIGPIPE for the whole process.
///
/// A write to a socket or pipe whose other end has closed raises SIGPIPE, and the default action
/// ends the process. The app's own sockets opt out one by one (`SO_NOSIGPIPE`, `F_SETNOSIGPIPE`),
/// but the system's do not: ICUBE-19G and ICUBE-17N died inside `DNSServiceBrowseInternal`, a
/// Bonjour browse writing to mDNSResponder's socket after the app came back to the foreground.
/// Ignored, the same write returns `EPIPE` to its caller.
///
/// `main()` calls `ignore()` before anything else runs. sentry-cocoa leaves an ignored signal
/// ignored when it installs its handlers (`SentryCrashMonitor_Signal.c` puts `SIG_IGN` back), and
/// the core's fault handler takes SIGSEGV and SIGBUS only; `ensureIgnored(after:)` checks both.
@objc(DOLBrokenPipeSignal)
final class BrokenPipeSignal: NSObject {
  @objc static func ignore() {
    signal(SIGPIPE, SIG_IGN)
  }

  /// Whether SIGPIPE's disposition is `SIG_IGN` right now.
  @objc static var isIgnored: Bool {
    var current = sigaction()
    guard sigaction(SIGPIPE, nil, &current) == 0 else { return false }
    // Compared as bits: `SIG_IGN` is the handler address 1, not a function that can be called.
    return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
      == unsafeBitCast(SIG_IGN, to: Int.self)
  }

  /// Checks that `step` left SIGPIPE ignored and ignores it again if it did not.
  /// Returns `false` when the disposition had to be put back.
  @discardableResult
  @objc static func ensureIgnored(after step: String) -> Bool {
    if isIgnored { return true }
    fileLog.error("SIGPIPE was no longer ignored after \(step); ignoring it again")
    ignore()
    return false
  }
}
