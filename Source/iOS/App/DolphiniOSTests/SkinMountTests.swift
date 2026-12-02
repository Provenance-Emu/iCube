// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import Combine
import XCTest
@testable import iCube

@MainActor
final class SkinMountTests: XCTestCase {
  private static let infoFileName = "info.json"
  /// A portrait-only GameCube skin: a 100x200 mapping with the game screen across its top half.
  private static let portraitOnlyInfo = """
  {"name":"Pocket","identifier":"pocket","gameTypeIdentifier":"public.aoshuang.game.ngc","representations":{
    "iphone":{"edgeToEdge":{"portrait":{"mappingSize":{"width":100,"height":200},
      "screens":[{"outputFrame":{"x":0,"y":0,"width":100,"height":100}}],"items":[]}}}}}
  """
  private static let screenlessInfo = """
  {"name":"Bare","identifier":"bare","gameTypeIdentifier":"public.aoshuang.game.ngc","representations":{
    "iphone":{"edgeToEdge":{"portrait":{"mappingSize":{"width":100,"height":200},"items":[]}}}}}
  """

  private var scratch: URL!
  private var library: SkinLibrary!

  override func setUpWithError() throws {
    scratch = FileManager.default.temporaryDirectory.appendingPathComponent("SkinMountTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try install(Self.portraitOnlyInfo, folder: "pocket")
    try install(Self.screenlessInfo, folder: "bare")
    let nes = Self.portraitOnlyInfo
      .replacingOccurrences(of: "public.aoshuang.game.ngc", with: "com.rileytestut.delta.game.nes")
      .replacingOccurrences(of: #""pocket""#, with: #""nes""#)
    try install(nes, folder: "nes")
    library = SkinLibrary(rootURL: scratch)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: scratch)
  }

  private func install(_ info: String, folder: String) throws {
    let directory = scratch.appendingPathComponent(folder, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try info.write(to: directory.appendingPathComponent(Self.infoFileName), atomically: true, encoding: .utf8)
  }

  private func skin(_ id: String) throws -> InstalledSkin {
    try XCTUnwrap(library.skins.first { $0.id == id })
  }

  // MARK: Overlay choice

  func testFamilyPickPersistsAndOnlyAppliesToItsFamily() throws {
    let nes = try skin("nes")
    let cube = try skin("pocket")
    library.select(nes, for: .gameCube, orientation: .portrait)
    XCTAssertNil(library.selectedSkin(for: .gameCube, orientation: .portrait))
    library.select(cube, for: .gameCube, orientation: .portrait)
    library.select(nes, for: .gameCube, orientation: .portrait, family: .nes)
    library.select(cube, for: .gameCube, orientation: .portrait, family: .nes)
    let reloaded = SkinLibrary(rootURL: scratch)
    XCTAssertTrue(reloaded.hasSelection(orientation: .portrait, family: .nes))
    XCTAssertEqual(reloaded.selectedSkin(for: .gameCube, orientation: .portrait, family: .nes), nes)
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, family: .nes, library: reloaded, isPad: false), .skin(nes))
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, family: .snes, library: reloaded, isPad: false), .skin(cube))
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, library: reloaded, isPad: false), .skin(cube))
  }

  func testLegacyFamilySelectionsMigrateWhileOtherPicksStayInTheirSlots() throws {
    let otherNES = Self.portraitOnlyInfo
      .replacingOccurrences(of: "public.aoshuang.game.ngc", with: "com.rileytestut.delta.game.nes")
      .replacingOccurrences(of: #""pocket""#, with: #""other-nes""#)
    try install(otherNES, folder: "other-nes")
    let portrait = TouchOverlayLayoutStore.key(.gameCube, .portrait)
    let landscape = TouchOverlayLayoutStore.key(.gameCube, .landscape)
    let wiiPortrait = TouchOverlayLayoutStore.key(.wiiRemoteSideways, .portrait)
    let otherDefault = TouchOverlayLayoutStore.key(.wiiClassic, .portrait)
    let file = scratch.appendingPathComponent("selection.json")
    let oldSelection = [portrait: "nes", landscape: "nes", landscape + ".nes": "other-nes", wiiPortrait: "missing", otherDefault: "pocket"]
    try JSONEncoder().encode(oldSelection).write(to: file)

    let migrated = SkinLibrary(rootURL: scratch)
    let persisted = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
    XCTAssertEqual(persisted, [portrait + ".nes": "nes", landscape + ".nes": "other-nes", wiiPortrait: "missing", otherDefault: "pocket"])
    XCTAssertEqual(migrated.selectedSkin(for: .gameCube, orientation: .portrait, family: .nes)?.id, "nes")
    XCTAssertEqual(migrated.selectedSkin(for: .gameCube, orientation: .landscape, family: .nes)?.id, "other-nes")
    XCTAssertNil(migrated.selectedSkin(for: .gameCube, orientation: .portrait))
  }

  func testMissingLegacyPickMigratesWhenReinstalled() throws {
    let nes = try skin("nes")
    let key = TouchOverlayLayoutStore.key(.gameCube, .portrait)
    let file = scratch.appendingPathComponent("selection.json")
    try JSONEncoder().encode([key: nes.id]).write(to: file)
    // Keep the staged skin outside the library while its selections load.
    let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.moveItem(at: nes.directory, to: outside)
    defer { try? FileManager.default.removeItem(at: outside) }
    let reloaded = SkinLibrary(rootURL: scratch)
    try reloaded.importUnpackedSkin(from: outside)
    XCTAssertEqual(reloaded.selectedSkin(for: .gameCube, orientation: .portrait, family: .nes)?.id, nes.id)
  }

  func testFamilyPickWithoutUsableLayoutFallsBackToDefaultThenProgrammatic() throws {
    let cube = try skin("pocket")
    let nes = try skin("nes")
    library.select(cube, for: .gameCube, orientation: .portrait)
    library.select(nes, for: .gameCube, orientation: .portrait, family: .nes)
    try FileManager.default.removeItem(at: nes.directory)
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, family: .nes, library: library, isPad: false), .skin(cube))
    library.select(nil, for: .gameCube, orientation: .portrait)
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, family: .nes, library: library, isPad: false), .programmatic)
  }

  func testBezelCompatibilityUsesTheActiveSkinRepresentation() throws {
    let controls = try skin("bare")
    XCTAssertTrue(SkinMount.allowsBezel(controls, orientation: .portrait, isPad: false))
    XCTAssertFalse(SkinMount.allowsBezel(controls, orientation: .landscape, isPad: false))
  }

  func testEditingPortraitCanChangeTheGamesBezelOnlyWhilePortraitIsActive() {
    var canvas = CGSize(width: 800, height: 400)
    XCTAssertFalse(SkinMount.isActiveOrientation(.portrait, canvas: canvas))
    canvas = CGSize(width: 400, height: 800)
    XCTAssertTrue(SkinMount.isActiveOrientation(.portrait, canvas: canvas))
    // Rotation while the background is being checked invalidates the pending edit.
    canvas = CGSize(width: 800, height: 400)
    XCTAssertFalse(SkinMount.isActiveOrientation(.portrait, canvas: canvas))
    XCTAssertFalse(SkinMount.isActiveOrientation(.portrait, canvas: .zero))
  }

  func testNoSelectionIsProgrammatic() {
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, library: library, isPad: false), .programmatic)
  }

  func testSelectionForTheOtherOrientationOnlyIsProgrammatic() throws {
    library.select(try skin("pocket"), for: .gameCube, orientation: .landscape)
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, library: library, isPad: false), .programmatic)
  }

  func testSelectedSkinIsChosenForItsOrientation() throws {
    let pocket = try skin("pocket")
    library.select(pocket, for: .gameCube, orientation: .portrait)
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, library: library, isPad: false), .skin(pocket))
  }

  func testSkinWhoseFilesWereDeletedFallsBackWithoutTouchingTheSelection() throws {
    let pocket = try skin("pocket")
    library.select(pocket, for: .gameCube, orientation: .portrait)
    try FileManager.default.removeItem(at: pocket.directory)
    var published = 0
    let observer = library.objectWillChange.sink { published += 1 }
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .portrait, library: library, isPad: false), .programmatic)
    XCTAssertEqual(published, 0, "choosing during a view update must not publish")
    XCTAssertNotNil(library.selectedSkin(for: .gameCube, orientation: .portrait))
    observer.cancel()
  }

  func testForgetDeadSelectionsClearsOnlyThePicksWhoseFilesAreGone() throws {
    let pocket = try skin("pocket")
    let bare = try skin("bare")
    library.select(pocket, for: .gameCube, orientation: .portrait)
    library.select(bare, for: .gameCube, orientation: .landscape)
    try FileManager.default.removeItem(at: pocket.directory)
    SkinMount.forgetDeadSelections(in: library)
    XCTAssertNil(library.selectedSkin(for: .gameCube, orientation: .portrait), "the dead pick is forgotten")
    XCTAssertEqual(library.selectedSkin(for: .gameCube, orientation: .landscape), bare)
  }

  func testSupportsReportsWhetherTheSkinHasALayoutForTheOrientation() throws {
    let pocket = try skin("pocket")
    XCTAssertTrue(SkinMount.supports(pocket, orientation: .portrait, isPad: false))
    XCTAssertFalse(SkinMount.supports(pocket, orientation: .landscape, isPad: false))
    XCTAssertTrue(SkinMount.supports(pocket, orientation: .portrait, isPad: true), "an iPad falls back to the iPhone layout")
  }

  func testSkinWithoutALayoutForTheOrientationFallsBackButKeepsTheSelection() throws {
    let pocket = try skin("pocket")
    library.select(pocket, for: .gameCube, orientation: .landscape)
    XCTAssertEqual(SkinMount.overlayChoice(padKind: .gameCube, orientation: .landscape, library: library, isPad: false), .programmatic)
    XCTAssertEqual(library.selectedSkin(for: .gameCube, orientation: .landscape), pocket)
  }

  // MARK: Hosted overlay

  func testHostedOverlayWhenTheFlagIsOnOrASkinIsChosen() throws {
    let pocket = try skin("pocket")
    XCTAssertTrue(SkinMount.usesHostedOverlay(flag: true, choice: .programmatic))
    XCTAssertTrue(SkinMount.usesHostedOverlay(flag: true, choice: .skin(pocket)))
    XCTAssertTrue(SkinMount.usesHostedOverlay(flag: false, choice: .skin(pocket)))
    XCTAssertFalse(SkinMount.usesHostedOverlay(flag: false, choice: .programmatic))
  }

  // MARK: Action notification

  func testSkinActionsTravelThroughTheNotification() {
    var received: [SkinAction] = []
    let token = NotificationCenter.default.addObserver(forName: SkinActionNotification.name, object: nil, queue: nil) { note in
      if let action = SkinActionNotification.action(in: note) { received.append(action) }
    }
    defer { NotificationCenter.default.removeObserver(token) }
    SkinActionNotification.post(.menu)
    SkinActionNotification.post(.quickSave)
    XCTAssertEqual(received, [.menu, .quickSave])
    XCTAssertNil(SkinActionNotification.action(in: Notification(name: SkinActionNotification.name)))
  }

  // MARK: Game picture

  func testGamePictureFrameIsTheSkinsScreenAreaOnTheCanvas() throws {
    // Scale 2 (200x400 canvas for a 100x200 mapping): the 100x100 screen becomes 200x200 at the top.
    let frame = SkinMount.gamePictureFrame(for: try skin("pocket"), canvas: CGSize(width: 200, height: 400), isPad: false)
    XCTAssertEqual(frame, CGRect(x: 0, y: 0, width: 200, height: 200))
  }

  func testGamePictureFrameFollowsTheLayoutsBottomAnchor() throws {
    // A taller canvas leaves the skin bottom-anchored, so the screen sits below the top edge.
    let frame = SkinMount.gamePictureFrame(for: try skin("pocket"), canvas: CGSize(width: 200, height: 500), isPad: false)
    XCTAssertEqual(frame, CGRect(x: 0, y: 100, width: 200, height: 200))
  }

  func testNoGamePictureFrameWithoutAScreenOrALayout() throws {
    XCTAssertNil(SkinMount.gamePictureFrame(for: try skin("bare"), canvas: CGSize(width: 200, height: 400), isPad: false))
    XCTAssertNil(SkinMount.gamePictureFrame(for: try skin("pocket"), canvas: CGSize(width: 400, height: 200), isPad: false),
                 "the portrait-only skin has no landscape layout")
  }

  func testAspectFitCentresInsideTheRect() {
    let rect = CGRect(x: 10, y: 20, width: 200, height: 100)
    XCTAssertEqual(SkinMount.aspectFit(aspect: 1, in: rect), CGRect(x: 60, y: 20, width: 100, height: 100), "pillarboxed")
    XCTAssertEqual(SkinMount.aspectFit(aspect: 4, in: rect), CGRect(x: 10, y: 45, width: 200, height: 50), "letterboxed")
    XCTAssertEqual(SkinMount.aspectFit(aspect: 2, in: rect), rect)
  }

  func testAspectFitWithoutAUsableAspectFillsTheRect() {
    let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
    XCTAssertEqual(SkinMount.aspectFit(aspect: 0, in: rect), rect)
  }

  // MARK: Selection scan

  func testHasSelectionIsPerOrientation() throws {
    XCTAssertFalse(library.hasSelection(orientation: .portrait))
    XCTAssertFalse(library.hasSelection(orientation: .landscape))
    library.select(try skin("pocket"), for: .gameCube, orientation: .portrait)
    XCTAssertTrue(library.hasSelection(orientation: .portrait))
    XCTAssertFalse(library.hasSelection(orientation: .landscape))
    library.select(nil, for: .gameCube, orientation: .portrait)
    XCTAssertFalse(library.hasSelection(orientation: .portrait))
  }

  // MARK: Caches

  private func reimport(_ skin: InstalledSkin, update: (URL) throws -> Void = { _ in }) throws {
    let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: staged) }
    try FileManager.default.copyItem(at: skin.directory, to: staged)
    try update(staged)
    try library.importUnpackedSkin(from: staged)
  }

  func testLibraryChangeDropsTheParsedInfoOfAReimportedSkin() throws {
    let pocket = try skin("pocket")
    let canvas = CGSize(width: 200, height: 400)
    // Re-imported with a different layout but the very same modification time (a deterministic zip).
    let infoURL = pocket.directory.appendingPathComponent(Self.infoFileName)
    let modified = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: infoURL.path)
    SkinMount.clearInfoCache()
    XCTAssertNotNil(SkinMount.gamePictureFrame(for: pocket, canvas: canvas, isPad: false))
    library.select(try skin("bare"), for: .gameCube, orientation: .landscape)
    try reimport(pocket) { staged in
      let replacement = staged.appendingPathComponent(Self.infoFileName)
      try Self.screenlessInfo.replacingOccurrences(of: "bare", with: "pocket").write(to: replacement, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: replacement.path)
    }
    XCTAssertNil(SkinMount.gamePictureFrame(for: pocket, canvas: canvas, isPad: false))
  }

  func testLibraryChangeDropsDecodedAssetImages() throws {
    let pocket = try skin("pocket")
    let png = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }.pngData()!
    try png.write(to: pocket.directory.appendingPathComponent("art.png"))
    let size = CGSize(width: 4, height: 4)
    let first = try XCTUnwrap(SkinAssetRenderer.image(named: "art.png", in: pocket.directory, size: size, scale: 1))
    XCTAssertTrue(first === SkinAssetRenderer.image(named: "art.png", in: pocket.directory, size: size, scale: 1))

    library.select(try skin("bare"), for: .gameCube, orientation: .landscape)
    XCTAssertTrue(first === SkinAssetRenderer.image(named: "art.png", in: pocket.directory, size: size, scale: 1))
    try reimport(pocket)
    XCTAssertFalse(first === SkinAssetRenderer.image(named: "art.png", in: pocket.directory, size: size, scale: 1))
  }

  func testStickKnobArtResolvesAgainForANewLibraryGeneration() throws {
    let pocket = try skin("pocket")
    let png = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }.pngData()!
    try png.write(to: pocket.directory.appendingPathComponent("knob.png"))
    let size = CGSize(width: 4, height: 4)
    let art = SkinKnobArt()
    let first = try XCTUnwrap(art.image(named: "knob.png", in: pocket.directory, size: size, scale: 1, generation: 0))
    XCTAssertTrue(first === art.image(named: "knob.png", in: pocket.directory, size: size, scale: 1, generation: 0))

    // A library change (e.g. the skin re-imported) drops the renderer's cache and bumps the
    // generation, so the knob reads its art again instead of keeping the old image.
    try reimport(pocket)
    XCTAssertFalse(first === art.image(named: "knob.png", in: pocket.directory, size: size, scale: 1, generation: 1))
  }
}
#endif
