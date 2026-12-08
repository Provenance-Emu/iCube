// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

/// A setup for the Inputs rows, as plain values: the hub and player screen builder tests use it too.
struct InputsFixture {
  static let xbox = "MFi/0/Xbox Wireless Controller"
  static let dualSense = "MFi/1/DualSense"
  static let touchscreen = "iOS/4/Touchscreen"
  static let joe = PhoneDevice(pid: "pid-joe", qualifier: "DSUClient/0/Joe's iPhone", name: "Joe's iPhone")

  var slotDevices: [Int: String] = [1: InputsFixture.xbox]
  var pads: [PadSensors] = [
    PadSensors(qualifier: InputsFixture.xbox, name: "Xbox"),
    PadSensors(qualifier: InputsFixture.dualSense, name: "DualSense", hasGyro: true, hasAccelerometer: true, hasTouchpad: true),
  ]
  /// Pads that are connected; a pad in `pads` that is not here is off.
  var connectedPads: [String] = [InputsFixture.xbox]
  var phones: [PhoneDevice] = []
  var attached: [String: Int] = [:]
  var siriRemote = false
  var siriRemoteHasGyro = false
  var platform: PlatformKind = .tvos
  var choices: [Int: [InputRole: SourceChoice]] = [:]
  var touchscreenStyle: PointerStyle = .touchFollow
  var phoneStyles: [String: PointerStyle] = [:]
  var unmirrored: Set<String> = []
  var report = SourceBindingReport()

  var snapshot: PlayerSourcesSnapshot {
    let touchscreens = slotDevices.values.filter { $0.hasSuffix(SourceDeviceCatalog.touchscreenSuffix) }
    let devices = SourceDeviceCatalog.devices(.init(
      pads: pads, connected: connectedPads + phones.map(\.qualifier) + touchscreens, phones: phones,
      absoluteTouchPhones: Set(phones.map(\.qualifier)), hasSiriRemote: siriRemote, siriRemoteHasGyro: siriRemoteHasGyro,
      platform: platform, deviceModel: platform == .tvos ? "Apple TV" : "iPad"))
    let input = PlayerSourcesResolver.Input(
      slotDevices: slotDevices, devices: devices, attachedPhones: attached, choices: choices, platform: platform,
      touchscreenStyle: touchscreenStyle, phoneStyles: phoneStyles)
    return PlayerSourcesSnapshot(input: input, phones: phones, phoneRoles: [:], unmirroredPhones: unmirrored, report: report)
  }

  func model(wiimote: Int = 1, hasNunchuk: Bool = false) -> PlayerInputsModel? {
    PlayerInputsModel.make(snapshot: snapshot, wiimote: wiimote, hasNunchuk: hasNunchuk)
  }

  /// Every bound Wii Remote's model, as `ControllerHubState.inputs` holds them.
  var hubInputs: [Int: PlayerInputsModel] {
    var out: [Int: PlayerInputsModel] = [:]
    for wiimote in slotDevices.keys { out[wiimote] = model(wiimote: wiimote) }
    return out
  }
}

final class PlayerInputsModelTests: XCTestCase {
  private typealias Fixture = InputsFixture

  func testAnUnboundWiiRemoteHasNoModel() {
    XCTAssertNil(Fixture().model(wiimote: 2))
  }

  func testAPlainPadWithNothingElseSaysWhatWouldAim() throws {
    let model = try XCTUnwrap(Fixture().model())
    XCTAssertEqual(model.buttons, "Xbox")
    XCTAssertEqual(model.rows.map(\.role), [.pointer, .remoteMotion])
    let pointer = try XCTUnwrap(model.row(.pointer))
    XCTAssertEqual(pointer.value, "No pointer")
    XCTAssertEqual(pointer.options, [])
    XCTAssertEqual(pointer.explanation, "Pair an iPhone or connect a controller with motion.")
    XCTAssertEqual(model.row(.remoteMotion)?.value, "None")
    XCTAssertEqual(model.pointerKind, .none)
    XCTAssertEqual(model.pointerHeadline, "No pointer")

    var ios = Fixture()
    ios.platform = .ios
    XCTAssertEqual(ios.model()?.row(.pointer)?.explanation, "Connect a controller with motion.")
  }

  func testAGyroPadAimsWithItsOwnGyroAndOffersItsTouchpad() throws {
    var fixture = Fixture()
    fixture.slotDevices = [1: Fixture.dualSense]
    fixture.connectedPads = [Fixture.dualSense]
    let model = try XCTUnwrap(fixture.model())
    let pointer = try XCTUnwrap(model.row(.pointer))
    XCTAssertEqual(pointer.value, "DualSense gyro")
    XCTAssertEqual(pointer.options.map(\.title), ["Automatic", "Off", "DualSense gyro", "DualSense touchpad"])
    XCTAssertEqual(pointer.selected, .automatic)
    XCTAssertNil(pointer.explanation)
    XCTAssertEqual(model.row(.remoteMotion)?.value, "DualSense")
    XCTAssertEqual(model.pointerKind, .ownGyro)
    XCTAssertEqual(model.pointerHeadline, "Pointer: DualSense gyro")

    fixture.choices = [1: [.pointer: .source(id: SourceDevice.ownDeviceID, style: .touchDrag)]]
    let touchpad = try XCTUnwrap(fixture.model())
    XCTAssertEqual(touchpad.row(.pointer)?.value, "DualSense touchpad")
    XCTAssertEqual(touchpad.row(.pointer)?.selected, .source(id: SourceDevice.ownDeviceID, style: .touchDrag))
    XCTAssertEqual(touchpad.pointerKind, .ownTouchpad)

    fixture.choices = [1: [.pointer: .off]]
    let off = try XCTUnwrap(fixture.model())
    XCTAssertEqual(off.row(.pointer)?.value, "Off")
    XCTAssertEqual(off.pointerKind, .none)
  }

