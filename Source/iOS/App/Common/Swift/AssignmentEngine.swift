// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One concrete write the engine has decided on.
/// `qualifier == nil` means the on-screen Touchscreen virtual device.
struct ControllerAssignment: Equatable {
  let qualifier: String?
  /// 0-based player index (0 == Player 1 / Wiimote 1).
  let playerZeroBased: Int
  let system: EmulatedSystem
}

/// A slot the user chose explicitly in the setup / remap UI. Auto-assignment never takes a
/// pinned slot: before this, picking Touchscreen for Player 1 with a pad connected was undone by
/// the very next reconcile, because a slot holding the on-screen pad counted as free.
struct PinnedSlot: Hashable {
  let system: EmulatedSystem
  let playerZeroBased: Int
}

/// The complete set of writes to apply for one reconcile pass. An empty list
/// means the current configuration is already correct — the engine is
/// idempotent, so a second pass over an unchanged state decides nothing.
struct AssignmentDecision: Equatable {
  let assignments: [ControllerAssignment]
  /// Phones this pass attached to a player instead of giving them a slot. The service remembers
  /// each one per phone (`PhoneRoleStore`), so the next pass decides nothing new.
  var attachments: [PhoneAttachment] = []

  static let none = AssignmentDecision(assignments: [])
}

/// A phone attached to a player: it holds no Wii Remote and feeds that player's pointer and motion.
struct PhoneAttachment: Equatable {
  let pid: String
  /// 1-based.
  let wiimote: Int
}

/// A pad that just connected taking Player 1 from the on-screen controls
/// (`AssignmentEngine.player1Takeover`).
struct Player1Takeover: Equatable {
  /// GameCube port 1 in a GameCube title, Wii Remote 1 in a Wii title.
  let system: EmulatedSystem
  /// The 0-based slot of the same system the pad held before, cleared so one press does not reach
  /// two players.
  let vacatedPlayerZeroBased: Int?
}

/// What the pre-boot pass writes (`AssignmentEngine.decideBoot`).
struct BootDecision: Equatable {
  /// Plug a standard controller into GameCube port 1 (`SIDevice0`).
  let activatesGCPort1: Bool
  /// Switch Wii Remote 1 to Emulated.
  let activatesWiimote1: Bool
  /// 0-based Wii Remotes whose source is switched off.
  let deactivatedWiimotes: [Int]
  /// Touchscreen fallbacks (`qualifier == nil`) for Player 1 and Wii Remote 1.
  let assignments: [ControllerAssignment]
}

/// The **only** policy that chooses which controller owns which port.
///
/// Before this, six writers raced: two C++ auto-assign policies, this engine, a
/// bridge fallback that bypassed the assignment service, and four scattered
/// `playerIndex =` writes. A single connect event could assign, re-decide and
/// reassign the same controller several times. The C++ side is now purely
/// mechanical — it enumerates devices, binds, loads and saves — and every
/// *choice* is made here, from an immutable snapshot, and applied through
/// `ControllerAssignmentService`. A device that goes away keeps its binding (it
/// reads as a free slot here), as Dolphin itself keeps it.
///
/// This engine deliberately does NOT reshape Dolphin's `ciface`/`ControllerEmu`
/// layer: Dolphin polls per frame through per-system INI profiles shared with
/// every other backend. The arbitration lives above it, in app code.
final class AssignmentEngine {
  private let usesDesktopInput: Bool

  init(usesDesktopInput: Bool = ProcessInfo.processInfo.isMacCatalystApp) {
    self.usesDesktopInput = usesDesktopInput
  }

  // iPad shares the local pad with touch input. Desktop-only mouse and
  // phone routing still use usesDesktopInput independently.
  private var keyboardUsesLocalPad: Bool {
    #if os(iOS)
    true
    #else
    usesDesktopInput
    #endif
  }

  static let firstGCPortOneBased = 1

  /// Wii Remote 1 belongs to the on-screen controls only while they are actually using it
  /// (`State.touchscreenHoldsWiimote1`: iOS, controls shown, Wii Remote 1 on the Touchscreen).
  /// Otherwise (tvOS, controls hidden, or Wii Remote 1 on another device) the first pad takes it,
  /// instead of a lone pad landing on Wii Remote 2.
  static func firstWiimoteSlotOneBased(for state: ControllerStateStore.State) -> Int {
    state.touchscreenHoldsWiimote1 ? 2 : 1
  }

