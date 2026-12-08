// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import XCTest
@testable import iCube

final class PhoneRemoteSettingsTests: XCTestCase {
  // MARK: Layout

  func test_phoneState_namesTheLayoutTheWayTheBonjourRecordDoes() {
    func state(_ layout: DSUControllerLayout) -> PhoneLinkMessage.PhoneState {
      PhoneRemoteSettings.phoneState(layout: layout, pointer: .touchDrag, mirrorButtons: false)
    }
    XCTAssertEqual(state(.wiiRemote), .init(layout: .wii, ext: "", sideways: false, pointer: .touchDrag, mirrorButtons: false))
    XCTAssertEqual(state(.wiiClassic).ext, "classic")
    XCTAssertEqual(state(.wiiSideways).sideways, true)
    XCTAssertEqual(state(.gamecube).layout, .gamecube)
    XCTAssertEqual(state(.appleVirtual).layout, .appleVirtual)
    XCTAssertEqual(state(.pointerOnly).layout, .pointer)
  }

  func test_everyLayout_comesBackFromItsOwnState() {
    for layout in DSUControllerLayout.allCases {
      let state = PhoneRemoteSettings.phoneState(layout: layout, pointer: .gyro, mirrorButtons: true)
      for current in DSUControllerLayout.allCases where current != layout {
        XCTAssertEqual(PhoneRemoteSettings.layout(requestedBy: state, current: current), layout)
      }
      XCTAssertNil(PhoneRemoteSettings.layout(requestedBy: state, current: layout), "already showing")
    }
  }

  func test_aPartialRequest_keepsTheRestOfTheCurrentLayout() {
    XCTAssertEqual(PhoneRemoteSettings.layout(requestedBy: .init(sideways: true), current: .wiiRemote), .wiiSideways)
    XCTAssertEqual(PhoneRemoteSettings.layout(requestedBy: .init(sideways: false), current: .wiiSideways), .wiiRemote)
    XCTAssertEqual(PhoneRemoteSettings.layout(requestedBy: .init(ext: "classic"), current: .wiiRemote), .wiiClassic)
    XCTAssertEqual(PhoneRemoteSettings.layout(requestedBy: .init(ext: ""), current: .wiiClassic), .wiiRemote)
    XCTAssertEqual(PhoneRemoteSettings.layout(requestedBy: .init(layout: .wii), current: .gamecube), .wiiRemote)
  }

  func test_aRequestWithoutALayout_orForOneThisBuildLacks_changesNothing() {
    XCTAssertNil(PhoneRemoteSettings.layout(requestedBy: .init(pointer: .gyro, mirrorButtons: true), current: .wiiRemote))
    XCTAssertNil(PhoneRemoteSettings.layout(requestedBy: .init(ext: "guitar"), current: .wiiRemote))
    // Sideways means nothing to a layout that is not a Wii Remote.
    XCTAssertNil(PhoneRemoteSettings.layout(requestedBy: .init(sideways: true), current: .gamecube))
  }

  func test_pointerModes_mapBothWays() {
    for mode in PointerMode.allCases {
      XCTAssertEqual(PhoneRemoteSettings.pointerMode(PhoneRemoteSettings.wirePointer(mode)), mode)
    }
  }

  // MARK: Buttons

  func test_buttonsAreMuted_onlyWhileLinkedWithMirrorOff_andAttachedToAPlayer() {
    let attached = PhoneLinkMessage.Role(player: 1, attachment: .attached, feeds: [.pointer])
    let player = PhoneLinkMessage.Role(player: 2, attachment: .player, feeds: nil)
    XCTAssertTrue(PhoneRemoteSettings.buttonsMuted(linked: true, mirrorButtons: false, role: attached))
    // The TV has not said what the phone is: it may be a player's only controller.
    XCTAssertFalse(PhoneRemoteSettings.buttonsMuted(linked: true, mirrorButtons: false, role: nil))
    XCTAssertFalse(PhoneRemoteSettings.buttonsMuted(linked: true, mirrorButtons: false,
                                                    role: .init(player: 1, attachment: nil, feeds: [.pointer])))
    XCTAssertFalse(PhoneRemoteSettings.buttonsMuted(linked: true, mirrorButtons: true, role: attached))
    XCTAssertFalse(PhoneRemoteSettings.buttonsMuted(linked: false, mirrorButtons: false, role: nil))
    XCTAssertFalse(PhoneRemoteSettings.buttonsMuted(linked: true, mirrorButtons: false, role: player))
  }

  func test_mirrorButtons_isTheTVsValueWhileItHasSetOne() {
    XCTAssertTrue(PhoneRemoteSettings.mirrorButtons(stored: true, setByTV: nil))
    XCTAssertFalse(PhoneRemoteSettings.mirrorButtons(stored: true, setByTV: false))
    XCTAssertTrue(PhoneRemoteSettings.mirrorButtons(stored: false, setByTV: true))
  }

  // MARK: Role

  func test_roleRequest_asksForThePointerAndTheChosenMotion_andKeepsThePlayer() {
    let current = PhoneLinkMessage.Role(player: 3, attachment: .attached, feeds: [.pointer, .remoteMotion])
    XCTAssertEqual(PhoneRemoteSettings.roleRequest(motionTarget: .nunchuk, current: current),
                   .init(player: 3, attachment: .attached, feeds: [.pointer, .nunchukMotion]))
    XCTAssertEqual(PhoneRemoteSettings.roleRequest(motionTarget: .remote, current: nil),
                   .init(player: nil, attachment: nil, feeds: [.pointer, .remoteMotion]))
  }

  func test_statusLine_saysWhatTheTVSaysThePhoneIs() {
    XCTAssertEqual(PhoneRemoteSettings.statusLine(
      role: .init(player: 1, attachment: .attached, feeds: [.remoteMotion, .pointer]), tvName: "Den"),
    "Player 1 · pointer and motion")
    XCTAssertEqual(PhoneRemoteSettings.statusLine(role: .init(player: 2, attachment: .player, feeds: nil), tvName: "Den"),
                   "Player 2 · Wii Remote")
    XCTAssertEqual(PhoneRemoteSettings.statusLine(
      role: .init(player: 1, attachment: .attached, feeds: [.nunchukMotion]), tvName: nil),
    "Player 1 · Nunchuk motion")
    XCTAssertEqual(PhoneRemoteSettings.statusLine(role: .init(player: 4, attachment: .attached, feeds: []), tvName: nil),
                   "Player 4 · attached")
  }

  func test_statusLine_namesTheTV_untilItHasSaidWhatThePhoneIs() {
    XCTAssertEqual(PhoneRemoteSettings.statusLine(role: nil, tvName: "Living Room"), "Linked to Living Room")
    XCTAssertEqual(PhoneRemoteSettings.statusLine(role: nil, tvName: nil), "Linked to Apple TV")
    XCTAssertEqual(PhoneRemoteSettings.statusLine(role: .init(feeds: [.pointer]), tvName: ""), "Linked to Apple TV")
  }
}
#endif
