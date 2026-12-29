// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Metal
import PVSlangRuntime
import SkinKitBezelsUI
import XCTest

@testable import iCube

/// iCube's glue for the shared TV bezels: how the emulation screen's state maps onto SkinKit's placement rule,
/// where the game surface goes while a TV is previewed over a paused game, and the strip's controller input.
/// The rules themselves are tested in SkinKit.
final class GameplayBezelTests: XCTestCase {
  private static let landscape = CGSize(width: 852, height: 393)
  private static let portrait = CGSize(width: 393, height: 852)

  private func state(canvas: CGSize = GameplayBezelTests.landscape, touch: Bool = false, skin: Bool = false,
                     controller: Bool = false, external: Bool = false, editing: Bool = false) -> ICubeBezels.ScreenState {
    ICubeBezels.ScreenState(canvas: canvas, touchControlsShown: touch, skinShown: skin, controllerConnected: controller,
                            onExternalDisplay: external, editingLayout: editing)
  }

  func testOnlyLiveBezelsOnTheBuiltInPadDisplayUseOnePixelPerPoint() {
    let preset = "compiled_shaders/bezel/uborder/base_presets/koko-ambi/koko-ambi-crt-lottes.oecompiledshader"
    XCTAssertEqual(ICubeBezels.renderScale(displayScale: 2, builtInPad: true, scene: true, filterPath: nil), 1)
    XCTAssertEqual(ICubeBezels.renderScale(displayScale: 2, builtInPad: true, scene: false, filterPath: preset), 1)
    XCTAssertEqual(ICubeBezels.renderScale(displayScale: 2, builtInPad: true, scene: false, filterPath: "crt/lottes"), 2)
    XCTAssertEqual(ICubeBezels.renderScale(displayScale: 2, builtInPad: true, scene: false, filterPath: nil), 2)
    XCTAssertEqual(ICubeBezels.renderScale(displayScale: 2, builtInPad: false, scene: true, filterPath: preset), 2)
  }

  func testOnlyBezelPictureFiltersReduceTheBuiltInPadDisplayScale() {
    let url = URL(fileURLWithPath: "/compiled_shaders/bezel/uborder/bezel.oecompiledshader")
    let builtIn = ICubeBezels.PictureShader.builtIn(url, [:])
    let hostPath = url.path
    XCTAssertEqual(ICubeBezels.renderScale(displayScale: 2, builtInPad: true, scene: false,
                                           filterPath: builtIn.renderScalePath(hostPath: nil)), 1)
    XCTAssertEqual(ICubeBezels.PictureShader.host.renderScalePath(hostPath: hostPath), hostPath)
    XCTAssertNil(ICubeBezels.PictureShader.off.renderScalePath(hostPath: hostPath))
  }

  func testFailedSceneVariantDoesNotSuppressOtherCompositors() throws {
    let failed = try vgaMonitorRequest(lightsRoom: true, effect: .automatic)
    let failures: Set = [failed.variant]
    XCTAssertFalse(failures.contains(try vgaMonitorRequest(lightsRoom: true, effect: .none).variant))
    XCTAssertFalse(failures.contains(try vgaMonitorRequest(lightsRoom: false, effect: .automatic).variant))
  }

  func testStandaloneCRTUsesSharedCabinetCompositorInNoneAndHostModes() throws {
    let preset = TVBezel(presetID: TVBezelShader.ambientID, name: "uBorder Ambient")
    var request = GameplayBezelRenderer.Request(
      bezel: preset, canvas: TVBezelArtwork.canvas, viewport: CGRect(x: 0, y: 0, width: 1, height: 1),
      surfaceAspect: 16.0 / 9.0, pixelWidth: 640, shape: .standard, lightsRoom: false, flatGlass: true)
    let legacy = try XCTUnwrap(GameplayBezelRenderer.makeScene(request) { $0 == TVBezelShader.ambientID })
    for effect in [ICubeBezels.ScreenEffect.none, .passthrough] {
      request.screenEffect = effect
      XCTAssertTrue(ICubeBezels.usesLiveScene(bezel: preset, effect: effect))
      let fallback = try XCTUnwrap(GameplayBezelRenderer.makeScene(request) { $0 == TVBezelShader.bezelOnlyID })
      XCTAssertEqual(fallback.presetID, TVBezelShader.bezelOnlyID)
      XCTAssertEqual(fallback.tubeRect, legacy.tubeRect)
      XCTAssertEqual(fallback.values["bz_shine"], 0.1)
      XCTAssertEqual(fallback.values[TVBezelShader.glassCurvatureName], 0)
      XCTAssertNil(fallback.borderPNG, "Use the compositor's shared cabinet textures")
    }
    request.screenEffect = .builtin
    XCTAssertEqual(GameplayBezelRenderer.makeScene(request) { $0 == TVBezelShader.ambientID }?.presetID, TVBezelShader.ambientID)
    XCTAssertEqual(ICubeBezels.ScreenEffect.builtin.pictureShader(for: preset), .off)

    let unknown = TVBezel(presetID: TVBezelShader.presetID(libraryPath: "bezel/unknown"), name: "Unknown")
    XCTAssertFalse(ICubeBezels.usesLiveScene(bezel: unknown, effect: .none))
  }