  /// The owner's setup.
  func testAnAttachedPhoneAimsAndMovesForAPlainPad() throws {
    var fixture = Fixture()
    fixture.phones = [Fixture.joe]
    fixture.attached = [Fixture.joe.qualifier: 1]
    fixture.phoneStyles = [Fixture.joe.qualifier: .touchFollow]
    let model = try XCTUnwrap(fixture.model(hasNunchuk: true))
    XCTAssertEqual(model.row(.pointer)?.value, "Joe's iPhone · Touch – Follow")
    XCTAssertEqual(model.row(.pointer)?.options.map(\.title), ["Automatic", "Off", "Joe's iPhone · Touch – Follow"])
    XCTAssertEqual(model.row(.remoteMotion)?.value, "Joe's iPhone")
    XCTAssertEqual(model.row(.nunchukMotion)?.value, "None")
    XCTAssertEqual(model.row(.nunchukMotion)?.options.map(\.title), ["Automatic", "Off", "Joe's iPhone"])
    XCTAssertNil(model.row(.nunchukMotion)?.explanation)
    XCTAssertEqual(model.pointerKind, .other)
    XCTAssertEqual(model.phones, [PlayerInputsModel.Phone(
      pid: "pid-joe", name: "Joe's iPhone", role: .attached(toWiimote: 1),
      options: [
        .init(title: "Its own player", role: .player(wiimote: nil)),
        .init(title: "Attached to Wii Remote 1", role: .attached(toWiimote: 1)),
      ],
      mirrorsButtons: true)])

    fixture.phoneStyles = [:]
    XCTAssertEqual(fixture.model()?.row(.pointer)?.value, "Joe's iPhone", "the phone has not said how it aims")
    fixture.unmirrored = ["pid-joe"]
    XCTAssertEqual(fixture.model()?.phones.first?.mirrorsButtons, false)
  }

  func testAPhoneThatIsThePlayerCanBeAttachedToAPadsPlayer() throws {
    var fixture = Fixture()
    fixture.phones = [Fixture.joe]
    fixture.slotDevices = [1: Fixture.xbox, 2: Fixture.joe.qualifier]
    let phone = try XCTUnwrap(fixture.model(wiimote: 2)?.phones.first)
    XCTAssertEqual(phone.role, .player(wiimote: nil))
    XCTAssertNil(phone.mirrorsButtons)
    XCTAssertEqual(phone.options.map(\.role), [.player(wiimote: nil), .attached(toWiimote: 1)])
    XCTAssertEqual(fixture.model(wiimote: 1)?.phones, [], "not this player's")

    // Alone, it has nobody to attach to.
    fixture.slotDevices = [1: Fixture.joe.qualifier]
    fixture.connectedPads = []
    XCTAssertEqual(fixture.model()?.phones.first?.options.map(\.role), [.player(wiimote: nil)])
  }

  func testTheSiriRemotesGyro() throws {
    var fixture = Fixture()
    fixture.siriRemote = true
    fixture.siriRemoteHasGyro = true
    let model = try XCTUnwrap(fixture.model())
    XCTAssertEqual(model.row(.pointer)?.value, "Siri Remote")
    XCTAssertEqual(model.row(.pointer)?.options.map(\.title), ["Automatic", "Off", "Siri Remote"])
    XCTAssertEqual(model.pointerKind, .siriRemoteGyro)
    XCTAssertEqual(model.row(.remoteMotion)?.value, "None", "the remote's tilt is project 3")
  }

  func testACustomBindingIsNamed() throws {
    var fixture = Fixture()
    fixture.phones = [Fixture.joe]
    fixture.attached = [Fixture.joe.qualifier: 1]
    fixture.report.customRoles = [1: [.pointer]]
    let model = try XCTUnwrap(fixture.model())
    XCTAssertEqual(model.row(.pointer)?.value, "Custom binding")
    XCTAssertEqual(model.row(.pointer)?.isCustom, true)
    XCTAssertNotNil(model.row(.pointer)?.explanation)
    XCTAssertEqual(model.row(.remoteMotion)?.isCustom, false)
  }

  func testTheOnScreenControlsOnIOSKeepTheirOwnRows() throws {
    var fixture = Fixture()
    fixture.platform = .ios
    fixture.slotDevices = [1: Fixture.touchscreen]
    fixture.connectedPads = []
    fixture.touchscreenStyle = .gyro
    let model = try XCTUnwrap(fixture.model())
    XCTAssertEqual(model.rows, [])
    XCTAssertEqual(model.pointerHeadline, "Pointer: iPad gyro")
    fixture.touchscreenStyle = .touchDrag
    XCTAssertEqual(fixture.model()?.pointerHeadline, "Pointer: Touch (Drag)")
  }

  func testASourceAnotherPlayerHoldsIsNotOffered() throws {
    var fixture = Fixture()
    fixture.slotDevices = [1: Fixture.xbox, 2: Fixture.dualSense]
    fixture.connectedPads = [Fixture.xbox, Fixture.dualSense]
    XCTAssertEqual(fixture.model(wiimote: 1)?.row(.pointer)?.options, [])
    XCTAssertEqual(fixture.model(wiimote: 2)?.row(.pointer)?.value, "DualSense gyro")
  }
}
