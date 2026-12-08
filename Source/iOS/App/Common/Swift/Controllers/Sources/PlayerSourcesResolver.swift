// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One entry of a role's picker: a device (and, for a pointer, how it aims) and the choice that
/// selects it.
struct SourceOption: Equatable {
  /// A `SourceDevice.id`.
  let source: String
  let pointerStyle: PointerStyle?
  let choice: SourceChoice
}

/// Turns the stored choices and the connected devices into each Wii Remote's sources (input routing
/// redesign, project 1). Pure: the hub, the player screen and `SourceBindingReconciler` all read it
/// through `PlayerSourcesLive`.
///
/// Automatic order, for the slot's player:
/// - Buttons: the slot's own device.
/// - Pointer: own pad gyro, own pad touchpad, attached phone, Siri Remote (gyro if it has one, else
///   touch), none.
/// - Remote motion: own pad, attached phone, Siri Remote with motion, none.
/// - Nunchuk motion: none unless chosen.
///
/// A source feeds one player: a slot's own device and a phone attached to it are that slot's, and
/// a device nobody holds (the Siri Remote, a spare pad) goes to the lowest slot that chose it, else
/// to the lowest slot whose automatic order reaches it. One device's sensors feed Remote motion or
/// Nunchuk motion, not both: a chosen Nunchuk motion wins.
enum PlayerSourcesResolver {
  static let slots = 1 ... 4

  struct Input: Equatable {
    /// 1-based Wii Remote to its own (buttons) device id; missing or "" while the slot is off.
    var slotDevices: [Int: String]
    /// Everything connected that can feed a role.
    var devices: [SourceDevice]
    /// Phone device id to the 1-based Wii Remote it is attached to.
    var attachedPhones: [String: Int] = [:]
    var choices: [Int: [InputRole: SourceChoice]] = [:]
    var platform: PlatformKind
    /// iOS: how the on-screen controls aim (the Follow / Drag / Gyro row). That row IS the choice of
    /// a touchscreen slot, so a stored pointer choice is ignored there.
    var touchscreenStyle: PointerStyle = .touchFollow
    /// What each phone says its pointer style is (project 2); missing while unknown.
    var phoneStyles: [String: PointerStyle] = [:]
  }

  /// One candidate for a role. `automatic` false: offered in the picker, never picked by itself.
  private struct Candidate: Equatable {
    let device: SourceDevice
    let style: PointerStyle?
    var automatic = true
  }

  // MARK: Resolve

  static func resolve(_ input: Input) -> [PlayerSources] {
    var owners = fixedOwners(input)
    claimChosenFloatingDevices(input, owners: &owners)
    return slots.map { slot in resolve(slot: slot, input: input, owners: &owners) }
  }

  /// What a role's picker offers for a slot besides Automatic and Off: every source that can do the
  /// role and is not another player's.
  static func options(for role: InputRole, slot: Int, input: Input) -> [SourceOption] {
    guard role != .buttons, let own = ownDevice(slot: slot, input: input) else { return [] }
    if role == .pointer, isIOSTouchscreen(own, input: input) { return [] }
    var owners = fixedOwners(input)
    claimChosenFloatingDevices(input, owners: &owners)
    for lower in slots where lower < slot { _ = resolve(slot: lower, input: input, owners: &owners) }
    return candidates(for: role, slot: slot, input: input)
      .filter { owners[$0.device.id] == nil || owners[$0.device.id] == slot }
      .map { candidate in
        let id = candidate.device.id == own.id ? SourceDevice.ownDeviceID : candidate.device.id
        return SourceOption(
          source: candidate.device.id, pointerStyle: candidate.style, choice: .source(id: id, style: candidate.style))
      }
  }

  /// The stored choice when this setup can honour it, else `.automatic` (a stale choice shows as
  /// Automatic and is kept, so it comes back with its device).
  static func honouredChoice(for role: InputRole, slot: Int, input: Input) -> SourceChoice {
    guard let choice = input.choices[slot]?[role], let own = ownDevice(slot: slot, input: input) else { return .automatic }
    if role == .pointer, isIOSTouchscreen(own, input: input) { return .automatic }
    switch choice {
    case .automatic, .off: return choice
    case .source:
      let offered = options(for: role, slot: slot, input: input)
      guard let match = offered.first(where: { matches(choice, source: $0.source, style: $0.pointerStyle, own: own, devices: input.devices) })
      else { return .automatic }
      return match.choice
    }
  }

  // MARK: Private

  private static func ownDevice(slot: Int, input: Input) -> SourceDevice? {
    guard let id = input.slotDevices[slot], !id.isEmpty else { return nil }
    // A bound device that is not connected has no known capabilities: buttons only.
    return input.devices.first { $0.id == id }
      ?? SourceDevice(id: id, kind: .pad, name: SourceDevice.name(fromQualifier: id), capabilities: .plainPad)
  }

  private static func isIOSTouchscreen(_ device: SourceDevice, input: Input) -> Bool {
    input.platform == .ios && device.kind == .touchscreen
  }

  /// Devices that are some slot's by construction: its own device (the lowest slot wins a device
  /// bound twice) and a phone attached to a bound slot.
  private static func fixedOwners(_ input: Input) -> [String: Int] {
    var owners: [String: Int] = [:]
    for slot in slots {
      if let id = input.slotDevices[slot], !id.isEmpty, owners[id] == nil { owners[id] = slot }
    }
    for (phone, slot) in input.attachedPhones where owners[phone] == nil {
      owners[phone] = slot
    }
    return owners
  }

