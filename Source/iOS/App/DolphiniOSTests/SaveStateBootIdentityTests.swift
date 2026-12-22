// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest
@testable import iCube

/// A state only fits the disc revision and mods it was taken with, and they all share a game id.
final class SaveStateBootIdentityTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

  private func snapshot(_ url: URL, identity: SaveStateBootIdentity?) -> SaveStateCompletedSnapshot {
    SaveStateCompletedSnapshot(filePath: url.path, gameID: "GALE01", playTimeSeconds: 7,
                               savedAt: Date(timeIntervalSince1970: 100), sessionIdentifier: 3, bootIdentity: identity)
  }

  // MARK: - Recorded with new states

  func testSlotSidecarRecordsTheBootIdentity() {
    let identity = SaveStateBootIdentity(discRevision: 2, mod: nil)
    let metadata = SaveStateService.slotMetadata(1, title: nil, gameTitle: nil,
                                                 for: snapshot(root.appendingPathComponent("GALE01.s01"), identity: identity))
    XCTAssertEqual(metadata.bootIdentity, identity)
  }

  func testHistorySidecarRecordsTheBootIdentity() throws {
    let identity = SaveStateBootIdentity(discRevision: 1, mod: "copy:Mod.iso")
    let store = QuickSaveHistoryPersistence(root: root, writeSnapshot: { url in
      try? Data("new".utf8).write(to: url)
      return self.snapshot(url, identity: identity)
    }, isCurrentSession: { true })
    let saved = try XCTUnwrap(store.save(gameID: "GALE01", sessionIdentifier: 3).snapshot)
    XCTAssertEqual(SaveStateMetadataStore.read(forStateFile: URL(fileURLWithPath: saved.filePath))?.bootIdentity, identity)
  }

  func testResumeStateSidecarRecordsTheBootIdentity() throws {
    let url = root.appendingPathComponent("GALE01.auto")
    try Data("state".utf8).write(to: url)
    ResumeStateRecorder.record(stateFile: url.path, gameID: "GALE01", discRevision: 2, playTimeSeconds: 9)
    let metadata = try XCTUnwrap(SaveStateMetadataStore.read(forStateFile: url))
    XCTAssertEqual(metadata.bootIdentity, SaveStateBootIdentity(discRevision: 2, mod: nil))
    XCTAssertEqual(metadata.title, "Continue")
    XCTAssertTrue(metadata.isAuto)
  }

  // MARK: - Warnings

  func testStatesWithoutAnIdentityStillLoadSilently() throws {
    let url = root.appendingPathComponent("GALE01.s01")
    let legacy = #"{"schemaVersion":1,"title":"Legacy","gameID":"GALE01","savedAt":"2026-01-01T00:00:00Z","isAuto":false}"#
    try Data(legacy.utf8).write(to: url.appendingPathExtension("json"))
    XCTAssertNotNil(SaveStateMetadataStore.read(forStateFile: url))
    XCTAssertNil(SaveStateBootIdentity.warning(forStateAt: url, current: .init(discRevision: 2, mod: "copy:Mod.iso")))
    XCTAssertNil(SaveStateBootIdentity.warning(forStateAt: root.appendingPathComponent("none.s01"),
                                               current: .init(discRevision: 0, mod: nil)))
  }

  func testOnlyADifferentRevisionOrModWarns() {
    let vanilla = SaveStateBootIdentity(discRevision: 0, mod: nil)
    let revised = SaveStateBootIdentity(discRevision: 2, mod: nil)
    let modded = SaveStateBootIdentity(discRevision: 0, mod: "copy:A.iso")
    let other = SaveStateBootIdentity(discRevision: 0, mod: "copy:B.iso")
    XCTAssertNil(SaveStateBootIdentity.warning(recorded: vanilla, current: vanilla))
    XCTAssertNil(SaveStateBootIdentity.warning(recorded: modded, current: modded))
    XCTAssertNotNil(SaveStateBootIdentity.warning(recorded: vanilla, current: revised))
    XCTAssertNotNil(SaveStateBootIdentity.warning(recorded: vanilla, current: modded))
    XCTAssertNotNil(SaveStateBootIdentity.warning(recorded: modded, current: vanilla))
    XCTAssertNotNil(SaveStateBootIdentity.warning(recorded: modded, current: other))
  }

  // MARK: - Mod identity

  private func identity(_ path: URL) -> String? {
    ModdedBoot.modIdentity(path: path.path, patchedDiscsDirectory: root.appendingPathComponent("PatchedDiscs").path,
                           patchedSoftwareDirectory: root.appendingPathComponent("Patched").path)
  }

  private func descriptor(_ name: String, base: String, choice: Int) throws -> URL {
    try descriptor(name, base: base, options: #"{"section-name":"S","option-id":"o","choice":\#(choice)}"#)
  }

  private func descriptor(_ name: String, base: String, options: String, patch: String = "Mod") throws -> URL {
    let url = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let json = """
    {"type":"dolphin-game-mod-descriptor","version":1,"base-file":"\(base)","display-name":"\(name)",
     "riivolution":{"patches":[{"xml":"\(base)/../riivolution/\(patch).xml","root":"\(base)/..",
      "options":[\(options)]}]}}
    """
    try Data(json.utf8).write(to: url)
    return url
  }

  func testAnUnmodifiedDiscHasNoModIdentity() {
    XCTAssertNil(identity(root.appendingPathComponent("Software/Game.iso")))
  }

  /// A single play writes `ModRuns/<new UUID>.json`; a saved copy lives elsewhere with other relative paths.
  func testTheSameModChoicesHaveOneIdentityWhereverTheDescriptorIs() throws {
    let run = try descriptor("ModRuns/\(UUID().uuidString).json", base: "../../Software/Game.iso", choice: 1)
    let saved = try descriptor("Mods/My Mod.json", base: "../Game.iso", choice: 1)
    let changed = try descriptor("ModRuns/\(UUID().uuidString).json", base: "../../Software/Game.iso", choice: 2)
    let first = try XCTUnwrap(identity(run))
    XCTAssertEqual(identity(saved), first)
    XCTAssertNotEqual(identity(changed), first)
    XCTAssertFalse(first.contains("/"))
  }

  /// An omitted option takes the XML's default, which may be on: it is not the same as choice 0.
  func testDisabledAndDefaultedPatchesKeepTheirOwnIdentity() throws {
    let disabled = try descriptor("a.json", base: "Game.iso", choice: 0)
    let defaulted = try descriptor("b.json", base: "Game.iso", options: "")
    let otherDefaulted = try descriptor("c.json", base: "Game.iso", options: "", patch: "Other")
    XCTAssertNotEqual(identity(disabled), identity(defaulted))
    XCTAssertNotEqual(identity(defaulted), identity(otherDefaulted))
  }

  /// Packs are applied in the descriptor's order, so a later one wins an address both patch.
  func testReversedPatchOrderIsADifferentMod() throws {
    func ordered(_ file: String, _ packs: [String]) throws -> String? {
      let patches = packs.map { #"{"xml":"riivolution/\#($0).xml","root":".","options":[]}"# }.joined(separator: ",")
      let url = root.appendingPathComponent(file)
      try Data(#"{"base-file":"Game.iso","riivolution":{"patches":[\#(patches)]}}"#.utf8).write(to: url)
      return identity(url)
    }
    let forwards = try ordered("a.json", ["First", "Second"])
    let backwards = try ordered("b.json", ["Second", "First"])
    XCTAssertNotEqual(forwards, backwards)
  }

  /// A pack update, or another pack with the same file name, changes what the XML applies.
  func testChangedPatchXMLIsADifferentMod() throws {
    let xml = root.appendingPathComponent("riivolution/Mod.xml")
    try FileManager.default.createDirectory(at: xml.deletingLastPathComponent(), withIntermediateDirectories: true)
    let run = root.appendingPathComponent("a.json")
    try Data(#"{"riivolution":{"patches":[{"xml":"riivolution/Mod.xml","root":".","options":[]}]}}"#.utf8).write(to: run)
    try Data("<wiidisc version=\"1\"/>".utf8).write(to: xml)
    let before = identity(run)
    try Data("<wiidisc version=\"1\"><patch id=\"new\"/></wiidisc>".utf8).write(to: xml)
    XCTAssertNotEqual(identity(run), before)
  }

  func testPatchedDiscsAreIdentifiedByCacheKeyOrCopyName() {
    XCTAssertEqual(identity(root.appendingPathComponent("PatchedDiscs/0011aabb/Patched.iso")), "patch:0011aabb")
    XCTAssertEqual(identity(root.appendingPathComponent("Patched/Hard Mode.rvz")), "copy:Hard Mode.rvz")
  }

  // MARK: - Loads

  @MainActor
  private func quickLoad(warning: String?, accept: Bool) async -> (QuickSaveActions.Outcome, requests: Int) {
    var requests = 0
    var environment = QuickSaveActions.LoadEnvironment(
      session: { .init(gameID: "GALE01", identifier: 3) }, isCurrent: { _ in true }, allowed: { true },
      isModded: { false }, states: { _ in [] }, slotPath: { _ in URL(fileURLWithPath: "/x/GALE01.s01") },
      exists: { _ in true }, compatible: { _ in true }, request: { _, _ in
        requests += 1
        return true
      })
    environment.mismatch = { _ in warning }
    environment.confirmMismatch = { _ in accept }
    let outcome = await QuickSaveActions.load(mode: .slots, slot: 1, environment: environment)
    return (outcome, requests)
  }

  @MainActor
  func testLoadingAMismatchedStateAsksFirst() async {
    let declined = await quickLoad(warning: "different", accept: false)
    XCTAssertEqual(declined.0, .cancelled)
    XCTAssertEqual(declined.requests, 0)
    let accepted = await quickLoad(warning: "different", accept: true)
    XCTAssertEqual(accepted.0, .loadRequested(URL(fileURLWithPath: "/x/GALE01.s01")))
    XCTAssertEqual(accepted.requests, 1)
    let matching = await quickLoad(warning: nil, accept: false)
    XCTAssertEqual(matching.requests, 1)
  }

  func testABootLoadOfAMismatchedStateIsSkippedAndKeepsTheResumeState() {
    var events: [String] = []
    var environment = SaveStateService.BootLoadEnvironment(
      session: { .init(gameID: "GALE01", identifier: 4) }, holdResumeState: { events.append("hold") },
      releaseResumeState: { _ in events.append("release") }, load: { _, _, _ in events.append("load") },
      report: { events.append($0) })
    environment.mismatch = { _ in "different" }
    SaveStateService.loadBootState(path: "/x/GALE01.auto", environment: environment)
    XCTAssertEqual(events, ["hold", L("This save state was made with a different disc revision or mod, so it wasn't loaded.")])
  }
}