  func testScreenEffectChoosesExactlyOnePictureSource() throws {
    let bezel = try makeBezel(frame: [:])
    let url = URL(fileURLWithPath: "/lcd-grid-v2.oecompiledshader")
    let findLCD: (String) -> URL? = { $0 == "slang:handheld/lcd-grid-v2" ? url : nil }
    XCTAssertEqual(ICubeBezels.ScreenEffect.automatic.pictureShader(for: bezel, findPreset: findLCD), .host)
    XCTAssertEqual(ICubeBezels.ScreenEffect.none.pictureShader(for: bezel, findPreset: findLCD), .off)
    XCTAssertEqual(ICubeBezels.ScreenEffect.builtin.pictureShader(for: bezel, findPreset: findLCD), .builtIn(url, ["GRID": 0.5]))
    XCTAssertEqual(ICubeBezels.ScreenEffect.builtin.pictureShader(for: bezel, findPreset: { _ in nil }), .off)
    XCTAssertEqual(ICubeBezels.ScreenEffect.passthrough.pictureShader(for: bezel, findPreset: findLCD), .host)
  }

  func testUnlitVGAMonitorUsesGuardedReflectionSamplingWithItsShippedFrame() throws {
    let request = try vgaMonitorRequest(lightsRoom: false, effect: .automatic)
    let scene = try XCTUnwrap(GameplayBezelRenderer.makeScene(request) { _ in true })
    XCTAssertEqual(request.bezel.name, "VGA Monitor")
    XCTAssertEqual(scene.presetID, TVBezelShader.bezelOnlyID)
    XCTAssertEqual(scene.values["bz_ref_str"], 0.22)
    XCTAssertNotNil(scene.borderPNG)
    XCTAssertTrue(ICubeBezels.usesLiveScene(bezel: request.bezel, effect: .automatic))

    let url = try XCTUnwrap(GameplayBezelRenderer.presetURL(scene.presetID))
    let container = try ZipCompiledShaderContainer.Decoder(url: url)
    defer { container.removeExtractedFiles() }
    let pass = try XCTUnwrap(container.shader.passes.first)
    XCTAssertEqual(container.shader.passes.count, 1)
    let guardExpression = try XCTUnwrap(pass.fragmentSource.range(of: "global.bz_ref_str != 0.0"))
    let reflection = try XCTUnwrap(pass.fragmentSource.range(of: "level(0.0)"))
    XCTAssertLessThan(guardExpression.upperBound, reflection.lowerBound)
    XCTAssertTrue(pass.fragmentSource[guardExpression.upperBound ..< reflection.lowerBound].contains("if ("))
    if MTLCreateSystemDefaultDevice() != nil {
      XCTAssertNotNil(GameplayBezelRenderer.load(request))
    }
  }

  func testExplicitVGAMonitorModesKeepRoomLightingWithNoCRTShader() throws {
    for effect in [ICubeBezels.ScreenEffect.none, .builtin, .passthrough] {
      let request = try vgaMonitorRequest(lightsRoom: true, effect: effect)
      let scene = try XCTUnwrap(GameplayBezelRenderer.makeScene(request) { _ in true })
      XCTAssertEqual(scene.presetID, GameplayBezelRenderer.plainRoomLightID)
      XCTAssertEqual(scene.values[TVBezelShader.glassCurvatureName], effect == .builtin ? 1 : 0)
      XCTAssertEqual(scene.values["bz_ref_str"], 0.22)
      let fallback = GameplayBezelRenderer.makeScene(request) { $0 == TVBezelShader.bezelOnlyID }
      XCTAssertEqual(fallback?.presetID, TVBezelShader.bezelOnlyID)
    }
    let url = try XCTUnwrap(GameplayBezelRenderer.presetURL(GameplayBezelRenderer.plainRoomLightID))
    let container = try ZipCompiledShaderContainer.Decoder(url: url)
    defer { container.removeExtractedFiles() }
    XCTAssertFalse(container.shader.parameters.contains { $0.name.hasPrefix("CN_") })
    XCTAssertTrue(container.shader.passes.last?.textures.contains { $0.name == "ambi_temporal_pass" } == true)
  }

  private func vgaMonitorRequest(lightsRoom: Bool, effect: ICubeBezels.ScreenEffect) throws -> GameplayBezelRenderer.Request {
    let bezel = try XCTUnwrap(TVBezelCatalog.bundled.first { $0.id == "vga-monitor" })
    return .init(bezel: bezel, canvas: TVBezelArtwork.canvas, viewport: CGRect(x: 0, y: 0, width: 1, height: 1),
                 surfaceAspect: 16.0 / 9.0, pixelWidth: 640, shape: .standard, lightsRoom: lightsRoom,
                 flatGlass: effect.usesFlatGlass ?? false, screenEffect: effect)
  }

  private func makeBezel(frame: [String: Float]) throws -> TVBezel {
    let data = try JSONSerialization.data(withJSONObject: [
      "id": "lcd-fixture", "name": "LCD Fixture", "artwork": "lcd.skin.json", "lightsRoom": false,
      "frame": frame, "look": ["shader": "slang:handheld/lcd-grid-v2", "values": ["GRID": 0.5]]
    ])
    return try JSONDecoder().decode(TVBezel.self, from: data)
  }

