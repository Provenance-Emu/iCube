// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

/// `PlayerSourcesResolver` (input routing redesign, project 1): every row of the automatic-order
/// table, on all four Wii Remotes; one source feeding one player; stale stored choices.
final class PlayerSourcesResolverTests: XCTestCase {
  private typealias Input = PlayerSourcesResolver.Input

  private static let xbox = SourceDevice(id: "MFi/0/Xbox", kind: .pad, name: "Xbox", capabilities: .plainPad)
  private static let xbox2 = SourceDevice(id: "MFi/1/Xbox", kind: .pad, name: "Xbox", capabilities: .plainPad)
  private static let dualSense = SourceDevice(
    id: "MFi/2/DualSense", kind: .pad, name: "DualSense",
    capabilities: SourceDevice.Capabilities(buttons: true, gyro: true, accelerometer: true, touchSurface: .relative))
  private static let touchpadOnly = SourceDevice(
    id: "MFi/3/Touchpad Pad", kind: .pad, name: "Touchpad Pad",
    capabilities: SourceDevice.Capabilities(buttons: true, touchSurface: .relative))
  private static let phone = SourceDevice(id: "DSUClient/0/Joe's iPhone", kind: .phone, name: "Joe's iPhone", capabilities: .phone)
  private static let phone2 = SourceDevice(id: "DSUClient/0/Ann's iPhone", kind: .phone, name: "Ann's iPhone", capabilities: .phone)
  private static let remoteGyro = SourceDevice(
    id: SourceDevice.siriRemoteID, kind: .siriRemote, name: "Siri Remote", capabilities: SourceDevice.Capabilities(gyro: true))
  private static let remoteTouch = SourceDevice(
    id: SourceDevice.siriRemoteID, kind: .siriRemote, name: "Siri Remote",
    capabilities: SourceDevice.Capabilities(touchSurface: .absolute))
  private static let remoteMotion = SourceDevice(
    id: SourceDevice.siriRemoteID, kind: .siriRemote, name: "Siri Remote",
    capabilities: SourceDevice.Capabilities(gyro: true, accelerometer: true))
  private static let touchscreen = SourceDevice(
    id: "iOS/4/Touchscreen", kind: .touchscreen, name: "Touchscreen", capabilities: .phone)
  private static let idleTouchscreen = SourceDevice(
    id: "iOS/4/Touchscreen", kind: .touchscreen, name: "Touchscreen", capabilities: .none)

  /// `own` on `slot`, everything else in `others` connected.
  private func input(
    slot: Int = 1, own: SourceDevice, others: [SourceDevice] = [], attached: [SourceDevice] = [],
    choices: [InputRole: SourceChoice] = [:], platform: PlatformKind = .tvos
  ) -> Input {
    Input(
      slotDevices: [slot: own.id], devices: [own] + others + attached,
      attachedPhones: Dictionary(uniqueKeysWithValues: attached.map { ($0.id, slot) }),
      choices: choices.isEmpty ? [:] : [slot: choices], platform: platform)
  }

  private func sources(_ input: Input, slot: Int = 1) -> PlayerSources {
    PlayerSourcesResolver.resolve(input)[slot - 1]
  }

  // MARK: Automatic order, on every Wii Remote

  func testMacMouseIsOnePointerWithoutHostMotion() throws {
    let id = Self.touchscreen.id
    let mouse = try XCTUnwrap(SourceDeviceCatalog.devices(.init(connected: [id], platform: .ios, usesMouse: true)).first)
    XCTAssertFalse(mouse.capabilities.hasMotion)
    var setup = Input(slotDevices: [1: Self.xbox.id, 2: Self.xbox2.id],
                      devices: [Self.xbox, Self.xbox2, mouse], platform: .ios, mouseDeviceID: id)
    XCTAssertEqual(sources(setup)[.pointer].source, id)
    XCTAssertNil(sources(setup, slot: 2)[.pointer].source)
    setup.choices[2] = [.pointer: .source(id: id, style: .touchFollow)]
    XCTAssertNil(sources(setup)[.pointer].source)
    let plan = SourceBindingPlan.plan(sources: sources(setup, slot: 2), devices: setup.devices)
    XCTAssertEqual(plan.imuPointer, false)
    for (offset, row) in SourceBindingPlan.pointerRows.enumerated() {
      XCTAssertEqual(plan.rows[row], .set(SourceBindingPlan.expression(device: id, input: "Axis \(112 + offset)")))
    }
    setup.slotDevices[1] = id
    XCTAssertEqual(sources(setup)[.pointer].source, id)
    XCTAssertNil(sources(setup, slot: 2)[.pointer].source)
    XCTAssertEqual(SourceBindingPlan.plan(sources: sources(setup), devices: setup.devices), .empty)
  }

