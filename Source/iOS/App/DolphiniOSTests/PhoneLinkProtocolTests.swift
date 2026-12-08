// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class PhoneLinkProtocolTests: XCTestCase {
  private func line(_ json: String) -> Data { Data(json.utf8) }

  private func object(_ message: PhoneLinkMessage) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: message.encoded()) as? [String: Any])
  }

  // MARK: Round trips

  func test_everyMessageTypeRoundTrips() {
    let state = PhoneLinkMessage.PhoneState(layout: .wii, ext: "classic", sideways: false, pointer: .touchDrag,
                                            mirrorButtons: true)
    let role = PhoneLinkMessage.Role(player: 2, attachment: .attached, feeds: [.pointer, .remoteMotion])
    let settings = PhoneLinkMessage.TVSettings(pointerSensitivity: 1.5, invertX: true, invertY: false, recenter: nil,
                                               game: "Wii Sports")
    let messages: [PhoneLinkMessage] = [
      .hello(.init(app: "2.3.1", name: "Joe's iPhone", pid: "6F1C2A", capabilities: [.buttons, .gyro, .accel, .touch])),
      .hello(.init(app: "2.3.1", name: "Living Room")),
      .phoneState(state),
      .setPhone(.init(pointer: .gyro)),
      .role(role),
      .setRole(.init(feeds: [.pointer, .nunchukMotion])),
      .tvSettings(settings),
      .setTV(.init(recenter: true)),
    ]
    for message in messages {
      XCTAssertEqual(PhoneLinkMessage.decode(message.encoded()), message)
    }
  }

  func test_encoded_isOneLineEndingInANewline() {
    let data = PhoneLinkMessage.hello(.init(name: "Two\nLines")).encoded()
    XCTAssertEqual(data.last, UInt8(ascii: "\n"))
    XCTAssertEqual(data.filter { $0 == UInt8(ascii: "\n") }.count, 1)
    XCTAssertEqual(PhoneLinkMessage.decode(data), .hello(.init(name: "Two\nLines")))
  }

  func test_encoded_usesTheDocumentedKeys() throws {
    let hello = try object(.hello(.init(app: "1", name: "N", pid: "P", capabilities: [.gyro])))
    XCTAssertEqual(Set(hello.keys), ["v", "t", "app", "name", "pid", "caps"])
    XCTAssertEqual(hello["v"] as? Int, 1)
    XCTAssertEqual(hello["t"] as? String, "hello")
    XCTAssertEqual(hello["caps"] as? [String], ["gyro"])

    let state = try object(.phoneState(.init(layout: .gamecube, ext: "", sideways: true, pointer: .touchFollow,
                                             mirrorButtons: false)))
    XCTAssertEqual(Set(state.keys), ["v", "t", "layout", "ext", "sideways", "pointer", "mirror"])
    XCTAssertEqual(state["layout"] as? String, "gc")
    XCTAssertEqual(state["pointer"] as? String, "touchFollow")

    let role = try object(.setRole(.init(player: 1, attachment: .player, feeds: [.nunchukMotion])))
    XCTAssertEqual(Set(role.keys), ["v", "t", "player", "mode", "feeds"])
    XCTAssertEqual(role["t"] as? String, "setRole")
    XCTAssertEqual(role["mode"] as? String, "player")
    XCTAssertEqual(role["feeds"] as? [String], ["nunchukMotion"])

    let settings = try object(.setTV(.init(pointerSensitivity: 2, invertX: true, invertY: true, recenter: true,
                                           game: "G")))
    XCTAssertEqual(Set(settings.keys), ["v", "t", "sens", "invertX", "invertY", "recenter", "game"])
  }

  func test_encoded_leavesOutFieldsThatAreNotSet() throws {
    XCTAssertEqual(Set(try object(.setPhone(.init(mirrorButtons: false))).keys), ["v", "t", "mirror"])
    XCTAssertEqual(Set(try object(.hello(.init())).keys), ["v", "t"])
  }

  // MARK: Tolerance

  func test_decode_ignoresUnknownTypes() {
    XCTAssertNil(PhoneLinkMessage.decode(line(#"{"v":1,"t":"rumble","strength":3}"#)))
    XCTAssertNil(PhoneLinkMessage.decode(line(#"{"v":1}"#)))
  }

  func test_decode_ignoresUnknownFields() {
    let decoded = PhoneLinkMessage.decode(line(#"{"v":1,"t":"role","player":3,"mode":"attached","colour":"red","nested":{"a":[1]}}"#))
    XCTAssertEqual(decoded, .role(.init(player: 3, attachment: .attached, feeds: nil)))
  }

  func test_decode_readsALaterVersionTheSameWay() {
    let decoded = PhoneLinkMessage.decode(line(#"{"v":7,"t":"setTV","invertY":true,"newInV7":"x"}"#))
    XCTAssertEqual(decoded, .setTV(.init(invertY: true)))
  }

  func test_decode_dropsWhatHasNoUsableVersion() {
    XCTAssertNil(PhoneLinkMessage.decode(line(#"{"t":"hello","name":"N"}"#)))
    XCTAssertNil(PhoneLinkMessage.decode(line(#"{"v":0,"t":"hello"}"#)))
    XCTAssertNil(PhoneLinkMessage.decode(line(#"{"v":"1","t":"hello"}"#)))
    XCTAssertNil(PhoneLinkMessage.decode(line(#"{"v":true,"t":"hello"}"#)))
  }

  func test_decode_dropsWhatIsNotAnObject() {
    XCTAssertNil(PhoneLinkMessage.decode(line("")))
    XCTAssertNil(PhoneLinkMessage.decode(line("hello")))
    XCTAssertNil(PhoneLinkMessage.decode(line(#"[1,2]"#)))
    XCTAssertNil(PhoneLinkMessage.decode(line(#"{"v":1,"t":"hello""#)))
  }

  func test_decode_dropsAValueItCannotRead_andKeepsTheRest() {
    let state = PhoneLinkMessage.decode(line(#"{"v":1,"t":"phoneState","layout":"hologram","pointer":"gyro","sideways":3,"mirror":"yes","ext":5}"#))
    XCTAssertEqual(state, .phoneState(.init(pointer: .gyro)))

    let role = PhoneLinkMessage.decode(line(#"{"v":1,"t":"setRole","player":true,"mode":"boss","feeds":["pointer","laser",4]}"#))
    XCTAssertEqual(role, .setRole(.init(feeds: [.pointer])))

    let settings = PhoneLinkMessage.decode(line(#"{"v":1,"t":"setTV","sens":"fast","invertX":1,"recenter":true}"#))
    XCTAssertEqual(settings, .setTV(.init(recenter: true)))

    let hello = PhoneLinkMessage.decode(line(#"{"v":1,"t":"hello","name":7,"caps":"gyro"}"#))
    XCTAssertEqual(hello, .hello(.init()))
  }

  func test_decode_acceptsALineWithItsNewline() {
    XCTAssertEqual(PhoneLinkMessage.decode(line("{\"v\":1,\"t\":\"setTV\",\"sens\":0.75}\n")),
                   .setTV(.init(pointerSensitivity: 0.75)))
  }

  // MARK: Merging

  func test_merging_replacesOnlyTheFieldsThePatchCarries() {
    let state = PhoneLinkMessage.PhoneState(layout: .wii, ext: "", sideways: false, pointer: .gyro, mirrorButtons: true)
    XCTAssertEqual(state.merging(.init(pointer: .touchFollow)),
                   .init(layout: .wii, ext: "", sideways: false, pointer: .touchFollow, mirrorButtons: true))

    let settings = PhoneLinkMessage.TVSettings(pointerSensitivity: 1, invertX: false, invertY: false, game: "G")
    XCTAssertEqual(settings.merging(.init(invertX: true, recenter: true)),
                   .init(pointerSensitivity: 1, invertX: true, invertY: false, recenter: nil, game: "G"))
  }

  // MARK: Framing

  func test_framer_joinsALineSplitAcrossChunks() {
    var framer = PhoneLinkFramer()
    XCTAssertEqual(framer.append(Data(#"{"v":1,"#.utf8)), [])
    XCTAssertEqual(framer.append(Data("\"t\":\"hello\"}\n".utf8)), [Data(#"{"v":1,"t":"hello"}"#.utf8)])
  }

  func test_framer_cutsSeveralLinesFromOneChunk_andKeepsTheTail() {
    var framer = PhoneLinkFramer()
    XCTAssertEqual(framer.append(Data("a\nbb\n\nccc".utf8)), [Data("a".utf8), Data("bb".utf8)])
    XCTAssertEqual(framer.append(Data("c\n".utf8)), [Data("cccc".utf8)])
  }

  func test_framer_refusesALineThatOutgrowsTheLimit() {
    var framer = PhoneLinkFramer()
    let chunk = Data(repeating: UInt8(ascii: "x"), count: PhoneLinkFramer.maximumLineBytes)
    XCTAssertEqual(framer.append(chunk), [])
    XCTAssertNil(framer.append(Data("x".utf8)))

    var whole = PhoneLinkFramer()
    XCTAssertNil(whole.append(chunk + Data("xx\n".utf8)))
  }

  func test_aPlayerOutsideOneToFour_isDropped_andTheRestOfTheRoleKept() {
    for bad in ["0", "5", "-1", "99999", "2.5"] {
      let decoded = PhoneLinkMessage.decode(line(#"{"v":1,"t":"role","player":\#(bad),"mode":"attached"}"#))
      XCTAssertEqual(decoded, .role(.init(player: nil, attachment: .attached, feeds: nil)), bad)
    }
    XCTAssertEqual(PhoneLinkMessage.decode(line(#"{"v":1,"t":"setRole","player":4}"#)),
                   .setRole(.init(player: 4, attachment: nil, feeds: nil)))
  }

  // MARK: Rate limit

  func test_theRateLimiter_allowsItsShare_thenRefusesUntilTheNextWindow() {
    var limiter = PhoneLinkRateLimiter(limit: 3, window: 1)
    XCTAssertTrue(limiter.allow(at: 10))
    XCTAssertTrue(limiter.allow(at: 10.2))
    XCTAssertTrue(limiter.allow(at: 10.9))
    XCTAssertFalse(limiter.allow(at: 10.95))
    XCTAssertTrue(limiter.allow(at: 11.1), "a new window")
  }
}