  private func sceneRequest(lightsRoom: Bool) throws -> GameplayBezelRenderer.Request {
    let bezel = try XCTUnwrap(TVBezelCatalog.bundled.first { $0.lightsRoom })
    return .init(bezel: bezel, canvas: TVBezelArtwork.canvas, viewport: CGRect(x: 0, y: 0, width: 1, height: 1),
                 surfaceAspect: 16.0 / 9.0, pixelWidth: 640, shape: .standard, lightsRoom: lightsRoom, flatGlass: true)
  }

  @MainActor
  func testCoolingRespectsTheCurrentRoomLightChoice() async throws {
    let center = NotificationCenter()
    var current: ProcessInfo.ThermalState = .critical
    let pressure = ThermalPressureMonitor(center: center, cooldown: .zero) { current }
    let session = GameplayBezelSession(pressure: pressure)
    session.screenState = state()
    let bezel = try XCTUnwrap(TVBezelCatalog.bundled.first { $0.lightsRoom })
    session.bezelPreview = BezelPreview(choice: bezel.id, lightsRoom: true)
    try XCTSkipUnless(session.supportsRoomLight, "Room lighting needs Metal and the ambient preset")
    XCTAssertTrue(session.wantsRoomLight)
    XCTAssertFalse(session.rendersRoomLight)

    session.bezelPreview = BezelPreview(choice: bezel.id, lightsRoom: false)
    let cooled = expectation(description: "Session can use the requested quality again")
    let observer = pressure.$reduceEffects.dropFirst().sink { if !$0 { cooled.fulfill() } }
    defer { observer.cancel() }
    current = .fair
    center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
    await fulfillment(of: [cooled], timeout: 2)
    XCTAssertFalse(session.rendersRoomLight)
    session.bezelPreview = BezelPreview(choice: bezel.id, lightsRoom: true)
    XCTAssertTrue(session.rendersRoomLight)
  }

  func testMissingBezelPresetLeavesNoScene() throws {
    let request = try sceneRequest(lightsRoom: true)
    XCTAssertNil(GameplayBezelRenderer.load(request, findPreset: { _ in nil }))
  }

  func testRoomLightFallsBackToPackagedReflectionsWhenAmbientIsMissing() throws {
    try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal is unavailable")
    let loaded = GameplayBezelRenderer.load(try sceneRequest(lightsRoom: true)) { id in
      id == TVBezelShader.ambientID ? nil : GameplayBezelRenderer.presetURL(id)
    }
    XCTAssertEqual(loaded?.scene.presetID, TVBezelShader.bezelOnlyID)
  }

  func testLightingPassesShrinkButRestoreTheOriginalPicture() throws {
    for request in try [sceneRequest(lightsRoom: true), vgaMonitorRequest(lightsRoom: true, effect: .none)] {
      let scene = try XCTUnwrap(GameplayBezelRenderer.makeScene(request) { _ in true })
      let url = try XCTUnwrap(GameplayBezelRenderer.presetURL(scene.presetID))
      let preset = try ZipCompiledShaderContainer.Decoder(url: url)
      defer { preset.removeExtractedFiles() }
      let lean = try XCTUnwrap(RoomLightPreset(base: preset, scene: scene))
      let ratio = try XCTUnwrap(TVBezelRoomLightPasses.tubeOverScene(scene))
      for pass in lean.shader.passes.prefix(3) {
        XCTAssertEqual(pass.scaleX, .source(scale: 0.5))
        XCTAssertEqual(pass.scaleY, .source(scale: 0.5))
      }
      XCTAssertEqual(lean.shader.passes[3].scaleX, .viewport(scale: ratio.width))
      XCTAssertEqual(lean.shader.passes[3].scaleY, .viewport(scale: ratio.height))
      XCTAssertEqual(lean.shader.passes[4].scaleX, preset.shader.passes[4].scaleX)
      XCTAssertNil(RoomLightPreset(base: lean, scene: scene))
      var stretched = request
      stretched.stretchesPicture.toggle()
      XCTAssertTrue(request.sharesResources(with: stretched))
      stretched.fullSizeLight = true
      XCTAssertFalse(request.sharesResources(with: stretched))
    }
  }

  func testPackagedRoomLightPresetLoadsWithSkinKitBorder() throws {
    try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal is unavailable")
    let loaded = GameplayBezelRenderer.load(try sceneRequest(lightsRoom: true))
    XCTAssertEqual(loaded?.scene.presetID, TVBezelShader.ambientID)
    XCTAssertNotNil(loaded?.scene.borderPNG)
  }

  /// A scene that cannot be loaded must not stay "requested": that kept the screen filter off and the TV's
  /// image away for as long as the same TV was chosen.
  @MainActor
  func testASceneThatFailsToLoadStopsBeingRequestedAndIsReported() throws {
    let request = try sceneRequest(lightsRoom: false)
    let renderer = GameplayBezelRenderer(loader: { _ in nil })
    let failed = expectation(description: "the session is told")
    var failedVariant: GameplayBezelRenderer.Request.Variant?
    renderer.didFail = { variant in
      failedVariant = variant
      failed.fulfill()
    }
    var didLoad = false
    XCTAssertTrue(renderer.update(request, didLoad: { didLoad = true }))
    XCTAssertTrue(renderer.isRequested)
    wait(for: [failed], timeout: 5)
    XCTAssertEqual(failedVariant, request.variant)
    XCTAssertFalse(didLoad)
    XCTAssertFalse(renderer.isRequested)
    XCTAssertFalse(renderer.isReady)
    // The same request again is not loaded again on every layout pass.
    XCTAssertFalse(renderer.update(request, didLoad: {}))
    XCTAssertFalse(renderer.isRequested)
    // Asking for nothing and then for the TV again is a new try. Its load fails too, possibly after this test
    // has returned: nobody is listening by then.
    renderer.didFail = nil
    XCTAssertTrue(renderer.update(nil, didLoad: {}))
    XCTAssertTrue(renderer.update(request, didLoad: {}))
    XCTAssertTrue(renderer.isRequested)
  }

