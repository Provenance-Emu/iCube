// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

private let xbox = "MFi/0/Xbox Wireless Controller"
private let xbox2 = "MFi/1/Xbox Wireless Controller"
private let dualSense = "MFi/2/DualSense"
private let wiiTouchscreen = "iOS/4/Touchscreen"
private let joe = PhoneDevice(pid: "pid-joe", qualifier: "DSUClient/0/Joe's iPhone", name: "Joe's iPhone")
private let ann = PhoneDevice(pid: "pid-ann", qualifier: "DSUClient/0/Ann's iPhone", name: "Ann's iPhone")

/// A tvOS Wii title: nothing holds Wii Remote 1 for the touchscreen.
private func state(
  wii: [String] = ["", "", "", ""], inactive: Set<Int> = [], connected: [String], phones: [PhoneDevice] = [joe],
  roles: [String: PhoneRole] = [:], motionless: [String] = [xbox, xbox2], isWii: Bool = true
) -> ControllerStateStore.State {
  func slots(_ qualifiers: [String], inactive: Set<Int> = []) -> [ControllerStateStore.PortAssignment] {
    qualifiers.enumerated().map {
      ControllerStateStore.PortAssignment(
        portOneBased: $0.offset + 1, defaultDeviceQualifier: $0.element, isActive: !inactive.contains($0.offset + 1))
    }
  }
  return ControllerStateStore.State(
    controllers: [], portAssignments: slots(["", "", "", ""]), wiimoteAssignments: slots(wii, inactive: inactive),
    connectedQualifiers: connected, isWiiSystem: isWii, touchscreenHoldsWiimote1: false, menuRemoteQualifiers: [],
    phones: phones, phoneRoles: roles, motionlessQualifiers: motionless)
}

private func wiiSlot(_ qualifier: String, _ player: Int) -> ControllerAssignment {
  ControllerAssignment(qualifier: qualifier, playerZeroBased: player, system: .wii)
}

/// The attach decision (input routing redesign, project 1): a phone the TV knows is a player or is
/// attached to one.
final class AssignmentEnginePhoneTests: XCTestCase {
  private let engine = AssignmentEngine()

  func testAPhoneAttachesToAPlayerWhosePadHasNoMotion() {
    let decision = engine.decide(from: state(wii: [xbox, "", "", ""], connected: [xbox, joe.qualifier]))
    XCTAssertEqual(decision.assignments, [], "it holds no Wii Remote")
    XCTAssertEqual(decision.attachments, [PhoneAttachment(pid: joe.pid, wiimote: 1)])
  }

  func testAPadAndAPhoneThatAppearTogetherAreAPlayerAndItsPhone() {
    // The phone is listed first: pads are still placed first.
    let decision = engine.decide(from: state(connected: [joe.qualifier, xbox]))
    XCTAssertEqual(decision.assignments, [wiiSlot(xbox, 0)])
    XCTAssertEqual(decision.attachments, [PhoneAttachment(pid: joe.pid, wiimote: 1)])
  }

  func testAPhoneAttachesToTheLowestPlayerThatNeedsIt() {
    let decision = engine.decide(from: state(wii: [dualSense, xbox, xbox2, ""], connected: [dualSense, xbox, xbox2, joe.qualifier]))
    XCTAssertEqual(decision.attachments, [PhoneAttachment(pid: joe.pid, wiimote: 2)])
    XCTAssertEqual(decision.assignments, [])
  }

