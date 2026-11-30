// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

/// The tvOS Save States pane's pure parts: `-ICubePauseFocus` parsing (Scripts/tvos_screens.sh captures a
/// focused slot with it) and which state each slot card shows.
final class TVSaveSlotsPaneTests: XCTestCase {
  @MainActor
  func testDeletePromptsForNewAndLegacySlotsAndOnlyConfirmationRemovesFile() async throws {
    let (root, provider) = try makeDeletionFixture()
    defer { try? FileManager.default.removeItem(at: root) }

    for name in ["GALE01.s01", "GALE01.s002", "GALE01 Slot-3.sav"] {
      let path = root.appendingPathComponent(name)
      try Data([1]).write(to: path)
      let savedAt = Date(timeIntervalSince1970: 100)
      if name == "GALE01.s01" {
        XCTAssertTrue(SaveStateMetadataStore.write(
          SaveStateMetadata(title: "New state", gameID: "GALE01", savedAt: savedAt, scmRevision: nil),
          forStateFile: path))
      }

      let states = await provider.states(for: "GALE01")
      let state = try XCTUnwrap(states.first { $0.path.lastPathComponent == name })
      if name == "GALE01.s01" { XCTAssertEqual(state.modifiedAt, savedAt) }
      var pending: SaveStateService.SlotFileIdentity?
      let action = TVSaveSlotsPane.deleteItem(state: state, onStale: { XCTFail("Scan is current") },
                                              onPrompt: { pending = $0 })
      let dismiss = { pending = nil }
      let confirmation = TVSaveSlotsPane.deleteConfirmation(onCancel: dismiss, onDelete: {
        guard let identity = pending else { return XCTFail("Expected a pending deletion") }
        XCTAssertTrue(SaveStateService.deleteConfirmedSlot(state, identity: identity, gameID: "GALE01",
                                                           provider: provider))
        dismiss()
      }).sections[0].items

      action.activateInPlace()
      XCTAssertNotNil(pending)
      XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
      confirmation[0].activateInPlace()
      XCTAssertNil(pending)
      XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))

