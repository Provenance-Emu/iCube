// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import XCTest

@testable import iCube

/// Controller profiles through the Wi-Fi upload page: what counts as one, the name it is installed
/// under, and where an exported one is written.
final class ProfileTransferTests: XCTestCase {
  private var root: URL!
  private var library: URL!
  private var profiles: URL!

  private static let gameCube = "[Profile]\nDevice = MFi/0/Xbox Wireless Controller\nButtons/A = `Button A`\nMain Stick/Up = `L Stick Y+`\nC-Stick/Up = `R Stick Y+`\n"
  private static let wiiRemote = "[Profile]\nButtons/A = `Button A`\nButtons/- = `Options`\nButtons/+ = `Menu`\nIMUIR/Enabled = False\n"
  private static let gameSettings = "[Core]\nCPUThread = True\n[Video_Settings]\nSafeTextureCacheColorSamples = 0\n"

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileTransferTests-\(UUID().uuidString)")
    library = root.appendingPathComponent("Software", isDirectory: true)
    profiles = root.appendingPathComponent("Config/Profiles", isDirectory: true)
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  private func upload(_ text: String, named name: String, folder: String? = nil) throws -> URL {
    let directory = folder.map { library.appendingPathComponent($0, isDirectory: true) } ?? library!
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    return url
  }

  private func installed(_ kind: ProfileTransfer.Kind, _ name: String) -> String? {
    try? String(contentsOf: profiles.appendingPathComponent(kind.folderName).appendingPathComponent(name + ".ini"), encoding: .utf8)
  }

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  // MARK: What a file is

  func test_kind_isReadFromTheKeys() {
    XCTAssertEqual(ProfileTransfer.kind(ofText: Self.gameCube), .gameCube)
    XCTAssertEqual(ProfileTransfer.kind(ofText: Self.wiiRemote), .wiiRemote)
    XCTAssertNil(ProfileTransfer.kind(ofText: Self.gameSettings), "a game's settings are not a profile")
    XCTAssertNil(ProfileTransfer.kind(ofText: ""))
  }

  /// A pasted profile without its header is still one.
  func test_kind_needsNoHeader() {
    XCTAssertEqual(ProfileTransfer.kind(ofText: "Main Stick/Up = `L Stick Y+`\n"), .gameCube)
  }

  /// A profile that only names a device has no telling key: the folder it was dropped in decides.
  func test_kind_fallsBackToTheFolder() {
    let bare = "[Profile]\nDevice = MFi/0/Xbox Wireless Controller\n"
    XCTAssertNil(ProfileTransfer.kind(ofText: bare))
    XCTAssertNil(ProfileTransfer.kind(ofText: bare, folderName: "Software"))
    XCTAssertEqual(ProfileTransfer.kind(ofText: bare, folderName: "gcpad"), .gameCube)
    XCTAssertEqual(ProfileTransfer.kind(ofText: bare, folderName: "Wiimote"), .wiiRemote)
    XCTAssertNil(ProfileTransfer.kind(ofText: Self.gameSettings, folderName: "GCPad"), "no [Profile] section")
  }

  /// The bundled profiles are what a player is most likely to copy, edit and send back.
  func test_kind_matchesTheFoldersOfTheBundledDefaults() {
    XCTAssertEqual(ProfileTransfer.Kind(.gameCube).folderName, "GCPad")
    XCTAssertEqual(ProfileTransfer.Kind(.wiiRemote).folderName, "Wiimote")
  }

  // MARK: Names

  func test_installName_keepsAFreeName() {
    XCTAssertEqual(ProfileTransfer.installName(for: "My Pad.ini", existing: ["Other"]), "My Pad")
  }

  func test_installName_numbersATakenName() {
    XCTAssertEqual(ProfileTransfer.installName(for: "My Pad.ini", existing: ["my pad"]), "My Pad 2")
    XCTAssertEqual(ProfileTransfer.installName(for: "My Pad.ini", existing: ["My Pad", "My Pad 2"]), "My Pad 3")
  }

