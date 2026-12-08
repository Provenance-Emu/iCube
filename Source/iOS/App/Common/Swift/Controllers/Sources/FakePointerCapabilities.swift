// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

#if DEBUG
/// `-ICubeFakePointerCapabilities <value>` (DEBUG builds only): the hub's reader reports stand-in
/// devices on Wii Remote 1, so the Inputs rows can be screenshotted in the simulator, which has no
/// pads, no remote gyro and no paired phone. Nothing is written to a mapping while it is set.
///
/// - `pad-gyro`, `pad-touchpad`, `none`: a stand-in pad with that much.
/// - `remote-motion`: a plain pad and a Siri Remote that reports rotation.
/// - `remote`: a plain pad and a Siri Remote without motion.
/// - `phone`: a plain pad with a stand-in iPhone attached to it.
/// - `phone-player`: the stand-in iPhone holds Wii Remote 1 itself.
enum FakePointerCapabilities: String {
  case remoteMotion = "remote-motion"
  case remote
  case padGyro = "pad-gyro"
  case padTouchpad = "pad-touchpad"
  case phone
  case phonePlayer = "phone-player"
  case none

  static let launchArgument = "-ICubeFakePointerCapabilities"

  static let current: FakePointerCapabilities? = {
    let args = ProcessInfo.processInfo.arguments
    guard let index = args.firstIndex(of: launchArgument), args.indices.contains(index + 1) else { return nil }
    return FakePointerCapabilities(rawValue: args[index + 1])
  }()

  static let padQualifier = "MFi/9/Stand-in Controller"
  static let standInPhone = PhoneDevice(pid: "stand-in-phone", qualifier: "DSUClient/9/Stand-in iPhone", name: "Stand-in iPhone")

  /// What Wii Remote 1 reports while it has no device of its own (or the touchscreen).
  var slotQualifier: String { self == .phonePlayer ? Self.standInPhone.qualifier : Self.padQualifier }

  var siriRemoteHasMotion: Bool { self == .remoteMotion }

  var pads: [ConnectedPadState] {
    var pads: [ConnectedPadState] = []
    if self != .phonePlayer {
      var pad = ConnectedPadState(
        qualifier: Self.padQualifier, name: "Stand-in Controller", batteryPercent: nil, isCharging: false, playerLabel: "P1")
      pad.hasGyro = self == .padGyro
      pad.hasAccelerometer = self == .padGyro
      pad.hasTouchpad = self == .padTouchpad
      pads.append(pad)
    }
    if self == .remoteMotion || self == .remote {
      pads.append(ConnectedPadState(
        qualifier: "MFi/8/Siri Remote", name: "Siri Remote", batteryPercent: nil, isCharging: false, playerLabel: nil,
        isMenuRemote: true))
    }
    return pads
  }

  /// The stand-in phone and what it is to Wii Remote 1; nil for the values without one.
  var phone: (device: PhoneDevice, role: PhoneRole)? {
    switch self {
    case .phone: return (Self.standInPhone, .attached(toWiimote: 1))
    case .phonePlayer: return (Self.standInPhone, .player(wiimote: nil))
    case .remoteMotion, .remote, .padGyro, .padTouchpad, .none: return nil
    }
  }
}
#endif
