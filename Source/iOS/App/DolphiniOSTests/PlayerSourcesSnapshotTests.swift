// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

private let xbox = "MFi/0/Xbox Wireless Controller"
private let dualSense = "MFi/1/DualSense"
private let joe = PhoneDevice(pid: "pid-joe", qualifier: "DSUClient/0/Joe's iPhone", name: "Joe's iPhone")
private let thirdParty = "DSUClient/1/cemuhook"
private let touchscreen = "iOS/4/Touchscreen"

final class SourceDeviceCatalogTests: XCTestCase {
  private func devices(_ change: (inout SourceDeviceCatalog.Input) -> Void) -> [SourceDevice] {
    var input = SourceDeviceCatalog.Input(platform: .tvos, deviceModel: "Apple TV")
    change(&input)
    return SourceDeviceCatalog.devices(input)
  }

  func testPadsCarryWhatTheyReport() {
    let out = devices {
      $0.connected = [xbox, dualSense]
      $0.pads = [
        PadSensors(qualifier: xbox, name: "Xbox"),
        PadSensors(qualifier: dualSense, name: "DualSense", hasGyro: true, hasAccelerometer: true, hasTouchpad: true),
      ]
    }
    XCTAssertEqual(out.map(\.kind), [.pad, .pad])
    XCTAssertEqual(out[0].capabilities, .plainPad)
    XCTAssertEqual(out[1].capabilities, .init(buttons: true, gyro: true, accelerometer: true, touchSurface: .relative))
    XCTAssertEqual(out[1].name, "DualSense")
  }

  func testAKnownPhoneIsAPhoneAndAnyOtherDSUDeviceAPadWithMotion() {
    let out = devices {
      $0.connected = [joe.qualifier, thirdParty]
      $0.phones = [joe]
      $0.absoluteTouchPhones = [joe.qualifier]
    }
    XCTAssertEqual(out[0], SourceDevice(id: joe.qualifier, kind: .phone, name: "Joe's iPhone", capabilities: .phone))
    XCTAssertEqual(out[1], SourceDevice(id: thirdParty, kind: .pad, name: "cemuhook", capabilities: .motionPad))
  }

  func testAPhoneOnACoreWithoutAbsoluteTouchAimsWithItsGyro() {
    let out = devices {
      $0.connected = [joe.qualifier]
      $0.phones = [joe]
    }
    XCTAssertEqual(out[0].capabilities.touchSurface, .relative)
    XCTAssertTrue(out[0].capabilities.gyro)
  }

  func testTheTouchscreenIsIdleOnTVOSAndFullOnIOS() {
    XCTAssertEqual(devices { $0.connected = [touchscreen] }[0].capabilities, .plainPad)
    let phone = devices {
      $0.connected = [touchscreen]
      $0.platform = .ios
      $0.deviceModel = "iPhone"
    }
    XCTAssertEqual(phone[0].kind, .touchscreen)
    XCTAssertEqual(phone[0].name, "iPhone")
    XCTAssertTrue(phone[0].capabilities.accelerometer)
  }

  func testTheSiriRemoteAimsOnlyWithAGyroInThisBuild() {
    let without = devices { $0.hasSiriRemote = true }
    XCTAssertEqual(without.map(\.id), [SourceDevice.siriRemoteID])
    XCTAssertEqual(without[0].capabilities, .plainPad, "project 3 adds its touch surface and tilt")
    let with = devices {
      $0.hasSiriRemote = true
      $0.siriRemoteHasGyro = true
    }
    XCTAssertTrue(with[0].capabilities.gyro)
    XCTAssertFalse(with[0].capabilities.accelerometer)
    let ios = devices {
      $0.hasSiriRemote = true
      $0.platform = .ios
    }
    XCTAssertEqual(ios, [])
  }

  func testAnUnknownDeviceIsLeftOut() {
    XCTAssertEqual(devices { $0.connected = ["Keyboard/0/Keyboard"] }, [])
  }
}

final class PlayerSourcesSnapshotTests: XCTestCase {
  private func snapshot(
    attached: [String: Int] = [joe.qualifier: 1], unmirrored: Set<String> = [], remoteGyro: Bool = false
  ) -> PlayerSourcesSnapshot {
    let devices = SourceDeviceCatalog.devices(.init(
      pads: [PadSensors(qualifier: xbox, name: "Xbox")], connected: [xbox, joe.qualifier], phones: [joe],
      absoluteTouchPhones: [joe.qualifier], hasSiriRemote: remoteGyro, siriRemoteHasGyro: remoteGyro, platform: .tvos))
    let input = PlayerSourcesResolver.Input(slotDevices: [1: xbox], devices: devices, attachedPhones: attached, platform: .tvos)
    return PlayerSourcesSnapshot(input: input, phones: [joe], phoneRoles: [:], unmirroredPhones: unmirrored)
  }

  /// The owner's setup: an Xbox pad, an attached phone.
  func testAnXboxPadWithAnAttachedPhone() {
    let current = snapshot()
    XCTAssertEqual(current.sources(forWiimote: 1)[.pointer].source, joe.qualifier)
    XCTAssertEqual(current.attachedPhones(toWiimote: 1), [joe])
    let plan = current.plans()[1]
    // 4 pointer + 12 motion + 11 mirrored buttons.
    XCTAssertEqual(plan?.rows.count, 27)
    XCTAssertEqual(plan?.imuPointer, false)
    XCTAssertEqual(current.plans()[2], .empty)
    XCTAssertFalse(current.siriRemoteAimsByGyro)
  }

  func testMirrorButtonsOffWritesNoButtons() {
    XCTAssertEqual(snapshot(unmirrored: [joe.pid]).plans()[1]?.rows.count, 16)
  }

  func testTheSiriRemotesGyroNeedsTheIntegrator() {
    let current = snapshot(attached: [:], remoteGyro: true)
    XCTAssertEqual(current.sources(forWiimote: 1)[.pointer].source, SourceDevice.siriRemoteID)
    XCTAssertTrue(current.siriRemoteAimsByGyro)
    XCTAssertEqual(current.plans()[1]?.rows.count, 4)
  }
}
