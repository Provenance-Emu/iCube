// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import MetalKit
import PVSlangRuntime
import SkinKitBezels
import UIKit

private let fileLog = ICubeLog.logger("GameplayBezelRenderer")

/// One game session owns the request and GPU failure latch, independently of its view layout.
final class GameplayBezelRenderer: @unchecked Sendable {
  struct Request: Equatable, Sendable {
    let bezel: TVBezel
    let canvas: CGSize
    let viewport: CGRect
    let surfaceAspect: CGFloat
    let pixelWidth: CGFloat
    let shape: TVBezelPictureShape
    let lightsRoom: Bool
    let flatGlass: Bool
    var screenEffect: ICubeBezels.ScreenEffect = .automatic
    /// The picture covers the whole tube ("Stretch to Window"); otherwise it is fitted to its own shape.
    var stretchesPicture = false
    var fullSizeLight = false
    var reflections = true
    var topInset: CGFloat = 0

    func sharesResources(with other: Request) -> Bool {
      bezel == other.bezel && canvas == other.canvas && pixelWidth == other.pixelWidth &&
        shape == other.shape && topInset == other.topInset && variant == other.variant
    }

    struct Variant: Hashable, Sendable {
      let fullSizeLight: Bool
      let bezelID: String
      let screenEffect: ICubeBezels.ScreenEffect
      let lightsRoom: Bool
      let flatGlass: Bool
      var reflections = true
    }

    var variant: Variant {
      .init(fullSizeLight: fullSizeLight, bezelID: bezel.id, screenEffect: screenEffect, lightsRoom: lightsRoom, flatGlass: flatGlass, reflections: reflections)
    }

    /// Whether the scene loaded for `self` can stay on screen while `next`'s loads: the same TV in the same
    /// place, drawn another way (a tube of another shape, the room light). The picture changing shape then
    /// swaps one TV for the next, with no frame of the bare picture in between.
    func keepsScene(until next: Request) -> Bool {
      bezel.id == next.bezel.id && canvas == next.canvas && topInset == next.topInset && viewport == next.viewport
        && surfaceAspect == next.surfaceAspect && screenEffect == next.screenEffect
    }
  }

  /// A scene ready to draw: SkinKit's description of it, its filter chain and a plain chain for the tube.
  typealias Loaded = (scene: TVBezelScene, chain: FilterChain, plain: MetalPictureCompositor)

  /// How many frames in a row may fail to encode before the scene is given up. A chain that is still preparing
  /// its next frame fails for a frame or two; a second of failures is not that.
  static let encodeFailureLimit = 60

  private static let loadQueue = DispatchQueue(label: "iCube.TVBezel.load", qos: .userInitiated)
  private let lock = NSLock()
  private let loader: @Sendable (Request) -> Loaded?
  private var generation = 0
  private var needsHistoryFrame = false
  private var request: Request?
  private var loaded: Loaded?
  private var loadedRequest: Request?
  // Only one stateless reflection scene. Never replay a temporal feedback chain or a
  // previous game's picture. Release it on dismissal, geometry changes or GPU failure.
  private var reflectionScene: (Request, Loaded)?
  private var dropped = false
  /// `request` could not be loaded or drawn. It stays the request, so the same one is not loaded again on every
  /// layout pass, but it no longer counts as requested: the screen filter and the image path take over.
  private var requestFailed = false
  private var encodeFailures = 0

  /// - Parameter loader: builds a request's scene; tests replace it.
  init(loader: @escaping @Sendable (Request) -> Loaded? = { GameplayBezelRenderer.load($0) }) {
    self.loader = loader
  }

  private var picture: CGRect?
  private weak var pictureCommandBuffer: MTLCommandBuffer?
  private var tube: MTLTexture?

  /// Restricts the measurement to the frame where the bezel actually drew.
  func pictureInViewport(encodedOn commandBuffer: MTLCommandBuffer) -> CGRect? {
    lock.withLock { pictureCommandBuffer === commandBuffer ? picture : nil }
  }

