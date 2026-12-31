// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

/// `EmulationState` is the one answer to "is a game running?" for library background work. These
/// tests drive it through its own `NotificationCenter` so the app's real notifications stay out of it.
@MainActor
final class EmulationStateTests: XCTestCase {
  private var center: NotificationCenter!
  /// Stands in for the EmulationCoordinator, which posts DidEnd with itself as the object.
  private let coordinator = NSObject()
  private var state: EmulationState!

  override func setUp() {
    super.setUp()
    center = NotificationCenter()
    state = EmulationState(center: center)
  }

  /// `EmulationState` hops to the main queue to apply a notification.
  private func drainMainQueue() {
    let drained = expectation(description: "main queue drained")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 2)
  }

  func testQuitBeforeDidStartCanRecoverAndRetryAfterBoot() throws {
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "A"])
    let early = try XCTUnwrap(state.beginTopBarQuit())
    XCTAssertNil(state.beginTopBarQuit())
    XCTAssertTrue(state.completeTopBarQuit(early, queued: false))
    center.post(name: Notification.Name("DOLEmulationDidStartNotification"), object: coordinator)
    let retry = try XCTUnwrap(state.beginTopBarQuit())
    XCTAssertTrue(state.completeTopBarQuit(retry, queued: true))
    XCTAssertFalse(state.completeTopBarQuit(early, queued: false))
    XCTAssertTrue(state.topBarStopQueued)
    center.post(name: EmulationState.didEndName, object: coordinator, userInfo: ["bootID": "A"])
    XCTAssertFalse(state.topBarQuitBusy)
  }

  func testTopBarQuitBlocksRepeatsUntilMatchingCoordinatorEnd() throws {
    XCTAssertNil(state.beginTopBarQuit())
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "first"])
    let attempt = try XCTUnwrap(state.beginTopBarQuit())
    XCTAssertNil(state.beginTopBarQuit())
    XCTAssertTrue(state.completeTopBarQuit(attempt, queued: true))
    XCTAssertTrue(state.topBarStopQueued)
    XCTAssertFalse(state.completeTopBarQuit(attempt, queued: false))
    center.post(name: EmulationState.didEndName, object: nil)
    center.post(name: EmulationState.didEndName, object: coordinator, userInfo: ["bootID": "old"])
    XCTAssertNil(state.beginTopBarQuit())
    XCTAssertTrue(state.topBarQuitBusy)
    center.post(name: EmulationState.didEndName, object: coordinator, userInfo: ["bootID": "first"])
    XCTAssertFalse(state.topBarQuitBusy)
    XCTAssertFalse(state.topBarStopQueued)
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "second"])
    XCTAssertNotNil(state.beginTopBarQuit())
  }

  func testRejectedSaveAndDiscardAllowRetryAndIgnoreLateCompletions() throws {
    state.setActive(true)
    let save = try XCTUnwrap(state.beginTopBarQuit())
    XCTAssertTrue(state.completeTopBarQuit(save, queued: false))
    let discard = try XCTUnwrap(state.beginTopBarQuit())
    XCTAssertFalse(state.completeTopBarQuit(save, queued: true))
    XCTAssertTrue(state.completeTopBarQuit(discard, queued: false))
    let retry = try XCTUnwrap(state.beginTopBarQuit())
    state.setActive(false)
    state.setActive(true)
    let next = try XCTUnwrap(state.beginTopBarQuit())
    XCTAssertFalse(state.completeTopBarQuit(retry, queued: false))
    XCTAssertFalse(state.completeTopBarQuit(retry, queued: true))
    XCTAssertTrue(state.topBarQuitBusy)
    XCTAssertTrue(state.completeTopBarQuit(next, queued: true))
  }

  func testReplacementKeepsSelectedVariantUntilRealSessionEnd() {
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["path": "/mods/A.xml"])
    XCTAssertTrue(state.matchesLaunch(path: "/mods/A.xml", gameID: "TITLE", runningID: "TITLE"))
    center.post(name: EmulationState.didEndName, object: nil)
    XCTAssertFalse(state.matchesLaunch(path: "/games/B.iso", gameID: "TITLE", runningID: "TITLE"))
    center.post(name: EmulationState.didEndName, object: coordinator)
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["path": "/games/B.iso"])
    XCTAssertTrue(state.matchesLaunch(path: "/games/B.iso", gameID: "TITLE", runningID: "TITLE"))
    XCTAssertFalse(state.matchesLaunch(path: "/mods/A.xml", gameID: "TITLE", runningID: "TITLE"))
  }

  func testReplacementRetiresExitBeforeOutgoingEnd() throws {
    var resets = 0
    state.onBootReplacement = { resets += 1 }
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "A"])
    let old = try XCTUnwrap(state.beginTopBarQuit())
    XCTAssertTrue(state.completeTopBarQuit(old, queued: true))
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "A"])
    XCTAssertTrue(state.topBarQuitBusy)
    XCTAssertEqual(resets, 0)
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "B"])
    XCTAssertEqual(resets, 1)
    let current = try XCTUnwrap(state.beginTopBarQuit())
    center.post(name: EmulationState.didEndName, object: coordinator, userInfo: ["bootID": "A"])
    XCTAssertFalse(state.completeTopBarQuit(old, queued: false))
    XCTAssertTrue(state.completeTopBarQuit(current, queued: true))
  }

  func testLateEndFromOutgoingBootKeepsReplacementActive() {
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "A", "path": "/A"])
    var flushes = 0
    let deferred = EmulationDeferral(state: state) { flushes += 1 }
    deferred.request()
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["bootID": "B", "path": "/B"])
    center.post(name: EmulationState.didEndName, object: coordinator, userInfo: ["bootID": "A"])
    XCTAssertTrue(state.isActive)
    XCTAssertTrue(state.matchesLaunch(path: "/B", gameID: "B", runningID: "B"))
    XCTAssertEqual(flushes, 0)
    center.post(name: EmulationState.didEndName, object: coordinator, userInfo: ["bootID": "B"])
    XCTAssertEqual(flushes, 1)
  }

  func testFinishingARemoteDownloadKeepsTheOriginalStreamSession() {
    let stream = "https://example.invalid/games/A.rvz"
    center.post(name: EmulationState.willStartName, object: coordinator, userInfo: ["path": stream])
    XCTAssertTrue(state.matchesLaunch(path: "/cache/A.rvz", sourcePath: stream, gameID: "A", runningID: "A"))
    XCTAssertFalse(state.matchesLaunch(path: "/cache/B.rvz", sourcePath: stream + ".mod", gameID: "A", runningID: "A"))
  }

  func testPathlessLaunchRequiresKnownMatchingCoreID() {
    XCTAssertFalse(state.matchesLaunch(path: "/games/B.iso", gameID: "B", runningID: "A"))
    XCTAssertFalse(state.matchesLaunch(path: "/games/B.iso", gameID: "<unknown>", runningID: "<unknown>"))
    XCTAssertTrue(state.matchesLaunch(path: "/games/B.iso", gameID: "B", runningID: "B"))
  }

  func testSelectedReplacementWaitsForBothTeardownAndNavigationDismissal() {
    let item = TVGameItem(demoTitle: "B", gameID: "GSAME1", platform: 0, maker: "", countryName: "", fileSize: 1, accentHue: 0)
    var pending = PendingGameReplacement(item: item, waitsForStartup: false)
    XCTAssertNil(pending.destination(outgoingScreenPresented: true))
    XCTAssertNil(pending.destination(outgoingScreenPresented: false))
    pending.sessionEnded = true
    XCTAssertNil(pending.destination(outgoingScreenPresented: true))
    XCTAssertTrue(pending.destination(outgoingScreenPresented: false) === item)
  }

  func testStoppedCoreRejectsStartPublication() {
    XCTAssertFalse(TVEmulationBridge.isRunning())
    let session = TVEmulationBridge.currentSessionIdentifier()
    XCTAssertFalse(TVEmulationBridge.markCurrentSessionStarted())
    XCTAssertFalse(TVEmulationBridge.hasSessionStarted(session))
    XCTAssertEqual(TVEmulationBridge.startedCPUCore(), -1)
  }

  func test_startsInactive() {
    XCTAssertFalse(state.isActive)
  }

  func test_willStartActivates_didEndDeactivates() {
    center.post(name: EmulationState.willStartName, object: nil)
    drainMainQueue()
    XCTAssertTrue(state.isActive)

    center.post(name: EmulationState.didEndName, object: coordinator)
    drainMainQueue()
    XCTAssertFalse(state.isActive)
  }

  func test_screenExitPostWithoutObjectKeepsTheSessionActive() {
    // The in-game screen posts DidEnd with a nil object when it asks to exit; the core may still
    // be stopping, so only the coordinator's post (with an object) ends the session.
    center.post(name: EmulationState.willStartName, object: nil)
    drainMainQueue()
    center.post(name: EmulationState.didEndName, object: nil)
    drainMainQueue()
    XCTAssertTrue(state.isActive)

    center.post(name: EmulationState.didEndName, object: coordinator)
    drainMainQueue()
    XCTAssertFalse(state.isActive)
  }

  func test_notificationNamesMatchTheOnesTheCorePosts() {
    XCTAssertEqual(EmulationState.willStartName.rawValue, "DOLEmulationWillStartNotification")
    XCTAssertEqual(EmulationState.didEndName.rawValue, "DOLEmulationDidEndNotification")
  }

  func test_didEndWithoutWillStartIsIgnored() {
    // A cancelled JIT prompt posts DidEnd for a session that never started.
    var calls = 0
    state.addTransitionHandler { _ in calls += 1 }
    center.post(name: EmulationState.didEndName, object: nil)
    drainMainQueue()
    XCTAssertFalse(state.isActive)
    XCTAssertEqual(calls, 0)
  }

  func test_repeatedDidEndNotifiesOnce() {
    // The core and the in-game screen both post DidEnd on exit.
    var transitions: [Bool] = []
    state.addTransitionHandler { transitions.append($0) }
    state.setActive(true)
    state.setActive(false)
    state.setActive(false)
    XCTAssertEqual(transitions, [true, false])
  }

  func test_handlersSeeTheUpdatedFlag() {
    var seen: [Bool] = []
    state.addTransitionHandler { [unowned state] _ in seen.append(state!.isActive) }
    state.setActive(true)
    state.setActive(false)
    XCTAssertEqual(seen, [true, false], "a handler must never observe the previous state")
  }

  func test_removedHandlerIsNotCalled() {
    var calls = 0
    let token = state.addTransitionHandler { _ in calls += 1 }
    state.removeTransitionHandler(token)
    state.setActive(true)
    XCTAssertEqual(calls, 0)
  }

  // MARK: - EmulationDeferral

  func test_deferral_runsImmediatelyWhenIdle() {
    var runs = 0
    let deferral = EmulationDeferral(state: state) { runs += 1 }
    deferral.request()
    XCTAssertEqual(runs, 1)
    XCTAssertFalse(deferral.isPending)
  }

  func test_deferral_holdsDuringASessionAndRunsOnceAtTheEnd() {
    var runs = 0
    let deferral = EmulationDeferral(state: state) { runs += 1 }
    state.setActive(true)
    deferral.request()
    deferral.request()
    deferral.request()
    XCTAssertEqual(runs, 0)
    XCTAssertTrue(deferral.isPending)

    state.setActive(false)
    XCTAssertEqual(runs, 1, "any number of requests collapse into one run")
    XCTAssertFalse(deferral.isPending)
  }

  func test_deferral_doesNotRunAtTheEndWithoutARequest() {
    var runs = 0
    _ = EmulationDeferral(state: state) { runs += 1 }
    state.setActive(true)
    state.setActive(false)
    XCTAssertEqual(runs, 0)
  }

  func test_deferral_doesNotRunWhenASessionStartsWithARequestPending() {
    var runs = 0
    let deferral = EmulationDeferral(state: state) { runs += 1 }
    deferral.request()
    XCTAssertEqual(runs, 1)
    state.setActive(true)
    XCTAssertEqual(runs, 1)
  }
}