  func testMacKeyboardPlayerCanUsePhoneMotionWhileAimingWithMouse() {
    let mouse = Self.idleTouchscreen
    var setup = input(own: mouse, attached: [Self.phone], platform: .ios)
    setup.mouseDeviceID = mouse.id
    XCTAssertEqual(sources(setup)[.pointer].source, Self.phone.id)
    setup.choices[1] = [.pointer: .source(id: mouse.id, style: .touchFollow)]
    XCTAssertEqual(sources(setup)[.buttons].source, mouse.id)
    XCTAssertEqual(sources(setup)[.pointer].source, mouse.id)
    XCTAssertEqual(sources(setup)[.remoteMotion].source, Self.phone.id)
  }

  func testMouseLeavesControllerAndPhonePointersAvailable() {
    var setup = input(own: Self.dualSense, others: [Self.idleTouchscreen], attached: [Self.phone], platform: .ios)
    setup.mouseDeviceID = Self.idleTouchscreen.id
    XCTAssertEqual(sources(setup)[.pointer].pointerStyle, .gyro)
    setup.choices[1] = [.pointer: .source(id: Self.idleTouchscreen.id, style: .touchFollow)]
    XCTAssertEqual(sources(setup)[.pointer].source, Self.idleTouchscreen.id)
    XCTAssertEqual(sources(setup)[.remoteMotion].source, Self.dualSense.id)
    setup.choices[1] = [.pointer: .off]
    XCTAssertNil(sources(setup)[.pointer].source)
    setup.choices = [:]
    setup.slotDevices[1] = Self.xbox.id
    setup.devices.append(Self.xbox)
    XCTAssertEqual(sources(setup)[.pointer].source, Self.phone.id)
  }

  func testButtonsAreTheSlotsOwnDevice() {
    for slot in PlayerSourcesResolver.slots {
      let result = sources(input(slot: slot, own: Self.xbox, others: [Self.remoteGyro], attached: [Self.phone]), slot: slot)
      XCTAssertEqual(result[.buttons].source, Self.xbox.id, "Wii Remote \(slot)")
    }
  }

  func testPointerPrefersOwnPadGyro() {
    for slot in PlayerSourcesResolver.slots {
      let result = sources(input(slot: slot, own: Self.dualSense, others: [Self.remoteGyro], attached: [Self.phone]), slot: slot)
      XCTAssertEqual(result[.pointer], RoleAssignment(role: .pointer, source: Self.dualSense.id, pointerStyle: .gyro), "Wii Remote \(slot)")
    }
  }

  func testPointerThenOwnPadTouchpad() {
    for slot in PlayerSourcesResolver.slots {
      let result = sources(input(slot: slot, own: Self.touchpadOnly, others: [Self.remoteGyro], attached: [Self.phone]), slot: slot)
      XCTAssertEqual(result[.pointer], RoleAssignment(role: .pointer, source: Self.touchpadOnly.id, pointerStyle: .touchDrag), "Wii Remote \(slot)")
    }
  }

  func testPointerThenAttachedPhone() {
    for slot in PlayerSourcesResolver.slots {
      let result = sources(input(slot: slot, own: Self.xbox, others: [Self.remoteGyro], attached: [Self.phone]), slot: slot)
      XCTAssertEqual(result[.pointer].source, Self.phone.id, "Wii Remote \(slot)")
      XCTAssertNil(result[.pointer].pointerStyle, "the phone has not said how it aims")
    }
  }