  static func presetURL(_ id: String, in bundle: Bundle = .main) -> URL? {
    guard let path = TVBezelShader.libraryPath(ofPresetID: id),
          let root = bundle.resourceURL else { return nil }
    let url = root.appendingPathComponent("compiled_shaders").appendingPathComponent(path + ".oecompiledshader")
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  static let plainRoomLightID = TVBezelShader.presetID(libraryPath: "bezel/uborder/preset_tools/icube-uborder-room-light")
  static let supportsRoomLight = MTLCreateSystemDefaultDevice() != nil && presetURL(TVBezelShader.ambientID) != nil
  static let supportsPlainRoomLight = MTLCreateSystemDefaultDevice() != nil && presetURL(plainRoomLightID) != nil

  private var encodedSummary = "TV"
  var renderSummary: String { lock.withLock { encodedSummary } }

  var isRequested: Bool { lock.withLock { request != nil && !dropped && !requestFailed } }
  private var lastEffects: Set<BezelEffect> = []
  var activeEffects: Set<BezelEffect> { lock.withLock { loaded == nil ? [] : lastEffects } }
  var isReady: Bool { lock.withLock { loaded != nil } }
  var pictureInViewport: CGRect? { lock.withLock { picture } }

  @MainActor
  func update(_ next: Request?, redrawImmediately: Bool = true, didLoad: @escaping @MainActor @Sendable () -> Void) -> Bool {
    var reused = false
    let token = lock.withLock { () -> Int? in
      guard request != next, !dropped else { return nil }
      generation += 1
      let keepsScene = next.flatMap { request?.keepsScene(until: $0) } ?? false
      request = next
      if let next, let (cached, resources) = reflectionScene, cached.sharesResources(with: next) {
        loaded = resources
        loadedRequest = cached
        reflectionScene = nil
        reused = true
      } else if let next, loaded != nil, loadedRequest?.sharesResources(with: next) == true {
        reused = true
      } else if !keepsScene {
        reflectionScene = nil
        loadedRequest = nil
        loaded = nil
        tube = nil
        picture = nil
      }
      requestFailed = false
      encodeFailures = 0
      return generation
    }
    guard let token else { return false }
    if redrawImmediately { TVEmulationBridge.redrawPausedFrame() }
    guard let next else { return true }
    if reused {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.lock.withLock({ self.generation == token && !self.dropped }) else { return }
        didLoad()
      }
      return true
    }
    Self.loadQueue.async { [weak self] in
      guard let self, self.lock.withLock({ self.generation == token && !self.dropped }) else { return }
      let loaded = self.loader(next)
      DispatchQueue.main.async {
        let accepted = self.lock.withLock {
          guard self.generation == token, !self.dropped else { return false }
          if let old = self.loadedRequest, let resources = self.loaded,
             resources.scene.presetID == TVBezelShader.bezelOnlyID,
             !old.lightsRoom, next.lightsRoom, old.pixelWidth == next.pixelWidth,
             old.keepsScene(until: next), loaded != nil {
            self.reflectionScene = (old, resources)
          } else {
            self.reflectionScene = nil
          }
          self.loadedRequest = loaded == nil ? nil : next
          self.loaded = loaded
          self.needsHistoryFrame = loaded?.scene.presetID.hasSuffix("/phosphor-persistence") == true
          // A scene that did not load must not keep the screen filter off or the image path away.
          self.requestFailed = loaded == nil
          return true
        }
        guard accepted else { return }
        if loaded == nil {
          self.didFail?(next.variant)
        } else {
          didLoad()
        }
        TVEmulationBridge.redrawPausedFrame()
      }
    }
    return true
  }

  static func makeScene(_ request: Request, hasPreset: (String) -> Bool) -> TVBezelScene? {
    if let effect = request.screenEffect.sharedEffect {
      let light = request.lightsRoom && request.bezel.presetID == nil ? plainRoomLightID : nil
      let key = TVBezelScene.key(bezel: request.bezel, screenEffect: effect, roomLightPresetID: light,
                                 scenePixelWidth: request.pixelWidth, canvas: request.canvas, shape: request.shape, topInset: request.topInset)
      return TVBezelScene.make(bezel: request.bezel, screenEffect: effect, roomLightPresetID: light,
                               scenePixelWidth: request.pixelWidth, key: key, canvas: request.canvas,
                               shape: request.shape, topInset: request.topInset, hasPreset: hasPreset)
    }
    let key = TVBezelScene.key(bezel: request.bezel, lightsRoom: request.lightsRoom, flatGlass: request.flatGlass,
                               scenePixelWidth: request.pixelWidth, canvas: request.canvas, shape: request.shape, topInset: request.topInset)
    return TVBezelScene.make(bezel: request.bezel, lightsRoom: request.lightsRoom, flatGlass: request.flatGlass,
                             scenePixelWidth: request.pixelWidth, key: key, canvas: request.canvas,
                             shape: request.shape, topInset: request.topInset, hasPreset: hasPreset)
  }