#if targetEnvironment(simulator)
import UIKit

/// Boot two self-contained GameCube executables through the app's shipped Dolphin bridge.
@MainActor
final class GameReplacementCoreTests: XCTestCase {
  func testPausedQuitThenBootAnotherTitleAndQuitWithoutSaving() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let defaults = UserDefaults.standard
    let resume = defaults.object(forKey: "resume_where_left_off")
    defaults.set(false, forKey: "resume_where_left_off")
    defer { defaults.set(resume, forKey: "resume_where_left_off") }

    // The simulator cannot compile Dolphin's framebuffer-fetch Metal pipelines.
    // Exercise the real CPU, state files and boot coordinator with its headless renderer.
    let backend = DOLConfigBridge.gfxBackend()
    DOLConfigBridge.setGfxBackend("Null")
    defer { DOLConfigBridge.setGfxBackend(backend) }

    let display = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
    let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
    window.addSubview(display)
    defer { display.removeFromSuperview() }

    var savedResume: (url: URL, bytes: Data)?
    defer { if let savedResume { try? FileManager.default.removeItem(at: savedResume.url) } }
    var admission: UInt64?
    defer { if let admission { ICubeCloudSyncBootGate.finishCoreDrain(admission) } }
    for (index, name) in ["ICubeFixtureA", "ICubeFixtureB"].enumerated() {
      let file = folder.appendingPathComponent(name + ".dol")
      try Self.loopingProgram.write(to: file)
      TVEmulationBridge.registerMainDisplay(display)
      let start = expectation(forNotification: Notification.Name("DOLEmulationDidStartNotification"), object: EmulationCoordinator.shared())
      TVEmulationBridge.launchGame(atPath: file.path)
      await fulfillment(of: [start], timeout: 30)
      let expected = "ID-" + name
      XCTAssertEqual(TVEmulationBridge.currentGameID(), expected)
      guard TVEmulationBridge.isRunning() else { return XCTFail("Fixture did not boot") }
      TVEmulationBridge.pause()
      XCTAssertTrue(TVEmulationBridge.isPaused())
      let session = TVEmulationBridge.currentSessionIdentifier()
      // The coordinator posts from a worker. XCTest can see the notification
      // before the main-queue lifecycle observer processes that same post.
      let end = expectation(forNotification: EmulationState.didEndName, object: EmulationCoordinator.shared())
      let inactive = expectation(description: "Lifecycle processed coordinator end")
      let observer = EmulationState.shared.addTransitionHandler { active in
        if !active { inactive.fulfill() }
      }
      defer { EmulationState.shared.removeTransitionHandler(observer) }
      if index == 0 {
        let url = try XCTUnwrap(SaveStateService.autoStateURL)
        defaults.set(true, forKey: "resume_where_left_off")
        let accepted = await SaveStateService.stopForUserAsync(expectedGameID: expected, expectedSessionIdentifier: session)
        XCTAssertTrue(accepted)
        savedResume = (url, try Data(contentsOf: url))
      } else {
        let lifecycle = EmulationState.shared
        let rejected = try XCTUnwrap(lifecycle.beginTopBarQuit())
        let stale = TVEmulationBridge.stopWithoutSavingForUser(expectedSessionIdentifier: session &- 1)
        XCTAssertFalse(stale)
        XCTAssertTrue(lifecycle.completeTopBarQuit(rejected, queued: stale))
        let discard = try XCTUnwrap(lifecycle.beginTopBarQuit())
        let accepted = TVEmulationBridge.stopWithoutSavingForUser(expectedSessionIdentifier: session)
        XCTAssertTrue(accepted)
        XCTAssertTrue(lifecycle.completeTopBarQuit(discard, queued: accepted))
        XCTAssertNil(lifecycle.beginTopBarQuit())
        // B and then C request admission before the host dispatches A's accepted stop.
        SyncLocalIOGate.shared.beginEmulation()
        admission = SyncLocalIOGate.shared.beginEmulation()
      }
      await fulfillment(of: [end, inactive], timeout: 20)
      XCTAssertFalse(EmulationState.shared.topBarQuitBusy)
      XCTAssertFalse(TVEmulationBridge.isRunning())
    }

