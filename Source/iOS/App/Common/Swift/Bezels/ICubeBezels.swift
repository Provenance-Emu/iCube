// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation
import PVSystems
import SkinKitBezels

/// iCube's side of the shared TV bezels (SkinKit `docs/bezels.md`): a TV drawn around the game picture in
/// landscape, and the pause menu's strip that previews TVs over the paused game.
///
/// SkinKit owns the rules, the bundled TVs, the player's own bezels and the views. What is here is what only
/// iCube knows: where things are stored, which system is running, and how the emulation screen's state maps
/// onto the package's placement rule.
enum ICubeBezels {
  /// `SystemIdentifier` raw values (PVSystems): the bundled TVs and The Bezel Project's table are keyed by them.
  static let gameCubeSystemID = SystemIdentifier.GameCube.rawValue
  static let wiiSystemID = SystemIdentifier.Wii.rawValue

  /// Before every stored choice's key, in the app's `snake_case` defaults style (`bezel_chosenBezel`, ...).
  static let settingsKeyPrefix = "bezel_"
  /// Sent with The Bezel Project's list requests: the app's name, nothing about the player.
  static let userAgent = "iCube"
  /// The `PauseArbiter` reason that keeps the game paused under the switcher strip.
  static let pauseReason = "bezel-switcher"
  /// The picture's shape until the core reports one.
  static let fallbackPictureAspect: CGFloat = 4.0 / 3.0
  /// Where the stored seat lives. iCube's own key; the package stores nothing under this name.
  static let seatKey = settingsKeyPrefix + "seat"

  static let screenEffectKey = settingsKeyPrefix + "screen_effect"

  /// Keep the choice compatible with SkinKit's screen-effect API while iCube pins SkinKit 0.12/0.13.
  enum ScreenEffect: String, CaseIterable, Sendable {
    case automatic
    case none
    case builtin
    case passthrough

    var title: String {
      switch self {
      case .automatic: L("Automatic")
      case .none: L("None")
      case .builtin: L("Built-In Shader")
      case .passthrough: L("Host Shader")
      }
    }

    var usesFlatGlass: Bool? {
      switch self {
      case .automatic: nil
      case .none, .passthrough: true
      case .builtin: false
      }
    }

    var usesStandaloneArtworkFallback: Bool { self == .none || self == .passthrough }

    func pictureShader(for bezel: TVBezel, findPreset: (String) -> URL? = { GameplayBezelRenderer.presetURL($0) }) -> PictureShader {
      switch self {
      case .automatic, .passthrough: return .host
      case .none: return .off
      case .builtin:
        guard let look = bezel.look, let url = findPreset(look.shader) else { return .off }
        return .builtIn(url, look.values)
      }
    }
  }

  enum PictureShader: Equatable, Sendable {
    case host
    case off
    case builtIn(URL, [String: Float])
  }

  /// SkinKit's checked standalone presets share the bezel-only compositor's BORDER and LAYER2 textures.
  /// Keep the per-preset frame values from SkinKit #203 until its successor release provides this fallback.
  static let standaloneArtworkValues: [String: [String: Float]] = [
    "uborder-bezel-reflections": ["bz_shine": 0.1, "bz_shine_size": 0.9],
    "uborder-koko-ambi": ["bz_shine": 0.1, "bz_shine_size": 0.9],
    "base_presets/uborder-bezel-reflections/crt/crt-geom": [:],
    "base_presets/uborder-bezel-reflections/crt/phosphor-persistence": [:],
    "base_presets/uborder-bezel-reflections/vector/uborder-bezel-reflections-vector": ["bz_shine_enable": 0, "bz_ambient_enable": 0],
    "base_presets/uborder-koko-ambi/crt/crt-geom": [:],
  ].reduce(into: [:]) { values, item in
    values[TVBezelShader.presetID(libraryPath: "bezel/uborder/" + item.key)] = item.value
  }

  /// Plain artwork can skip the two live Metal stages when it supplies the whole cabinet and glass.
  /// A missing parameter keeps the uBorder default, which may still draw that effect.
  static func usesLiveScene(bezel: TVBezel, lightsRoom: Bool, flatGlass: Bool, effect: ScreenEffect) -> Bool {
    if let presetID = bezel.presetID {
      return !effect.usesStandaloneArtworkFallback || standaloneArtworkValues[presetID] != nil
    }
    guard bezel.image == nil else { return false }
    let frame = bezel.frame
    guard !lightsRoom, flatGlass || frame[TVBezelShader.glassCurvatureName] == 0 else { return true }
    return ["bz_ref_str", "bz_shine", "bz_ambient", "bz_inner_bezel_x", "bz_inner_bezel_y",
            "bz_middle_bezel_x", "bz_middle_bezel_y", "bz_outer_bezel_x", "bz_outer_bezel_y"]
      .contains { frame[$0] != 0 }
  }

