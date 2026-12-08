// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import XCTest
@testable import iCube

/// The phone's server and the TV's client talking over the loopback interface.
@MainActor
final class PhoneLinkLoopbackTests: XCTestCase {
  private static let loopback = "127.0.0.1"
  private let suiteName = "PhoneLinkLoopbackTests"
  private var defaults: UserDefaults!
  private var approved = false
  private var recenters = 0
  private var server: PhoneLinkServer!
  private var client: PhoneLinkClient!
  private var subscriptions: Set<AnyCancellable> = []

  override func setUp() async throws {
    try await super.setUp()
    defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    MotionSettings.registerDefaults(in: defaults)
    approved = false
    recenters = 0
    server = PhoneLinkServer(
      hello: { .init(app: "9.9", name: "Test iPhone", pid: "PHONE", capabilities: [.gyro, .touch]) },
      isPeerApproved: { [unowned self] ip in self.approved && ip == Self.loopback },
      publishPort: { _ in })
    client = PhoneLinkClient(
      hello: { .init(app: "9.9", name: "Test TV") },
      settings: PhoneLinkTVSettingsStore(defaults: defaults, recenter: { [unowned self] in self.recenters += 1 }),
      retryInterval: 0.1)
  }

  override func tearDown() async throws {
    client.sync([])
    server.stop()
    subscriptions.removeAll()
    defaults.removePersistentDomain(forName: suiteName)
    try await super.tearDown()
  }