  /// A user profile named like a default would replace that default for every pad.
  func test_installName_neverTakesABuiltInName() {
    for name in DefaultPadProfile.allNames {
      let installed = ProfileTransfer.installName(for: name + ".ini", existing: [])
      XCTAssertFalse(ProfileNaming.isBuiltIn(installed), name)
      XCTAssertTrue(installed.hasPrefix(name), name)
    }
  }

  func test_exportFileName_hasNoSeparators() {
    XCTAssertEqual(ProfileTransfer.exportFileName("Player 1 - Pad: A/B"), "Player 1 - Pad- A-B.ini")
  }

  // MARK: In

  func test_installUpload_movesAProfileIntoItsFolder() throws {
    let url = try upload(Self.gameCube, named: "Racing.ini")
    XCTAssertEqual(ProfileTransfer.installUpload(at: url, profilesRoot: profiles), .added(name: "Racing", kind: .gameCube))
    XCTAssertEqual(installed(.gameCube, "Racing"), Self.gameCube)
    XCTAssertFalse(exists(url), "the games folder keeps no copy")
  }

  func test_installUpload_neverReplacesAProfile() throws {
    _ = ProfileTransfer.installUpload(at: try upload(Self.wiiRemote, named: "Sword.ini"), profilesRoot: profiles)
    let changed = Self.wiiRemote + "Buttons/B = `Button B`\n"
    let second = ProfileTransfer.installUpload(at: try upload(changed, named: "Sword.ini"), profilesRoot: profiles)
    XCTAssertEqual(second, .added(name: "Sword 2", kind: .wiiRemote))
    XCTAssertEqual(installed(.wiiRemote, "Sword"), Self.wiiRemote)
    XCTAssertEqual(installed(.wiiRemote, "Sword 2"), changed)
  }

  func test_installUpload_dropsAnIdenticalCopy() throws {
    _ = ProfileTransfer.installUpload(at: try upload(Self.gameCube, named: "Racing.ini"), profilesRoot: profiles)
    let again = try upload(Self.gameCube, named: "Racing.ini")
    XCTAssertEqual(ProfileTransfer.installUpload(at: again, profilesRoot: profiles), .alreadyPresent(name: "Racing"))
    XCTAssertFalse(exists(again))
    XCTAssertEqual(ProfileTransfer.profileNames(in: profiles.appendingPathComponent("GCPad")), ["Racing"])
  }

  func test_installUpload_leavesOtherFilesAlone() throws {
    let settings = try upload(Self.gameSettings, named: "GALE01.ini")
    XCTAssertNil(ProfileTransfer.installUpload(at: settings, profilesRoot: profiles))
    XCTAssertTrue(exists(settings))

    let notIni = try upload(Self.gameCube, named: "Racing.txt")
    XCTAssertNil(ProfileTransfer.installUpload(at: notIni, profilesRoot: profiles))
    XCTAssertTrue(exists(notIni))

    let huge = try upload(Self.gameCube + String(repeating: "#", count: ProfileTransfer.maximumBytes), named: "Huge.ini")
    XCTAssertNil(ProfileTransfer.installUpload(at: huge, profilesRoot: profiles))
    XCTAssertTrue(exists(huge))
  }

  func test_installUpload_takesTheKindFromTheFolderWhenTheKeysDoNotSay() throws {
    let url = try upload("[Profile]\nDevice = MFi/0/Pad\n", named: "Bare.ini", folder: "Profiles/Wiimote")
    XCTAssertEqual(ProfileTransfer.installUpload(at: url, profilesRoot: profiles), .added(name: "Bare", kind: .wiiRemote))
  }

  // MARK: Out

