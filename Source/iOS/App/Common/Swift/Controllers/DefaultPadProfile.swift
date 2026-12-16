// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GamepadKit

/// Which bundled profile a device gets when it is first bound to a port, and on Reset: by what the
/// device is (`DeviceFamily`) and what it can do (its input names). Pure; the live caller is
/// `BridgeControllerConfigWriter.defaultProfileName(forQualifier:system:)`.
///
/// The files are `Data/Sys/Profiles/GCPad/<name>.ini` and `Data/Sys/Profiles/Wiimote/<name>.ini`.
/// A Wii profile has a second form for a pad without motion sensors, named with
/// `noMotionSuffix`: no accelerometer or gyroscope bindings and the motion pointer off.
enum DefaultPadProfile {
  static let touchscreen = "Touchscreen"
  static let dsu = "DSU"
  /// The profile every pad got before the per-family ones, and still the fallback for a pad whose
  /// layout is not known.
  static let generic = "Physical Controller"
  static let xbox = "Xbox Controller"
  static let playStation = "PlayStation Controller"
  static let nintendo = "Nintendo Controller"
  /// A clamshell pad the phone docks into (`ClamshellDockCatalog`: 8BitDo FlipPad, GameSir Pocket
  /// Taco): a D-pad and no sticks, so the D-pad drives the stick and L shifts it to the other one.
  static let clamshell = "Clamshell Controller"
  static let noMotionSuffix = " (No Motion)"

  /// Every name `name(forQualifier:system:inputs:)` can return.
  static let allNames: [String] = [touchscreen, dsu]
    + [generic, xbox, playStation, nintendo, clamshell].flatMap { [$0, $0 + noMotionSuffix] }

  /// - Parameter inputs: the device's input names as the core lists them
  ///   (`TVControllerMappingBridge.inputs(forQualifiedDevice:)`). Empty for a device that is not
  ///   connected: the family then decides alone, which is right for the pads whose family is known
  ///   and leaves any other pad on the profile it always had.
  static func name(forQualifier qualifier: String, system: EmulatedSystem, inputs: [String]) -> String? {
    if qualifier.hasPrefix("DSUClient/") { return dsu }
    if qualifier.hasPrefix("iOS/") { return touchscreen }
    let family = padFamily(qualifier: qualifier, inputs: inputs)
    let base: String
    if isClamshell(qualifier) {
      base = clamshell
    } else {
      switch family {
      case .xbox: base = xbox
      case .playStation: base = playStation
      case .nintendo: base = nintendo
      default: base = generic
      }
    }
    guard system == .wii, !hasMotion(family: family, inputs: inputs) else { return base }
    return base + noMotionSuffix
  }

  /// The family whose profile fits, or `.genericMFi`. A family profile puts Wii "-" and "+" on the
  /// pad's two centre buttons, so a pad of a known family that shows only one of them (a single
  /// Joy-Con) stays generic. So does a Switch Online SNES or N64 pad: the core already arranges
  /// its buttons for the generic profile (`PhysicalProfileMapping`), and the Nintendo profile's
  /// swapped face buttons would undo that.
  static func padFamily(qualifier: String, inputs: [String]) -> DeviceFamily {
    let family = DeviceFamily.from(qualifier: qualifier)
    guard [.xbox, .playStation, .nintendo].contains(family) else { return .genericMFi }
    if family == .nintendo, isSwitchOnlinePad(qualifier) { return .genericMFi }
    let hasBothCentreButtons = inputs.isEmpty || (inputs.contains("Menu") && inputs.contains(OptionsButtonBinding.inputName))
    return hasBothCentreButtons ? family : .genericMFi
  }

  /// Any accelerometer or gyroscope input (`MFiController.mm` adds them only when the pad reports
  /// motion). With no inputs to read: a PlayStation pad has sensors, an Xbox or Nintendo pad is not
  /// given any by the system, and an unknown pad keeps the motion profile it always got.
  static func hasMotion(family: DeviceFamily, inputs: [String]) -> Bool {
    guard !inputs.isEmpty else { return family == .playStation || family == .genericMFi }
    return inputs.contains { $0.hasPrefix("Accel ") || $0.hasPrefix("Gyro ") }
  }

  /// The device name (`MFi/<id>/<name>`) is one `ClamshellDockCatalog` knows.
  static func isClamshell(_ qualifier: String) -> Bool {
    let name = qualifier.split(separator: "/", maxSplits: 2).dropFirst(2).first.map(String.init) ?? qualifier
    return ClamshellDockCatalog.entry(forControllerNamed: name) != nil
  }

  /// Mirrors `PhysicalProfile::IsSwitchOnlinePad` on the device name.
  private static func isSwitchOnlinePad(_ qualifier: String) -> Bool {
    let name = qualifier.lowercased().replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
    return ["n64", "snes", "super famicom"].contains { name.contains($0) }
  }
}