  func testPointerThenSiriRemoteGyroElseTouch() {
    for slot in PlayerSourcesResolver.slots {
      let gyro = sources(input(slot: slot, own: Self.xbox, others: [Self.remoteGyro]), slot: slot)
      XCTAssertEqual(gyro[.pointer], RoleAssignment(role: .pointer, source: SourceDevice.siriRemoteID, pointerStyle: .gyro), "Wii Remote \(slot)")
      let touch = sources(input(slot: slot, own: Self.xbox, others: [Self.remoteTouch]), slot: slot)
      XCTAssertEqual(touch[.pointer], RoleAssignment(role: .pointer, source: SourceDevice.siriRemoteID, pointerStyle: .touchFollow), "Wii Remote \(slot)")
    }
  }

  func testPointerNoneWhenNothingCanAim() {
    for slot in PlayerSourcesResolver.slots {
      XCTAssertNil(sources(input(slot: slot, own: Self.xbox), slot: slot)[.pointer].source, "Wii Remote \(slot)")
    }
  }

  func testRemoteMotionOrder() {
    for slot in PlayerSourcesResolver.slots {
      let own = sources(input(slot: slot, own: Self.dualSense, others: [Self.remoteMotion], attached: [Self.phone]), slot: slot)
      XCTAssertEqual(own[.remoteMotion].source, Self.dualSense.id, "own pad first, Wii Remote \(slot)")
      let phone = sources(input(slot: slot, own: Self.xbox, others: [Self.remoteMotion], attached: [Self.phone]), slot: slot)
      XCTAssertEqual(phone[.remoteMotion].source, Self.phone.id, "then the attached phone, Wii Remote \(slot)")
      let remote = sources(input(slot: slot, own: Self.xbox, others: [Self.remoteMotion]), slot: slot)
      XCTAssertEqual(remote[.remoteMotion].source, SourceDevice.siriRemoteID, "then a Siri Remote with motion, Wii Remote \(slot)")
      let gyroOnly = sources(input(slot: slot, own: Self.xbox, others: [Self.remoteGyro]), slot: slot)
      XCTAssertNil(gyroOnly[.remoteMotion].source, "a remote without an accelerometer cannot tilt, Wii Remote \(slot)")
      XCTAssertNil(sources(input(slot: slot, own: Self.xbox), slot: slot)[.remoteMotion].source, "none, Wii Remote \(slot)")
    }
  }

  func testNunchukMotionIsNoneUnlessChosen() {
    for slot in PlayerSourcesResolver.slots {
      let automatic = sources(input(slot: slot, own: Self.dualSense, attached: [Self.phone]), slot: slot)
      XCTAssertNil(automatic[.nunchukMotion].source, "Wii Remote \(slot)")
      let chosen = sources(input(
        slot: slot, own: Self.xbox, attached: [Self.phone],
        choices: [.nunchukMotion: .source(id: Self.phone.id, style: nil)]), slot: slot)
      XCTAssertEqual(chosen[.nunchukMotion].source, Self.phone.id, "Wii Remote \(slot)")
      XCTAssertNil(chosen[.remoteMotion].source, "one phone has one set of sensors, Wii Remote \(slot)")
      XCTAssertEqual(chosen[.pointer].source, Self.phone.id, "the pointer is not a motion role")
    }
  }

  func testAnUnboundSlotHasNoSources() {
    let result = PlayerSourcesResolver.resolve(Input(slotDevices: [:], devices: [Self.remoteGyro, Self.phone], platform: .tvos))
    XCTAssertEqual(result, PlayerSourcesResolver.slots.map { PlayerSources.empty(slot: $0) })
  }

  func testADisconnectedOwnDeviceStillHoldsTheButtons() {
    let result = sources(Input(slotDevices: [1: "MFi/7/Gone"], devices: [Self.remoteGyro], platform: .tvos))
    XCTAssertEqual(result[.buttons].source, "MFi/7/Gone")
    XCTAssertEqual(result[.pointer].source, SourceDevice.siriRemoteID)
  }

  // MARK: The touchscreen