  static func load(_ request: Request, findPreset: (String) -> URL? = { presetURL($0) }) -> Loaded? {
    guard let scene = makeScene(request, hasPreset: { findPreset($0) != nil }),
          let url = findPreset(scene.presetID), let device = MTLCreateSystemDefaultDevice() else { return nil }
    do {
      let container = try ZipCompiledShaderContainer.Decoder(url: url)
      defer { container.removeExtractedFiles() }
      let chain = try FilterChain(iCubeDevice: device)
      var textures: [String: MTLTexture] = [:]
      if let png = scene.borderPNG {
        guard container.shader.luts.contains(where: { $0.name == TVBezelShader.borderTextureName }) else { return nil }
        textures[TVBezelShader.borderTextureName] = try MTKTextureLoader(device: device).newTexture(
          data: png, options: [.SRGB: false, .generateMipmaps: false])
      }
      if request.lightsRoom, !request.fullSizeLight, let lean = RoomLightPreset(base: container, scene: scene) {
        try chain.setCompiledShader(lean, textures: textures)
      } else {
        try chain.setCompiledShader(container, textures: textures)
      }
      chain.setDefaultFilteringLinear(true)
      for (name, value) in scene.applying(disabledEffects: request.reflections ? [] : [.reflections]).values {
        chain.setValue(CGFloat(value), forParameterName: name)
      }
      return (scene, chain, try MetalPictureCompositor(device: device, pixelFormat: .bgra8Unorm))
    } catch {
      fileLog.error("[Bezels] Could not load \(String(describing: scene.presetID)): \(String(describing: error))")
      return nil
    }
  }

  /// Runs on Dolphin's video thread. A requested but unavailable scene leaves the source frame intact.
  func render(game: MTLTexture, sourceRect: CGRect, target: MTLTexture, pictureFilter: FilterChain?,
              commandBuffer: MTLCommandBuffer, flip: Bool, sample: Bool = false) -> Bool {
    lock.withLock {
      guard !dropped, let request, let (scene, chain, plain) = loaded else { return false }
      let size = CGSize(width: target.width, height: target.height)
      picture = nil
      // SwiftUI and the Metal layer can deliver a rotation on different frames.
      guard abs(size.width / size.height - request.surfaceAspect) < 0.02 else { return false }
      let viewport = CGRect(x: request.viewport.minX * size.width, y: request.viewport.minY * size.height,
                            width: request.viewport.width * size.width, height: request.viewport.height * size.height)
        .integral.intersection(CGRect(origin: .zero, size: size))
      guard !viewport.isEmpty else { return false }
      var encoded = false
      defer {
        if encoded {
          encodeFailures = 0
        } else {
          // One frame that could not be encoded is retried on the next: the scene stays loaded.
          encodeFailures += 1
          if encodeFailures >= Self.encodeFailureLimit { giveUpLocked(request) }
        }
      }
      let tubeInDrawable = CGRect(x: viewport.minX + scene.tubeRect.minX / scene.canvas.width * viewport.width,
                                  y: viewport.minY + scene.tubeRect.minY / scene.canvas.height * viewport.height,
                                  width: scene.tubeRect.width / scene.canvas.width * viewport.width,
                                  height: scene.tubeRect.height / scene.canvas.height * viewport.height)
      let width = max(1, Int(tubeInDrawable.width.rounded()))
      let height = max(1, Int(tubeInDrawable.height.rounded()))
      if tube?.width != width || tube?.height != height || tube?.pixelFormat != target.pixelFormat {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        tube = target.device.makeTexture(descriptor: descriptor)
      }
      guard let tube else { return false }
      let tubeSize = CGSize(width: width, height: height)
      let gameSize = sourceRect.size
      let bounds = CGRect(origin: .zero, size: tubeSize)
      let gameRect = ICubeBezels.gameRect(gameSize: gameSize, tube: tubeSize, stretches: request.stretchesPicture)
      if let pictureFilter {
        pictureFilter.setOutputPixelFormat(tube.pixelFormat)
        pictureFilter.drawableSize = tubeSize
        pictureFilter.outputRect = gameRect
        pictureFilter.setSourceRect(sourceRect, aspect: gameSize)
        guard pictureFilter.render(sourceTexture: game, commandBuffer: commandBuffer,
                                   renderPassDescriptor: Self.pass(tube), flipVertically: flip) else { return false }
      } else {
        var compositor = plain
        if plain.pixelFormat != tube.pixelFormat {
          guard let replacement = try? MetalPictureCompositor(device: target.device, pixelFormat: tube.pixelFormat) else { return false }
          loaded = (scene, chain, replacement)
          compositor = replacement
        }
        guard compositor.render(game, sourceRect: sourceRect, destination: gameRect, flipVertically: flip,
                                commandBuffer: commandBuffer, renderPassDescriptor: Self.pass(tube)) else { return false }
      }
      #if DEBUG
      chain.applyICubeDiagnostics()
      #endif
      chain.setOutputPixelFormat(target.pixelFormat)
      chain.drawableSize = size
      chain.outputRect = viewport
      chain.setSourceRect(bounds, aspect: tubeSize)
      guard chain.render(sourceTexture: tube, commandBuffer: commandBuffer, renderPassDescriptor: Self.pass(target),
                         requireCompleteFrame: true) else { return false }

      lastEffects.removeAll(keepingCapacity: true)
      if loadedRequest?.reflections == true { lastEffects.insert(.reflections) }
      let presetEffect = scene.borderPNG == nil && !request.screenEffect.usesStandaloneArtworkFallback
      if pictureFilter != nil || presetEffect || (scene.values[TVBezelShader.glassCurvatureName] ?? 0) > 0 {
        lastEffects.insert(.screenEffects)
      }
      picture = Self.projectPicture(gameRect, tubeSize: tubeSize, aperture: tubeInDrawable, drawableSize: size)
      if sample {
        let lit = scene.presetID == TVBezelShader.ambientID || scene.presetID == Self.plainRoomLightID
        encodedSummary = "TV " + String(tube.width) + "×" + String(tube.height)
          + (lit ? " · Light" : " · Unlit") + " #" + String(generation)
      }
      pictureCommandBuffer = commandBuffer
      // Phosphor Persistence presents the previous frame. A paused switch
      // needs one more present after the first frame has populated history.
      if needsHistoryFrame {
        needsHistoryFrame = false
        let token = generation
        commandBuffer.addCompletedHandler { [weak self] buffer in
          guard buffer.status == .completed else { return }
          DispatchQueue.main.async {
            guard let self, self.lock.withLock({ self.generation == token && !self.dropped }),
                  TVEmulationBridge.isPaused() else { return }
            TVEmulationBridge.redrawPausedFrame()
          }
        }
      }
      commandBuffer.addCompletedHandler { [weak self] buffer in
        guard let error = buffer.error else { return }
        let action = TVFrameFailure.action(for: error)
        guard action != .logOnly else { return }
        DispatchQueue.main.async { [weak self] in self?.dropAfterGPUFailure(action) }
      }
      encoded = true
      return true
    }
  }