  /// Viewport-sized Metal passes scale quadratically with display scale.
  static func renderScale(displayScale: CGFloat, builtInPad: Bool, scene: Bool, filterPath: String?) -> CGFloat {
    guard builtInPad, displayScale > 1 else { return displayScale }
    if scene { return 1 }
    guard let filterPath, ShaderLook.looks(path: filterPath, category: "").contains(.bezel) else { return displayScale }
    return 1
  }

  /// Where the player sits in front of a built-in TV: how much of the room is drawn. Back until the player picks
  /// another seat, and for a stored value this build does not know.
  static func seat(in defaults: UserDefaults = .standard) -> TVBezelSeat {
    defaults.string(forKey: seatKey).flatMap(TVBezelSeat.init(rawValue:)) ?? .back
  }

  static func setSeat(_ seat: TVBezelSeat, in defaults: UserDefaults = .standard) {
    defaults.set(seat.rawValue, forKey: seatKey)
  }

  /// `bezel` laid out as a plain image over `container`. A built-in TV's room is drawn for the container's shape
  /// from `seat`, so it covers the screen on a phone and a tablet alike; draw its artwork on `TVBezelLayout.canvas`.
  /// `safeAreaTop` is the screen's top inset: in portrait the TV hangs from the top and is placed below a notch
  /// or Dynamic Island. `bottomObscured` is how much of the screen under `container` a clamshell controller
  /// covers (`ControllerClearance.coveredHeight`): the TV's room is then drawn for the whole screen and runs on
  /// under the window.
  static func layout(bezel: TVBezel, container: CGSize, pictureAspect: CGSize,
                     seat: TVBezelSeat = ICubeBezels.seat(), safeAreaTop: CGFloat = 0,
                     bottomObscured: CGFloat = 0) -> TVBezelLayout? {
    TVBezelLayout(bezel: bezel, container: container, pictureAspect: pictureAspect, seat: seat, safeAreaTop: safeAreaTop,
                  bottomObscured: bottomObscured)
  }

  private static let log = ICubeLog.logger("Bezels")
  private static let lock = NSLock()
  private static var isConfigured = false

  /// Sets the package's environment. Idempotent; call it at launch, before anything else of the package is used.
  static func configure() {
    lock.lock()
    defer { lock.unlock() }
    guard !isConfigured else { return }
    isConfigured = true

    #if os(tvOS)
    let libraryRoot = URL.cachesDirectory.appendingPathComponent("Bezels", isDirectory: true)
    #else
    let libraryRoot = BezelEnvironment.defaultLibraryRootURL
    #endif
    BezelEnvironment.current = BezelEnvironment(
      libraryRootURL: libraryRoot,
      userAgent: userAgent,
      settings: UserDefaultsBezelSettings(prefix: settingsKeyPrefix),
      systems: {
        [BezelEnvironment.System(id: gameCubeSystemID, name: "GameCube"),
         BezelEnvironment.System(id: wiiSystemID, name: "Wii")]
      },
      hasShaderPreset: { GameplayBezelRenderer.presetURL($0) != nil })
    BezelLog.handler = { level, message in
      switch level {
      case .info: log.info("\(message)")
      case .warning: log.warning("\(message)")
      case .error: log.error("\(message)")
      }
    }
  }

  static func systemID(isWii: Bool) -> String { isWii ? wiiSystemID : gameCubeSystemID }

  /// The key a game's own TV is stored under: the running core's game ID, or the library's while the core is
  /// still booting. `nil` (no "this game only") when neither is known.
  static func gameKey(running: String, library: String) -> String? {
    if !running.isEmpty { return running }
    return library.isEmpty ? nil : library
  }

  // MARK: - Whether a TV may show

  /// What the emulation screen knows that decides whether a TV may be drawn around the picture.
  struct ScreenState: Equatable {
    /// The whole screen the game is laid out on, safe areas included.
    var isAppleTV = false
    var canvas: CGSize = .zero
    /// The on-screen controls are showing.
    var touchControlsShown = false
    /// What shows is a Delta or Manic skin, which frames the picture itself.
    var skinShown = false
    /// A hardware controller is connected.
    var controllerConnected = false
    /// The picture is on an external display, not on this screen.
    var onExternalDisplay = false
    /// The layout editor is open over the game.
    var editingLayout = false
  }

  static func controls(_ state: ScreenState) -> GameplayBezelPlacement.Controls {
    if state.touchControlsShown { return state.skinShown ? .skin : .generated }
    return state.controllerConnected ? .hiddenByController : .bare
  }

  /// The package's placement inputs for the screen as it is now.
  /// - Parameter choiceIsAutomatic: `Resolution.isAutomatic` of the TV that would show.
  static func placementInputs(_ state: ScreenState, choiceIsAutomatic: Bool) -> GameplayBezelPlacement.Inputs {
    GameplayBezelPlacement.Inputs(
      isAppleTV: state.isAppleTV,
      isLandscape: state.canvas.width > state.canvas.height,
      controls: controls(state),
      layoutSupportsTV: !state.onExternalDisplay,
      choiceIsAutomatic: choiceIsAutomatic,
      editingLayout: state.editingLayout,
      // The TV is a plain image laid out over the whole screen (`layout`), which draws a portrait room.
      supportsPortrait: true)
  }