  func testIOSTouchscreenAimsWithItsModeAndIgnoresAChoice() {
    for style in PointerStyle.allCases {
      var touch = input(own: Self.touchscreen, choices: [.pointer: .off], platform: .ios)
      touch.touchscreenStyle = style
      XCTAssertEqual(sources(touch)[.pointer], RoleAssignment(role: .pointer, source: Self.touchscreen.id, pointerStyle: style))
      XCTAssertEqual(PlayerSourcesResolver.options(for: .pointer, slot: 1, input: touch), [])
      XCTAssertEqual(PlayerSourcesResolver.honouredChoice(for: .pointer, slot: 1, input: touch), .automatic)
    }
    XCTAssertEqual(sources(input(own: Self.touchscreen, platform: .ios))[.remoteMotion].source, Self.touchscreen.id)
  }

  func testTVTouchscreenSlotFallsToTheSiriRemote() {
    let result = sources(input(own: Self.idleTouchscreen, others: [Self.remoteGyro]))
    XCTAssertEqual(result[.pointer].source, SourceDevice.siriRemoteID)
    XCTAssertNil(result[.remoteMotion].source)
  }

  // MARK: A phone

  func testAPhoneThatIsThePlayerAimsAndTiltsItself() {
    let result = sources(input(own: Self.phone, others: [Self.remoteGyro]))
    XCTAssertEqual(result[.buttons].source, Self.phone.id)
    XCTAssertEqual(result[.pointer].source, Self.phone.id)
    XCTAssertEqual(result[.remoteMotion].source, Self.phone.id)
  }

  func testAPhonesOwnStyleIsReported() {
    var attached = input(own: Self.xbox, attached: [Self.phone])
    attached.phoneStyles = [Self.phone.id: .touchDrag]
    XCTAssertEqual(sources(attached)[.pointer].pointerStyle, .touchDrag)
  }

  func testAPhoneWithoutAbsoluteTouchAimsByGyro() {
    var old = Self.phone
    old.capabilities.touchSurface = .relative
    XCTAssertEqual(sources(input(own: Self.xbox, attached: [old]))[.pointer].pointerStyle, .gyro)
  }

  func testAPhoneAttachedElsewhereIsNotOffered() {
    let both = Input(
      slotDevices: [1: Self.xbox.id, 2: Self.xbox2.id], devices: [Self.xbox, Self.xbox2, Self.phone],
      attachedPhones: [Self.phone.id: 2], platform: .tvos)
    let result = PlayerSourcesResolver.resolve(both)
    XCTAssertNil(result[0][.pointer].source)
    XCTAssertEqual(result[1][.pointer].source, Self.phone.id)
    XCTAssertEqual(PlayerSourcesResolver.options(for: .pointer, slot: 1, input: both), [])
    XCTAssertEqual(PlayerSourcesResolver.options(for: .pointer, slot: 2, input: both).map(\.source), [Self.phone.id])
  }

  // MARK: One source feeds one player

  func testTheSiriRemoteGoesToTheLowestPlayerThatNeedsIt() {
    let two = Input(
      slotDevices: [1: Self.dualSense.id, 2: Self.xbox.id, 3: Self.xbox2.id],
      devices: [Self.dualSense, Self.xbox, Self.xbox2, Self.remoteMotion], platform: .tvos)
    let result = PlayerSourcesResolver.resolve(two)
    XCTAssertEqual(result[0][.pointer].source, Self.dualSense.id, "Player 1 has its own gyro")
    XCTAssertEqual(result[1][.pointer].source, SourceDevice.siriRemoteID)
    XCTAssertEqual(result[1][.remoteMotion].source, SourceDevice.siriRemoteID)
    XCTAssertNil(result[2][.pointer].source, "the remote is Player 2's")
    XCTAssertNil(result[2][.remoteMotion].source)
  }

  func testAChoiceBeatsALowerPlayersAutomaticOrder() {
    var two = Input(
      slotDevices: [1: Self.xbox.id, 2: Self.xbox2.id], devices: [Self.xbox, Self.xbox2, Self.remoteGyro], platform: .tvos)
    two.choices = [2: [.pointer: .source(id: SourceDevice.siriRemoteID, style: .gyro)]]
    let result = PlayerSourcesResolver.resolve(two)
    XCTAssertNil(result[0][.pointer].source)
    XCTAssertEqual(result[1][.pointer].source, SourceDevice.siriRemoteID)
    // And Player 1's picker no longer offers it.
    XCTAssertEqual(PlayerSourcesResolver.options(for: .pointer, slot: 1, input: two), [])
  }