  /// The tube texture's integral allocation can differ from the aperture the shader draws.
  static func projectPicture(_ picture: CGRect, tubeSize: CGSize, aperture: CGRect, drawableSize: CGSize) -> CGRect {
    let scaleX = aperture.width / tubeSize.width
    let scaleY = aperture.height / tubeSize.height
    return CGRect(x: (aperture.minX + picture.minX * scaleX) / drawableSize.width,
                  y: (aperture.minY + picture.minY * scaleY) / drawableSize.height,
                  width: picture.width * scaleX / drawableSize.width,
                  height: picture.height * scaleY / drawableSize.height)
  }

  private static func pass(_ target: MTLTexture) -> MTLRenderPassDescriptor {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    pass.colorAttachments[0].storeAction = .store
    return pass
  }

  /// Call with `lock` held, on the video thread: the scene cannot be drawn. The request stops counting as
  /// requested and the session is told, so the screen falls back to the TV as an image.
  private func giveUpLocked(_ request: Request) {
    reflectionScene = nil
    loadedRequest = nil
    loaded = nil
    tube = nil
    picture = nil
    requestFailed = true
    encodeFailures = 0
    let token = generation
    let variant = request.variant
    fileLog.error("[Bezels] Could not encode the TV scene for \(Self.encodeFailureLimit) frames; falling back")
    DispatchQueue.main.async { [weak self] in
      guard let self, self.lock.withLock({ self.generation == token && self.requestFailed }) else { return }
      self.didFail?(variant)
      TVEmulationBridge.redrawPausedFrame()
    }
  }

  @MainActor var didDrop: (() -> Void)?
  /// This TV rendering variant could not be loaded or drawn. The GPU is not at fault (that is `didDrop`),
  /// so only this TV's scene is given up: the session shows it as an image instead.
  @MainActor var didFail: ((Request.Variant) -> Void)?

  @MainActor
  private func dropAfterGPUFailure(_ action: TVFrameFailure.Action) {
    // Command buffers in flight when the app leaves the foreground time out as a matter of course: that is not
    // a GPU that cannot draw the TV, so it does not cost the player the TV for the rest of the game. A real
    // failure shows again on the first frames after the app returns, and is latched then.
    guard action == .accessRevoked || UIApplication.shared.applicationState == .active else { return }
    let didChange = lock.withLock {
      guard !dropped else { return false }
      dropped = true
      request = nil
      requestFailed = false
      reflectionScene = nil
      loadedRequest = nil
      loaded = nil
      tube = nil
      picture = nil
      return true
    }
    guard didChange else { return }
    fileLog.error("[Bezels] Disabled for this game session after a Metal command buffer failure")
    didDrop?()
    if action != .accessRevoked { TVEmulationBridge.redrawPausedFrame() }
  }
}