  /// A choice naming a device nobody holds beats another slot's automatic order: the lowest slot
  /// that chose it gets it.
  private static func claimChosenFloatingDevices(_ input: Input, owners: inout [String: Int]) {
    for slot in slots {
      guard let own = ownDevice(slot: slot, input: input) else { continue }
      for role in InputRole.choosable {
        guard let choice = input.choices[slot]?[role], case .source = choice else { continue }
        let chosen = candidates(for: role, slot: slot, input: input).first {
          owners[$0.device.id] == nil && matches(choice, source: $0.device.id, style: $0.style, own: own, devices: input.devices)
        }
        if let chosen { owners[chosen.device.id] = slot }
      }
    }
  }

  private static func resolve(slot: Int, input: Input, owners: inout [String: Int]) -> PlayerSources {
    guard let own = ownDevice(slot: slot, input: input) else { return .empty(slot: slot) }
    var result = PlayerSources.empty(slot: slot)
    result.assignments[.buttons] = RoleAssignment(role: .buttons, source: own.id, pointerStyle: nil)

    func pick(_ role: InputRole, excluding excluded: String? = nil) -> Candidate? {
      let available = candidates(for: role, slot: slot, input: input).filter {
        ($0.device.id != excluded) && (owners[$0.device.id] == nil || owners[$0.device.id] == slot)
      }
      let choice = input.choices[slot]?[role] ?? .automatic
      // The on-screen controls aim with their own mode row.
      let effective = role == .pointer && isIOSTouchscreen(own, input: input) ? .automatic : choice
      switch effective {
      case .off:
        return nil
      case .source:
        if let chosen = available.first(where: {
          matches(effective, source: $0.device.id, style: $0.style, own: own, devices: input.devices)
        }) { return chosen }
        // Stale (the device left, or is another player's now): Automatic.
        return available.first(where: \.automatic)
      case .automatic:
        return available.first(where: \.automatic)
      }
    }

    // Nunchuk motion first: when chosen it takes that device's sensors from Remote motion.
    let nunchuk = pick(.nunchukMotion)
    let remote = pick(.remoteMotion, excluding: nunchuk?.device.id)
    let pointer = pick(.pointer)
    for (role, candidate) in [(InputRole.nunchukMotion, nunchuk), (.remoteMotion, remote), (.pointer, pointer)] {
      guard let candidate else { continue }
      owners[candidate.device.id] = slot
      result.assignments[role] = RoleAssignment(
        role: role, source: candidate.device.id, pointerStyle: role == .pointer ? candidate.style : nil)
    }
    return result
  }

  /// A stored choice against one candidate. A phone aims however the phone says, so its stored style
  /// is not compared; a choice without a style takes the device's first way of aiming.
  private static func matches(
    _ choice: SourceChoice, source: String, style: PointerStyle?, own: SourceDevice, devices: [SourceDevice]
  ) -> Bool {
    guard case .source(let id, let chosenStyle) = choice else { return false }
    guard (id == SourceDevice.ownDeviceID ? own.id : id) == source else { return false }
    if chosenStyle == nil || chosenStyle == style { return true }
    return devices.first { $0.id == source }?.kind == .phone
  }

  /// Every source that can do `role` for `slot`, in the automatic order, ignoring who holds what.
  private static func candidates(for role: InputRole, slot: Int, input: Input) -> [Candidate] {
    guard let own = ownDevice(slot: slot, input: input) else { return [] }
    let attached = input.devices
      .filter { $0.kind == .phone && input.attachedPhones[$0.id] == slot && $0.id != own.id }
      .sorted { $0.id < $1.id }
    let remotes = input.devices.filter { $0.kind == .siriRemote }
    let bound = Set(input.slotDevices.values)
    // A connected pad no slot holds: never automatic, but it can be chosen (a spare pad as a wand).
    let spare = input.devices.filter { $0.kind == .pad && !bound.contains($0.id) }

    switch role {
    case .buttons:
      return [Candidate(device: own, style: nil)]
    case .pointer:
      if isIOSTouchscreen(own, input: input) { return [Candidate(device: own, style: input.touchscreenStyle)] }
      var out = pointerCandidates(own, input: input)
      out += attached.flatMap { pointerCandidates($0, input: input) }
      out += remotes.flatMap { pointerCandidates($0, input: input) }
      out += spare.flatMap { pointerCandidates($0, input: input) }.map { Candidate(device: $0.device, style: $0.style, automatic: false) }
      return out
    case .remoteMotion, .nunchukMotion:
      let automatic = role == .remoteMotion
      let ordered = [own] + attached + remotes
      return ordered.filter(\.capabilities.accelerometer).map { Candidate(device: $0, style: nil, automatic: automatic) }
        + spare.filter(\.capabilities.accelerometer).map { Candidate(device: $0, style: nil, automatic: false) }
    }
  }

  /// The ways one device can aim, best first.
  private static func pointerCandidates(_ device: SourceDevice, input: Input) -> [Candidate] {
    let caps = device.capabilities
    switch device.kind {
    case .touchscreen:
      // tvOS: the idle touchscreen device aims nothing by itself.
      return []
    case .pad:
      var out: [Candidate] = []
      if caps.gyro { out.append(Candidate(device: device, style: .gyro)) }
      if caps.touchSurface != .none { out.append(Candidate(device: device, style: .touchDrag)) }
      return out
    case .phone:
      // The phone computes its own cursor and sends it as an absolute touch, whatever its style.
      if caps.touchSurface == .absolute { return [Candidate(device: device, style: input.phoneStyles[device.id])] }
      // A core without the absolute touch inputs: the phone's gyro, as before.
      return caps.gyro ? [Candidate(device: device, style: .gyro)] : []
    case .siriRemote:
      if caps.gyro { return [Candidate(device: device, style: .gyro)] }
      return caps.touchSurface != .none ? [Candidate(device: device, style: .touchFollow)] : []
    }
  }
}
