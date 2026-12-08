// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import Foundation

/// The phone remote screen's own choices and how they map onto the phone and TV link.
enum PhoneRemoteSettings {
  /// Whether the on-screen buttons act for the player. Unset reads as on.
  static let mirrorButtonsKey = "dsu_mirror_buttons"
  static let motionTargetKey = "dsu_motion_target"

  /// Which of the player's controllers the phone's tilt and shake move.
  enum MotionTarget: String, CaseIterable, Identifiable {
    case remote, nunchuk

    var id: String { rawValue }

    var title: String {
      switch self {
      case .remote: return L("Wii Remote")
      case .nunchuk: return L("Nunchuk")
      }
    }

    var feed: PhoneLinkMessage.Feed {
      switch self {
      case .remote: return .remoteMotion
      case .nunchuk: return .nunchukMotion
      }
    }
  }

  // MARK: Link state

  /// The remote screen's setup as the link reports it. The layout uses the Bonjour record's values.
  static func phoneState(layout: DSUControllerLayout, pointer: PointerMode, mirrorButtons: Bool) -> PhoneLinkMessage.PhoneState {
    let wire = wireLayout(layout)
    return PhoneLinkMessage.PhoneState(layout: wire.layout, ext: wire.ext ?? "", sideways: wire.sideways,
                                       pointer: wirePointer(pointer), mirrorButtons: mirrorButtons)
  }

  static func wireLayout(_ layout: DSUControllerLayout) -> (layout: PhoneLinkMessage.Layout, ext: String?, sideways: Bool) {
    switch layout {
    case .appleVirtual: return (.appleVirtual, nil, false)
    case .gamecube: return (.gamecube, nil, false)
    case .wiiRemote: return (.wii, nil, false)
    case .wiiClassic: return (.wii, classicExtension, false)
    case .wiiSideways: return (.wii, nil, true)
    case .pointerOnly: return (.pointer, nil, false)
    }
  }

  /// The layout a `setPhone` asks for, given the one showing. `nil` when it asks for no change or
  /// for one this build does not have. A patch may carry only part of a Wii layout (just
  /// `sideways`, say); the rest is taken from `current`.
  static func layout(requestedBy patch: PhoneLinkMessage.PhoneState, current: DSUControllerLayout) -> DSUControllerLayout? {
    guard patch.layout != nil || patch.ext != nil || patch.sideways != nil else { return nil }
    let now = wireLayout(current)
    let requested: DSUControllerLayout?
    switch patch.layout ?? now.layout {
    case .appleVirtual: requested = .appleVirtual
    case .gamecube: requested = .gamecube
    case .pointer: requested = .pointerOnly
    case .wii:
      let ext = patch.ext ?? now.ext ?? ""
      if ext == classicExtension {
        requested = .wiiClassic
      } else if ext.isEmpty {
        requested = (patch.sideways ?? now.sideways) ? .wiiSideways : .wiiRemote
      } else {
        requested = nil
      }
    }
    return requested == current ? nil : requested
  }

  static func wirePointer(_ mode: PointerMode) -> PhoneLinkMessage.Pointer {
    switch mode {
    case .gyro: return .gyro
    case .touchFollow: return .touchFollow
    case .touchDrag: return .touchDrag
    }
  }

  static func pointerMode(_ pointer: PhoneLinkMessage.Pointer) -> PointerMode {
    switch pointer {
    case .gyro: return .gyro
    case .touchFollow: return .touchFollow
    case .touchDrag: return .touchDrag
    }
  }

  private static let classicExtension = "classic"

  // MARK: Buttons

  /// Mirror Buttons as it applies now: what the linked TV set for this link, else the phone's own
  /// stored choice.
  static func mirrorButtons(stored: Bool, setByTV: Bool?) -> Bool {
    setByTV ?? stored
  }

  /// Whether the DSU server sends buttons at rest, leaving motion and the pointer. Only while a TV
  /// is linked with Mirror buttons off and has said the phone is attached to a player. Until the
  /// TV says so the phone may be a player of its own, whose buttons are the only ones it has.
  static func buttonsMuted(linked: Bool, mirrorButtons: Bool, role: PhoneLinkMessage.Role?) -> Bool {
    linked && !mirrorButtons && role?.attachment == .attached
  }

  // MARK: Role

  /// The `setRole` for a motion target: the pointer and that controller's motion. The player and
  /// whether the phone is attached are left as the TV has them.
  static func roleRequest(motionTarget: MotionTarget, current: PhoneLinkMessage.Role?) -> PhoneLinkMessage.Role {
    PhoneLinkMessage.Role(player: current?.player, attachment: current?.attachment, feeds: [.pointer, motionTarget.feed])
  }

  /// The status line while a TV is linked: "Player 1 · pointer and motion", "Player 2 · Wii Remote",
  /// or the TV's name until it has said what the phone is.
  static func statusLine(role: PhoneLinkMessage.Role?, tvName: String?) -> String {
    guard let role, let player = role.player else {
      guard let tvName, !tvName.isEmpty else { return L("Linked to Apple TV") }
      return String(format: L("Linked to %@"), tvName)
    }
    return String(format: L("Player %d · %@"), player, roleDescription(role))
  }

  private static func roleDescription(_ role: PhoneLinkMessage.Role) -> String {
    if role.attachment == .player { return L("Wii Remote") }
    // In a fixed order, whatever order the TV listed them in.
    let names: [(PhoneLinkMessage.Feed, String)] = [
      (.buttons, L("buttons")), (.pointer, L("pointer")), (.remoteMotion, L("motion")), (.nunchukMotion, L("Nunchuk motion")),
    ]
    let fed = names.filter { role.feeds?.contains($0.0) == true }.map(\.1)
    return fed.isEmpty ? L("attached") : ListFormatter.localizedString(byJoining: fed)
  }
}
#endif