  func decide(from state: ControllerStateStore.State, pinned: Set<PinnedSlot> = []) -> AssignmentDecision {
    let connectedQualifiers = playable(state)
    let connected = Set(connectedQualifiers)
    let physical = connectedQualifiers.filter { !Self.isVirtual($0) }
    var out: [ControllerAssignment] = []
    let pinnedGC = Set(pinned.filter { $0.system == .gamecube }.map(\.playerZeroBased))
    let pinnedWii = Set(pinned.filter { $0.system == .wii }.map(\.playerZeroBased))

    // MARK: GameCube pads

    // A pad goes where the running title reads it: GameCube ports for a GameCube title, Wii
    // Remotes for a Wii title. Binding it to both made one press reach two emulated controllers
    // in Wii games that also read the GameCube ports. Bindings already in place are left alone.

    var gcSlots = Self.slots(from: state.portAssignments)
    if !state.isWiiSystem {
      for qualifier in physical where !gcSlots.contains(qualifier) {
        guard let slot = Self.firstFreeSlot(in: gcSlots, connected: connected,
                                            startingAt: Self.firstGCPortOneBased, pinned: pinnedGC) else { break }
        gcSlots[slot] = qualifier
        out.append(ControllerAssignment(qualifier: qualifier, playerZeroBased: slot, system: .gamecube))
      }
    }

    // With nothing physical attached, Pad 1 falls back to the on-screen pad so
    // the game is still playable (unless the user pinned something else there).
    // A pad that disconnected keeps its binding, so Pad 1 may still name it: the
    // service stashes that pad's mapping before the Touchscreen takes the port and
    // gives it back when the pad returns. tvOS enumerates no Touchscreen, and
    // there the binding simply waits for the pad. In a Wii title a Player 1 the
    // user switched off stays off: binding would plug it back in.
    let player1IsOff = state.portAssignments.contains { $0.portOneBased == 1 && !$0.isActive }
    if physical.isEmpty, connectedQualifiers.contains(where: Self.isVirtual),
       let pad1 = gcSlots.first, !Self.isVirtual(pad1), !pinnedGC.contains(0),
       !(state.isWiiSystem && player1IsOff) {
      out.append(ControllerAssignment(qualifier: nil, playerZeroBased: 0, system: .gamecube))
    }

    // MARK: Wiimotes

    //
    // The old C++ auto-assign hardcoded `isWii:NO`, so during a Wii game it only
    // ever touched GC pad config and silently no-opped on Wiimote config — a
    // controller connected mid-Wii-game reached no Wiimote slot at all. The
    // snapshot has always carried `isWiiSystem`; now it is actually used.
    guard state.isWiiSystem else { return AssignmentDecision(assignments: out) }

    var wiiSlots = Self.slots(from: state.wiimoteAssignments)
    let firstWiimoteSlot = Self.firstWiimoteSlotOneBased(for: state)
    let phones = Dictionary(state.phones.map { ($0.qualifier, $0) }, uniquingKeysWith: { first, _ in first })
    let unplaced = physical.filter { !wiiSlots.contains($0) }
    /// False when no Wii Remote is free.
    func takeFreeSlot(_ qualifier: String) -> Bool {
      guard let slot = Self.firstFreeSlot(in: wiiSlots, connected: connected,
                                          startingAt: firstWiimoteSlot, pinned: pinnedWii) else { return false }
      wiiSlots[slot] = qualifier
      out.append(ControllerAssignment(qualifier: qualifier, playerZeroBased: slot, system: .wii))
      return true
    }
    // Pads first, so a pad and a phone that appear together are seen as a player and its phone.
    for qualifier in unplaced where phones[qualifier] == nil {
      guard takeFreeSlot(qualifier) else { break }
    }

    // MARK: Phones

    // A phone the TV knows (`state.phones`; none on an iPhone or iPad, where nothing changes) is a
    // player or is attached to one. A remembered attachment stands while its player's device is
    // connected and no other phone has it (the lowest `pid` keeps a player two phones remember).
    // Otherwise the phone attaches to the lowest player whose device has no motion sensors and no
    // phone yet, unless the user made it a player: then it takes the Wii Remote they chose while
    // that one is free. Failing all that it takes the first free Wii Remote, as every DSU device
    // does.
    let motionless = Set(state.motionlessQualifiers)
    let switchedOff = Set(state.wiimoteAssignments.filter { !$0.isActive }.map { $0.portOneBased - 1 })
    let newlyBound = Set(out.filter { $0.system == .wii }.map(\.playerZeroBased))
    // A switched-off Wii Remote has no player to attach to, as `PlayerSourcesLive.snapshot` reads
    // it ("" while off). Without this a phone that remembers such a player stood as attached here,
    // so it got no Wii Remote, while the resolver dropped the attachment: it fed no one.
    func slotDevices() -> [Int: String] {
      Dictionary(uniqueKeysWithValues: wiiSlots.enumerated().map { index, device in
        (index + 1, switchedOff.contains(index) && !newlyBound.contains(index) ? "" : device)
      })
    }
    let unplacedPhones = unplaced.compactMap { phones[$0] }
    let standing = PhoneAttachments.effective(
      phones: unplacedPhones, roles: state.phoneRoles, slotDevices: slotDevices(), connected: connected, usesDesktopInput: usesDesktopInput)
    var slotsWithPhone = Set(standing.values.map { $0 - 1 })
    let undecided = unplacedPhones.filter { standing[$0.qualifier] == nil }
    var attachments: [PhoneAttachment] = []
    for phone in undecided {
      let isPlayerByChoice: Bool
      if case .player = state.phoneRoles[phone.pid] { isPlayerByChoice = true } else { isPlayerByChoice = false }
      let target = isPlayerByChoice ? nil : wiiSlots.indices.first { index in
        let device = wiiSlots[index]
        return motionless.contains(device) && connected.contains(device) && phones[device] == nil
          && (newlyBound.contains(index) || !switchedOff.contains(index)) && !slotsWithPhone.contains(index)
      }
      if let target {
        slotsWithPhone.insert(target)
        attachments.append(PhoneAttachment(pid: phone.pid, wiimote: target + 1))
      } else if case .player(let chosen?) = state.phoneRoles[phone.pid], chosen >= firstWiimoteSlot,
                Self.firstFreeSlot(in: Array(wiiSlots.prefix(chosen)), connected: connected, startingAt: chosen, pinned: pinnedWii) != nil {
        wiiSlots[chosen - 1] = phone.qualifier
        out.append(ControllerAssignment(qualifier: phone.qualifier, playerZeroBased: chosen - 1, system: .wii))
      } else if !takeFreeSlot(phone.qualifier) {
        break
      }
    }

    return AssignmentDecision(assignments: out, attachments: attachments)
  }