  func test_export_writesUnderProfilesInTheGamesFolder() throws {
    let url = try ProfileTransfer.export(
      text: "Buttons/A = `Button A`", named: "Player 1 - Pad", kind: .gameCube, softwareFolder: library)
    XCTAssertEqual(url.path, library.appendingPathComponent("Profiles/GCPad/Player 1 - Pad.ini").path)
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "[Profile]\nButtons/A = `Button A`\n", "with the header the core needs")
  }

  /// What is exported comes back as the same profile.
  func test_export_roundTripsThroughAnUpload() throws {
    let url = try ProfileTransfer.export(text: Self.wiiRemote, named: "Wii Remote 1", kind: .wiiRemote, softwareFolder: library)
    XCTAssertEqual(ProfileTransfer.installUpload(at: url, profilesRoot: profiles), .added(name: "Wii Remote 1", kind: .wiiRemote))
    XCTAssertEqual(installed(.wiiRemote, "Wii Remote 1"), Self.wiiRemote)
  }

  // MARK: The upload service

  func test_uploadService_installsAProfileAndSaysSo() throws {
    let service = WebUploadImportService()
    service.profilesRoot = { [profiles] in profiles }
    let url = try upload(Self.gameCube, named: "Racing.ini")
    service.processUpload(atPath: url.path, libraryFolder: library.path)

    XCTAssertEqual(installed(.gameCube, "Racing"), Self.gameCube)
    XCTAssertFalse(exists(url))
    XCTAssertTrue(service.consumeSummary(defaultUploadCount: 1)?.contains("Racing") ?? false)
    XCTAssertNil(service.consumeSummary(defaultUploadCount: 1), "said once")
  }

  func test_uploadService_leavesAGameSettingsFileInTheLibrary() throws {
    let service = WebUploadImportService()
    service.profilesRoot = { [profiles] in profiles }
    let url = try upload(Self.gameSettings, named: "GALE01.ini")
    service.processUpload(atPath: url.path, libraryFolder: library.path)

    XCTAssertTrue(exists(url))
    XCTAssertFalse(exists(profiles))
  }

  // MARK: The Apple TV view's rows

  private func viewer(_ text: String, save: @escaping () -> Void = {}, reset: @escaping () -> Void = {}) -> MenuModel {
    ProfileTextViewerModelBuilder.make(
      text: text, actions: .init(loadDestination: { AnyView(EmptyView()) }, save: save, reset: reset))
  }

  func test_viewer_hasLoadSaveAndResetFirst() {
    var calls: [String] = []
    let model = viewer(Self.gameCube, save: { calls.append("save") }, reset: { calls.append("reset") })
    let actions = model.sections[0].items
    XCTAssertEqual(actions.map(\.id), [
      ProfileTextViewerModelBuilder.loadID, ProfileTextViewerModelBuilder.saveID, ProfileTextViewerModelBuilder.resetID,
    ])
    guard case .destination = actions[0].role else { return XCTFail("Load pushes the profile list") }
    for item in actions.dropFirst() {
      guard case .action(let action) = item.role else { return XCTFail("\(item.id) is an action") }
      action()
    }
    XCTAssertEqual(calls, ["save", "reset"])
  }

  /// A line a row, each enabled so tvOS focus can walk (and so scroll) the text.
  func test_viewer_showsEachLineAsOneFocusableRow() {
    let lines = viewer("[Profile]\n# mine\n\nButtons/A = `Button A`\nButtons/B =\n").sections[1].items
    XCTAssertEqual(lines.map(\.title), ["[Profile]", "# mine", "Buttons/A", "Buttons/B"])
    XCTAssertEqual(lines.map(\.subtitle), [nil, nil, "`Button A`", L("Not bound")])
    XCTAssertEqual(Set(lines.map(\.id)).count, lines.count)
    XCTAssertTrue(lines.allSatisfy(\.isEnabled))
  }

  func test_viewer_withNoTextHasOnlyTheActions() {
    XCTAssertEqual(viewer("").sections.map(\.id), ["profile-text-actions"])
  }
}
