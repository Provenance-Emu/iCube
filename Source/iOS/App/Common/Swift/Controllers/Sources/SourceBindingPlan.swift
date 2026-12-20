// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One control of a Wii Remote's mapping that the app may write for a role. Named by the control's
/// INI name, not its index, so a core that reorders a group does not move the binding.
struct SourceRow: Hashable {
  enum Owner: String {
    case wiimote
    case nunchuk
  }

  let owner: Owner
  /// `WiimoteEmu::WiimoteGroup` / `NunchukGroup`.
  let group: Int
  /// The control's INI name ("Up", "Pitch Up", "A").
  let control: String

  /// The ledger's key.
  var key: String { "\(owner.rawValue)/\(group)/\(control)" }
}

/// What the app wants a row to hold.
enum SourceRowWrite: Equatable {
  /// Exactly this expression ("" clears the row).
  case set(String)
  /// What the row holds, or-ed with this expression (Mirror buttons).
  case mirror(String)
}

/// Everything the app wants written for one Wii Remote. Rows it does not name are not the app's.
struct SlotBindingPlan: Equatable {
  var rows: [SourceRow: SourceRowWrite] = [:]
  /// `IMUIR/Enabled`, when the pointer's source needs it one way; nil leaves it as it is.
  var imuPointer: Bool?

  static let empty = SlotBindingPlan()
}

/// Turns one Wii Remote's resolved sources into the rows to write (input routing redesign, project
/// 1, "Writing the config"). Pure.
///
/// Only these groups, with expressions qualified by device:
/// - Remote motion from another device: `IMUAccelerometer/*`, `IMUGyroscope/*`.
/// - Nunchuk motion: the Nunchuk's accelerometer.
/// - Pointer from the Siri Remote: `IR/*` on the idle touchscreen device's IR axes, as before.
/// - Pointer from a phone: `IR/*` on the phone's absolute touch, `IMUIR/Enabled = False`.
/// - Buttons mirrored from an attached phone: `Buttons/*`, `D-Pad/*`.
///
/// The slot's own pad needs nothing written: its profile binds it, as before.
///
/// **Adding a source kind** (project 3's Siri Remote touch and motion): give the kind its inputs in
/// `pointerExpressions(for:)` / `motionInputs(for:)`. A kind that returns nil there gets no rows.
enum SourceBindingPlan {
  // `WiimoteEmu::WiimoteGroup` and `NunchukGroup` raw values.
  static let buttonsGroup = 0
  static let dpadGroup = 1
  static let pointGroup = 3
  static let imuAccelerometerGroup = 10
  static let imuGyroscopeGroup = 11
  static let nunchukAccelerometerGroup = 5

  static let directions = ["Up", "Down", "Left", "Right"]
  static let accelerometerControls = ["Up", "Down", "Left", "Right", "Forward", "Backward"]
  static let gyroscopeControls = ["Pitch Up", "Pitch Down", "Roll Left", "Roll Right", "Yaw Left", "Yaw Right"]

  static let pointerRows = directions.map { SourceRow(owner: .wiimote, group: pointGroup, control: $0) }
  static let remoteMotionRows = accelerometerControls.map { SourceRow(owner: .wiimote, group: imuAccelerometerGroup, control: $0) }
    + gyroscopeControls.map { SourceRow(owner: .wiimote, group: imuGyroscopeGroup, control: $0) }
  static let nunchukMotionRows = accelerometerControls.map {
    SourceRow(owner: .nunchuk, group: nunchukAccelerometerGroup, control: $0)
  }

  /// A Wii button to the DSU input a phone's on-screen button sends (the bundled
  /// `Profiles/Wiimote/DSU.ini`).
  static let mirroredButtons: [(row: SourceRow, input: String)] = [
    ("A", "Cross"), ("B", "Circle"), ("1", "Square"), ("2", "Triangle"), ("-", "Share"), ("+", "Options"), ("Home", "PS"),
  ].map { (SourceRow(owner: .wiimote, group: buttonsGroup, control: $0.0), $0.1) }
    + [("Up", "Pad N"), ("Down", "Pad S"), ("Left", "Pad W"), ("Right", "Pad E")]
    .map { (SourceRow(owner: .wiimote, group: dpadGroup, control: $0.0), $0.1) }