  // MARK: Connect

  /// "Controllers Take Player 1": a pad that connects while the on-screen controls are Player 1
  /// (GameCube port 1 in a GameCube title, Wii Remote 1 in a Wii title) takes Player 1, even when
  /// the user picked the Touchscreen there; `decide` alone leaves a pinned Touchscreen alone and, in
  /// a Wii title with the controls shown, starts at Wii Remote 2. nil when Player 1 is not on the
  /// Touchscreen or is switched off, the pad already is Player 1, the user pinned the pad to the
  /// slot it holds, or the device is a menu remote (the Siri Remote never plays).
  static func player1Takeover(
    of qualifier: String, in state: ControllerStateStore.State, pinned: Set<PinnedSlot>
  ) -> Player1Takeover? {
    guard isPhysical(qualifier), !state.menuRemoteQualifiers.contains(qualifier) else { return nil }
    let system: EmulatedSystem = state.isWiiSystem ? .wii : .gamecube
    let slots = (state.isWiiSystem ? state.wiimoteAssignments : state.portAssignments)
      .sorted { $0.portOneBased < $1.portOneBased }
    guard let player1 = slots.first, player1.portOneBased == 1, player1.isActive,
          isVirtual(player1.defaultDeviceQualifier) else { return nil }
    let held = slots.firstIndex { $0.defaultDeviceQualifier == qualifier }
    if let held, pinned.contains(PinnedSlot(system: system, playerZeroBased: held)) { return nil }
    return Player1Takeover(system: system, vacatedPlayerZeroBased: held)
  }

  // MARK: Boot