      action.activateInPlace()
      dismiss() // Back uses the same dismissal as Cancel.
      XCTAssertNil(pending)
      XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))

      action.activateInPlace()
      confirmation[1].activateInPlace()
      XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
  }

  @MainActor
  func testDeleteRejectsChangedFileOrGameAndStaleSession() async throws {
    let (root, provider) = try makeDeletionFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("GALE01 Slot-3.sav")
    try Data([1]).write(to: path)
    let states = await provider.states(for: "GALE01")
    let state = try XCTUnwrap(states.first)
    let identity = try XCTUnwrap(state.slotFileIdentity)

    XCTAssertFalse(SaveStateService.deleteConfirmedSlot(state, identity: identity, gameID: "RSBE01",
                                                        provider: provider))
    let outsideRoot = FilesystemSaveStateProvider(root: root.deletingLastPathComponent())
    XCTAssertFalse(SaveStateService.deleteConfirmedSlot(state, identity: identity, gameID: "GALE01",
                                                        provider: outsideRoot))
    let deleted = await SaveStateService.deleteSlotAsync(state, identity: identity,
                                                         session: .init(gameID: "GALE01", identifier: 0))
    XCTAssertFalse(deleted)
    XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))

    try Data([1, 2]).write(to: path, options: .atomic)
    var didReject = false
    TVSaveSlotsPane.deleteItem(state: state, onStale: { didReject = true },
                               onPrompt: { _ in XCTFail("File was replaced") }).activateInPlace()
    XCTAssertTrue(didReject)
    XCTAssertFalse(SaveStateService.deleteConfirmedSlot(state, identity: identity, gameID: "GALE01",
                                                        provider: provider))
    XCTAssertEqual(try Data(contentsOf: path), Data([1, 2]))
  }

  private func makeDeletionFixture() throws -> (URL, FilesystemSaveStateProvider) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (root, FilesystemSaveStateProvider(root: root))
  }

  func testDebugFocusSlotsUseTheUINumbering() {
    XCTAssertEqual(TVSaveSlotsPane.debugFocus("slot-1"), .slot(1))
    XCTAssertEqual(TVSaveSlotsPane.debugFocus("slot-10"), .slot(10))
    XCTAssertEqual(TVSaveSlotsPane.debugFocus("view-all"), .viewAll)
  }

  func testDebugFocusUnknownOrOutOfRangeIsNil() {
    XCTAssertNil(TVSaveSlotsPane.debugFocus(nil))
    XCTAssertNil(TVSaveSlotsPane.debugFocus("slot-0"))
    XCTAssertNil(TVSaveSlotsPane.debugFocus("slot-11"))
    XCTAssertNil(TVSaveSlotsPane.debugFocus("slot-x"))
    XCTAssertNil(TVSaveSlotsPane.debugFocus("back"))
  }

  func testLatestBySlotKeepsTheNewestStatePerSlot() {
    let older = state(slot: 2, modified: 100)
    let newer = state(slot: 2, modified: 200)
    let other = state(slot: 5, modified: 50)
    let bySlot = TVSaveSlotsPane.latestBySlot([older, other, newer], destination: destination)
    XCTAssertEqual(bySlot[2]?.id, newer.id)
    XCTAssertEqual(bySlot[5]?.id, other.id)
    XCTAssertEqual(bySlot.count, 2)
  }

  func testLatestBySlotSkipsTheAutoStateAndSlotlessStates() {
    let auto = state(slot: 1, modified: 300, isAuto: true)
    let slotless = state(slot: nil, modified: 300)
    XCTAssertTrue(TVSaveSlotsPane.latestBySlot([auto, slotless], destination: destination).isEmpty)
  }

  func testLatestBySlotFallsBackToCreatedAt() {
    let created = state(slot: 3, modified: nil, created: 500)
    let modified = state(slot: 3, modified: 400)
    XCTAssertEqual(TVSaveSlotsPane.latestBySlot([modified, created], destination: destination)[3]?.id, created.id)
  }

  func testLatestBySlotUsesTheQuickLoadPathEvenWhenALegacyExportIsNewer() {
    let canonical = state(slot: 2, modified: 100)
    let legacy = state(slot: 2, modified: 200, filename: "GALE01-slot-2.sav")
    let legacyOnly = state(slot: 3, modified: 300, filename: "GALE01-slot-3.sav")
    let bySlot = TVSaveSlotsPane.latestBySlot([legacy, canonical, legacyOnly], destination: destination)
    XCTAssertEqual(bySlot[2]?.path, canonical.path)
    XCTAssertNil(bySlot[3])
  }

  @MainActor
  func testPrimaryPaneLoadItemDisablesEmptyIncompatibleAndBusyStatesWithoutActivation() {
    let valid = state(slot: 4, modified: 10)
    let incompatible = SaveStateInfo(gameID: valid.gameID, displayName: valid.displayName, slot: valid.slot,
                                     createdAt: valid.createdAt, modifiedAt: valid.modifiedAt, sizeBytes: valid.sizeBytes,
                                     versionHash: valid.versionHash, isCompatible: false, path: valid.path,
                                     thumbnailURL: valid.thumbnailURL, isAuto: valid.isAuto)
    var loads = 0
    for (candidate, busy) in [(nil, false), (incompatible, false), (valid, true)] as [(SaveStateInfo?, Bool)] {
      let item = TVSaveSlotsPane.loadItem(state: candidate, busy: busy) { _ in loads += 1 }
      XCTAssertFalse(item.isEnabled)
      item.activateInPlace()
    }
    XCTAssertEqual(loads, 0)
  }

  @MainActor
  func testPrimaryPaneLoadItemActivatesOnlyItsCompatibleSelectedFile() {
    let selected = state(slot: 4, modified: 10)
    var loadedPath: URL?
    let item = TVSaveSlotsPane.loadItem(state: selected, busy: false) { loadedPath = $0.path }
    XCTAssertTrue(item.isEnabled)
    item.activateInPlace()
    XCTAssertEqual(loadedPath, selected.path)
  }

  @MainActor
  func testManageSaveHereCannotReplaceDestinationOccupiedAfterPanelOpened() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("GALE01.s04")
    let session = QuickSaveSurfaceSession(gameID: "GALE01", identifier: 7)
    let scan = QuickSavePickerScan()
    await scan.reload { [] }
    guard case .save(let request) = scan.prepareSave(slot: 4, session: session, destination: path,
                                                     occupancy: QuickSaveDestinationOccupancy.read(path)) else {
      return XCTFail("The managed request must begin as an empty Save Here")
    }
    var writeTask: Task<Bool?, Never>?
    var writes = 0
    let item = TVSaveSlotsPane.saveItem(request: request, requiresOverwrite: false, busy: false) { captured, confirmed in
      writeTask = Task {
        await scan.save(captured, confirmed: confirmed, isCurrent: { $0 == session },
                        destination: { _ in path }, occupancy: QuickSaveDestinationOccupancy.read) { _ in
          writes += 1
          return true
        }
      }
    }
    // A sync/queued save lands after this actual manage item was built, before its activation.
    try Data([9, 8, 7]).write(to: path)
    item.activateInPlace()
    let task = try XCTUnwrap(writeTask)
    let result = await task.value
    XCTAssertNil(result)
    XCTAssertEqual(writes, 0)
    XCTAssertEqual(try Data(contentsOf: path), Data([9, 8, 7]))
  }

  @MainActor
  func testManageOverwritePreservesExplicitApprovalAndCapturedRequest() async throws {
    let path = URL(fileURLWithPath: "/states/GALE01.s04")
    let session = QuickSaveSurfaceSession(gameID: "GALE01", identifier: 7)
    let scan = QuickSavePickerScan()
    await scan.reload { [] }
    guard case .confirm(let request) = scan.prepareSave(slot: 4, session: session, destination: path,
                                                        occupancy: .occupied) else {
      return XCTFail("An occupied slot must begin with explicit Overwrite")
    }
    var writeTask: Task<Bool?, Never>?
    var writes = 0
    var managedRequiresOverwrite = true
    let item = TVSaveSlotsPane.saveItem(request: request, requiresOverwrite: managedRequiresOverwrite, busy: false) { captured, confirmed in
      // The view closes the manage panel and resets its mutable flag before the async write.
      managedRequiresOverwrite = false
      writeTask = Task {
        await scan.save(captured, confirmed: confirmed, isCurrent: { $0 == session },
                        destination: { _ in path }, occupancy: { _ in .occupied }) { written in
          XCTAssertEqual(written.session, session)
          XCTAssertEqual(written.slot, 4)
          XCTAssertEqual(written.path, path)
          writes += 1
          return true
        }
      }
    }
    item.activateInPlace()
    let task = try XCTUnwrap(writeTask)
    let result = await task.value
    XCTAssertEqual(result, true)
    XCTAssertEqual(writes, 1)
    XCTAssertFalse(managedRequiresOverwrite)
  }

  private func destination(_ slot: Int) -> URL? {
    URL(fileURLWithPath: "/tmp/GALE01.s0\(slot)")
  }

  private func state(slot: Int?, modified: TimeInterval?, created: TimeInterval? = nil,
                     isAuto: Bool = false, filename: String? = nil) -> SaveStateInfo {
    SaveStateInfo(gameID: "GALE01", displayName: "State", slot: slot,
                  createdAt: created.map(Date.init(timeIntervalSince1970:)),
                  modifiedAt: modified.map(Date.init(timeIntervalSince1970:)),
                  sizeBytes: nil, versionHash: nil, isCompatible: true,
                  path: URL(fileURLWithPath: "/tmp/" + (filename ?? "GALE01.s0\(slot ?? 0)")), thumbnailURL: nil, isAuto: isAuto)
  }
}