    // launchGame posts WillStart synchronously but queues Core::Init on a worker.
    // A play link arriving now must stop that startup before the library receives it.
    TVEmulationBridge.registerMainDisplay(display)
    let endedDuringBoot = expectation(forNotification: EmulationState.didEndName, object: EmulationCoordinator.shared())
    let nextID = UUID().uuidString
    let playLink = expectation(forNotification: Notification.Name("DOLLaunchGameByGameID"), object: nil) {
      $0.userInfo?["gameID"] as? String == nextID
    }
    TVEmulationBridge.launchGame(atPath: folder.appendingPathComponent("ICubeFixtureA.dol").path)
    XCTAssertTrue(EmulationState.shared.isActive)
    // Exercise the UIKit warning path while the replacement quit is pending.
    // This is a notification, not a real jetsam or an allocation stress test.
    GameLaunchRequest.launch(gameID: "superseded-link")
    GameLaunchRequest.launch(gameID: nextID)
    NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification,
                                    object: UIApplication.shared)
    await fulfillment(of: [endedDuringBoot, playLink], timeout: 25, enforceOrder: true)
    XCTAssertFalse(TVEmulationBridge.isRunning())
    let original = try XCTUnwrap(savedResume)
    XCTAssertEqual(try Data(contentsOf: original.url), original.bytes)
  }

  /// One text section containing the PowerPC instruction "branch to self".
  private static var loopingProgram: Data {
    var data = Data(repeating: 0, count: 0x104)
    func word(_ offset: Int, _ value: UInt32) {
      withUnsafeBytes(of: value.bigEndian) { data.replaceSubrange(offset ..< offset + 4, with: $0) }
    }
    word(0x00, 0x100)
    word(0x48, 0x8000_4000)
    word(0x90, 4)
    word(0xE0, 0x8000_4000)
    word(0x100, 0x4800_0000)
    return data
  }
}
#endif