  // MARK: - Placement

  func test_controls_followWhatIsOnScreen() {
    XCTAssertEqual(ICubeBezels.controls(state(touch: true)), .generated)
    XCTAssertEqual(ICubeBezels.controls(state(touch: true, skin: true)), .skin)
    XCTAssertEqual(ICubeBezels.controls(state(controller: true)), .hiddenByController)
    XCTAssertEqual(ICubeBezels.controls(state()), .bare)
    // The on-screen controls stay up beside a controller when the player assigned them a port.
    XCTAssertEqual(ICubeBezels.controls(state(touch: true, controller: true)), .generated)
    // A skin is picked but the on-screen controls are hidden: nothing frames the picture.
    XCTAssertEqual(ICubeBezels.controls(state(skin: true, controller: true)), .hiddenByController)
  }

  func test_placementInputs_readTheScreen() {
    let inputs = ICubeBezels.placementInputs(state(touch: true, editing: true), choiceIsAutomatic: true)
    XCTAssertEqual(inputs, GameplayBezelPlacement.Inputs(isAppleTV: false, isLandscape: true, controls: .generated,
                                                         layoutSupportsTV: true, choiceIsAutomatic: true, editingLayout: true,
                                                         supportsPortrait: true))
    XCTAssertFalse(ICubeBezels.placementInputs(state(canvas: GameplayBezelTests.portrait), choiceIsAutomatic: false).isLandscape)
    XCTAssertFalse(ICubeBezels.placementInputs(state(external: true), choiceIsAutomatic: false).layoutSupportsTV)
    // A square window is not landscape: the automatic TV needs room beside the picture.
    XCTAssertFalse(ICubeBezels.placementInputs(state(canvas: CGSize(width: 500, height: 500)), choiceIsAutomatic: true).isLandscape)
  }

  func test_automaticTV_showsInLandscapeWithAControllerOrGeneratedControls() {
    XCTAssertTrue(ICubeBezels.showsTV(state(controller: true), choiceIsAutomatic: true))
    XCTAssertTrue(ICubeBezels.showsTV(state(touch: true), choiceIsAutomatic: true))
  }

  func testAppleTVShowsAutomaticAndOffersSwitcherWithoutTouchControls() {
    var appleTV = ICubeBezels.ScreenState(isAppleTV: true)
    XCTAssertTrue(ICubeBezels.showsTV(appleTV, choiceIsAutomatic: true))
    XCTAssertTrue(ICubeBezels.offersSwitcher(appleTV))
    appleTV.onExternalDisplay = true
    XCTAssertFalse(ICubeBezels.offersSwitcher(appleTV))
  }

  func testLivePlacementUsesPortraitRoomAndFrontRim() throws {
    let tv = try XCTUnwrap(TVBezelCatalog.bezel(id: "studio-monitor"))
    let phone = CGSize(width: 402, height: 874)
    let portrait = try XCTUnwrap(ICubeBezels.livePlacement(bezel: tv, display: phone, seat: .front, shape: .standard,
                                                           safeTop: 62, covered: 0))
    XCTAssertGreaterThan(portrait.canvas.height, portrait.canvas.width)
    XCTAssertEqual(portrait.topInset * phone.width / portrait.canvas.width, 62, accuracy: 0.001)
    XCTAssertEqual(portrait.surface, CGRect(origin: .zero, size: phone))
    XCTAssertTrue(ICubeBezels.supportsLiveRoom(bezel: tv, display: phone, covered: 0))
    XCTAssertFalse(ICubeBezels.supportsLiveRoom(bezel: tv, display: phone, covered: 130))
    XCTAssertNil(ICubeBezels.livePlacement(bezel: tv, display: phone, seat: .front, shape: .standard, safeTop: 62, covered: 130))
    let wide = CGSize(width: phone.height, height: phone.width)
    let front = try XCTUnwrap(ICubeBezels.livePlacement(bezel: tv, display: wide, seat: .front, shape: .standard,
                                                        safeTop: 0, covered: 0))
    XCTAssertGreaterThan(front.surface.height, wide.height)
    XCTAssertEqual(front.viewport, CGRect(x: 0, y: 0, width: 1, height: 1))
    XCTAssertTrue(front.surface.contains(CGRect(origin: .zero, size: wide)))
  }

  func test_portrait_showsATV_asLandscapeDoes() {
    XCTAssertTrue(ICubeBezels.showsTV(state(canvas: GameplayBezelTests.portrait, controller: true), choiceIsAutomatic: true))
    XCTAssertTrue(ICubeBezels.showsTV(state(canvas: GameplayBezelTests.portrait, touch: true), choiceIsAutomatic: true))
    XCTAssertFalse(ICubeBezels.showsTV(state(canvas: GameplayBezelTests.portrait, touch: true, skin: true), choiceIsAutomatic: false))
  }