  private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool,
                         file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      guard Date() < deadline else {
        XCTFail("Timed out waiting until \(what)", file: file, line: line)
        return
      }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
  }

  /// Starts the server, points the client at it and waits for the link when `approved`.
  private func connect(pid: String = "PHONE") async {
    server.start()
    await waitUntil("the listener has a port") { server.port != nil }
    client.sync([PhoneLinkTarget(pid: pid, host: Self.loopback, port: server.port ?? 0)])
    if approved { await waitUntil("the two ends are linked") { server.isLinked && client.phones[pid] != nil } }
  }

  func test_unapprovedPeer_getsNothing_andLinksOnceApproved() async {
    await connect()
    try? await Task.sleep(nanoseconds: 400_000_000)
    XCTAssertFalse(server.isLinked)
    XCTAssertTrue(client.phones.isEmpty)

    approved = true
    await waitUntil("the retry links") { server.isLinked && client.phones["PHONE"] != nil }
    XCTAssertEqual(server.peerName, "Test TV")
    XCTAssertEqual(client.phones["PHONE"]?.name, "Test iPhone")
    XCTAssertEqual(client.phones["PHONE"]?.appVersion, "9.9")
    XCTAssertEqual(client.phones["PHONE"]?.capabilities, [.gyro, .touch])
  }

  func test_phoneState_reachesTheTV_onLinkAndOnChange() async {
    approved = true
    let first = PhoneLinkMessage.PhoneState(layout: .wii, ext: "", sideways: false, pointer: .gyro, mirrorButtons: true)
    server.update(state: first)
    await connect()
    await waitUntil("the first state arrives") { client.phones["PHONE"]?.state == first }

    let second = first.merging(.init(layout: .pointer, pointer: .touchFollow))
    server.update(state: second)
    await waitUntil("the change arrives") { client.phones["PHONE"]?.state == second }
  }

  func test_setRole_isKeptAndPublished_andRoleReachesThePhone() async {
    approved = true
    await connect()
    var seen: [PhoneLinkClient.RoleRequest] = []
    client.roleRequests.sink { seen.append($0) }.store(in: &subscriptions)

    let request = PhoneLinkMessage.Role(feeds: [.pointer, .nunchukMotion])
    XCTAssertTrue(server.requestRole(request))
    await waitUntil("the request arrives") { !seen.isEmpty }
    XCTAssertEqual(seen, [.init(pid: "PHONE", role: request)])
    XCTAssertEqual(client.requestedRoles["PHONE"], request)

    let role = PhoneLinkMessage.Role(player: 1, attachment: .attached, feeds: [.pointer, .nunchukMotion])
    client.sendRole(role, to: "PHONE")
    await waitUntil("the role arrives") { server.role == role }
  }

  func test_setTV_changesTheMotionSettings_andTheTVReportsThem() async {
    approved = true
    await connect()
    await waitUntil("the settings arrive") { server.tvSettings != nil }
    XCTAssertEqual(server.tvSettings, .init(pointerSensitivity: 1, invertX: false, invertY: false, game: ""))

    XCTAssertTrue(server.changeTV(.init(pointerSensitivity: 2.5, invertY: true)))
    await waitUntil("the TV applied it") { MotionSettings.invertPitch(in: defaults) }
    XCTAssertEqual(MotionSettings.gyroPointerSensitivity(in: defaults), 2.5)
    XCTAssertFalse(MotionSettings.invertRoll(in: defaults))

    server.changeTV(.init(recenter: true))
    await waitUntil("the TV recentered") { recenters == 1 }

    client.setGameTitle("Wii Sports")
    await waitUntil("the title arrives") { server.tvSettings?.game == "Wii Sports" }
    XCTAssertEqual(server.tvSettings, .init(pointerSensitivity: 2.5, invertX: false, invertY: true, game: "Wii Sports"))
  }

  func test_setPhone_reachesTheRemoteScreen() async {
    approved = true
    await connect()
    var seen: [PhoneLinkMessage.PhoneState] = []
    server.phoneRequests.sink { seen.append($0) }.store(in: &subscriptions)

    XCTAssertTrue(client.changePhone(.init(pointer: .touchDrag), on: "PHONE"))
    await waitUntil("the request arrives") { !seen.isEmpty }
    XCTAssertEqual(seen, [.init(pointer: .touchDrag)])
    XCTAssertFalse(client.changePhone(.init(pointer: .gyro), on: "ANOTHER"))
  }

  func test_mirrorButtonsSetByTheTV_lastsOnlyAsLongAsTheLink() async {
    approved = true
    await connect()
    XCTAssertNil(server.tvMirrorButtons)
    client.changePhone(.init(mirrorButtons: false), on: "PHONE")
    await waitUntil("the TV's value arrives") { server.tvMirrorButtons == false }

    client.sync([])
    await waitUntil("the phone notices") { !server.isLinked }
    XCTAssertNil(server.tvMirrorButtons, "the phone is back to its own choice")
  }

  func test_theUsersOwnMirrorButtonsChoice_replacesTheTVs() async {
    approved = true
    await connect()
    client.changePhone(.init(mirrorButtons: false), on: "PHONE")
    await waitUntil("the TV's value arrives") { server.tvMirrorButtons == false }
    server.forgetTVMirrorButtons()
    XCTAssertNil(server.tvMirrorButtons)
  }

  func test_withdrawnApproval_unlinksBothEnds() async {
    approved = true
    await connect()
    client.sendRole(.init(player: 1, attachment: .attached, feeds: [.pointer]), to: "PHONE")
    await waitUntil("the role arrives") { server.role != nil }

    approved = false
    server.dropPeer(ip: Self.loopback)
    XCTAssertFalse(server.isLinked)
    XCTAssertNil(server.role)
    XCTAssertNil(server.tvSettings)
    await waitUntil("the TV notices") { client.phones.isEmpty }
    try? await Task.sleep(nanoseconds: 400_000_000)
    XCTAssertTrue(client.phones.isEmpty, "the retries are refused")
  }

  func test_aRoleSentBeforeTheLink_isDeliveredWhenItLinks() async {
    await connect()
    let role = PhoneLinkMessage.Role(player: 2, attachment: .player, feeds: nil)
    client.sendRole(role, to: "PHONE")
    approved = true
    await waitUntil("the role arrives") { server.role == role }
  }

  func test_aRoleSentBeforeThePhoneIsFound_isDeliveredWhenItLinks() async {
    let role = PhoneLinkMessage.Role(player: 3, attachment: .attached, feeds: [.pointer])
    client.sendRole(role, to: "PHONE")
    approved = true
    await connect()
    await waitUntil("the role arrives") { server.role == role }
  }

  func test_aRole_isSentAgain_afterThePhoneWasDroppedAndFoundAgain() async {
    approved = true
    await connect()
    let role = PhoneLinkMessage.Role(player: 1, attachment: .attached, feeds: [.pointer, .remoteMotion])
    client.sendRole(role, to: "PHONE")
    await waitUntil("the role arrives") { server.role == role }

    client.sync([])
    await waitUntil("the phone notices") { !server.isLinked && server.role == nil }
    await connect()
    await waitUntil("the role arrives again") { server.role == role }
  }

  func test_aForgottenRole_isNotSentAgain() async {
    approved = true
    await connect()
    client.sendRole(PhoneLinkMessage.Role(player: 1, attachment: .attached, feeds: nil), to: "PHONE")
    await waitUntil("the role arrives") { server.role != nil }

    client.sendRole(nil, to: "PHONE")
    client.sync([])
    await waitUntil("the phone notices") { !server.isLinked }
    await connect()
    try? await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertNil(server.role)
  }

  func test_aSettingChangedOnTheTV_reachesThePhone() async {
    approved = true
    await connect()
    await waitUntil("the settings arrive") { server.tvSettings != nil }
    MotionSettings.setInvertPitch(!MotionSettings.invertPitch(in: defaults), in: defaults)
    let expected = MotionSettings.invertPitch(in: defaults)
    await waitUntil("the change arrives") { server.tvSettings?.invertY == expected }
  }

  func test_aPhoneThatDoesNotSayWhoItIs_isNotLinked() async {
    approved = true
    let anonymous = PhoneLinkServer(hello: { .init(app: "9.9", name: "Test iPhone", pid: nil, capabilities: [.touch]) },
                                    isPeerApproved: { $0 == Self.loopback }, publishPort: { _ in })
    defer { anonymous.stop() }
    anonymous.start()
    await waitUntil("the listener has a port") { anonymous.port != nil }
    client.sync([PhoneLinkTarget(pid: "PHONE", host: Self.loopback, port: anonymous.port ?? 0)])
    try? await Task.sleep(nanoseconds: 500_000_000)
    XCTAssertTrue(client.phones.isEmpty)
    XCTAssertNil(anonymous.tvSettings, "it is told nothing")
  }

  func test_anotherDeviceAtThePhonesAddress_isNotLinked() async {
    approved = true
    server.start()
    await waitUntil("the listener has a port") { server.port != nil }
    client.sync([PhoneLinkTarget(pid: "SOMEONE-ELSE", host: Self.loopback, port: server.port ?? 0)])
    try? await Task.sleep(nanoseconds: 500_000_000)
    XCTAssertTrue(client.phones.isEmpty)
  }

  func test_sync_dropsAPhoneNoLongerListed() async {
    approved = true
    await connect()
    client.sync([])
    XCTAssertTrue(client.phones.isEmpty)
    await waitUntil("the phone notices") { !server.isLinked }
  }

  func test_aLostListener_comesBack_andPublishesItsPortAgain() async {
    var published: [Int?] = []
    let lossy = PhoneLinkServer(hello: { .init(app: "9.9", name: "Test iPhone", pid: "PHONE", capabilities: []) },
                                isPeerApproved: { _ in true }, publishPort: { published.append($0) })
    defer { lossy.stop() }
    lossy.start()
    await waitUntil("the listener has a port") { lossy.port != nil }
    lossy.listenerLost()
    XCTAssertNil(lossy.port)
    XCTAssertEqual(published.last ?? 0, nil, "ctl leaves the record while the listener is down")
    await waitUntil("the listener is back") { lossy.port != nil }
    XCTAssertEqual(published.last ?? nil, lossy.port)
  }

  func test_aStoppedListener_staysDown() async {
    server.start()
    await waitUntil("the listener has a port") { server.port != nil }
    server.listenerLost()
    server.stop()
    try? await Task.sleep(nanoseconds: 1_300_000_000)
    XCTAssertNil(server.port)
  }

  func test_theRestartDelay_doubles_upToTheLongest() {
    XCTAssertEqual(PhoneLinkServer.restartDelay(after: 1), 2)
    XCTAssertEqual(PhoneLinkServer.restartDelay(after: 16), 30)
    XCTAssertEqual(PhoneLinkServer.restartDelay(after: 30), 30)
  }

  func test_stop_takesThePortDown() async {
    var published: [Int?] = []
    let server = PhoneLinkServer(hello: { .init() }, isPeerApproved: { _ in false }, publishPort: { published.append($0) })
    server.start()
    await waitUntil("the listener has a port") { server.port != nil }
    server.stop()
    XCTAssertNil(server.port)
    XCTAssertEqual(published.count, 2)
    XCTAssertNotNil(published.first ?? nil)
    XCTAssertNil(published.last ?? nil)
  }
}

