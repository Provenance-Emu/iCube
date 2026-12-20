// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What one Wii Remote's Inputs rows show: each role's source, what else could feed it, and the
/// phones that belong to this player. Pure: built from a `PlayerSourcesSnapshot`, drawn by the hub
/// and the player screen.
struct PlayerInputsModel: Equatable {
  struct Option: Equatable {
    let title: String
    let choice: SourceChoice
  }

  struct Row: Equatable {
    let role: InputRole
    /// "Joe's iPhone · Touch (Follow)", "DualSense gyro", "None", "Custom binding".
    let value: String
    let systemImage: String
    /// Automatic, Off, then every source that can do the role. Empty: nothing to choose.
    let options: [Option]
    /// The stored choice while this setup can honour it, else Automatic.
    let selected: SourceChoice
    /// Why nothing feeds the role and what would, or that the mapping holds the user's own binding.
    let explanation: String?
    /// The mapping's rows for this role hold the user's own binding: the app left them alone.
    let isCustom: Bool
  }

  /// What aims, as far as the settings under the Pointer row care.
  enum PointerKind: Equatable {
    case none
    /// The slot's own pad's gyro, through the core's IMU pointer: Aim with Controller Motion.
    case ownGyro
    case ownTouchpad
    /// The app integrates the Siri Remote's rotation: recenter, sensitivity, invert.
    case siriRemoteGyro
    case other
  }

  struct PhoneRoleOption: Equatable {
    let title: String
    let role: PhoneRole
  }

  /// A phone that is this player's: attached to it, or the player itself.
  struct Phone: Equatable {
    let pid: String
    let name: String
    /// What the role row shows as selected.
    let role: PhoneRole
    let options: [PhoneRoleOption]
    /// Mirror buttons; nil for a phone that is the player (its buttons are the player's).
    let mirrorsButtons: Bool?
  }

  /// 1-based.
  let wiimote: Int
  /// The slot's own device, by name.
  let buttons: String
  /// Pointer, Remote motion and (with a Nunchuk) Nunchuk motion. Empty for the on-screen controls on
  /// iOS, which keep their own pointer and motion rows.
  let rows: [Row]
  let pointerKind: PointerKind
  /// What aims, as the Pointer row says it: "DualSense gyro", "Touch (Follow)", "No pointer".
  let pointerLabel: String
  let phones: [Phone]

  /// "Pointer: DualSense gyro"; just "No pointer" when nothing aims.
  var pointerHeadline: String {
    pointerKind == .none ? pointerLabel : String(format: L("Pointer: %@"), pointerLabel)
  }

  func row(_ role: InputRole) -> Row? { rows.first { $0.role == role } }

  // MARK: Build

  /// nil while the Wii Remote has no device.
  static func make(snapshot: PlayerSourcesSnapshot, wiimote: Int, hasNunchuk: Bool) -> PlayerInputsModel? {
    let input = snapshot.input
    guard let ownID = input.slotDevices[wiimote], !ownID.isEmpty else { return nil }
    let own = snapshot.device(ownID)
    let buttons = own?.name ?? SourceDevice.name(fromQualifier: ownID)
    let phones = phoneRows(snapshot: snapshot, wiimote: wiimote, ownID: ownID)
    let sources = snapshot.sources(forWiimote: wiimote)
    if let own, own.kind == .touchscreen, input.platform == .ios, input.mouseDeviceID == nil {
      return PlayerInputsModel(
        wiimote: wiimote, buttons: buttons, rows: [], pointerKind: .other,
        pointerLabel: label(own, role: .pointer, style: sources[.pointer].pointerStyle), phones: phones)
    }
    let roles: [InputRole] = hasNunchuk ? [.pointer, .remoteMotion, .nunchukMotion] : [.pointer, .remoteMotion]
    let rows = roles.map { row(for: $0, sources: sources, snapshot: snapshot) }
    return PlayerInputsModel(
      wiimote: wiimote, buttons: buttons, rows: rows,
      pointerKind: pointerKind(sources[.pointer], snapshot: snapshot, ownID: ownID),
      pointerLabel: rows.first { $0.role == .pointer }?.value ?? L("No pointer"), phones: phones)
  }