  func test_noTV_withASkin_onAnExternalDisplay_orWhileEditing() {
    XCTAssertFalse(ICubeBezels.showsTV(state(touch: true, skin: true), choiceIsAutomatic: true))
    XCTAssertFalse(ICubeBezels.showsTV(state(controller: true, external: true), choiceIsAutomatic: true))
    XCTAssertFalse(ICubeBezels.showsTV(state(touch: true, editing: true), choiceIsAutomatic: true))
  }

  func test_switcher_isOfferedWhereAChosenTVCouldShow() {
    XCTAssertTrue(ICubeBezels.offersSwitcher(state(touch: true)))
    XCTAssertTrue(ICubeBezels.offersSwitcher(state(controller: true)))
    XCTAssertTrue(ICubeBezels.offersSwitcher(state(canvas: GameplayBezelTests.portrait, controller: true)))
    XCTAssertTrue(ICubeBezels.offersSwitcher(state(canvas: GameplayBezelTests.portrait, touch: true)))
    XCTAssertTrue(ICubeBezels.offersSwitcher(state(touch: true, skin: true)))
    XCTAssertFalse(ICubeBezels.offersSwitcher(state(controller: true, external: true)))
  }

  // MARK: - The package inside the app

  /// The seat is a stored choice: Back until the player picks another, and Back again for a value this build
  /// does not know.
  func testTheSeatIsStoredAndFallsBackToTheBackSeat() throws {
    let suite = "GameplayBezelTests.seat.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    XCTAssertEqual(ICubeBezels.seat(in: defaults), .back)
    ICubeBezels.setSeat(.front, in: defaults)
    XCTAssertEqual(defaults.string(forKey: ICubeBezels.seatKey), "front")
    XCTAssertEqual(ICubeBezels.seat(in: defaults), .front)
    defaults.set("wholeRoom", forKey: ICubeBezels.seatKey)
    XCTAssertEqual(ICubeBezels.seat(in: defaults), .back)
  }

  /// A closer seat draws the tube larger on the same screen.
  @MainActor
  func testACloserSeatDrawsTheTubeLarger() throws {
    ICubeBezels.configure()
    let bezel = try XCTUnwrap(TVBezelCatalog.bezel(id: "living-room-tv"))
    let container = CGSize(width: 1194, height: 834)
    let aspect = CGSize(width: 4, height: 3)
    let back = try XCTUnwrap(ICubeBezels.layout(bezel: bezel, container: container, pictureAspect: aspect, seat: .back))
    let front = try XCTUnwrap(ICubeBezels.layout(bezel: bezel, container: container, pictureAspect: aspect, seat: .front))
    XCTAssertGreaterThan(front.screenFrame.width, back.screenFrame.width)
    let bounds = CGRect(origin: .zero, size: container)
    XCTAssertTrue(front.artworkFrame.contains(bounds))
    XCTAssertTrue(bounds.contains(front.screenFrame))
  }

  /// A built-in TV's room is drawn for the screen's shape, so it covers a phone and a tablet alike.
  @MainActor
  func testABuiltInTVCoversTheScreenOnPhoneAndTablet() throws {
    ICubeBezels.configure()
    let bezel = try XCTUnwrap(TVBezelCatalog.bezel(id: "living-room-tv"))
    for container in [CGSize(width: 844, height: 390), CGSize(width: 1194, height: 834), CGSize(width: 1920, height: 1080)] {
      let layout = try XCTUnwrap(ICubeBezels.layout(bezel: bezel, container: container, pictureAspect: CGSize(width: 4, height: 3)),
                                 "\(container)")
      let bounds = CGRect(origin: .zero, size: container)
      XCTAssertEqual(layout.artworkFrame, bounds, "\(container)")
      XCTAssertTrue(bounds.contains(layout.screenFrame), "\(container)")
      XCTAssertEqual(layout.screenFrame.midX, bounds.midX, accuracy: 0.5, "\(container)")
      XCTAssertNotNil(layout.canvas, "\(container)")
    }
  }

  /// With nothing chosen, a GameCube game gets a bundled TV, and that TV lays out on a phone in landscape with
  /// the picture inside the screen. Fails if the package's bundled TVs did not make it into the app.
  @MainActor
  func test_nothingChosen_resolvesToABundledTV_thatLaysOutInLandscape() throws {
    ICubeBezels.configure()
    let suite = "GameplayBezelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = UserDefaultsBezelSettings(defaults: defaults, prefix: ICubeBezels.settingsKeyPrefix)

    for isWii in [false, true] {
      let resolved = BezelChoice.resolve(gameID: nil, systemID: ICubeBezels.systemID(isWii: isWii), systemSuitsTV: true,
                                         preview: nil, settings: settings)
      XCTAssertTrue(resolved.resolution.isAutomatic)
      let bezel = try XCTUnwrap(resolved.bezel, "no TV for \(ICubeBezels.systemID(isWii: isWii))")
      let canvas = GameplayBezelTests.landscape
      let layout = try XCTUnwrap(TVBezelLayout(bezel: bezel, container: canvas, pictureAspect: CGSize(width: 4, height: 3)))
      XCTAssertEqual(layout.placement, .behindPicture, "a built-in TV's cabinet goes behind the picture")
      XCTAssertTrue(CGRect(origin: .zero, size: canvas).contains(layout.pictureFrame))
      XCTAssertTrue(layout.screenFrame.insetBy(dx: -0.5, dy: -0.5).contains(layout.pictureFrame))
      XCTAssertEqual(layout.pictureFrame.width / layout.pictureFrame.height, 4.0 / 3.0, accuracy: 0.01)
      XCTAssertNotNil(TVBezelPlainArtwork.image(for: bezel, maxPixel: canvas.width), "the TV's artwork could not be drawn")
    }
    // An explicit Off is no TV.
    settings.chosenBezel = ExternalDisplayBezelRules.noBezelID
    XCTAssertNil(BezelChoice.resolve(gameID: nil, systemID: ICubeBezels.gameCubeSystemID, systemSuitsTV: true,
                                     preview: nil, settings: settings).bezel)
    // The switcher's preview is read ahead of it.
    let preview = BezelPreview(choice: ExternalDisplayBezelRules.automaticBezelID, lightsRoom: false)
    XCTAssertNotNil(BezelChoice.resolve(gameID: nil, systemID: ICubeBezels.gameCubeSystemID, systemSuitsTV: true,
                                        preview: preview, settings: settings).bezel)
  }