  func testTwoPlayersChoosingTheSameDeviceTheLowerOneWins() {
    var two = Input(
      slotDevices: [1: Self.xbox.id, 2: Self.xbox2.id], devices: [Self.xbox, Self.xbox2, Self.remoteGyro], platform: .tvos)
    let remote = SourceChoice.source(id: SourceDevice.siriRemoteID, style: nil)
    two.choices = [1: [.pointer: remote], 2: [.pointer: remote]]
    let result = PlayerSourcesResolver.resolve(two)
    XCTAssertEqual(result[0][.pointer].source, SourceDevice.siriRemoteID)
    XCTAssertNil(result[1][.pointer].source)
  }

  func testAnotherPlayersPadIsNeverASource() {
    var two = Input(slotDevices: [1: Self.xbox.id, 2: Self.dualSense.id], devices: [Self.xbox, Self.dualSense], platform: .tvos)
    two.choices = [1: [.pointer: .source(id: Self.dualSense.id, style: .gyro), .remoteMotion: .source(id: Self.dualSense.id, style: nil)]]
    let result = PlayerSourcesResolver.resolve(two)
    XCTAssertNil(result[0][.pointer].source)
    XCTAssertNil(result[0][.remoteMotion].source)
    XCTAssertEqual(result[1][.pointer].source, Self.dualSense.id)
  }

  func testASparePadCanBeChosenButIsNeverAutomatic() {
    var spare = input(own: Self.xbox, others: [Self.dualSense])
    XCTAssertNil(sources(spare)[.pointer].source)
    XCTAssertEqual(
      PlayerSourcesResolver.options(for: .pointer, slot: 1, input: spare).map(\.pointerStyle), [.gyro, .touchDrag])
    spare.choices = [1: [.pointer: .source(id: Self.dualSense.id, style: .touchDrag), .remoteMotion: .source(id: Self.dualSense.id, style: nil)]]
    XCTAssertEqual(sources(spare)[.pointer], RoleAssignment(role: .pointer, source: Self.dualSense.id, pointerStyle: .touchDrag))
    XCTAssertEqual(sources(spare)[.remoteMotion].source, Self.dualSense.id)
  }

  // MARK: A gyro pointer and Remote motion share a device

  func testAutomaticRemoteMotionFollowsASparePadsGyroPointer() {
    // Own pad with an accelerometer but no gyro; the spare DualSense is picked to aim.
    let tilt = SourceDevice(
      id: "MFi/4/Tilt Pad", kind: .pad, name: "Tilt Pad", capabilities: SourceDevice.Capabilities(buttons: true, accelerometer: true))
    let spare = input(own: tilt, others: [Self.dualSense], choices: [.pointer: .source(id: Self.dualSense.id, style: .gyro)])
    XCTAssertEqual(sources(spare)[.pointer], RoleAssignment(role: .pointer, source: Self.dualSense.id, pointerStyle: .gyro))
    XCTAssertEqual(sources(spare)[.remoteMotion].source, Self.dualSense.id, "the IMU pointer reads the Remote motion rows")
  }

  func testAChosenRemoteMotionRulesOutAnotherDevicesGyroPointer() {
    let choices: [InputRole: SourceChoice] = [
      .pointer: .source(id: Self.dualSense.id, style: .gyro), .remoteMotion: .source(id: Self.phone.id, style: nil),
    ]
    var phoneMotion = input(own: Self.xbox, others: [Self.dualSense], attached: [Self.phone], choices: choices)
    XCTAssertEqual(sources(phoneMotion)[.remoteMotion].source, Self.phone.id, "the chosen motion stands")
    XCTAssertEqual(sources(phoneMotion)[.pointer].source, Self.phone.id, "the spare pad's gyro cannot aim: the next in order")
    let offered = PlayerSourcesResolver.options(for: .pointer, slot: 1, input: phoneMotion)
    XCTAssertFalse(offered.contains { $0.source == Self.dualSense.id && $0.pointerStyle == .gyro })
    XCTAssertTrue(offered.contains { $0.source == Self.dualSense.id && $0.pointerStyle == .touchDrag }, "its touchpad still can")
    XCTAssertEqual(PlayerSourcesResolver.honouredChoice(for: .pointer, slot: 1, input: phoneMotion), .automatic)

    phoneMotion.choices = [1: [.pointer: .source(id: Self.dualSense.id, style: .gyro), .remoteMotion: .off]]
    XCTAssertNil(sources(phoneMotion)[.remoteMotion].source)
    XCTAssertNotEqual(sources(phoneMotion)[.pointer].source, Self.dualSense.id)
  }