  /// The pre-boot pass, run once after the ControllerInterface starts and before the core boots
  /// (`ControllerManager.prepareForBoot`). It used to be `EnsurePad1DefaultsToTouchscreen` in
  /// EmulationCoordinator.mm, which ignored pins, loaded Touchscreen.ini over the mapping of a pad
  /// that was switched off at boot, and plugged GameCube port 1 in for every title.
  ///
  /// `state.isWiiSystem` is the title about to boot. Player 1 and Wii Remote 1 fall back to the
  /// Touchscreen unless the user pinned them, a connected pad holds them, or another active slot
  /// already has the Touchscreen; a pad that is bound but off keeps its mapping (the service
  /// stashes it) and takes the slot back when it connects. Wii Remote 1 is emulated, and Wii
  /// Remotes 2-4 are switched off unless a connected pad holds them or the user pinned them.
  /// Without a Touchscreen (tvOS) only GameCube port 1 is written, as before.
  func decideBoot(from state: ControllerStateStore.State, pinned: Set<PinnedSlot> = []) -> BootDecision {
    let connected = Set(playable(state))
    func heldByConnectedPad(_ slot: ControllerStateStore.PortAssignment) -> Bool {
      Self.isPhysical(slot.defaultDeviceQualifier) && connected.contains(slot.defaultDeviceQualifier)
    }
    let pinnedGC = Set(pinned.filter { $0.system == .gamecube }.map(\.playerZeroBased))
    let pinnedWii = Set(pinned.filter { $0.system == .wii }.map(\.playerZeroBased))
    let gc = state.portAssignments.sorted { $0.portOneBased < $1.portOneBased }
    let wii = state.wiimoteAssignments.sorted { $0.portOneBased < $1.portOneBased }
    let hasTouchscreen = state.connectedQualifiers.contains(where: Self.isVirtual)
    // A GameCube title needs a controller in port 1; a Wii title keeps the port as the user left it.
    let activatesGCPort1 = !state.isWiiSystem

    let deactivatedWiimotes: [Int] = hasTouchscreen
      ? wii.indices.dropFirst().filter { !heldByConnectedPad(wii[$0]) && !pinnedWii.contains($0) }
      : []
    var assignments: [ControllerAssignment] = []
    if hasTouchscreen, let player1 = gc.first, !pinnedGC.contains(0), !heldByConnectedPad(player1),
       activatesGCPort1 || player1.isActive,
       !gc.dropFirst().contains(where: { $0.isActive && Self.isVirtual($0.defaultDeviceQualifier) }) {
      assignments.append(ControllerAssignment(qualifier: nil, playerZeroBased: 0, system: .gamecube))
    }
    // The other Wii Remotes count once this pass has switched off the ones it switches off.
    let otherWiimoteHasTouchscreen = wii.indices.dropFirst().contains { index in
      wii[index].isActive && !deactivatedWiimotes.contains(index) && Self.isVirtual(wii[index].defaultDeviceQualifier)
    }
    if hasTouchscreen, let wiimote1 = wii.first, !pinnedWii.contains(0), !heldByConnectedPad(wiimote1),
       !otherWiimoteHasTouchscreen {
      assignments.append(ControllerAssignment(qualifier: nil, playerZeroBased: 0, system: .wii))
    }
    return BootDecision(
      activatesGCPort1: activatesGCPort1, activatesWiimote1: hasTouchscreen, deactivatedWiimotes: deactivatedWiimotes,
      assignments: assignments)
  }

  /// Device qualifiers are `source/id/name`. The only virtual source the app
  /// binds is `iOS` (the on-screen Touchscreen); `MFi` and `DSUClient` are real
  /// hardware and are what auto-assign is for.
  static func isVirtual(_ qualifier: String) -> Bool {
    qualifier.hasPrefix("iOS/")
  }

  /// A real controller's qualifier, connected or not: what a mapping stash is kept for.
  static func isPhysical(_ qualifier: String) -> Bool {
    !qualifier.isEmpty && !isVirtual(qualifier)
  }

  // MARK: Private

  /// `state.connectedQualifiers` without the menu remotes. `ControllerStateStore.snapshot()` already
  /// leaves them out; the engine does not rely on that.
  func playable(_ state: ControllerStateStore.State) -> [String] {
    let remotes = Set(state.menuRemoteQualifiers)
    return state.connectedQualifiers.filter { qualifier in
      // The keyboard drives the local virtual pad. Giving it a physical pad
      // profile binds nonexistent "Button A" inputs and displaces that pad.
      if keyboardUsesLocalPad, qualifier.hasPrefix("MFi/"), qualifier.hasSuffix("/Keyboard") { return false }
      return !remotes.contains(qualifier)
    }
  }

  private static func slots(from assignments: [ControllerStateStore.PortAssignment]) -> [String] {
    assignments.sorted { $0.portOneBased < $1.portOneBased }.map(\.defaultDeviceQualifier)
  }

  /// A slot is available when it is empty, holds the on-screen pad, or holds a
  /// device that is no longer enumerated. Slots below `startingAt` are reserved
  /// and never considered.
  private static func firstFreeSlot(in slots: [String], connected: Set<String>,
                                    startingAt oneBased: Int, pinned: Set<Int> = []) -> Int? {
    let start = max(0, oneBased - 1)
    guard start < slots.count else { return nil }
    return (start ..< slots.count).first { index in
      guard !pinned.contains(index) else { return false }
      let qualifier = slots[index]
      return qualifier.isEmpty || isVirtual(qualifier) || !connected.contains(qualifier)
    }
  }
}
