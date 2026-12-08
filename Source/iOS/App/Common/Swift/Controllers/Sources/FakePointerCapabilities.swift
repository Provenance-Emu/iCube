// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

#if DEBUG
/// `-ICubeFakePointerCapabilities <remote-motion|pad-gyro|pad-touchpad|none>` (DEBUG builds only):
/// the hub's reader reports a stand-in pad on Wii Remote 1 with these capabilities, and
/// `remote-motion` adds a stand-in Siri Remote that reports motion. The tvOS simulator has no
/// remote gyro and no pads, so this is how the pointer rows get screenshotted.
enum FakePointerCapabilities: String {
  case remoteMotion = "remote-motion"
  case padGyro = "pad-gyro"
  case padTouchpad = "pad-touchpad"
  case none

  static let launchArgument = "-ICubeFakePointerCapabilities"

  static let current: FakePointerCapabilities? = {
    let args = ProcessInfo.processInfo.arguments
    guard let index = args.firstIndex(of: launchArgument), args.indices.contains(index + 1) else { return nil }
    return FakePointerCapabilities(rawValue: args[index + 1])
  }()

  /// The stand-in pad Wii Remote 1 reports while it has no device of its own (or the touchscreen).
  var padQualifier: String { "MFi/9/Stand-in Controller" }

  var pads: [ConnectedPadState] {
    var pad = ConnectedPadState(
      qualifier: padQualifier, name: "Stand-in Controller", batteryPercent: nil, isCharging: false, playerLabel: "P1")
    pad.hasGyro = self == .padGyro
    pad.hasTouchpad = self == .padTouchpad
    var pads = [pad]
    if self == .remoteMotion {
      pads.append(ConnectedPadState(
        qualifier: "MFi/8/Siri Remote", name: "Siri Remote", batteryPercent: nil, isCharging: false, playerLabel: nil,
        isMenuRemote: true))
    }
    return pads
  }
}
#endif
