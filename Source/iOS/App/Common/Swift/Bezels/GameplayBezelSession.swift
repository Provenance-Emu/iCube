// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import SkinKitBezelsUI

/// The TV in effect for the game on screen, and what the pause menu's switcher needs from it.
///
/// `EmulationScreen` owns one. It keeps the resolved TV (the switcher's preview first, then the game's own TV,
/// then the saved choice) so the screen's body reads a stored value instead of running the rules on every pass,
/// and resolves again when the game, the preview or a stored choice changes.
@MainActor
final class GameplayBezelSession: ObservableObject, BezelSwitcherSession, BezelProcessingProvider {
  var disabledBezelEffects: Set<BezelEffect> {
    get { ICubeBezels.settings.disabledBezelEffects }
    set { ICubeBezels.settings.disabledBezelEffects = newValue }
  }

  var effectOverrides: Set<BezelEffect> { bezelPreview?.disabledEffects ?? disabledBezelEffects }

  var bezelProcessingStatus: BezelProcessingStatus {
    guard let bezel, !droppedForSession else { return .init(renderer: .none, supported: [], active: []) }
    var supported: Set<BezelEffect> = [.screenEffects]
    if renderer.isReady || (isBezelLoading && bezel.image == nil) { supported.insert(.reflections) }
    var active = renderer.activeEffects
    if DOLShaderPostProcessor.shared.hasPictureFilter(for: renderer) { active.insert(.screenEffects) }
    return .init(renderer: renderer.isReady || !active.isEmpty ? .metal : .none,
                 supported: supported, active: active, preset: bezel.name)
  }

  /// The TV to draw, when the screen's state also allows one (`ICubeBezels.showsTV`). `nil` is the picture alone.
  @Published private(set) var bezel: TVBezel?
  /// `Resolution.isAutomatic` of `bezel`: nobody chose this TV.
  @Published private(set) var choiceIsAutomatic = true
  /// The TV on screen has not drawn its artwork yet.
  @Published private(set) var isBezelLoading = false
  /// The choice the switcher is trying. Read ahead of the stored choices and stored nowhere.
  @Published var bezelPreview: BezelPreview? {
    didSet { if bezelPreview != oldValue { resolve() } }
  }

  let renderer = GameplayBezelRenderer()
  @Published private(set) var droppedForSession = false
  /// Scene variants that failed. Choosing another screen effect or light state can load a different compositor.
  @Published private(set) var sceneUnavailable: Set<GameplayBezelRenderer.Request.Variant> = []

  /// How much of the screen under the window a clamshell controller covers. The window is shortened when it
  /// changes, so the layout that reads this is made again.
  var bottomObscured: CGFloat {
    #if os(iOS) && !targetEnvironment(macCatalyst)
    ControllerClearance.shared.coveredHeight
    #else
    0
    #endif
  }

  var supportsRoomLight: Bool { supportsRoomLight(for: .automatic) }

  func supportsRoomLight(for effect: ICubeBezels.ScreenEffect) -> Bool {
    let hasPreset = effect == .automatic ? GameplayBezelRenderer.supportsRoomLight : GameplayBezelRenderer.supportsPlainRoomLight
    guard hasPreset, !droppedForSession, let bezel, bezel.image == nil, bezel.lightsRoom else { return false }
    return ICubeBezels.supportsLiveRoom(bezel: bezel, display: screenState.canvas, covered: bottomObscured)
  }

  @Published private(set) var wantsRoomLight = false

  var lightsRoom: Bool { supportsRoomLight && wantsRoomLight }

  @Published private var reduceEffects = false
  var rendersRoomLight: Bool { rendersRoomLight(for: .automatic) }

  func rendersRoomLight(for effect: ICubeBezels.ScreenEffect) -> Bool {
    supportsRoomLight(for: effect) && wantsRoomLight && !reduceEffects
  }

  struct RenderRequest: Equatable {
    var scene: GameplayBezelRenderer.Request?
    var pictureShader: ICubeBezels.PictureShader = .host
  }

  func show(_ request: RenderRequest) {
    renderer.didDrop = { [weak self] in
      self?.droppedForSession = true
      self?.isBezelLoading = false
    }
    renderer.didFail = { [weak self] variant in
      self?.sceneUnavailable.insert(variant)
      self?.isBezelLoading = false
    }
    let sceneChanged = renderer.update(request.scene, redrawImmediately: false,
                                       didLoad: { [weak self] in self?.isBezelLoading = false })
    if sceneChanged { isBezelLoading = request.scene != nil }
    let filterChanged = DOLShaderPostProcessor.shared.useBezelRenderer(renderer, pictureShader: request.pictureShader)
    // A new chain redraws when it finishes loading. Drawing an empty chain first
    // flashes the unframed picture and can leave a paused surface on that frame.
    if sceneChanged || filterChanged, request.scene == nil || renderer.isReady {
      TVEmulationBridge.redrawPausedFrame()
    }
  }

  func clearPresentation() {
    _ = renderer.update(nil, redrawImmediately: false, didLoad: {})
    DOLShaderPostProcessor.shared.removeBezelRenderer(renderer)
  }

