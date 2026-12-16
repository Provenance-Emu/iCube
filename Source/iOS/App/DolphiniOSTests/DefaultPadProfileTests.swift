// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

final class DefaultPadProfileTests: XCTestCase {
  private static let xbox = "MFi/0/Xbox Wireless Controller"
  private static let dualSense = "MFi/0/DualSense Wireless Controller"
  private static let dualShock = "MFi/1/DUALSHOCK 4 Wireless Controller"
  private static let proController = "MFi/0/Pro Controller"
  private static let unknownPad = "MFi/0/Gamepad"

  /// What `MFiController.mm` lists for an extended gamepad with both centre buttons.
  private static let buttons = ["Button A", "Button B", "Button X", "Button Y", "Menu", "Options", "L Stick", "R Stick"]
  private static let motion = ["Accel Up", "Accel Down", "Gyro Pitch Up", "Gyro Yaw Left"]

  private func name(_ qualifier: String, _ system: EmulatedSystem, _ inputs: [String]) -> String? {
    DefaultPadProfile.name(forQualifier: qualifier, system: system, inputs: inputs)
  }

  // MARK: Not a pad

  func test_touchscreenAndDSU_keepTheirOwnProfiles() {
    for system in [EmulatedSystem.gamecube, .wii] {
      XCTAssertEqual(name("iOS/0/Touchscreen", system, []), "Touchscreen")
      XCTAssertEqual(name("DSUClient/0/DSU Controller", system, Self.motion), "DSU")
    }
  }

  // MARK: GameCube: by family only

  func test_gameCube_picksByFamily_whateverTheMotion() {
    XCTAssertEqual(name(Self.xbox, .gamecube, Self.buttons), "Xbox Controller")
    XCTAssertEqual(name(Self.dualSense, .gamecube, Self.buttons + Self.motion), "PlayStation Controller")
    XCTAssertEqual(name(Self.dualShock, .gamecube, Self.buttons), "PlayStation Controller")
    XCTAssertEqual(name(Self.proController, .gamecube, Self.buttons), "Nintendo Controller")
    XCTAssertEqual(name(Self.unknownPad, .gamecube, Self.buttons), "Physical Controller")
  }

  // MARK: Wii: by family and motion

  func test_wii_xbox_hasNoMotion() {
    XCTAssertEqual(name(Self.xbox, .wii, Self.buttons), "Xbox Controller (No Motion)")
    XCTAssertEqual(name(Self.xbox, .wii, Self.buttons + Self.motion), "Xbox Controller")
  }

  func test_wii_playStation_withAndWithoutMotion() {
    XCTAssertEqual(name(Self.dualSense, .wii, Self.buttons + Self.motion), "PlayStation Controller")
    XCTAssertEqual(name(Self.dualShock, .wii, Self.buttons), "PlayStation Controller (No Motion)")
  }

  func test_wii_nintendo_withAndWithoutMotion() {
    XCTAssertEqual(name(Self.proController, .wii, Self.buttons), "Nintendo Controller (No Motion)")
    XCTAssertEqual(name(Self.proController, .wii, Self.buttons + Self.motion), "Nintendo Controller")
    XCTAssertEqual(name("MFi/0/Joy-Con (L/R)", .wii, Self.buttons), "Nintendo Controller (No Motion)")
  }

  func test_wii_unknownPad_withAndWithoutMotion() {
    XCTAssertEqual(name(Self.unknownPad, .wii, Self.buttons + Self.motion), "Physical Controller")
    XCTAssertEqual(name(Self.unknownPad, .wii, Self.buttons), "Physical Controller (No Motion)")
  }

  /// An accelerometer alone (no gyroscope) still tilts and shakes the remote.
  func test_wii_accelerometerOnly_countsAsMotion() {
    XCTAssertEqual(name(Self.unknownPad, .wii, Self.buttons + ["Accel Up"]), "Physical Controller")
  }

  // MARK: Pads a family profile does not fit

  /// The family profiles put "-" and "+" on the two centre buttons; a pad showing one stays generic.
  func test_knownFamilyWithoutBothCentreButtons_staysGeneric() {
    let oneCentreButton = Self.buttons.filter { $0 != "Options" }
    XCTAssertEqual(name("MFi/0/Joy-Con (L)", .gamecube, oneCentreButton), "Physical Controller")
    XCTAssertEqual(name(Self.xbox, .wii, oneCentreButton), "Physical Controller (No Motion)")
  }

  /// The core arranges a Switch Online pad's buttons for the generic profile already.
  func test_switchOnlinePads_stayGeneric() {
    for pad in ["MFi/0/Nintendo Switch Online N64 Controller", "MFi/0/SNES Controller", "MFi/0/Nintendo Super-Famicom Controller"] {
      XCTAssertEqual(name(pad, .gamecube, Self.buttons), "Physical Controller", pad)
      XCTAssertEqual(name(pad, .wii, Self.buttons), "Physical Controller (No Motion)", pad)
    }
  }

  // MARK: A device that is not connected (no inputs to read)

  func test_withoutInputs_theFamilyDecides() {
    XCTAssertEqual(name(Self.xbox, .wii, []), "Xbox Controller (No Motion)")
    XCTAssertEqual(name(Self.dualSense, .wii, []), "PlayStation Controller")
    XCTAssertEqual(name(Self.proController, .wii, []), "Nintendo Controller (No Motion)")
    XCTAssertEqual(name(Self.unknownPad, .wii, []), "Physical Controller", "what every pad got before")
    XCTAssertEqual(name(Self.xbox, .gamecube, []), "Xbox Controller")
  }

  // MARK: Clamshell pads

  /// The FlipPad lists D-pad and face buttons but no stick (2026-12-16, on an iPhone).
  func test_clamshellPads_getTheClamshellProfile() {
    let flipPadInputs = ["Button A", "Button B", "Button X", "Button Y", "D-Pad Up", "L Shoulder", "R Shoulder",
                         "L Trigger", "R Trigger", "Menu", "Options", "Home"]
    for qualifier in ["MFi/0/8BitDo FlipPad", "MFi/1/GameSir Pocket Taco"] {
      XCTAssertEqual(name(qualifier, .gamecube, flipPadInputs), "Clamshell Controller")
      XCTAssertEqual(name(qualifier, .wii, flipPadInputs), "Clamshell Controller (No Motion)")
    }
    XCTAssertEqual(name(Self.unknownPad, .gamecube, Self.buttons), "Physical Controller")
  }

  // MARK: The bundled files

  /// Every name a first bind can load is a bundled profile of that system.
  func test_everyPadProfileName_isBundled() {
    let gameCube = TVControllerMappingBridge.allProfiles(forGCPort: 1) as [String]
    let wii = TVControllerMappingBridge.allProfiles(forWiimote: 1) as [String]
    for name in DefaultPadProfile.allNames {
      XCTAssertTrue(wii.contains(name), "Wiimote/\(name).ini")
      if !name.hasSuffix(DefaultPadProfile.noMotionSuffix) {
        XCTAssertTrue(gameCube.contains(name), "GCPad/\(name).ini")
      }
    }
  }
}
