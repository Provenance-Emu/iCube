// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
//
// Detects a boot that never got past its resume/boot-into-state load, so the
// NEXT launch can decline the same auto-resume instead of re-entering the same
// hang forever (WS-1 item 1d/1c).
//
// Mirrors JitManager's TXM-handshake pattern exactly (kTXMHandshakeInFlightKey /
// beginTXMHandshake / noteTXMHandshakeResult / txmHandshakeBlocked in
// JitManager.m): persist a sticky marker in NSUserDefaults BEFORE the risky step
// (synchronized to disk immediately, since the step might hang or crash before
// anything else runs), and only clear it once something proves the step didn't
// take down the app. A marker still set at the next launch is proof the previous
// attempt never got that far.
//
// ObjC visibility: `@objc`/NSObject so TVEmulationBridge.mm (ObjC++) can call
// `[BootWatchdog clearOnStop]` when the player leaves the game, through the
// generated iCube-Swift.h.

import Foundation

@objc(BootWatchdog)
public final class BootWatchdog: NSObject {
  private static let inFlightKey = "ICubeBootWatchdogInFlight"

  /// What a boot-time load has reported so far.
  enum BootLoadEvent {
    /// The core's load returned and reported success. The game has not been seen running yet.
    case finished
    /// Emulated time advanced after the load.
    case alive
    /// The load returned, and emulated time then stood still.
    case stuck
    /// Nothing was loaded (refused, failed or skipped). The game booted fresh and runs.
    case notLoaded
  }

  private static let lock = NSLock()
  /// True from arming until the load returns, and again once the game is found frozen. While it is
  /// set, the player leaving the game does not show that the load was survived.
  private static var unsettled = false

  private static func setUnsettled(_ value: Bool) {
    lock.lock()
    unsettled = value
    lock.unlock()
  }

  static var isUnsettled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return unsettled
  }

  static func note(_ event: BootLoadEvent) {
    switch event {
    case .finished: setUnsettled(false)
    case .alive, .notLoaded: clear()
    case .stuck: setUnsettled(true)
    }
  }

  /// A clean exit. It clears the marker unless a boot-time load is still running or left the game
  /// frozen: the player can only leave such a game, and the next boot must not repeat the load.
  @objc public static func clearOnStop() {
    if !isUnsettled { clear() }
  }

  /// True at launch iff a previous boot attempt armed the watchdog and nothing
  /// ever cleared it — i.e. that attempt never confirmed it got past its resume
  /// (or boot-into-state) load, whether by hanging or by crashing outright.
  @objc public static var previousBootNeverCompleted: Bool {
    UserDefaults.standard.bool(forKey: inFlightKey)
  }

  /// Call immediately before issuing a resume/boot-into-state load — the step
  /// that has actually caused hangs (a bad auto-state). `synchronize()` so the
  /// marker reaches disk even if the process is about to hang or get killed.
  @objc public static func armBeforeBoot() {
    setUnsettled(true)
    let defaults = UserDefaults.standard
    defaults.set(true, forKey: inFlightKey)
    defaults.synchronize()
  }

  /// Call once the boot has been confirmed alive, or when nothing was loaded. A clean exit goes
  /// through `clearOnStop()`.
  @objc public static func clear() {
    setUnsettled(false)
    let defaults = UserDefaults.standard
    defaults.removeObject(forKey: inFlightKey)
    defaults.synchronize()
  }
}