  @MainActor
  func testClearingPinRetriesAMissedGameArtworkMatch() async {
    ICubeBezels.configure()
    let settings = BezelEnvironment.current.settings
    let original = settings.showsGameArtwork
    let id = UUID().uuidString
    defer {
      settings.pinnedBezels[id] = nil
      settings.showsGameArtwork = original
    }
    settings.showsGameArtwork = true
    let first = expectation(description: "initial lookup")
    let retry = expectation(description: "matching resumed")
    var count = 0
    let session = GameplayBezelSession { context, _ in
      XCTAssertEqual(context.gameID, id)
      count += 1
      (count == 1 ? first : retry).fulfill()
      return nil
    }
    session.setGame(key: id, isWii: true, filePath: "/games/title.rvz", title: "Title")
    await fulfillment(of: [first], timeout: 2)
    settings.pinnedBezels[id] = ExternalDisplayBezelRules.noBezelID
    // Changing the preview synchronously resolves the current settings too.
    session.bezelPreview = BezelPreview(choice: ExternalDisplayBezelRules.noBezelID, lightsRoom: false)
    settings.pinnedBezels[id] = nil
    session.bezelPreview = nil
    await fulfillment(of: [retry], timeout: 2)
    XCTAssertEqual(count, 2)
  }

  // MARK: - Keys

  func test_systemIDs_areTheSharedIdentifiers() {
    XCTAssertEqual(ICubeBezels.systemID(isWii: false), "com.provenance.gamecube")
    XCTAssertEqual(ICubeBezels.systemID(isWii: true), "com.provenance.wii")
  }

  func test_gameKey_prefersTheRunningGame() {
    XCTAssertEqual(ICubeBezels.gameKey(running: "GALE01", library: "GALP01"), "GALE01")
    XCTAssertEqual(ICubeBezels.gameKey(running: "", library: "GALP01"), "GALP01")
    XCTAssertNil(ICubeBezels.gameKey(running: "", library: ""))
  }

  // MARK: - The picture's shape

  /// A Wii game turns widescreen after the screen first read its aspect: the TV must follow, or the 16:9 picture
  /// is letterboxed in a 4:3 tube.
  func test_pictureAspect_followsTheGameWhenItsShapeChanges() {
    XCTAssertEqual(ICubeBezels.pictureAspect(current: nil, reported: 4.0 / 3.0), 4.0 / 3.0)
    XCTAssertEqual(ICubeBezels.pictureAspect(current: 4.0 / 3.0, reported: 16.0 / 9.0), 16.0 / 9.0)
    XCTAssertEqual(ICubeBezels.pictureAspect(current: 16.0 / 9.0, reported: 4.0 / 3.0), 4.0 / 3.0)
  }

  func test_pictureAspect_keepsTheSameShape_andIgnoresWhatIsNotOne() {
    XCTAssertNil(ICubeBezels.pictureAspect(current: 4.0 / 3.0, reported: 4.0 / 3.0))
    // The surface's own rounding is not a new shape.
    XCTAssertNil(ICubeBezels.pictureAspect(current: 16.0 / 9.0, reported: 16.0 / 9.0 + 0.005))
    for bad in [CGFloat.nan, .infinity, 0, -1, 0.1, 9] {
      XCTAssertNil(ICubeBezels.pictureAspect(current: 4.0 / 3.0, reported: bad), "\(bad)")
      XCTAssertNil(ICubeBezels.pictureAspect(current: nil, reported: bad), "\(bad)")
    }
  }