  func testAPhoneIsItsOwnPlayerWhenEveryPadHasMotion() {
    let decision = engine.decide(from: state(wii: [dualSense, "", "", ""], connected: [dualSense, joe.qualifier]))
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 1)])
    XCTAssertEqual(decision.attachments, [])
  }

  func testAPhoneAloneIsPlayer1() {
    let decision = engine.decide(from: state(connected: [joe.qualifier]))
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 0)])
    XCTAssertEqual(decision.attachments, [])
  }

  func testARememberedAttachmentDecidesNothing() {
    let remembered = state(
      wii: [xbox, "", "", ""], connected: [xbox, joe.qualifier], roles: [joe.pid: .attached(toWiimote: 1)])
    XCTAssertEqual(engine.decide(from: remembered), .none)
  }

  func testARememberedAttachmentToAPlayerWithMotionStands() {
    // The user attached the phone to a DualSense player on the TV: not re-decided.
    let remembered = state(
      wii: [dualSense, "", "", ""], connected: [dualSense, joe.qualifier], roles: [joe.pid: .attached(toWiimote: 1)])
    XCTAssertEqual(engine.decide(from: remembered), .none)
  }

  func testAPhoneWhosePlayersPadIsOffPlaysByItself() {
    // Wii Remote 1 still names the pad, which is not connected: the slot is free, as for any pad.
    let alone = state(wii: [xbox, "", "", ""], connected: [joe.qualifier], roles: [joe.pid: .attached(toWiimote: 1)])
    let decision = engine.decide(from: alone)
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 0)])
    XCTAssertEqual(decision.attachments, [])
  }

  func testAStaleAttachmentMovesToAPlayerThatNeedsIt() {
    let moved = state(
      wii: ["", xbox, "", ""], connected: [xbox, joe.qualifier], roles: [joe.pid: .attached(toWiimote: 1)])
    XCTAssertEqual(engine.decide(from: moved).attachments, [PhoneAttachment(pid: joe.pid, wiimote: 2)])
  }

  func testAPhoneTheUserMadeAPlayerIsNeverAttached() {
    let player = state(wii: [xbox, "", "", ""], connected: [xbox, joe.qualifier], roles: [joe.pid: .player(wiimote: nil)])
    let decision = engine.decide(from: player)
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 1)])
    XCTAssertEqual(decision.attachments, [])
  }

  func testAPhoneThatHoldsAWiiRemoteStaysAPlayer() {
    let player = state(wii: [xbox, joe.qualifier, "", ""], connected: [xbox, joe.qualifier])
    XCTAssertEqual(engine.decide(from: player), .none)
  }

  func testOnePhonePerPlayer() {
    let onePad = state(wii: [xbox, "", "", ""], connected: [xbox, joe.qualifier, ann.qualifier], phones: [joe, ann])
    let first = engine.decide(from: onePad)
    XCTAssertEqual(first.attachments, [PhoneAttachment(pid: joe.pid, wiimote: 1)])
    XCTAssertEqual(first.assignments, [wiiSlot(ann.qualifier, 1)], "the second phone is its own player")

    let twoPads = state(wii: [xbox, xbox2, "", ""], connected: [xbox, xbox2, joe.qualifier, ann.qualifier], phones: [joe, ann])
    XCTAssertEqual(engine.decide(from: twoPads).attachments, [
      PhoneAttachment(pid: joe.pid, wiimote: 1), PhoneAttachment(pid: ann.pid, wiimote: 2),
    ])

    let taken = state(
      wii: [xbox, xbox2, "", ""], connected: [xbox, xbox2, joe.qualifier, ann.qualifier], phones: [joe, ann],
      roles: [joe.pid: .attached(toWiimote: 1)])
    XCTAssertEqual(engine.decide(from: taken).attachments, [PhoneAttachment(pid: ann.pid, wiimote: 2)])
  }

  func testAPlayerThatIsSwitchedOffOrOnTheTouchscreenGetsNoPhone() {
    let off = state(wii: [xbox, "", "", ""], inactive: [1], connected: [xbox, joe.qualifier])
    XCTAssertEqual(engine.decide(from: off).attachments, [])
    let touch = state(wii: [wiiTouchscreen, "", "", ""], connected: [wiiTouchscreen, joe.qualifier])
    let decision = engine.decide(from: touch)
    XCTAssertEqual(decision.attachments, [])
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 0)])
  }

  func testAPhoneWhosePlayersWiiRemoteIsSwitchedOffIsPlacedAfresh() {
    let off = state(
      wii: [xbox, "", "", ""], inactive: [1], connected: [xbox, joe.qualifier], roles: [joe.pid: .attached(toWiimote: 1)])
    let decision = engine.decide(from: off)
    XCTAssertEqual(decision.attachments, [])
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 1)], "the remembered attachment no longer stands")
  }

  func testAPhoneBumpedFromItsPlayerIsPlacedAfresh() {
    // Both remember Wii Remote 1 (Joe was away when Ann took it): the lowest pid keeps it.
    let both = state(
      wii: [xbox, xbox2, "", ""], connected: [xbox, xbox2, joe.qualifier, ann.qualifier], phones: [joe, ann],
      roles: [joe.pid: .attached(toWiimote: 1), ann.pid: .attached(toWiimote: 1)])
    let decision = engine.decide(from: both)
    XCTAssertEqual(decision.attachments, [PhoneAttachment(pid: joe.pid, wiimote: 2)], "pid-ann sorts first and keeps Wii Remote 1")
    XCTAssertEqual(decision.assignments, [])
  }

  func testAPhoneTakesTheWiiRemoteTheUserChoseForIt() {
    let chosen = state(wii: [dualSense, "", "", ""], connected: [dualSense, joe.qualifier], roles: [joe.pid: .player(wiimote: 3)])
    XCTAssertEqual(engine.decide(from: chosen).assignments, [wiiSlot(joe.qualifier, 2)])

    let taken = state(
      wii: [dualSense, "", xbox, ""], connected: [dualSense, xbox, joe.qualifier], roles: [joe.pid: .player(wiimote: 3)])
    XCTAssertEqual(engine.decide(from: taken).assignments, [wiiSlot(joe.qualifier, 1)], "taken: the first free one")

    let pinned = engine.decide(from: chosen, pinned: [PinnedSlot(system: .wii, playerZeroBased: 2)])
    XCTAssertEqual(pinned.assignments, [wiiSlot(joe.qualifier, 1)])
  }

  func testAPinnedSlotIsNotTakenByAPhonePlayer() {
    let pinned = state(wii: [dualSense, "", "", ""], connected: [dualSense, joe.qualifier])
    let decision = engine.decide(from: pinned, pinned: [PinnedSlot(system: .wii, playerZeroBased: 1)])
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 2)])
  }

  // MARK: Unchanged behaviour

  func testADSUDeviceTheTVDoesNotKnowIsAPlayerAsBefore() {
    // iPhone-only play and third-party DSU servers: `state.phones` is empty.
    let unknown = state(wii: [xbox, "", "", ""], connected: [xbox, joe.qualifier], phones: [])
    let decision = engine.decide(from: unknown)
    XCTAssertEqual(decision.assignments, [wiiSlot(joe.qualifier, 1)])
    XCTAssertEqual(decision.attachments, [])
  }

  func testAGameCubeTitleAttachesNothing() {
    let gameCube = state(wii: [xbox, "", "", ""], connected: [xbox, joe.qualifier], isWii: false)
    let decision = engine.decide(from: gameCube)
    XCTAssertEqual(decision.attachments, [])
    XCTAssertEqual(decision.assignments, [
      ControllerAssignment(qualifier: xbox, playerZeroBased: 0, system: .gamecube),
      ControllerAssignment(qualifier: joe.qualifier, playerZeroBased: 1, system: .gamecube),
    ])
  }
}