  private static func row(for role: InputRole, sources: PlayerSources, snapshot: PlayerSourcesSnapshot) -> Row {
    let input = snapshot.input
    let wiimote = sources.slot
    let assignment = sources[role]
    let offered = PlayerSourcesResolver.options(for: role, slot: wiimote, input: input)
    let selected = PlayerSourcesResolver.honouredChoice(for: role, slot: wiimote, input: input)
    var options: [Option] = []
    if !offered.isEmpty {
      options = [Option(title: L("Automatic"), choice: .automatic), Option(title: L("Off"), choice: .off)]
      options += offered.compactMap { option in
        snapshot.device(option.source).map {
          Option(title: label($0, role: role, style: option.pointerStyle), choice: option.choice)
        }
      }
    }
    let isCustom = snapshot.report.isCustom(role, wiimote: wiimote)
    let device = snapshot.device(assignment.source)
    var value = device.map { label($0, role: role, style: assignment.pointerStyle) }
      ?? (selected == .off ? L("Off") : (role == .pointer ? L("No pointer") : L("None")))
    var explanation: String?
    if isCustom {
      value = L("Custom binding")
      explanation = L("This player's mapping has its own binding here, so it is left as it is. Clear it under Advanced to use a source.")
    } else if device == nil, offered.isEmpty, role != .nunchukMotion {
      explanation = input.platform == .tvos
        ? L("Pair an iPhone or connect a controller with motion.") : L("Connect a controller with motion.")
    }
    return Row(
      role: role, value: value, systemImage: systemImage(device, role: role, style: assignment.pointerStyle),
      options: options, selected: selected, explanation: explanation, isCustom: isCustom)
  }

  /// "DualSense gyro", "DualSense touchpad", "Joe's iPhone · Touch – Follow", "Siri Remote".
  static func label(_ device: SourceDevice, role: InputRole, style: PointerStyle?) -> String {
    guard role == .pointer else { return device.name }
    switch device.kind {
    case .pad:
      return String(format: style == .touchDrag ? L("%@ touchpad") : L("%@ gyro"), device.name)
    case .phone:
      guard let style else { return device.name }
      return String(format: L("%1$@ · %2$@"), device.name, PointerMode(style).title)
    case .siriRemote:
      return style == .gyro ? device.name : String(format: L("%@ touch"), device.name)
    case .touchscreen:
      if PointerMode.usesMouse { return L("Mouse") }
      switch style {
      case .gyro: return String(format: L("%@ gyro"), device.name)
      case .touchDrag: return L("Touch (Drag)")
      case .touchFollow, nil: return L("Touch (Follow)")
      }
    }
  }

  private static func systemImage(_ device: SourceDevice?, role: InputRole, style: PointerStyle?) -> String {
    guard let device else { return role == .pointer ? "scope" : "gyroscope" }
    switch device.kind {
    case .phone: return "iphone.radiowaves.left.and.right"
    case .siriRemote: return "appletvremote.gen4"
    case .touchscreen where PointerMode.usesMouse: return "computermouse"
    case .pad, .touchscreen:
      guard role == .pointer, let style else { return "gyroscope" }
      return PointerMode(style).systemImage
    }
  }

  private static func pointerKind(_ pointer: RoleAssignment, snapshot: PlayerSourcesSnapshot, ownID: String) -> PointerKind {
    guard let device = snapshot.device(pointer.source) else { return .none }
    if device.kind == .siriRemote, pointer.pointerStyle == .gyro { return .siriRemoteGyro }
    guard device.id == ownID, device.kind == .pad else { return .other }
    return pointer.pointerStyle == .touchDrag ? .ownTouchpad : .ownGyro
  }

  // MARK: Phones

  /// A Wii Remote a phone can attach to: held by a connected device that is neither a phone nor the
  /// on-screen controls, with no other phone attached.
  static func attachTargets(for phone: PhoneDevice, snapshot: PlayerSourcesSnapshot) -> [Int] {
    let input = snapshot.input
    let phoneIDs = Set(snapshot.phones.map(\.qualifier))
    return PlayerSourcesResolver.slots.filter { slot in
      guard let id = input.slotDevices[slot], !id.isEmpty, !phoneIDs.contains(id),
            snapshot.device(id)?.kind == .pad else { return false }
      return !input.attachedPhones.contains { $0.value == slot && $0.key != phone.qualifier }
    }
  }

  private static func phoneRows(snapshot: PlayerSourcesSnapshot, wiimote: Int, ownID: String) -> [Phone] {
    func options(_ phone: PhoneDevice) -> [PhoneRoleOption] {
      [PhoneRoleOption(title: L("Its own player"), role: .player(wiimote: nil))]
        + attachTargets(for: phone, snapshot: snapshot).map {
          PhoneRoleOption(
            title: String(format: L("Attached to %@"), String(format: L("Wii Remote %d"), $0)), role: .attached(toWiimote: $0))
        }
    }
    var out = snapshot.attachedPhones(toWiimote: wiimote).map {
      Phone(
        pid: $0.pid, name: $0.name, role: .attached(toWiimote: wiimote), options: options($0),
        mirrorsButtons: !snapshot.unmirroredPhones.contains($0.pid))
    }
    if let own = snapshot.phones.first(where: { $0.qualifier == ownID }) {
      out.append(Phone(pid: own.pid, name: own.name, role: .player(wiimote: nil), options: options(own), mirrorsButtons: nil))
    }
    return out
  }
}

extension PointerMode {
  init(_ style: PointerStyle) {
    switch style {
    case .gyro: self = .gyro
    case .touchFollow: self = .touchFollow
    case .touchDrag: self = .touchDrag
    }
  }
}
