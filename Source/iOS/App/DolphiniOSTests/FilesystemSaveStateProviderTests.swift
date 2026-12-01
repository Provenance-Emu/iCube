import UIKit
import XCTest
@testable import iCube

final class FilesystemSaveStateProviderTests: XCTestCase {
  @MainActor
  func test_renamePreservesMalformedMetadataAndSupportsMissingLegacySidecar() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("GALE01.s01")
    try Data([0]).write(to: url)
    let provider = FilesystemSaveStateProvider(root: folder)
    let states = await provider.states(for: "GALE01")
    let state = try XCTUnwrap(states.first)
    let sidecar = SaveStateMetadataStore.sidecarURL(forStateFile: url)
    let damaged = Data("{".utf8)
    try damaged.write(to: sidecar)
    let model = SaveStatesViewModel(provider: provider, isCurrentBootModded: { false })
    await model.rename(state: state, to: "New title", inGameID: "GALE01")
    XCTAssertNotNil(model.editError)
    model.beginRename()
    XCTAssertNil(model.editError)
    XCTAssertEqual(try Data(contentsOf: sidecar), damaged)

    try FileManager.default.removeItem(at: sidecar)
    await model.rename(state: state, to: "New title", inGameID: "GALE01")
    XCTAssertNil(model.editError)
    XCTAssertEqual(SaveStateMetadataStore.read(forStateFile: url)?.title, "New title")
  }

  func test_scanKeepsFullCoreIDsWhenSidecarsAreMissing() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let expected = [
      "HABC.s02": "HABC",
      "ABCDEF-one.dol.s01": "ABCDEF-one.dol",
      "ABCDEF-two.auto": "ABCDEF-two",
      "Homebrew.quick-00000000-0000-0000-0000-000000000001.sav": "Homebrew",
      "GZLE01.quick-00000000-0000-0000-0000-000000000002.S01": "GZLE01",
      "GALE01 Slot-3.sav": "GALE01",
    ]
    for filename in expected.keys {
      try Data([0]).write(to: folder.appendingPathComponent(filename))
    }
    let groups = await FilesystemSaveStateProvider(root: folder).statesGroupedByGame()
    XCTAssertEqual(groups["GZLE01"]?.first?.isQuickSave, false)
    for (filename, id) in expected {
      XCTAssertEqual(groups[id]?.map { $0.path.lastPathComponent }, [filename])
    }
  }

  func test_scanExcludesWorkerRecordingAndUndoArtifactsButKeepsSlot99AndLegacyExports() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let committed = ["GALE01.s01", "GALE01.s99", "GALE01.auto", "GALE01.sav"]
    let artifacts = ["GALE01.s0142.tmp", "GALE01.s0142.tmp.previous", "GALE01.s01.dtm", "lastState.sav", "undo.sav", "GALE01.s00", "notes.txt", "GALE01.s01.json", "GALE01.s01.png"]
    for name in committed + artifacts {
      try Data([0]).write(to: folder.appendingPathComponent(name))
    }
    let groups = await FilesystemSaveStateProvider(root: folder).statesGroupedByGame()
    let observed = Set(groups.values.flatMap { $0 }.map { $0.path.lastPathComponent })
    XCTAssertEqual(observed, Set(committed))
  }
}

@MainActor
final class SaveStateEditErrorTests: XCTestCase {
  private final class Provider: SaveStateProviding {
    let state = SaveStateInfo(gameID: "GALE01", displayName: "Checkpoint", slot: 1,
                              createdAt: nil, modifiedAt: nil, sizeBytes: nil, versionHash: nil,
                              isCompatible: true, path: URL(fileURLWithPath: "/GALE01.s01"),
                              thumbnailURL: nil, isAuto: false)
    let error = CocoaError(.fileWriteNoPermission)
    var shouldFail = true

    func states(for gameID: String) async -> [SaveStateInfo] { [state] }
    func statesGroupedByGame() async -> [String: [SaveStateInfo]] { [state.gameID: [state]] }
    func thumbnail(for state: SaveStateInfo) async -> UIImage? { nil }
    func delete(state: SaveStateInfo) throws { if shouldFail { throw error } }
    func rename(state: SaveStateInfo, to title: String) throws { if shouldFail { throw error } }
  }

  func testEditFailuresPreserveListAndNextSubmissionClearsError() async {
    let provider = Provider()
    let vm = SaveStatesViewModel(provider: provider, isCurrentBootModded: { false })
    let state = provider.state
    await vm.load(gameID: state.gameID)

    vm.delete(state: state, inGameID: state.gameID)
    XCTAssertTrue(vm.editError?.contains(state.displayName) == true)
    XCTAssertTrue(vm.editError?.contains(provider.error.localizedDescription) == true)
    XCTAssertEqual(vm.states, [state])

    await vm.rename(state: state, to: "New name", inGameID: state.gameID)
    XCTAssertTrue(vm.editError?.contains(state.displayName) == true)
    XCTAssertTrue(vm.editError?.contains(provider.error.localizedDescription) == true)
    XCTAssertEqual(vm.states, [state])

    await vm.rename(state: state, to: "  ", inGameID: state.gameID)
    XCTAssertNil(vm.editError)

    vm.delete(state: state, inGameID: state.gameID)
    XCTAssertNotNil(vm.editError)
    provider.shouldFail = false
    vm.delete(state: state, inGameID: state.gameID)
    XCTAssertNil(vm.editError)
    XCTAssertTrue(vm.states.isEmpty)
  }
}
