// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What one Wii player needs fed (input routing redesign, project 1). Each role picks its own
/// source, so a pad can press the buttons while a phone aims and tilts.
enum InputRole: String, CaseIterable, Codable {
  case buttons
  case pointer
  /// Tilt, shake and MotionPlus of the Wii Remote itself.
  case remoteMotion
  /// The Nunchuk's accelerometer.
  case nunchukMotion

  var title: String {
    switch self {
    case .buttons: return L("Buttons")
    case .pointer: return L("Pointer")
    case .remoteMotion: return L("Remote motion")
    case .nunchukMotion: return L("Nunchuk motion")
    }
  }

  /// The roles a player chooses a source for. Buttons always come from the slot's own device.
  static let choosable: [InputRole] = [.pointer, .remoteMotion, .nunchukMotion]
}

/// One thing that can feed a role.
struct SourceDevice: Equatable {
  enum Kind: String, Equatable {
    case pad
    /// An iPhone acting as a remote over DSU, known to `PhoneControllerService`.
    case phone
    case siriRemote
    /// The on-screen controls' device (`iOS/<id>/Touchscreen`).
    case touchscreen
  }

  enum TouchSurface: Equatable {
    case none
    /// Reports movement only (a pad's touchpad).
    case relative
    /// Reports a position (a phone's screen).
    case absolute
  }

  /// What a device can feed. Replaces `PadCapabilities`.
  struct Capabilities: Equatable {
    var buttons = false
    /// Rotation rate: enough to aim.
    var gyro = false
    /// Acceleration the core can read: tilt and shake.
    var accelerometer = false
    var touchSurface: TouchSurface = .none

    static let none = Capabilities()
    /// A phone on a core that exposes its absolute touch (`Touch Abs …`).
    static let phone = Capabilities(buttons: true, gyro: true, accelerometer: true, touchSurface: .absolute)
    /// A pad with motion sensors and no touchpad.
    static let motionPad = Capabilities(buttons: true, gyro: true, accelerometer: true)
    static let plainPad = Capabilities(buttons: true)

    var hasMotion: Bool { gyro || accelerometer }
  }

  /// The core qualifier (`MFi/0/Xbox Wireless Controller`, `DSUClient/0/Joe's iPhone`), or
  /// `siriRemoteID` for the Siri Remote, which may have no qualifier yet.
  let id: String
  let kind: Kind
  /// What the UI calls it.
  var name: String
  var capabilities: Capabilities

  /// The Siri Remote holds no slot and is not always enumerated by the core: one fixed id.
  static let siriRemoteID = "SiriRemote"
  /// In a stored choice: "this slot's own device", so the choice survives the pad's index changing.
  static let ownDeviceID = "@own"
  /// The qualifier prefix of a DSU client device.
  static let dsuClientPrefix = "DSUClient/"

  /// "Xbox Wireless Controller" from `MFi/0/Xbox Wireless Controller`.
  static func name(fromQualifier qualifier: String) -> String {
    qualifier.split(separator: "/", maxSplits: 2).last.map(String.init) ?? qualifier
  }
}

/// How a pointer source aims. A pad's touchpad is `touchDrag`; a phone reports its own style.
enum PointerStyle: String, Codable, CaseIterable {
  case gyro
  case touchFollow
  case touchDrag
}

/// One role's resolved source. `source == nil`: nothing feeds it.
struct RoleAssignment: Equatable {
  let role: InputRole
  /// A `SourceDevice.id`, never `SourceDevice.ownDeviceID`.
  let source: String?
  /// Only for `.pointer`; nil when the source's style is not known (a phone that has not said).
  let pointerStyle: PointerStyle?

  static func none(_ role: InputRole) -> RoleAssignment {
    RoleAssignment(role: role, source: nil, pointerStyle: nil)
  }
}

/// One Wii Remote slot's resolved sources.
struct PlayerSources: Equatable {
  /// 1-based Wii Remote.
  var slot: Int
  var assignments: [InputRole: RoleAssignment]

  subscript(role: InputRole) -> RoleAssignment { assignments[role] ?? .none(role) }

  static func empty(slot: Int) -> PlayerSources {
    PlayerSources(slot: slot, assignments: Dictionary(uniqueKeysWithValues: InputRole.allCases.map { ($0, .none($0)) }))
  }
}

/// What the user picked for one slot and role. A missing entry is `.automatic`.
enum SourceChoice: Hashable, Codable {
  case automatic
  case off
  /// `id` is a `SourceDevice.id` or `SourceDevice.ownDeviceID`. `style` only matters for a pointer
  /// source that can aim two ways (a pad with a gyro and a touchpad).
  case source(id: String, style: PointerStyle?)
}

/// Whether a phone holds a Wii Remote slot of its own or feeds another player's roles.
enum PhoneRole: Hashable, Codable {
  /// Its own player; `wiimote` nil is "the first free slot".
  case player(wiimote: Int?)
  /// Holds no slot: pointer and motion (and, mirrored, buttons) for this 1-based Wii Remote.
  case attached(toWiimote: Int)
}
