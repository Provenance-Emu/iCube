import Combine
import Foundation
import Metal
import MetalKit
import PVSlangRuntime

private let fileLog = ICubeLog.logger("ShaderPostProcessor")

@objc(DOLShaderPostProcessor) final class DOLShaderPostProcessor: NSObject, ObservableObject {
  @objc static let shared = DOLShaderPostProcessor()
  override private init() {
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(resetRenderStats(_:)),
                                           name: Notification.Name("DOLEmulationWillStartNotification"), object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(_shaderSettingsChanged(_:)), name: Notification.Name("DOLShaderSettingsDidChange"), object: nil)
  }

  private var sampleRequested = false
  private var diagnostics = false
  private var lastRoute = "—"
  private var coreOutput = ""
  private var lastScale: UInt?
  private var scaleChanges = 0
  private var hostLoads = 0
  private var hostErrors = 0

  @objc private func resetRenderStats(_ note: Notification) {
    stateLock.withLock {
      lastRoute = "—"
      coreOutput = ""
      lastScale = nil
      scaleChanges = 0
      hostLoads = 0
      hostErrors = 0
    }
  }

  // Optional callback from newer cores. Sample on the video thread, never from SwiftUI.
  @objc(recordEFBScale:picture:)
  func recordEFBScale(_ scale: UInt, picture: CGSize) {
    stateLock.withLock {
      if let lastScale, lastScale != scale { scaleChanges += 1 }
      lastScale = scale
      guard coreSampleRequested else { return }
      coreSampleRequested = false
      coreOutput = String(format: "EFB %lu× · %.0f×%.0f px · Δ%ld\n", scale, picture.width, picture.height, scaleChanges)
    }
  }

  private var coreSampleRequested = false

  func sampleRenderSummary() -> String {
    // A preset may still be compiling under this lock. Never hold up the HUD or controls.
    guard stateLock.try() else { return "…" }
    defer { stateLock.unlock() }
    sampleRequested = true
    coreSampleRequested = true
    return coreOutput + lastRoute + " · loads " + String(hostLoads) + " / errors " + String(hostErrors)
  }

  private var device: MTLDevice?
  private var filter: FilterChain?
  private var library: CompiledShaderContainer?
  /// The preset the Metal chain actually loaded, exposed to the gameplay view on the main queue.
  @MainActor @Published private(set) var activePresetPath: String?
  private var cachedPresetPath: String? {
    didSet {
      guard cachedPresetPath != oldValue else { return }
      let path = cachedPresetPath
      DispatchQueue.main.async { self.activePresetPath = path }
    }
  }

  /// The game picture cut out of the core's frame, when the frame is larger than the picture. Video thread only.
  private var pictureTexture: MTLTexture?
  private weak var bezelRenderer: GameplayBezelRenderer?

  private var bezelPictureShader: ICubeBezels.PictureShader = .host
  /// The last built-in look attempted by the video thread on this device, including failed loads.
  private var loadedBezelPictureShader: ICubeBezels.PictureShader?
  private var bezelPictureFilter: FilterChain?

  @MainActor
  func useBezelRenderer(_ renderer: GameplayBezelRenderer, pictureShader: ICubeBezels.PictureShader) -> Bool {
    stateLock.withLock {
      guard bezelRenderer !== renderer || bezelPictureShader != pictureShader else { return false }
      copyRetryAfter = 0
      bezelRenderer = renderer
      bezelPictureShader = pictureShader
      loadedBezelPictureShader = nil
      bezelPictureFilter = nil
      return true
    }
  }

  @MainActor
  func removeBezelRenderer(_ renderer: GameplayBezelRenderer) {
    let changed = stateLock.withLock {
      guard bezelRenderer === renderer else { return false }
      copyRetryAfter = 0
      bezelRenderer = nil
      bezelPictureShader = .host
      loadedBezelPictureShader = nil
      bezelPictureFilter = nil
      return true
    }
    if changed { TVEmulationBridge.redrawPausedFrame() }
  }

  private var failedHostPath: String?

  static func hostRequest(enabled: Bool, path: String?, failed: String?) -> String? {
    guard enabled, let path, !path.isEmpty, path != failed else { return nil }
    return path
  }

  private var hostRequest: String? {
    let defaults = UserDefaults.standard
    return Self.hostRequest(enabled: defaults.bool(forKey: "shader_enabled"),
                            path: ShaderQuickApply.currentPath,
                            failed: needsReload ? nil : failedHostPath)
  }

  @objc var wantsPostProcessing: Bool {
    let requested = requestsProcessing
    stateLock.withLock {
      diagnostics = sampleRequested
      sampleRequested = false
      // A failed offscreen allocation presents directly without calling renderSource.
      if diagnostics { lastRoute = "Direct" }
    }
    return requested
  }

  private var requestsProcessing: Bool {
    stateLock.withLock {
      if copyRetryAfter > 0 {
        copyRetryAfter -= 1
        return false
      }
      guard let bezelRenderer else { return hostRequest != nil }
      if bezelRenderer.isReady { return true }
      switch bezelPictureShader {
      case .host: return hostRequest != nil
      case .off: return false
      case .builtIn: return loadedBezelPictureShader != bezelPictureShader || bezelPictureFilter != nil
      }
    }
  }

  /// Query the loaded picture pass without advancing the render retry counter.
  func hasPictureFilter(for renderer: GameplayBezelRenderer) -> Bool {
    stateLock.withLock {
      guard bezelRenderer === renderer, copyRetryAfter == 0 else { return false }
      switch bezelPictureShader {
      case .host: return filter?.hasShader == true && cachedPresetPath != nil
      case .off: return false
      case .builtIn: return bezelPictureFilter != nil
      }
    }
  }

  @objc var bezelPictureInViewport: CGRect {
    stateLock.withLock { bezelRenderer?.pictureInViewport ?? .null }
  }

  private var copyRetryAfter = 0
  private var needsReload: Bool = false {
    didSet { if needsReload { copyRetryAfter = 0 } }
  }

  /// `library`, `cachedPresetPath` and `needsReload` are written by the video thread in
  /// `renderSource` and read or flagged from the main thread by the pickers. Two threads
  /// assigning `library` at once released the old container twice (ICUBE-GV, ICUBE-N7).
  private let stateLock = NSLock()
  /// Why the screen filter could not be set up or loaded, or nil once one draws. The pickers show it.
  /// Written on the main queue only.
  @objc private(set) var lastError: String?
  /// Messages already logged and announced, so a failure that repeats every frame is reported once.
  /// Main queue only.
  private var reportedErrors: Set<String> = []

  /// Records a failure where the user can see it: logged once, announced once in a snackbar, and kept
  /// in `lastError` for the pickers. Every caller would otherwise fall back to the unfiltered frame
  /// silently, which is how a missing default.metallib went unnoticed for weeks.
  private func report(_ message: String, storesAsHostError: Bool = true) {
    DispatchQueue.main.async {
      if storesAsHostError { self.lastError = message }
      guard self.reportedErrors.insert(message).inserted else { return }
      fileLog.error("[Shaders] \(String(describing: message))")
      NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil,
                                      userInfo: ["text": message])
    }
  }

  private func clearError() {
    DispatchQueue.main.async { self.lastError = nil }
  }

  #if DEBUG
  private var debugChecker: MTLTexture?
  #endif

  @objc private func _shaderSettingsChanged(_ note: Notification) {
    // Flag a reload for the next frame to avoid mutating while GPU encoders are active
    stateLock.withLock {
      needsReload = true
      // Off bypasses renderSource, so publish the absence of a filter here.
      if ShaderQuickApply.currentPath?.isEmpty != false { cachedPresetPath = nil }
    }
  }

  /// Public API for C++/ObjC callers to force a reload at runtime
  @objc func reloadShadersNow() {
    stateLock.withLock {
      needsReload = true
      loadedBezelPictureShader = nil
    }
  }

  /// Apply a new preset path immediately and flag a reload (accepts bundle-relative or absolute)
  @objc func applyPresetPath(_ path: String?) {
    ShaderQuickApply.session.clear()
    if let p = path, !p.isEmpty {
      UserDefaults.standard.set(p, forKey: "shader_preset_path")
    } else {
      UserDefaults.standard.removeObject(forKey: "shader_preset_path")
    }
    // Only flag it: the video thread owns `library` and clears it in `renderSource` on its next
    // frame. Clearing it here as well raced that thread's own assignment.
    stateLock.withLock {
      needsReload = true
      // Off bypasses renderSource, so publish the absence of a filter here.
      if ShaderQuickApply.currentPath?.isEmpty != false { cachedPresetPath = nil }
    }
  }

  @objc func configureWithDevice(_ device: MTLDevice) {
    stateLock.withLock { configureLocked(device) }
  }

  /// `configureWithDevice` for a caller that already holds `stateLock`.
  private func configureLocked(_ device: MTLDevice) {
    if self.device?.registryID != device.registryID {
      failedHostPath = nil
      self.device = device
      fallbackCompositor = nil
      copyRetryAfter = 0
      do {
        filter = try FilterChain(iCubeDevice: device)
      } catch {
        filter = nil
        report(String(format: L("Screen filters are unavailable: %@"), "\(error)"))
      }
      library = nil
      cachedPresetPath = nil
      loadedBezelPictureShader = nil
      bezelPictureFilter = nil
      #if DEBUG
      debugChecker = nil
      #endif
    }
  }

  // Resolve a stored preset path to a valid URL in the current install.
  // Accepts absolute bundle paths from older installs, file URLs, or relative paths under the app bundle.
  private func resolvePresetURL(from storedPath: String) -> URL? {
    let p = storedPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !p.isEmpty else { return nil }

    let fm = FileManager.default
    let bundleURL = Bundle.main.bundleURL
    // Resolving a legacy bundle path must not persist a game override or a parameter preview.
    // 1) Handle file URL
    if p.hasPrefix("file://"), let url = URL(string: p) {
      let absPath = url.path
      if fm.fileExists(atPath: absPath) {
        return URL(fileURLWithPath: absPath)
      }
      // Try to rebuild against current bundle if previous bundle path changed
      if let dotApp = absPath.range(of: ".app/") {
        let suffix = String(absPath[dotApp.upperBound...])
        let rebuilt = bundleURL.appendingPathComponent(suffix)
        if fm.fileExists(atPath: rebuilt.path) {
          // print("[Shaders] Swift: rebuilt preset path from old bundle -> 'file://\(rebuilt.path)'")
          return rebuilt
        }
      }
    }

    // 2) Handle absolute POSIX path
    if p.hasPrefix("/") {
      if fm.fileExists(atPath: p) {
        return URL(fileURLWithPath: p)
      }
      if let dotApp = p.range(of: ".app/") {
        let suffix = String(p[dotApp.upperBound...])
        let rebuilt = bundleURL.appendingPathComponent(suffix)
        if fm.fileExists(atPath: rebuilt.path) {
          // print("[Shaders] Swift: rebuilt preset path from old bundle -> 'file://\(rebuilt.path)'")
          return rebuilt
        }
      }
    }

    // 3) Treat as relative path under current bundle
    let rel = bundleURL.appendingPathComponent(p)
    if fm.fileExists(atPath: rel.path) {
      return rel
    }

    // 4) Try resourcesURL explicitly (paranoid)
    if let res = Bundle.main.resourceURL?.appendingPathComponent(p), fm.fileExists(atPath: res.path) {
      return res
    }

    return nil
  }

  private func ensurePresetLoaded() {
    guard let filter else { return }
    let enabled = UserDefaults.standard.bool(forKey: "shader_enabled")
    // print("[Shaders] Swift: ensurePresetLoaded enabled=\(enabled)")
    guard enabled else {
      filter.hasShader = false
      library = nil
      cachedPresetPath = nil
      // print("[Shaders] Swift: disabled -> clearing")
      return
    }
    let p = ShaderQuickApply.currentPath ?? ""
    // print("[Shaders] Swift: preset path='\(p)'")
    guard !p.isEmpty, failedHostPath != p else {
      filter.hasShader = false
      library = nil
      cachedPresetPath = nil
      // print("[Shaders] Swift: no preset path set")
      return
    }
    // Reload if path changed OR we currently have no shader loaded
    if p == cachedPresetPath, filter.hasShader {
      return
    }
    // The video thread must not retry file I/O or pipeline creation on every frame.
    // A different selection, reload or device change permits another attempt.
    defer { failedHostPath = filter.hasShader ? nil : p }
    guard let url = resolvePresetURL(from: p) else {
      filter.hasShader = false
      library = nil
      cachedPresetPath = nil
      hostErrors += 1
      report(String(format: L("Shader preset not found: %@"), p))
      return
    }
    // print("[Shaders] Swift: preset exists checked")
    do {
      let data = try Data(contentsOf: url)
      // print("[Shaders] Swift: loading container from data, bytes=\(data.count)")
      let container = try ZipCompiledShaderContainer.Decoder(data: data)
      library = container
      try filter.setCompiledShader(container)
      filter.hasShader = true
      cachedPresetPath = p
      hostLoads += 1
      // Restore persisted parameter values for this preset
      restorePersistedParameters(forPresetPath: p)
      clearError()
      DispatchQueue.main.async {
        NotificationCenter.default.post(name: Notification.Name("DOLShaderPresetDidLoad"), object: nil)
      }
      // print("[Shaders] Swift: loaded preset OK, hasShader=\(filter.hasShader)")
      return
    } catch {
      // Fall through to the URL decoder; only its failure is reported.
    }
    do {
      // print("[Shaders] Swift: trying url decode fallback")
      let container = try ZipCompiledShaderContainer.Decoder(url: url)
      library = container
      try filter.setCompiledShader(container)
      filter.hasShader = true
      cachedPresetPath = p
      hostLoads += 1
      // Restore persisted parameter values for this preset
      restorePersistedParameters(forPresetPath: p)
      clearError()
      DispatchQueue.main.async {
        NotificationCenter.default.post(name: Notification.Name("DOLShaderPresetDidLoad"), object: nil)
      }
      // print("[Shaders] Swift: loaded preset via url OK, hasShader=\(filter.hasShader)")
      return
    } catch {
      filter.hasShader = false
      library = nil
      cachedPresetPath = nil
      hostErrors += 1
      report(String(format: L("Couldn't load shader %@: %@"),
                    URL(fileURLWithPath: p).deletingPathExtension().lastPathComponent, "\(error)"))
    }
  }

  private func persistenceKey(for presetPath: String, index: Int) -> String {
    return "shader_param_\(presetPath)_\(index)"
  }

  private func restorePersistedParameters(forPresetPath path: String) {
    guard let f = filter, let lib = library else { return }
    let params = lib.shader.parameters
    for p in params {
      let key = persistenceKey(for: path, index: p.index)
      if let saved = UserDefaults.standard.object(forKey: key) as? NSNumber {
        f.setValue(CGFloat(truncating: saved), forParameterIndex: p.index)
      }
    }
  }

  #if DEBUG
  private func makeCheckerTexture(tile: Int = 16, tiles: Int = 16) -> MTLTexture? {
    guard let device else { return nil }
    let width = tile * tiles
    let height = tile * tiles
    var data = [UInt32](repeating: 0, count: width * height)
    let c0: UInt32 = 0xFF00_0000 // black BGRA
    let c1: UInt32 = 0xFFFF_FFFF // white BGRA
    for y in 0 ..< height {
      for x in 0 ..< width {
        let sx = x / tile
        let sy = y / tile
        data[y * width + x] = ((sx + sy) & 1) == 0 ? c0 : c1
      }
    }
    guard let ctx = CGContext(data: &data,
                              width: width,
                              height: height,
                              bitsPerComponent: 8,
                              bytesPerRow: width * 4,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    guard let img = ctx.makeImage() else { return nil }
    let loader = MTKTextureLoader(device: device)
    return try? loader.newTexture(cgImage: img, options: [MTKTextureLoader.Option.SRGB: false])
  }
  #endif

  /// Loads the bezel author's look into its own chain so the app shader and its parameters stay independent.
  /// Call on the video thread with stateLock held.
  private func pictureFilter(for shader: ICubeBezels.PictureShader, device: MTLDevice) -> FilterChain? {
    switch shader {
    case .host:
      if needsReload {
        failedHostPath = nil
        library = nil
        cachedPresetPath = nil
        filter?.hasShader = false
        needsReload = false
      }
      ensurePresetLoaded()
      return filter?.hasShader == true ? filter : nil
    case .off:
      return nil
    case let .builtIn(url, values):
      guard loadedBezelPictureShader != shader else { return bezelPictureFilter }
      loadedBezelPictureShader = shader
      do {
        let container = try ZipCompiledShaderContainer.Decoder(url: url)
        defer { container.removeExtractedFiles() }
        let chain = try FilterChain(iCubeDevice: device)
        try chain.setCompiledShader(container)
        for (name, value) in values {
          chain.setValue(CGFloat(value), forParameterName: name)
        }
        bezelPictureFilter = chain
      } catch {
        bezelPictureFilter = nil
        report(String(format: L("Could not load the bezel’s screen shader: %@"),
                      url.deletingPathExtension().lastPathComponent), storesAsHostError: false)
      }
      return bezelPictureFilter
    }
  }

  // The host layer uses framebufferOnly. A drawable may be a render target but
  // cannot be a blit destination. Keep a fallback pipeline across frames.
  private var fallbackCompositor: MetalPictureCompositor?

  private func copyFrame(_ source: MTLTexture, to target: MTLTexture, commandBuffer: MTLCommandBuffer) -> Bool {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    func recover(_ reason: String) {
      // The core has already chosen offscreen rendering for this frame. Never present
      // undefined contents. Retry after a short direct interval so even a new device can re-enter.
      pass.colorAttachments[0].loadAction = .clear
      pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
      commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
      stateLock.withLock { copyRetryAfter = 120 }
      report(String(format: L("Screen filters are unavailable: %@"), reason))
    }

    if fallbackCompositor?.pixelFormat != target.pixelFormat {
      do {
        fallbackCompositor = try MetalPictureCompositor(device: target.device, pixelFormat: target.pixelFormat)
      } catch {
        recover(error.localizedDescription)
        return false
      }
    }
    let bounds = CGRect(x: 0, y: 0, width: target.width, height: target.height)
    guard let fallbackCompositor,
          fallbackCompositor.render(source, sourceRect: bounds, destination: bounds, commandBuffer: commandBuffer,
                                    renderPassDescriptor: pass) else {
      recover("MetalPictureCompositor.render")
      return false
    }
    return true
  }

  @objc func renderSource(_ source: MTLTexture, commandBuffer cb: MTLCommandBuffer, drawable: CAMetalDrawable) {
    let (bezel, activeFilter, device) = stateLock.withLock { () -> (GameplayBezelRenderer?, FilterChain?, MTLDevice?) in
      guard let device else { return (nil, nil, nil) }
      let bezel = bezelRenderer
      let shader = bezel == nil ? .host : bezelPictureShader
      return (bezel, pictureFilter(for: shader, device: device), device)
    }
    guard let device else { return }
    let bezelRequested = bezel?.isRequested == true
    func record(_ route: String, crop: Bool = false) {
      guard diagnostics else { return }
      stateLock.withLock {
        let label: String
        if activeFilter == nil || route == "Copy" { label = "—" }
        else if activeFilter === bezelPictureFilter { label = "Built-in" }
        else { label = cachedPresetPath.map { ShaderQuickApply.displayName(forPath: $0) } ?? "—" }
        let passes = activeFilter === filter && activeFilter != nil ? " · " + String(library?.shader.passes.count ?? 0) + "p" : ""
        lastRoute = route + (crop ? " · crop" : "") + "\n" + String(label.prefix(30)) + passes
      }
    }
    let dst = drawable.texture
    let srcSize = CGSize(width: source.width, height: source.height)
    let dstSize = CGSize(width: dst.width, height: dst.height)
    // print("[Shaders] Swift: render begin hasShader=\(filter.hasShader) src=\(Int(srcSize.width))x\(Int(srcSize.height)) dst=\(Int(dstSize.width))x\(Int(dstSize.height)) fmt src=\(source.pixelFormat.rawValue) dst=\(dst.pixelFormat.rawValue)")

    #if DEBUG
    activeFilter?.applyICubeDiagnostics()
    // Debug checkerboard: bypass compiled shader and draw a known pattern
    if let filter = activeFilter ?? filter, UserDefaults.standard.bool(forKey: "shader_debug_checker") {
      if debugChecker == nil { debugChecker = makeCheckerTexture() }
      guard let tex = debugChecker else { return }
      let rpd = MTLRenderPassDescriptor()
      rpd.colorAttachments[0].texture = dst
      rpd.colorAttachments[0].loadAction = .clear
      rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
      rpd.colorAttachments[0].storeAction = .store
      /* keep compiled shader active to render over checkerboard */
      filter.setOutputPixelFormat(dst.pixelFormat)
      filter.drawableSize = dstSize
      filter.outputRect = nil
      let texSize = CGSize(width: tex.width, height: tex.height)
      filter.setSourceRect(CGRect(origin: .zero, size: texSize), aspect: texSize)
      let applied = UserDefaults.standard.bool(forKey: "shader_debug_checker_apply")
      if applied, filter.hasShader {
        // Run full pipeline over checkerboard
        filter.render(sourceTexture: tex, commandBuffer: cb, renderPassDescriptor: rpd, flipVertically: false)
        // print("[Shaders] Swift: checker with shader applied")
      } else {
        // Show checker alone
        let hadShader = filter.hasShader
        filter.hasShader = false
        filter.render(sourceTexture: tex, commandBuffer: cb, renderPassDescriptor: rpd, flipVertically: false)
        filter.hasShader = hadShader
        // print("[Shaders] Swift: debug checker drawn")
      }
      return
    }
    #endif

    if bezelRequested, let bezel, bezel.isReady {
      let picture = ShaderPictureGeometry.pictureRect(reported: TVEmulationBridge.currentPictureRectInFrame(), textureSize: srcSize)
      let crop = activeFilter == nil ? nil : picture.flatMap { pictureSource(from: source, rect: $0, device: device, commandBuffer: cb) }
      let game = crop ?? source
      let rect = (activeFilter == nil ? picture : nil) ?? CGRect(x: 0, y: 0, width: game.width, height: game.height)
      let flip = UserDefaults.standard.bool(forKey: "shader_flip_vertical")
      if bezel.render(game: game, sourceRect: rect, target: dst, pictureFilter: activeFilter, commandBuffer: cb,
                      flip: flip, sample: diagnostics) {
        if diagnostics { record(bezel.renderSummary, crop: crop != nil) }
        return
      }
    }

    guard let filter = activeFilter, !bezelRequested else {
      let copied = copyFrame(source, to: dst, commandBuffer: cb)
      record(copied ? "Copy" : "Copy failed")
      return
    }

    // The frame is the size of the view; filter the game picture alone, and draw it back where it was.
    let picture = ShaderPictureGeometry.pictureRect(reported: TVEmulationBridge.currentPictureRectInFrame(), textureSize: srcSize)
    let filterSource = picture.flatMap { self.pictureSource(from: source, rect: $0, device: device, commandBuffer: cb) } ?? source
    let filterSourceSize = CGSize(width: filterSource.width, height: filterSource.height)
    let cropped = filterSource !== source

    let rpd = MTLRenderPassDescriptor()
    rpd.colorAttachments[0].texture = dst
    // Beside a cut-out picture the drawable shows the frame as the core drew it (see `background` below);
    // the clear only covers a frame that cannot be drawn.
    rpd.colorAttachments[0].loadAction = cropped ? .clear : .dontCare
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    rpd.colorAttachments[0].storeAction = .store

    // Pre-copy is bandwidth-heavy; keep it opt-in via a setting, and allow debug override to disable
    let preCopyEnabled = (UserDefaults.standard.object(forKey: "shader_precopy_enabled") as? Bool) ?? false
    #if DEBUG
    let preCopyDebugDisabled = UserDefaults.standard.bool(forKey: "shader_debug_disable_precopy")
    #else
    let preCopyDebugDisabled = false
    #endif
    // A cropped frame already draws this background to preserve the OSD. Draw it
    // at most once, inside the final render pass, never before a clear/discard.
    let drawBackground = ShaderPictureGeometry.needsBackground(cropped: cropped, compatibility: preCopyEnabled,
                                                               debugDisabled: preCopyDebugDisabled)

    #if DEBUG
    // Debug bypass: show the source without applying the compiled shader
    if UserDefaults.standard.bool(forKey: "shader_bypass") {
      let copied = copyFrame(source, to: dst, commandBuffer: cb)
      record(copied ? "Copy" : "Copy failed")
      return
    }

    // Debug: Fill the drawable to verify the render pass works if enabled
    if UserDefaults.standard.bool(forKey: "shader_debug_fill") {
      let dbg = MTLRenderPassDescriptor()
      dbg.colorAttachments[0].texture = dst
      dbg.colorAttachments[0].loadAction = .clear
      dbg.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 1)
      dbg.colorAttachments[0].storeAction = .store
      if let enc = cb.makeRenderCommandEncoder(descriptor: dbg) {
        enc.endEncoding()
      }
      // print("[Shaders] Swift: debug fill applied")
    }
    #endif

    // Pipe sizes/pixelFormat into the filter
    filter.setOutputPixelFormat(dst.pixelFormat)
    filter.drawableSize = dstSize
    filter.outputRect = cropped ? picture : nil
    filter.setSourceRect(CGRect(origin: .zero, size: filterSourceSize), aspect: filterSourceSize)

    #if DEBUG
    // Optional: show an intermediate pass
    if UserDefaults.standard.bool(forKey: "shader_debug_show_pass_enabled"),
       let idx = UserDefaults.standard.object(forKey: "shader_debug_show_pass") as? NSNumber {
      let passIndex = idx.intValue
      if filter.debugRenderPass(index: Int(passIndex), commandBuffer: cb, renderPassDescriptor: rpd) {
        // print("[Shaders] Swift: showing pass #\(passIndex) / count=\(filter.debugPassCount)")
        return
      } else {
        // print("[Shaders] Swift: invalid pass index #\(passIndex) (count=\(filter.debugPassCount))")
      }
    }
    #endif

    // Invoke the filter
    /// Default to no vertical flip to match OpenEmu orientation assumptions
    let flip = (UserDefaults.standard.object(forKey: "shader_flip_vertical") as? Bool) ?? false
    // The core draws its messages and counters into the frame before the filters run; some sit in the bars.
    let rendered = filter.render(sourceTexture: filterSource, commandBuffer: cb, renderPassDescriptor: rpd,
                                 flipVertically: flip, background: drawBackground ? source : nil)
    if rendered {
      record(preCopyEnabled && !preCopyDebugDisabled ? "Filter + compat" : "Filter", crop: cropped)
    } else {
      let copied = copyFrame(source, to: dst, commandBuffer: cb)
      record(copied ? "Filter failed → Copy" : "Filter + copy failed", crop: cropped)
    }
  }

  /// Copies `rect` of `source` into a texture of its own, which the filter chain takes as the whole picture.
  /// `nil` when the texture cannot be made; the caller then filters the whole frame, as before.
  private func pictureSource(from source: MTLTexture, rect: CGRect, device: MTLDevice,
                             commandBuffer: MTLCommandBuffer) -> MTLTexture? {
    let width = Int(rect.width)
    let height = Int(rect.height)
    if pictureTexture?.width != width || pictureTexture?.height != height
      || pictureTexture?.pixelFormat != source.pixelFormat || pictureTexture?.device.registryID != device.registryID {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: source.pixelFormat, width: width,
                                                                height: height, mipmapped: false)
      descriptor.storageMode = .private
      descriptor.usage = .shaderRead
      pictureTexture = device.makeTexture(descriptor: descriptor)
      pictureTexture?.label = "Screen filter picture"
    }
    guard let pictureTexture, let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
    blit.copy(from: source, sourceSlice: 0, sourceLevel: 0,
              sourceOrigin: MTLOrigin(x: Int(rect.minX), y: Int(rect.minY), z: 0),
              sourceSize: MTLSize(width: width, height: height, depth: 1),
              to: pictureTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
    blit.endEncoding()
    return pictureTexture
  }

  /// Expose compiled parameter metadata for UI
  func currentParameters() -> [Compiled.Parameter] {
    stateLock.withLock { library?.shader.parameters ?? [] }
  }

  /// Read the current parameter value by index
  @objc func currentValueForParameter(index: Int) -> CGFloat {
    guard let f = filter else { return 0 }
    return f.getValue(forParameterIndex: index)
  }

  /// Update parameter by index and apply immediately
  @objc func setValue(_ value: CGFloat, forParameterIndex index: Int) {
    filter?.setValue(value, forParameterIndex: index)
    if let path = stateLock.withLock({ cachedPresetPath }) {
      let key = persistenceKey(for: path, index: index)
      UserDefaults.standard.set(value, forKey: key)
    }
  }

  // MARK: - Preset-scoped parameter access (D16)

  //
  // The three methods below let the pause-menu quick picker's parameter editor
  // work for ANY preset the user just tapped, not only the one that happens to be
  // loaded into the live pipeline. That distinction matters because `renderSource`
  // — and therefore `ensurePresetLoaded()`, which is what actually decodes a newly
  // picked preset into `library`/`filter` — only runs while a frame is being
  // presented. The pause menu stops presenting frames while it's up (see
  // `SaveStateService.capturePausePreview`'s comment on why the pause-preview
  // screenshot has to be grabbed on the way in rather than live), so picking a
  // *different* preset while paused does not reload the live pipeline until the
  // game resumes and a frame actually renders. Routing parameter reads/writes for
  // a not-yet-loaded preset through `currentParameters()`/`setValue(_:forParameterIndex:)`
  // would silently do the wrong thing: `currentParameters()` would return the
  // OLD preset's parameter list, and `setValue` would persist the edit under the
  // OLD preset's `persistenceKey`, corrupting a shader the user didn't touch.

  /// Parameter metadata for `path`, whether or not it's the preset currently
  /// loaded into the live pipeline. If it is, this is a free lookup against
  /// `library`. Otherwise it does a one-off decode of that preset's container —
  /// the same decode `ensurePresetLoaded()` does — without touching `library`,
  /// `filter`, or `cachedPresetPath`, so it can't step on whatever preset is
  /// actually loaded.
  func parameters(forPresetPath path: String) -> [Compiled.Parameter] {
    if path == cachedPresetPath, let lib = library { return lib.shader.parameters }
    guard let url = resolvePresetURL(from: path) else { return [] }
    let container: ZipCompiledShaderContainer.Decoder
    if let data = try? Data(contentsOf: url), let decoded = try? ZipCompiledShaderContainer.Decoder(data: data) {
      container = decoded
    } else if let decoded = try? ZipCompiledShaderContainer.Decoder(url: url) {
      container = decoded
    } else {
      return []
    }
    // One-off decode: drop its extraction directory, otherwise every gear tap on a
    // non-live preset leaves a LUT folder in NSTemporaryDirectory().
    defer { container.removeExtractedFiles() }
    return container.shader.parameters
  }

  /// Current value of parameter `index` for `path`. Live preset -> the running
  /// filter's value (reflects any edit made this session, persisted or not).
  /// Any other preset -> the persisted value if one was saved earlier, else
  /// `fallback` (the shader's own default for that parameter).
  func parameterValue(forPresetPath path: String, index: Int, fallback: CGFloat) -> CGFloat {
    if path == cachedPresetPath, let f = filter { return f.getValue(forParameterIndex: index) }
    let key = persistenceKey(for: path, index: index)
    if let saved = UserDefaults.standard.object(forKey: key) as? NSNumber { return CGFloat(truncating: saved) }
    return fallback
  }

  /// Set parameter `index` for `path`. Live preset -> applies immediately
  /// through the running filter, same as `setValue(_:forParameterIndex:)`. Any
  /// other preset -> persists only, under the exact key `restorePersistedParameters`
  /// reads from when that preset next loads (e.g. after Resume) — so an edit made
  /// to a freshly-picked, not-yet-loaded preset isn't lost, it just doesn't have
  /// anything to visually preview until the pipeline actually loads it.
  func setParameterValue(_ value: CGFloat, forPresetPath path: String, index: Int) {
    if path == cachedPresetPath {
      setValue(value, forParameterIndex: index)
      return
    }
    UserDefaults.standard.set(value, forKey: persistenceKey(for: path, index: index))
  }

  @objc(bezelPictureInViewportEncodedOn:)
  func bezelPictureInViewport(encodedOn commandBuffer: MTLCommandBuffer) -> CGRect {
    stateLock.withLock { bezelRenderer?.pictureInViewport(encodedOn: commandBuffer) ?? .null }
  }
}