  /// The shapes Dolphin reports for a widescreen Wii game and for a GameCube game, in the phone's landscape
  /// screen: the wide picture fills a wide tube edge to edge, and the 4:3 one keeps the TV's 4:3 tube.
  func test_aWidescreenPictureFillsTheTube_andA4to3PictureKeepsItsOwn() throws {
    let bezel = try XCTUnwrap(TVBezelCatalog.bundled.first { $0.image == nil && $0.presetID == nil })
    let wideAspect = CGSize(width: 16, height: 9)
    let wide = try XCTUnwrap(ICubeBezels.layout(bezel: bezel, container: Self.landscape, pictureAspect: wideAspect, seat: .back))
    XCTAssertEqual(wide.shape, .wide)
    assertRect(wide.pictureFrame, wide.screenFrame, accuracy: 1)

    let standardAspect = CGSize(width: 4, height: 3)
    let standard = try XCTUnwrap(ICubeBezels.layout(bezel: bezel, container: Self.landscape, pictureAspect: standardAspect, seat: .back))
    XCTAssertEqual(standard.shape, .standard)
    assertRect(standard.pictureFrame, standard.screenFrame, accuracy: 1)
    // The wide tube is the 4:3 one made wider, not a shorter one: the picture is larger, with less wall beside it.
    XCTAssertEqual(wide.screenFrame.height, standard.screenFrame.height, accuracy: 1)
    XCTAssertGreaterThan(wide.screenFrame.width, standard.screenFrame.width * 1.3)

    // What went wrong: the wide picture laid out with the stale 4:3 aspect has bars above and below it.
    let stale = ICubeBezels.gameRect(gameSize: CGSize(width: 1600, height: 900), tube: standard.screenFrame.size, stretches: false)
    XCTAssertLessThan(stale.height, standard.screenFrame.height * 0.8)
  }

  func test_gameRect_fitsThePicture_orCoversTheTubeWhenStretched() {
    let tube = CGSize(width: 1600, height: 900)
    XCTAssertEqual(ICubeBezels.gameRect(gameSize: CGSize(width: 1920, height: 1080), tube: tube, stretches: false),
                   CGRect(origin: .zero, size: tube))
    XCTAssertEqual(ICubeBezels.gameRect(gameSize: CGSize(width: 640, height: 480), tube: tube, stretches: false),
                   CGRect(x: 200, y: 0, width: 1200, height: 900))
    // "Stretch to Window": a phone's 19.5:9 frame covers the 16:9 tube with no bars.
    XCTAssertEqual(ICubeBezels.gameRect(gameSize: CGSize(width: 1950, height: 900), tube: tube, stretches: true),
                   CGRect(origin: .zero, size: tube))
    XCTAssertEqual(ICubeBezels.gameRect(gameSize: .zero, tube: tube, stretches: false), CGRect(origin: .zero, size: tube))
  }

  func testPictureProjectsFromTheTubeTextureIntoTheDrawableAperture() {
    let picture = GameplayBezelRenderer.projectPicture(
      CGRect(x: 10, y: 20, width: 80, height: 60), tubeSize: CGSize(width: 100, height: 100),
      aperture: CGRect(x: 100, y: 300, width: 400, height: 200), drawableSize: CGSize(width: 1000, height: 1000))
    XCTAssertEqual(picture.minX, 0.14, accuracy: 0.000001)
    XCTAssertEqual(picture.minY, 0.34, accuracy: 0.000001)
    XCTAssertEqual(picture.width, 0.32, accuracy: 0.000001)
    XCTAssertEqual(picture.height, 0.12, accuracy: 0.000001)
  }

  func test_stretchesPicture_onlyForStretchToWindow() {
    XCTAssertTrue(ICubeBezels.stretchesPicture(aspectMode: AspectRatio.stretch.aspectRaw))
    for mode in [AspectRatio.auto, ._4_3, ._16_9] {
      XCTAssertFalse(ICubeBezels.stretchesPicture(aspectMode: mode.aspectRaw))
    }
  }

  /// The picture changing shape keeps the TV on screen until the one with the other tube is ready; another TV,
  /// or the same one somewhere else, does not.
  func test_keepsScene_whileTheSameTVLoadsAnotherTube() throws {
    let standard = try sceneRequest(lightsRoom: false)
    func request(bezel: TVBezel? = nil, viewport: CGRect? = nil, shape: TVBezelPictureShape = .wide) -> GameplayBezelRenderer.Request {
      .init(bezel: bezel ?? standard.bezel, canvas: standard.canvas, viewport: viewport ?? standard.viewport,
            surfaceAspect: standard.surfaceAspect, pixelWidth: standard.pixelWidth, shape: shape, lightsRoom: false, flatGlass: true)
    }
    XCTAssertTrue(standard.keepsScene(until: request()))
    XCTAssertNotEqual(standard, request())
    let other = try XCTUnwrap(TVBezelCatalog.bundled.first { $0.id != standard.bezel.id })
    XCTAssertFalse(standard.keepsScene(until: request(bezel: other)))
    XCTAssertFalse(standard.keepsScene(until: request(viewport: CGRect(x: 0.1, y: 0, width: 0.8, height: 1))))
  }

  // MARK: - Surface frame

  func test_aspectFit_centresThePicture() {
    let wide = ICubeBezels.aspectFit(aspect: 4.0 / 3.0, in: CGRect(x: 0, y: 0, width: 800, height: 300))
    assertRect(wide, CGRect(x: 200, y: 0, width: 400, height: 300))
    let tall = ICubeBezels.aspectFit(aspect: 2, in: CGRect(x: 10, y: 20, width: 300, height: 600))
    XCTAssertEqual(tall, CGRect(x: 10, y: 245, width: 300, height: 150))
    let bounds = CGRect(x: 0, y: 0, width: 300, height: 200)
    XCTAssertEqual(ICubeBezels.aspectFit(aspect: 0, in: bounds), bounds)
  }