  func testRemoteMotionOffLeavesTheOwnPadsGyroPointer() {
    let off = input(own: Self.dualSense, choices: [.remoteMotion: .off])
    XCTAssertEqual(sources(off)[.pointer], RoleAssignment(role: .pointer, source: Self.dualSense.id, pointerStyle: .gyro))
    XCTAssertNil(sources(off)[.remoteMotion].source)
  }

  // MARK: Choices

  func testOffAndOwnDeviceChoices() {
    let off = input(own: Self.dualSense, choices: [.pointer: .off, .remoteMotion: .off])
    XCTAssertNil(sources(off)[.pointer].source)
    XCTAssertNil(sources(off)[.remoteMotion].source)
    let touchpad = input(own: Self.dualSense, choices: [.pointer: .source(id: SourceDevice.ownDeviceID, style: .touchDrag)])
    XCTAssertEqual(sources(touchpad)[.pointer].pointerStyle, .touchDrag)
    XCTAssertEqual(
      PlayerSourcesResolver.honouredChoice(for: .pointer, slot: 1, input: touchpad),
      .source(id: SourceDevice.ownDeviceID, style: .touchDrag))
  }

  func testOptionsNameTheOwnDeviceAsOwn() {
    let options = PlayerSourcesResolver.options(
      for: .pointer, slot: 1, input: input(own: Self.dualSense, others: [Self.remoteGyro], attached: [Self.phone]))
    XCTAssertEqual(options.map(\.choice), [
      .source(id: SourceDevice.ownDeviceID, style: .gyro),
      .source(id: SourceDevice.ownDeviceID, style: .touchDrag),
      .source(id: Self.phone.id, style: nil),
      .source(id: SourceDevice.siriRemoteID, style: .gyro),
    ])
    XCTAssertEqual(PlayerSourcesResolver.options(for: .buttons, slot: 1, input: input(own: Self.dualSense)), [])
  }

  func testAStaleChoiceFallsBackToAutomatic() {
    // The chosen phone is gone: Automatic's order applies, and the picker shows Automatic.
    let gone = input(own: Self.xbox, others: [Self.remoteGyro], choices: [.pointer: .source(id: Self.phone.id, style: nil)])
    XCTAssertEqual(sources(gone)[.pointer].source, SourceDevice.siriRemoteID)
    XCTAssertEqual(PlayerSourcesResolver.honouredChoice(for: .pointer, slot: 1, input: gone), .automatic)
    // The pad was swapped for one without a gyro: "own gyro" cannot be honoured.
    let swapped = input(own: Self.xbox, attached: [Self.phone], choices: [.pointer: .source(id: SourceDevice.ownDeviceID, style: .gyro)])
    XCTAssertEqual(sources(swapped)[.pointer].source, Self.phone.id)
    // It comes back with its device.
    let back = input(own: Self.xbox, others: [Self.remoteGyro], attached: [Self.phone], choices: [.pointer: .source(id: Self.phone.id, style: nil)])
    XCTAssertEqual(sources(back)[.pointer].source, Self.phone.id)
    XCTAssertEqual(PlayerSourcesResolver.honouredChoice(for: .pointer, slot: 1, input: back), .source(id: Self.phone.id, style: nil))
  }

  func testAPhonesStoredStyleDoesNotMakeItsChoiceStale() {
    var styled = input(own: Self.xbox, others: [Self.remoteGyro], attached: [Self.phone], choices: [.pointer: .source(id: Self.phone.id, style: .touchFollow)])
    styled.phoneStyles = [Self.phone.id: .gyro]
    XCTAssertEqual(sources(styled)[.pointer], RoleAssignment(role: .pointer, source: Self.phone.id, pointerStyle: .gyro))
  }

