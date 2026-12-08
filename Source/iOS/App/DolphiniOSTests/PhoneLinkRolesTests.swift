// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class PhoneLinkRolesTests: XCTestCase {
  private let pad = SourceDevice(id: "MFi/0/Pad", kind: .pad, name: "Pad", capabilities: .plainPad)
  private let phone = PhoneDevice(pid: "PHONE", qualifier: "DSUClient/0/Phone", name: "Phone")

  private var phoneDevice: SourceDevice {
    SourceDevice(id: phone.qualifier, kind: .phone, name: phone.name,
                 capabilities: .init(buttons: true, gyro: true, accelerometer: true, touchSurface: .absolute))
  }

  private func snapshot(slotDevices: [Int: String], attached: [String: Int] = [:],
                        unmirrored: Set<String> = []) -> PlayerSourcesSnapshot {
    PlayerSourcesSnapshot(
      input: .init(slotDevices: slotDevices, devices: [pad, phoneDevice], attachedPhones: attached, platform: .tvos),
      phones: [phone], phoneRoles: [:], unmirroredPhones: unmirrored)
  }

  func test_anAttachedPhone_isToldItsPlayer_andWhatItFeeds() throws {
    let role = try XCTUnwrap(PhoneLinkRoles.roles(in: snapshot(slotDevices: [1: pad.id], attached: [phone.qualifier: 1]))["PHONE"])
    XCTAssertEqual(role.player, 1)
    XCTAssertEqual(role.attachment, .attached)
    let feeds = try XCTUnwrap(role.feeds)
    XCTAssertTrue(feeds.contains(.buttons))
    XCTAssertTrue(feeds.contains(.pointer), "a pad without a pointer takes the attached phone's")
  }

  func test_anUnmirroredPhone_isNotToldItFeedsButtons() throws {
    let all = PhoneLinkRoles.roles(in: snapshot(slotDevices: [1: pad.id], attached: [phone.qualifier: 1], unmirrored: ["PHONE"]))
    XCTAssertEqual(try XCTUnwrap(all["PHONE"]).feeds?.contains(.buttons), false)
  }

  func test_aPhoneHoldingAWiiRemote_isThatPlayer() {
    let all = PhoneLinkRoles.roles(in: snapshot(slotDevices: [1: pad.id, 2: phone.qualifier]))
    XCTAssertEqual(all["PHONE"], .init(player: 2, attachment: .player, feeds: nil))
  }

  func test_aPhoneThatIsNeither_hasNoRole() {
    XCTAssertNil(PhoneLinkRoles.roles(in: snapshot(slotDevices: [1: pad.id]))["PHONE"])
  }

  func test_pointerStyles_map() {
    XCTAssertEqual(PhoneLinkRoles.pointerStyle(.gyro), .gyro)
    XCTAssertEqual(PhoneLinkRoles.pointerStyle(.touchFollow), .touchFollow)
    XCTAssertEqual(PhoneLinkRoles.pointerStyle(.touchDrag), .touchDrag)
  }
}