  /// Every row the app may ever write, and the role it is written for.
  static let managedRows: [(row: SourceRow, role: InputRole)] =
    pointerRows.map { ($0, .pointer) } + remoteMotionRows.map { ($0, .remoteMotion) }
      + nunchukMotionRows.map { ($0, .nunchukMotion) } + mirroredButtons.map { ($0.row, .buttons) }

  /// `` `MFi/0/DualSense:Gyro Pitch Up` ``.
  static func expression(device: String, input: String) -> String { "`\(device):\(input)`" }

  /// A device whose name holds a backtick cannot be named in an expression: the backtick would end
  /// the control. Nothing is written for such a device.
  static func isExpressible(_ device: String) -> Bool { !device.contains("`") }

  /// Wii Remote 1's touchscreen device, always enumerated and idle on tvOS: the app writes the Siri
  /// Remote's pointer into its IR axes (`RemotePointerBinding`).
  static let siriRemotePointerDevice = "iOS/4/Touchscreen"
  private static let touchscreenIRAxes = ["Axis 112", "Axis 113", "Axis 114", "Axis 115"]
  /// A phone's cursor, in `directions` order. The phone's y grows downwards.
  private static let absoluteTouchInputs = ["Touch Abs Y-", "Touch Abs Y+", "Touch Abs X-", "Touch Abs X+"]

  /// What the Siri Remote pointer writes, by ledger key. Also what builds before the ledger wrote
  /// (`TVControllerMappingBridge.bindRemotePointer`), so a row left by one is recognised as the app's.
  static let siriRemotePointerExpressions: [SourceRow: String] = Dictionary(
    uniqueKeysWithValues: zip(pointerRows, touchscreenIRAxes.map { expression(device: siriRemotePointerDevice, input: $0) }))

  /// The four `IR/*` expressions a device aims with when it is not the slot's own pad; nil when the
  /// device aims through the IMU pointer or not at all.
  static func pointerExpressions(for device: SourceDevice) -> [String]? {
    switch device.kind {
    case .siriRemote:
      return touchscreenIRAxes.map { expression(device: siriRemotePointerDevice, input: $0) }
    case .phone where device.capabilities.touchSurface == .absolute:
      return absoluteTouchInputs.map { expression(device: device.id, input: $0) }
    case .phone, .pad, .touchscreen:
      return nil
    }
  }

  /// The device's accelerometer and gyroscope inputs, by IMU control name; nil for a device the
  /// core cannot read motion from.
  static func motionInputs(for device: SourceDevice) -> (accelerometer: [String: String], gyroscope: [String: String])? {
    guard device.kind == .pad || device.kind == .phone else { return nil }
    // The MFi backend calls it "Accel Back"; the DSU client "Accel Backward".
    let isDSU = device.id.hasPrefix(SourceDevice.dsuClientPrefix)
    var accelerometer: [String: String] = [:]
    if device.capabilities.accelerometer {
      for control in accelerometerControls {
        accelerometer[control] = "Accel " + (control == "Backward" && !isDSU ? "Back" : control)
      }
    }
    // A pad with an accelerometer only has no gyro inputs to name: those rows are cleared.
    let gyroscope = device.capabilities.gyro
      ? Dictionary(uniqueKeysWithValues: gyroscopeControls.map { ($0, "Gyro " + $0) }) : [:]
    return (accelerometer, gyroscope)
  }

  /// Whether `expression` is what a bundled profile gives the row for the slot's own device: the
  /// row may then be written over (and is put back afterwards). The pad and DSU profiles bind the
  /// Wii Remote's sensors to the device's own, unqualified; the Touchscreen profile binds every
  /// managed row to one of its numbered axes.
  static func isProfileDefault(_ expression: String, row: SourceRow, ownDevice: String) -> Bool {
    guard expression.hasPrefix("`"), expression.hasSuffix("`"), expression.count > 2 else { return false }
    let input = String(expression.dropFirst().dropLast())
    guard !input.contains("`"), !input.contains(":") else { return false }
    if ownDevice.hasSuffix("/" + touchscreenDeviceName) {
      return input.hasPrefix(touchscreenAxisPrefix) && Int(input.dropFirst(touchscreenAxisPrefix.count)) != nil
    }
    guard row.owner == .wiimote else { return false }
    switch row.group {
    case imuAccelerometerGroup: return input == "Accel " + row.control || (row.control == "Backward" && input == "Accel Back")
    case imuGyroscopeGroup: return input == "Gyro " + row.control
    default: return false
    }
  }