  func testTwoAttachedPhonesTheFirstByIDIsAutomatic() {
    let result = sources(input(own: Self.xbox, attached: [Self.phone, Self.phone2]))
    XCTAssertEqual(result[.pointer].source, Self.phone2.id)
    let chosen = sources(input(own: Self.xbox, attached: [Self.phone, Self.phone2], choices: [.nunchukMotion: .source(id: Self.phone2.id, style: nil)]))
    XCTAssertEqual(chosen[.nunchukMotion].source, Self.phone2.id)
    XCTAssertEqual(chosen[.remoteMotion].source, Self.phone.id, "the second phone tilts the remote")
  }
}

/// `SourceChoiceStore`, `PhoneRoleStore` and `PhoneAttachments`.
final class SourceStoresTests: XCTestCase {
  private func makeDefaults(_ name: String = #function) throws -> UserDefaults {
    let suite = "SourceStoresTests." + name
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    return defaults
  }

  func testChoicesRoundTripAndAutomaticRemoves() throws {
    let store = SourceChoiceStore(defaults: try makeDefaults())
    XCTAssertEqual(store.choice(slot: 3, role: .pointer), .automatic)
    store.set(.source(id: "DSUClient/0/Joe's iPhone", style: nil), slot: 3, role: .pointer)
    store.set(.off, slot: 3, role: .nunchukMotion)
    store.set(.source(id: SourceDevice.ownDeviceID, style: .touchDrag), slot: 1, role: .pointer)
    XCTAssertEqual(store.choices(), [
      1: [.pointer: .source(id: SourceDevice.ownDeviceID, style: .touchDrag)],
      3: [.pointer: .source(id: "DSUClient/0/Joe's iPhone", style: nil), .nunchukMotion: .off],
    ])
    store.set(.automatic, slot: 3, role: .pointer)
    store.set(.automatic, slot: 3, role: .nunchukMotion)
    store.set(.automatic, slot: 1, role: .pointer)
    XCTAssertEqual(store.choices(), [:])
    XCTAssertNil(store.defaults.data(forKey: SourceChoiceStore.defaultsKey))
  }

  func testTheOldPointerSourcePickMigratesOnce() throws {
    let cases: [(String, SourceChoice?)] = [
      ("padGyro", .source(id: SourceDevice.ownDeviceID, style: .gyro)),
      ("padTouchpad", .source(id: SourceDevice.ownDeviceID, style: .touchDrag)),
      ("phoneGyro", .source(id: SourceDevice.ownDeviceID, style: nil)),
      ("remoteGyro", .source(id: SourceDevice.siriRemoteID, style: .gyro)),
      ("deviceGyro", nil), ("touchFollow", nil), ("touchDrag", nil), ("none", nil), ("nonsense", nil),
    ]
    for (legacy, expected) in cases {
      let defaults = try makeDefaults("migrate." + legacy)
      defaults.set(legacy, forKey: SourceChoiceStore.legacyPointerOverrideKey)
      let store = SourceChoiceStore(defaults: defaults)
      XCTAssertEqual(store.choice(slot: 1, role: .pointer), expected ?? .automatic, legacy)
      XCTAssertNil(defaults.string(forKey: SourceChoiceStore.legacyPointerOverrideKey), "read once: \(legacy)")
      XCTAssertEqual(store.choices().keys.sorted(), expected == nil ? [] : [1], legacy)
    }
  }

  func testANewPickWinsOverALeftoverOldOne() throws {
    let defaults = try makeDefaults()
    let store = SourceChoiceStore(defaults: defaults)
    store.set(.off, slot: 1, role: .pointer)
    defaults.set("remoteGyro", forKey: SourceChoiceStore.legacyPointerOverrideKey)
    XCTAssertEqual(store.choice(slot: 1, role: .pointer), .off)
    XCTAssertNil(defaults.string(forKey: SourceChoiceStore.legacyPointerOverrideKey))
  }