final class PhoneLinkTVSettingsStoreTests: XCTestCase {
  private let suiteName = "PhoneLinkTVSettingsStoreTests"
  private var defaults: UserDefaults!

  override func setUp() {
    super.setUp()
    defaults = UserDefaults(suiteName: suiteName)
    defaults.removePersistentDomain(forName: suiteName)
    MotionSettings.registerDefaults(in: defaults)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  func test_current_readsTheMotionSettings() {
    MotionSettings.setGyroPointerSensitivity(1.5, in: defaults)
    MotionSettings.setInvertRoll(true, in: defaults)
    let store = PhoneLinkTVSettingsStore(defaults: defaults, recenter: {})
    XCTAssertEqual(store.current(game: "Zelda"),
                   .init(pointerSensitivity: 1.5, invertX: true, invertY: false, recenter: nil, game: "Zelda"))
    XCTAssertEqual(store.current(game: nil).game, "")
  }

  func test_apply_writesOnlyTheFieldsCarried() {
    var recenters = 0
    let store = PhoneLinkTVSettingsStore(defaults: defaults, recenter: { recenters += 1 })
    store.apply(.init(invertX: true))
    XCTAssertTrue(MotionSettings.invertRoll(in: defaults))
    XCTAssertFalse(MotionSettings.invertPitch(in: defaults))
    XCTAssertEqual(MotionSettings.gyroPointerSensitivity(in: defaults), 1)
    XCTAssertEqual(recenters, 0)

    store.apply(.init(recenter: false))
    XCTAssertEqual(recenters, 0)
    store.apply(.init(recenter: true))
    XCTAssertEqual(recenters, 1)
  }

  func test_apply_bringsTheSensitivityIntoTheTVsRange() {
    let store = PhoneLinkTVSettingsStore(defaults: defaults, recenter: {})
    store.apply(.init(pointerSensitivity: 50))
    XCTAssertEqual(MotionSettings.gyroPointerSensitivity(in: defaults), PhoneLinkTVSettingsStore.sensitivityRange.upperBound)
    store.apply(.init(pointerSensitivity: -1))
    XCTAssertEqual(MotionSettings.gyroPointerSensitivity(in: defaults), PhoneLinkTVSettingsStore.sensitivityRange.lowerBound)
    store.apply(.init(pointerSensitivity: .nan))
    XCTAssertEqual(MotionSettings.gyroPointerSensitivity(in: defaults), PhoneLinkTVSettingsStore.sensitivityRange.lowerBound)
  }
}
