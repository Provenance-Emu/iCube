// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest
@testable import iCube

/// A boot-time load (resume, "boot into this state", hand-off) that fails must say so and must leave
/// the resume state alone: the game booted fresh, and saving that over `.auto` destroys the state.
final class BootStateLoadTests: XCTestCase {
  private var events: [String] = []
  private var finish: ((Bool) -> Void)?
  private var session = QuickSaveSurfaceSession(gameID: "GALE01", identifier: 4)

  private func environment() -> SaveStateService.BootLoadEnvironment {
    .init(session: { self.session },
          holdResumeState: { self.events.append("hold") },
          releaseResumeState: { self.events.append("release \($0)") },
          load: { path, _, completion in
            self.events.append("load \(path)")
            self.finish = completion
          },
          report: { self.events.append("report \($0)") })
  }

  func testResumeStateIsHeldBeforeTheLoadIsRequested() {
    SaveStateService.loadBootState(path: "/x/GALE01.auto", environment: environment())
    XCTAssertEqual(events, ["hold", "load /x/GALE01.auto"])
  }

  func testSuccessfulLoadReleasesTheResumeState() {
    SaveStateService.loadBootState(path: "/x/GALE01.auto", environment: environment())
    finish?(true)
    XCTAssertEqual(events, ["hold", "load /x/GALE01.auto", "release 4"])
  }

  func testFailedLoadIsReportedAndKeepsTheResumeStateHeld() {
    SaveStateService.loadBootState(path: "/x/GALE01.s01", environment: environment())
    finish?(false)
    XCTAssertEqual(events, ["hold", "load /x/GALE01.s01", "report \(L("Couldn't resume"))"])
  }

  /// The player left before the load finished; the next game must not see this one's message.
  func testFailureForAReplacedSessionIsNotReported() {
    SaveStateService.loadBootState(path: "/x/GALE01.auto", environment: environment())
    session = QuickSaveSurfaceSession(gameID: "GALE01", identifier: 5)
    finish?(false)
    XCTAssertEqual(events, ["hold", "load /x/GALE01.auto"])
  }

  func testHoldAppliesToTheCurrentSessionUntilReleased() {
    TVEmulationBridge.holdResumeState()
    XCTAssertTrue(TVEmulationBridge.isResumeStateHeld())
    TVEmulationBridge.releaseResumeState(session: TVEmulationBridge.currentSessionIdentifier())
    XCTAssertFalse(TVEmulationBridge.isResumeStateHeld())
  }

  func testBootLoadAcceptsStateSavesAndReceivedHandoffsOnly() throws {
    let saves = try XCTUnwrap(DolphinPaths.stateSavesURL())
    let user = URL(fileURLWithPath: UserFolderUtil.getUserFolder(), isDirectory: true)
    XCTAssertTrue(TVEmulationBridge.isBootStatePathAllowed(saves.appendingPathComponent("GALE01.auto").path))
    XCTAssertTrue(TVEmulationBridge.isBootStatePathAllowed(user.appendingPathComponent("Continuity/Received/abc.s99").path))
    XCTAssertFalse(TVEmulationBridge.isBootStatePathAllowed(user.appendingPathComponent("Continuity/abc.s99").path))
    XCTAssertFalse(TVEmulationBridge.isBootStatePathAllowed(user.appendingPathComponent("Continuity/Received/../abc.s99").path))
    XCTAssertFalse(TVEmulationBridge.isBootStatePathAllowed("/tmp/GALE01.auto"))
  }

  private func loadEvents(accepted: Bool) async -> [String] {
    var events: [String] = []
    var environment = QuickSaveActions.LoadEnvironment(
      session: { .init(gameID: "GALE01", identifier: 3) }, isCurrent: { _ in true }, allowed: { true },
      isModded: { false }, states: { _ in [] }, slotPath: { _ in URL(fileURLWithPath: "/x/GALE01.s01") },
      exists: { _ in true }, compatible: { _ in true }, request: { _, _ in accepted })
    environment.didLoad = { url, session in events.append("\(url.lastPathComponent) \(session.identifier)") }
    _ = await QuickSaveActions.load(mode: .slots, slot: 1, environment: environment)
    return events
  }

  func testOnlyAnAcceptedMenuLoadIsReported() async {
    let accepted = await loadEvents(accepted: true)
    let refused = await loadEvents(accepted: false)
    XCTAssertEqual(accepted, ["GALE01.s01 3"])
    XCTAssertEqual(refused, [])
  }

  /// Only loading the resume state itself makes it safe to write again.
  func testOnlyTheResumeStateReleasesTheHold() {
    let auto = URL(fileURLWithPath: "/x/GALE01.auto")
    XCTAssertTrue(QuickSaveActions.isResumeState(auto, autoStatePath: "/x/GALE01.auto"))
    XCTAssertFalse(QuickSaveActions.isResumeState(URL(fileURLWithPath: "/x/GALE01.s01"), autoStatePath: "/x/GALE01.auto"))
    XCTAssertFalse(QuickSaveActions.isResumeState(auto, autoStatePath: nil))
  }

  /// The state list can spell a path through a symlink (`/private/var` for `/var`) that the core does not.
  func testTheResumeStateIsRecognisedThroughASymlink() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let real = root.appendingPathComponent("real")
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
    try Data("x".utf8).write(to: real.appendingPathComponent("GALE01.auto"))
    XCTAssertTrue(QuickSaveActions.isResumeState(alias.appendingPathComponent("GALE01.auto"),
                                                 autoStatePath: real.appendingPathComponent("GALE01.auto").path))
  }
}