  func testPhoneRolesAndMirrorButtons() throws {
    let store = PhoneRoleStore(defaults: try makeDefaults())
    XCTAssertNil(store.role(pid: "a"))
    XCTAssertTrue(store.mirrorsButtons(pid: "a"), "on by default")
    store.setRole(.attached(toWiimote: 2), pid: "a")
    store.setRole(.player(wiimote: nil), pid: "b")
    store.setMirrorsButtons(false, pid: "a")
    XCTAssertEqual(store.roles(), ["a": .attached(toWiimote: 2), "b": .player(wiimote: nil)])
    XCTAssertFalse(store.mirrorsButtons(pid: "a"))
    store.setRole(nil, pid: "a")
    XCTAssertEqual(store.roles(), ["b": .player(wiimote: nil)])
    XCTAssertFalse(store.mirrorsButtons(pid: "a"), "forgetting the role keeps the switch")
    store.setMirrorsButtons(true, pid: "a")
    store.setRole(nil, pid: "b")
    XCTAssertNil(store.defaults.data(forKey: PhoneRoleStore.defaultsKey))
  }

  func testPhoneDevicesMatchARowsDescription() {
    let devices = PhoneAttachments.devices(
      ownedDescriptions: ["pid-1": "Joe's iPhone", "pid-2": "Not Connected"], names: ["pid-1": "Joe’s iPhone"],
      connected: ["MFi/0/Xbox", "DSUClient/0/Joe's iPhone", "DSUClient/1/Other Server"])
    XCTAssertEqual(devices, [PhoneDevice(pid: "pid-1", qualifier: "DSUClient/0/Joe's iPhone", name: "Joe’s iPhone")])
  }

  func testAnAttachmentHoldsOnlyWhileItCanWork() {
    let phone = PhoneDevice(pid: "p", qualifier: "DSUClient/0/Joe's iPhone", name: "Joe's iPhone")
    let roles: [String: PhoneRole] = ["p": .attached(toWiimote: 1)]
    let pad = "MFi/0/Xbox"
    func attached(slots: [Int: String], connected: Set<String>) -> [String: Int] {
      PhoneAttachments.effective(phones: [phone], roles: roles, slotDevices: slots, connected: connected)
    }
    XCTAssertEqual(attached(slots: [1: pad], connected: [pad, phone.qualifier]), [phone.qualifier: 1])
    XCTAssertEqual(attached(slots: [1: pad], connected: [phone.qualifier]), [:], "the player's pad is off")
    XCTAssertEqual(attached(slots: [:], connected: [phone.qualifier]), [:], "nobody to attach to")
    XCTAssertEqual(attached(slots: [1: "iOS/4/Touchscreen"], connected: ["iOS/4/Touchscreen", phone.qualifier]), [:])
    XCTAssertEqual(
      PhoneAttachments.effective(phones: [phone], roles: roles, slotDevices: [1: "iOS/4/Touchscreen"],
                                 connected: ["iOS/4/Touchscreen", phone.qualifier], usesDesktopInput: true),
      [phone.qualifier: 1])
    XCTAssertEqual(attached(slots: [1: pad, 2: phone.qualifier], connected: [pad, phone.qualifier]), [:], "it is a player")
    XCTAssertEqual(attached(slots: [1: pad], connected: [pad]), [:], "the phone left")
    XCTAssertEqual(
      PhoneAttachments.effective(phones: [phone], roles: ["p": .player(wiimote: nil)], slotDevices: [1: pad], connected: [pad, phone.qualifier]),
      [:])
  }

  func testTwoPhonesThatRememberOnePlayerTheLowestPidHasIt() {
    let first = PhoneDevice(pid: "a", qualifier: "DSUClient/0/Ann's iPhone", name: "Ann's iPhone")
    let second = PhoneDevice(pid: "b", qualifier: "DSUClient/0/Joe's iPhone", name: "Joe's iPhone")
    let pad = "MFi/0/Xbox"
    let attached = PhoneAttachments.effective(
      phones: [second, first], roles: ["a": .attached(toWiimote: 1), "b": .attached(toWiimote: 1)], slotDevices: [1: pad],
      connected: [pad, first.qualifier, second.qualifier])
    XCTAssertEqual(attached, [first.qualifier: 1])
  }
}