  func test_surfaceFrame_isThePicture_whenNothingOlderIsOnIt() {
    let picture = CGRect(x: 100, y: 50, width: 400, height: 300)
    XCTAssertEqual(ICubeBezels.surfaceFrame(showing: picture, drawnAspect: nil), picture)
    XCTAssertEqual(ICubeBezels.surfaceFrame(showing: picture, drawnAspect: 4.0 / 3.0), picture)
    // Within the tolerance a rounding difference is the same shape.
    XCTAssertEqual(ICubeBezels.surfaceFrame(showing: picture, drawnAspect: 4.0 / 3.0 + 0.005), picture)
    XCTAssertEqual(ICubeBezels.surfaceFrame(showing: picture, drawnAspect: .nan), picture)
  }

  /// A paused frame drawn on a wide surface has bars beside the picture. The surface keeps that shape, sized so
  /// the picture inside it lands on the TV's screen.
  func test_surfaceFrame_keepsAWiderDrawnShape_aroundThePicture() {
    let picture = CGRect(x: 100, y: 50, width: 400, height: 300)
    let surface = ICubeBezels.surfaceFrame(showing: picture, drawnAspect: 2)
    XCTAssertEqual(surface, CGRect(x: 0, y: 50, width: 600, height: 300))
    // The core's aspect-fit of the picture inside that surface is the picture's frame.
    assertRect(ICubeBezels.aspectFit(aspect: 4.0 / 3.0, in: surface), picture)
  }

  func test_surfaceFrame_keepsATallerDrawnShape_aroundThePicture() {
    let picture = CGRect(x: 100, y: 50, width: 400, height: 300)
    let surface = ICubeBezels.surfaceFrame(showing: picture, drawnAspect: 1)
    XCTAssertEqual(surface, CGRect(x: 100, y: 0, width: 400, height: 400))
    assertRect(ICubeBezels.aspectFit(aspect: 4.0 / 3.0, in: surface), picture)
  }

  private func assertRect(_ rect: CGRect, _ expected: CGRect, accuracy: CGFloat = 0.001,
                          file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(rect.minX, expected.minX, accuracy: accuracy, file: file, line: line)
    XCTAssertEqual(rect.minY, expected.minY, accuracy: accuracy, file: file, line: line)
    XCTAssertEqual(rect.width, expected.width, accuracy: accuracy, file: file, line: line)
    XCTAssertEqual(rect.height, expected.height, accuracy: accuracy, file: file, line: line)
  }

  // MARK: - The strip's controller input

  func test_pad_firstPressesAreEdges() {
    var nav = BezelStripPadNav()
    XCTAssertEqual(nav.update(.init(right: true), at: 0), [.right])
    XCTAssertEqual(nav.update(.init(right: true), at: 0.1), [], "a hold repeats only after the delay")
    XCTAssertEqual(nav.update(.init(), at: 0.2), [])
    XCTAssertEqual(nav.update(.init(left: true), at: 0.3), [.left])
  }

  func test_pad_holdRepeatsAfterTheDelay() {
    var nav = BezelStripPadNav()
    _ = nav.update(.init(right: true), at: 0)
    XCTAssertEqual(nav.update(.init(right: true), at: 0.45), [.right])
    XCTAssertEqual(nav.update(.init(right: true), at: 0.46), [])
    XCTAssertEqual(nav.update(.init(right: true), at: 0.55), [.right])
  }

  func test_pad_buttonsMapToTheStripsActions() {
    var nav = BezelStripPadNav()
    XCTAssertEqual(nav.update(.init(a: true), at: 0), [.activate])
    XCTAssertEqual(nav.update(.init(b: true), at: 0.1), [.back])
    XCTAssertEqual(nav.update(.init(x: true), at: 0.2), [.toggleRoomLight])
    XCTAssertEqual(nav.update(.init(x: true), at: 0.3), [], "one toggle per press")
    XCTAssertEqual(nav.update(.init(y: true), at: 0.4), [.toggleThisGameOnly])
    XCTAssertEqual(nav.update(.init(leftShoulder: true), at: 0.5), [.previousGroup])
    XCTAssertEqual(nav.update(.init(rightShoulder: true), at: 0.6), [.nextGroup])
  }

  func test_pad_stickStepsOncePerPush() {
    var nav = BezelStripPadNav()
    XCTAssertEqual(nav.update(.init(stickX: 0.9), at: 0), [.right])
    XCTAssertEqual(nav.update(.init(stickX: 0.5), at: 0.05), [], "still engaged above the release threshold")
    XCTAssertEqual(nav.update(.init(stickX: 0.1), at: 0.1), [])
    XCTAssertEqual(nav.update(.init(stickX: -0.9), at: 0.15), [.left])
  }

  /// The A that chose "Bezels" in the pause menu is still down when the strip appears.
  func test_pad_resyncSwallowsWhatIsAlreadyHeld() {
    var nav = BezelStripPadNav()
    nav.resync(.init(right: true, a: true, x: true), at: 0)
    XCTAssertEqual(nav.update(.init(right: true, a: true, x: true), at: 1), [])
    XCTAssertEqual(nav.update(.init(), at: 1.1), [])
    XCTAssertEqual(nav.update(.init(a: true), at: 1.2), [.activate])
  }

  func test_pad_mergedInput_isAnyPad() {
    let merged = BezelStripPadNav.Input.merged([.init(left: true, stickX: 0.2), .init(stickX: -0.8, y: true)])
    XCTAssertEqual(merged, .init(left: true, stickX: -0.8, y: true))
    XCTAssertEqual(BezelStripPadNav.Input.merged([]), .init())
  }
}