  static func showsTV(_ state: ScreenState, choiceIsAutomatic: Bool) -> Bool {
    GameplayBezelPlacement.showsTV(placementInputs(state, choiceIsAutomatic: choiceIsAutomatic))
  }

  /// Whether the pause menu offers the Bezels item: a TV the player chose could show right now.
  static func offersSwitcher(_ state: ScreenState) -> Bool {
    GameplayBezelPlacement.offersSwitcher(placementInputs(state, choiceIsAutomatic: false))
  }

  // MARK: - The picture's shape

  /// The draw aspects (width / height) the core may report that are a picture's shape. Outside it the core has
  /// no surface yet, or a degenerate one.
  static let pictureAspectRange: ClosedRange<CGFloat> = 0.4 ... 3.5

  /// The aspect to lay the picture out with once the core reports `reported`, or `nil` to keep `current`.
  ///
  /// A game can change its picture's shape long after it starts: a Wii game turns widescreen once it has read
  /// the console's setting, the widescreen heuristic makes up its mind, the player changes Aspect Ratio in the
  /// pause menu. A TV is drawn with a tube for the picture's shape (`TVBezelPictureShape`), so a stale aspect
  /// leaves a 16:9 picture letterboxed in a 4:3 tube, with black bars where the glass should reflect it.
  /// Differences within `aspectTolerance` are the same shape: they are the surface's own rounding.
  static func pictureAspect(current: CGFloat?, reported: CGFloat) -> CGFloat? {
    guard reported.isFinite, pictureAspectRange.contains(reported) else { return nil }
    guard let current, current > 0 else { return reported }
    return abs(reported - current) > aspectTolerance * current ? reported : nil
  }

  /// Whether the picture is stretched over the whole tube, whatever its shape: Aspect Ratio is "Stretch to
  /// Window", and behind the glass of a TV the tube is the window.
  /// - Parameter aspectMode: `DOLConfigBridge.gfxAspectRatio()`.
  static func stretchesPicture(aspectMode: Int) -> Bool { aspectMode == AspectRatio.stretch.aspectRaw }

  /// Where the game goes in a tube of `tube` pixels: fitted to its own shape, or over all of it when stretched.
  static func gameRect(gameSize: CGSize, tube: CGSize, stretches: Bool) -> CGRect {
    let bounds = CGRect(origin: .zero, size: tube)
    guard !stretches, gameSize.width > 0, gameSize.height > 0 else { return bounds }
    return aspectFit(aspect: gameSize.width / gameSize.height, in: bounds).integral.intersection(bounds)
  }

  // MARK: - Where the game surface goes

  /// The largest rect of `aspect` (width / height) that fits `rect`, centred in it.
  static func aspectFit(aspect: CGFloat, in rect: CGRect) -> CGRect {
    guard aspect > 0, aspect.isFinite, rect.width > 0, rect.height > 0 else { return rect }
    let size = rect.width / rect.height > aspect
      ? CGSize(width: rect.height * aspect, height: rect.height)
      : CGSize(width: rect.width, height: rect.width / aspect)
    return CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
  }

  /// How far two aspect ratios may differ and still be the same shape.
  static let aspectTolerance: CGFloat = 0.01

  /// The frame to give the game surface so that the picture lands on `picture`, while the surface still shows
  /// a frame drawn when it had the shape `drawnAspect`.
  ///
  /// The core draws the picture aspect-fitted inside its surface and does not draw again while paused, so
  /// Core Animation stretches the last frame over whatever frame the surface is given. Previewing a TV over a
  /// paused game moves the surface: keeping the shape it was drawn at keeps the picture undistorted, and the
  /// caller clips the surface to `picture` to hide the bars that came with the old shape. With no `drawnAspect`,
  /// or one that is the picture's own shape, the surface is the picture.
  static func surfaceFrame(showing picture: CGRect, drawnAspect: CGFloat?) -> CGRect {
    guard let drawnAspect, drawnAspect > 0, drawnAspect.isFinite, picture.width > 0, picture.height > 0 else { return picture }
    let pictureAspect = picture.width / picture.height
    guard abs(drawnAspect - pictureAspect) > aspectTolerance * pictureAspect else { return picture }
    let size = drawnAspect > pictureAspect
      ? CGSize(width: picture.height * drawnAspect, height: picture.height)
      : CGSize(width: picture.width, height: picture.width / drawnAspect)
    return CGRect(x: picture.midX - size.width / 2, y: picture.midY - size.height / 2, width: size.width, height: size.height)
  }
}