  /// What the screen last reported, for `canShowBezel`.
  @Published var screenState = ICubeBezels.ScreenState()

  private var lastLookup: (game: ExternalDisplayGameContext, style: BezelProjectStyle)?
  typealias ArtworkLookup = @MainActor (ExternalDisplayGameContext, BezelProjectStyle) async -> TVBezel?
  private let fetchArtwork: ArtworkLookup
  private var lookupTask: Task<Void, Never>?
  private var artworkContext: ExternalDisplayGameContext?
  private var gameKey: String?
  private var isWii = false
  /// TVs whose artwork could not be read this session; the picture is shown alone instead of in an empty frame.
  private var unreadable: Set<String> = []
  private var subscriptions: Set<AnyCancellable> = []

  init(pressure: ThermalPressureMonitor? = nil,
       fetchArtwork: ArtworkLookup? = nil) {
    self.fetchArtwork = fetchArtwork ?? { context, style in
      await BezelProjectService.shared.artwork(for: context, style: style)
    }
    (pressure ?? .shared).$reduceEffects.assign(to: &$reduceEffects)
    ICubeBezels.configure()
    NotificationCenter.default.publisher(for: .bezelSettingsDidChange)
      .merge(with: NotificationCenter.default.publisher(for: TVBezelLibrary.didChangeNotification))
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.resolve() }
      .store(in: &subscriptions)
    resolve()
  }

  /// The game on screen. Call it when the screen appears, when the core starts and when the system is re-inferred.
  func setGame(key: String?, isWii: Bool, filePath: String = "", title: String = "") {
    let context = key.flatMap { id in
      filePath.isEmpty ? nil : ExternalDisplayGameContext(gameID: id, systemID: ICubeBezels.systemID(isWii: isWii),
                                                          romName: URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent, title: title)
    }
    guard key != gameKey || isWii != self.isWii || context != artworkContext else { return }
    artworkContext = context
    gameKey = key
    self.isWii = isWii
    resolve()
  }

  /// `TVBezelArtworkView`'s report for the TV with `id`: on screen, or unreadable.
  func artworkLoaded(_ loaded: Bool, id: String) {
    guard id == bezel?.id else { return }
    isBezelLoading = false
    guard !loaded, unreadable.insert(id).inserted else { return }
    resolve()
  }

  private func resolve() {
    let settings = BezelEnvironment.current.settings
    let style = settings.bezelProjectStyle
    if !settings.showsGameArtwork || settings.pinnedBezel(forGame: gameKey) != nil || artworkContext == nil {
      lookupTask?.cancel()
      lastLookup = nil
    } else if bezelPreview == nil, let context = artworkContext,
              lastLookup?.game != context || lastLookup?.style != style {
      lookupTask?.cancel()
      lastLookup = (context, style)
      let artwork = ExternalDisplayGameArtwork.shared
      // SkinKit also remembers unsuccessful attempts. Our session owns retries after a
      // pin is removed or matching is re-enabled, including a previous miss for this ID.
      let started = artwork.begin(game: context.gameID, style: style)
      if started || artwork.bezelID(forGame: context.gameID) == nil {
        lookupTask = Task { [weak self, fetchArtwork] in
          guard !Task.isCancelled,
                let bezel = await fetchArtwork(context, style),
                !Task.isCancelled, let self, self.artworkContext == context,
                settings.showsGameArtwork, settings.bezelProjectStyle == style,
                settings.pinnedBezel(forGame: context.gameID) == nil,
                artwork.finish(game: context.gameID, style: style, bezelID: bezel.id) else { return }
          self.resolve()
        }
      }
    }
    wantsRoomLight = BezelChoice.lightsRoom(preview: bezelPreview)
    let resolved = BezelChoice.resolve(gameID: gameKey, systemID: bezelSystemID, systemSuitsTV: bezelSystemSuitsTV,
                                       preview: bezelPreview)
    let next = resolved.bezel.flatMap { unreadable.contains($0.id) ? nil : $0 }
    if choiceIsAutomatic != resolved.resolution.isAutomatic { choiceIsAutomatic = resolved.resolution.isAutomatic }
    guard next != bezel else { return }
    isBezelLoading = next != nil
    bezel = next
  }

  // MARK: - BezelSwitcherSession

  var bezelGameID: String? { gameKey }
  var bezelSystemID: String? { ICubeBezels.systemID(isWii: isWii) }
  /// GameCube and Wii were both played on a TV.
  var bezelSystemSuitsTV: Bool { true }
  var canShowBezel: Bool { ICubeBezels.offersSwitcher(screenState) }

  /// The running game, for the picker's "Choose from The Bezel Project…".
  func gameContext(filePath: String, title: String) -> ExternalDisplayGameContext? {
    guard let gameKey else { return nil }
    let romName = URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
    return ExternalDisplayGameContext(gameID: gameKey, systemID: ICubeBezels.systemID(isWii: isWii), romName: romName, title: title)
  }
}