  private static let touchscreenDeviceName = "Touchscreen"
  private static let touchscreenAxisPrefix = "Axis "

  // MARK: Plan

  /// - Parameters:
  ///   - sources: the slot's resolved sources.
  ///   - devices: everything connected (`PlayerSourcesResolver.Input.devices`).
  ///   - choices: the slot's stored choices, to tell a chosen Off from "nothing available".
  ///   - mirroredPhones: phones attached to this slot whose buttons act for it.
  static func plan(
    sources: PlayerSources, devices: [SourceDevice], choices: [InputRole: SourceChoice] = [:], mirroredPhones: [String] = []
  ) -> SlotBindingPlan {
    guard let ownID = sources[.buttons].source else { return .empty }
    func device(_ id: String?) -> SourceDevice? { id.flatMap { id in devices.first { $0.id == id } } }
    /// Another device, as the app can name it in an expression.
    func foreign(_ id: String?) -> SourceDevice? {
      device(id).flatMap { $0.id == ownID || isExpressible($0.id) ? $0 : nil }
    }
    func binding(_ source: SourceDevice, _ input: String?) -> SourceRowWrite {
      .set(input.map { expression(device: source.id, input: $0) } ?? "")
    }
    let own = device(ownID)
    let ownIsPadOrPhone = own?.kind == .pad || own?.kind == .phone
    let pointer = sources[.pointer]
    var plan = SlotBindingPlan()

    // Remote motion.
    let motionSource = sources[.remoteMotion].source
    let nunchukSource = sources[.nunchukMotion].source
    if let motionSource {
      if motionSource != ownID, let source = foreign(motionSource), let inputs = motionInputs(for: source) {
        for row in remoteMotionRows {
          let input = (row.group == imuAccelerometerGroup ? inputs.accelerometer : inputs.gyroscope)[row.control]
          plan.rows[row] = binding(source, input)
        }
      }
    } else if ownIsPadOrPhone, own?.capabilities.hasMotion == true,
              choices[.remoteMotion] == .off || nunchukSource == ownID {
      // The pad's own profile binds these: Off, or its sensors going to the Nunchuk, clears them.
      // The gyroscope rows stay while the pad's own gyro aims: the IMU pointer reads them.
      let ownGyroAims = pointer.source == ownID && pointer.pointerStyle == .gyro
      for row in remoteMotionRows where !(ownGyroAims && row.group == imuGyroscopeGroup) {
        plan.rows[row] = .set("")
      }
    }

    // Nunchuk motion: accelerometer only, from any device, the slot's own included.
    if let source = foreign(nunchukSource), let inputs = motionInputs(for: source) {
      for row in nunchukMotionRows { plan.rows[row] = binding(source, inputs.accelerometer[row.control]) }
    }

    // Pointer.
    if let pointerSource = pointer.source, let source = foreign(pointerSource) {
      if source.kind == .touchscreen, pointerSource != ownID {
        // Catalyst mouse paired with a physical pad. Leave native touch profiles alone.
        for (row, axis) in zip(pointerRows, touchscreenIRAxes) {
          plan.rows[row] = binding(source, axis)
        }
        plan.imuPointer = false
      } else if let expressions = pointerExpressions(for: source) {
        for (row, expression) in zip(pointerRows, expressions) { plan.rows[row] = .set(expression) }
        // A phone's cursor is the pointer: the IMU pointer would fight it.
        if source.kind == .phone { plan.imuPointer = false }
      } else if pointerSource != ownID, pointer.pointerStyle == .gyro, motionSource == pointerSource {
        // Another device's gyro aims through the IMU pointer, which reads the rows written above.
        plan.imuPointer = true
      } else if pointerSource == ownID, pointer.pointerStyle == .touchDrag, own?.capabilities.gyro == true {
        // The touchpad was picked over the pad's gyro: the gyro must not aim too.
        plan.imuPointer = false
      }
    } else if choices[.pointer] == .off {
      // Whatever feeds the gyroscope rows (the pad, an attached phone's motion) must not aim.
      plan.imuPointer = false
    }

    // Mirror buttons: one phone's on-screen buttons act for the player it is attached to.
    if let phone = mirroredPhones.sorted().first(where: { $0 != ownID && isExpressible($0) }) {
      for button in mirroredButtons { plan.rows[button.row] = .mirror(expression(device: phone, input: button.input)) }
    }
    return plan
  }
}
