// Copyright (c) 2022, OpenEmu Team
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//     * Redistributions of source code must retain the above copyright
//       notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above copyright
//       notice, this list of conditions and the following disclaimer in the
//       documentation and/or other materials provided with the distribution.
//     * Neither the name of the OpenEmu Team nor the
//       names of its contributors may be used to endorse or promote products
//       derived from this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY OpenEmu Team ''AS IS'' AND ANY
// EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
// WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL OpenEmu Team BE LIABLE FOR ANY
// DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
// (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
// LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
// ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
// SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

import Foundation
import Metal
import MetalKit
import os.log

// swiftlint:disable type_body_length
public final class FilterChain {
  enum InitError: Error {
    case invalidSamplerState
  }

  private let device: MTLDevice
  private let library: MTLLibrary
  private let loader: MTKTextureLoader

  private var vertex = [
    Vertex(position: simd_float4(x: 0, y: 1, z: 0, w: 1), texCoord: simd_float2(x: 0, y: 1)),
    Vertex(position: simd_float4(x: 1, y: 1, z: 0, w: 1), texCoord: simd_float2(x: 1, y: 1)),
    Vertex(position: simd_float4(x: 0, y: 0, z: 0, w: 1), texCoord: simd_float2(x: 0, y: 0)),
    Vertex(position: simd_float4(x: 1, y: 0, z: 0, w: 1), texCoord: simd_float2(x: 1, y: 0))
  ]
  private var vertexFlipped = [
    Vertex(position: simd_float4(x: 0, y: 1, z: 0, w: 1), texCoord: simd_float2(x: 0, y: 0)),
    Vertex(position: simd_float4(x: 0, y: 0, z: 0, w: 1), texCoord: simd_float2(x: 0, y: 1)),
    Vertex(position: simd_float4(x: 1, y: 1, z: 0, w: 1), texCoord: simd_float2(x: 1, y: 0)),
    Vertex(position: simd_float4(x: 1, y: 0, z: 0, w: 1), texCoord: simd_float2(x: 1, y: 1))
  ]
  let vertexSizeBytes: Int

  private var samplers: SamplerFilterArray<MTLSamplerState>

  public var hasShader: Bool = false

  private var frameCount: UInt = 0
  private var passCount: Int = 0
  private var lastPassIndex: Int = 0
  private var historyCount: Int = 0

  // The OriginalHistory(N) semantic
  private var historyTextures = [Texture](repeating: .init(), count: Constants.maxFrameHistory + 1)

  private struct OutputFrame {
    var viewport: MTLViewport
    var outputSize: TextureSize

    init() {
      self.viewport = .init()
      self.outputSize = .init()
    }
  }

  private var outputFrame: OutputFrame = .init()

  private struct Pass {
    var format = MTLPixelFormat.bgra8Unorm
    var buffers = [MTLBuffer?](repeating: nil, count: Constants.maxConstantBuffers)
    var vBuffers = [MTLBuffer?](repeating: nil, count: Constants.maxConstantBuffers) // array used for vertex binding
    var fBuffers = [MTLBuffer?](repeating: nil, count: Constants.maxConstantBuffers) // array used for fragment binding
    var renderTarget = Texture()
    var feedbackTarget = Texture()
    var frameCount = UInt32(0)
    var frameCountMod = UInt32(0)
    var frameDirection = Int32(0)
    var bindings: ShaderPassBindings?
    var viewport = MTLViewport()
    var state: MTLRenderPipelineState?
    var hasFeedback = false
    var scaleX: ShaderPassScale?
    var scaleY: ShaderPassScale?
    var isScaled: Bool { scaleX != nil && scaleY != nil }
    /// The preset gives this pass a size in pixels on at least one axis.
    var hasAbsoluteSize: Bool {
      if case .absolute = scaleX { return true }
      if case .absolute = scaleY { return true }
      return false
    }

    func getOutputSize(viewport: CGSize, source: CGSize) -> CGSize {
      let width: CGFloat
      switch scaleX {
      case .source(let scale):
        width = source.width * scale
      case .absolute(let size):
        width = Double(size)
      case .viewport(let scale):
        width = viewport.width * scale
      default:
        width = source.width
      }

      let height: CGFloat
      switch scaleY {
      case .source(let scale):
        height = source.height * scale
      case .absolute(let size):
        height = Double(size)
      case .viewport(let scale):
        height = viewport.height * scale
      default:
        height = source.height
      }

      return CGSize(width: width.rounded(), height: height.rounded())
    }
  }

  private var pass = [Pass](repeating: .init(), count: Constants.maxShaderPasses)
  private var luts = [Texture](repeating: .init(), count: Constants.maxTextures)

  // Expected texture bindings (binding index, semantic name) per pass, built at load time for diagnostics
  private var expectedTextureBindingsPerPass: [[(Int, String)]] = []

  private var renderTargetsNeedResize = true
  private var historyNeedsInit = false
  private var shaderFrameReady = false
  private var fallbackTexture: MTLTexture?

  public private(set) var sourceRect = CGRect.zero

  private var aspectSize = CGSize.zero

  public private(set) var outputBounds = CGRect.zero

  public var frameDirection: Int = 1

  // render target layer state
  private var pipelineState: MTLRenderPipelineState
  private var outputColorPixelFormat: MTLPixelFormat = .bgra8Unorm

  private var _rotation: Float = 0

  private var uniforms = Uniforms.empty
  private var uniformsNoRotate = Uniforms.empty

  // One-shot logging guard
  private var didLogOnce: Bool = false

  /// Used as a fallback image when a look-up texture cannot be loaded.
  private lazy var checkers: MTLTexture = {
    // swiftlint:disable identifier_name force_try
    let T0 = UInt32(0xFF00_0000)
    let T1 = UInt32(0xFFFF_FFFF)
    var checkerboard = [
      T0, T1, T0, T1, T0, T1, T0, T1,
      T1, T0, T1, T0, T1, T0, T1, T0,
      T0, T1, T0, T1, T0, T1, T0, T1,
      T1, T0, T1, T0, T1, T0, T1, T0,
      T0, T1, T0, T1, T0, T1, T0, T1,
      T1, T0, T1, T0, T1, T0, T1, T0,
      T0, T1, T0, T1, T0, T1, T0, T1,
      T1, T0, T1, T0, T1, T0, T1, T0
    ]

    let ctx = CGContext(data: &checkerboard,
                        width: 8,
                        height: 8,
                        bitsPerComponent: 8,
                        bytesPerRow: 32,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
    let img = ctx.makeImage()!
    return try! loader.newTexture(cgImage: img)
  }()

  #if os(macOS)
  // device behaviour
  private let deviceHasUnifiedMemory: Bool
  #endif

  // parameters state
  private var parameters = [Float](repeating: 0, count: Constants.maxParameters)
  private var parametersCount = 0
  private var parametersMap = [String: Int]()

  private let plainPicturePipeline: Bool

  public init(device: MTLDevice, plainPicturePipeline: Bool = false) throws {
    self.plainPicturePipeline = plainPicturePipeline
    self.didLogOnce = false
    self.device = device
    #if os(macOS)
    if #available(macOS 10.15, iOS 11, *) {
      self.deviceHasUnifiedMemory = device.hasUnifiedMemory
    } else {
      self.deviceHasUnifiedMemory = false
    }
    #endif

    self.library = try device.makeDefaultLibrary(bundle: Bundle(for: Self.self))
    self.loader = .init(device: device)
    self.pipelineState = try Self.makePipelineState(device, library, colorPixelFormat: outputColorPixelFormat, plainPicture: plainPicturePipeline)
    self.samplers = try Self.makeSamplers(device)
    self.vertexSizeBytes = MemoryLayout<Vertex>.stride * vertex.count

    self.rotation = 0
    setDefaultFilteringLinear(false)
  }

  // MARK: - Static helpers

  private static func makePipelineState(_ device: MTLDevice, _ library: MTLLibrary, colorPixelFormat: MTLPixelFormat, plainPicture: Bool) throws -> MTLRenderPipelineState {
    let vd = MTLVertexDescriptor()
    if let attr = vd.attributes[VertexAttribute.position.rawValue] {
      attr.offset = MemoryLayout<Vertex>.offset(of: \.position)!
      attr.format = .float4
      attr.bufferIndex = BufferIndex.positions.rawValue
    }
    if let attr = vd.attributes[VertexAttribute.texCoord.rawValue] {
      attr.offset = MemoryLayout<Vertex>.offset(of: \.texCoord)!
      attr.format = .float2
      attr.bufferIndex = BufferIndex.positions.rawValue
    }
    if let l = vd.layouts[BufferIndex.positions.rawValue] {
      l.stride = MemoryLayout<Vertex>.stride
    }

    let psd = MTLRenderPipelineDescriptor()
    psd.label = "Pipeline+No Alpha"

    if let ca = psd.colorAttachments[0] {
      ca.pixelFormat = colorPixelFormat // Match the current drawable's format
      ca.isBlendingEnabled = false
      ca.sourceAlphaBlendFactor = .sourceAlpha
      ca.sourceRGBBlendFactor = .sourceAlpha
      ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
      ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
    }

    psd.vertexDescriptor = vd
    psd.vertexFunction = library.makeFunction(name: "basic_vertex_proj_tex")
    psd.fragmentFunction = library.makeFunction(name: plainPicture ? "bezel_picture" : "basic_fragment_proj_tex")

    return try device.makeRenderPipelineState(descriptor: psd)
  }

  // Allow caller to update the output pixel format to match the current CAMetalDrawable.
  public func setOutputPixelFormat(_ pixelFormat: MTLPixelFormat) {
    guard pixelFormat != outputColorPixelFormat else { return }
    outputColorPixelFormat = pixelFormat
    do {
      pipelineState = try Self.makePipelineState(device, library, colorPixelFormat: outputColorPixelFormat, plainPicture: plainPicturePipeline)
    } catch {
      // Fail fast, fail loud per user rules
      fatalError("Failed to recreate pipeline state for pixelFormat=\(pixelFormat): \(error)")
    }
    // Changing output format can enable direct-to-drawable on last pass if formats now match
    renderTargetsNeedResize = true
  }

  private static func makeSamplers(_ device: MTLDevice) throws -> SamplerFilterArray<MTLSamplerState> {
    var samplers = [[MTLSamplerState?]](repeating: [MTLSamplerState?](repeating: nil,
                                                                      count: ShaderPassWrap.allCases.count),
                                        count: ShaderPassFilter.allCases.count)
    let sd = MTLSamplerDescriptor()
    for i in ShaderPassWrap.allCases {
      var label = ""
      switch i {
      case .border:
        if #available(macOS 10.15, iOS 11, *) {
          if device.supportsFamily(.apple1) {
            label = "clamp_to_zero"
            sd.sAddressMode = .clampToZero
            break
          }
        }
        if #available(macOS 10.12, iOS 14, *) {
          label = "clamp_to_border"
          sd.sAddressMode = .clampToBorderColor
        } else {
          label = "clamp_to_zero"
          sd.sAddressMode = .clampToZero
        }

      case .edge:
        label = "clamp_to_edge"
        sd.sAddressMode = .clampToEdge

      case .repeat:
        label = "repeat"
        sd.sAddressMode = .repeat

      case .mirroredRepeat:
        label = "mirrored_repeat"
        sd.sAddressMode = .mirrorRepeat
      }

      sd.tAddressMode = sd.sAddressMode
      sd.rAddressMode = sd.sAddressMode
      sd.minFilter = .linear
      sd.magFilter = .linear
      sd.label = "\(label) (linear)"
      if let ss = device.makeSamplerState(descriptor: sd) {
        samplers[.linear][i] = ss
      } else {
        throw InitError.invalidSamplerState
      }

      sd.minFilter = .nearest
      sd.magFilter = .nearest
      sd.label = label
      if let ss = device.makeSamplerState(descriptor: sd) {
        samplers[.nearest][i] = ss
      } else {
        throw InitError.invalidSamplerState
      }
    }

    // swiftlint:disable:next force_cast
    return samplers.map { $0.compactMap { $0 } } as! SamplerFilterArray<MTLSamplerState>
  }

  public var rotation: Float {
    get { _rotation }
    set {
      _rotation = newValue * 270

      uniformsNoRotate.projectionMatrix = .makeOrtho(left: 0, right: 1, top: 0, bottom: 1)

      let rot = simd_float4x4.makeRotated(z: (Float.pi * newValue) / 180.0)
      uniforms.projectionMatrix = rot * uniformsNoRotate.projectionMatrix
    }
  }

  /// Sets the default filtering mode when a shader pass leaves the value unspecified.
  ///
  /// - parameters:
  ///     - linear: `true` to use linear filtering
  public func setDefaultFilteringLinear(_ linear: Bool) {
    if linear {
      samplers[.unspecified] = samplers[.linear]
    } else {
      samplers[.unspecified] = samplers[.nearest]
    }
  }

  private func updateHistory() -> Bool {
    guard historyCount > 0 else { return true }

    if historyNeedsInit {
      return initHistory()
    } else {
      // shift history and move last texture into first position
      let tmp = historyTextures[historyCount]
      for k in (1 ... historyCount).reversed() {
        historyTextures[k] = historyTextures[k - 1]
      }
      historyTextures[0] = tmp
    }
    return true
  }

  /*
   * Take the raw visible game rect and turn it into a smaller rect
   * which is centered inside 'bounds' and has aspect ratio 'aspectSize'.
   * Currently we try to fill the window, but maybe someday we'll support fixed zooms.
   */
  private static func fitAspectRectIntoRect(aspectSize: CGSize, size: CGSize) -> CGRect {
    let wantAspect = aspectSize.width / aspectSize.height
    let viewAspect = size.width / size.height

    var minFactor: CGFloat
    var outRectSize: CGSize

    if viewAspect >= wantAspect {
      // Raw image is too wide (normal case), squish inwards
      minFactor = wantAspect / viewAspect
      outRectSize = .init(width: size.width * minFactor, height: size.height)
    } else {
      // Raw image is too tall, squish upwards
      minFactor = viewAspect / wantAspect
      outRectSize = .init(width: size.width, height: size.height * minFactor)
    }

    let outRect = CGRect(origin: .init(x: (size.width - outRectSize.width) / 2,
                                       y: (size.height - outRectSize.height) / 2),
                         size: outRectSize)

    // This is going into a Nearest Neighbor, so the edges should be on pixels!
    return outRect.integral
  }

  /// Where the final pass draws in the drawable, in pixels. `nil` fits `aspectSize` into the drawable, centred.
  /// Set it when the caller knows the picture's own rectangle, so the filtered picture lands exactly where the
  /// unfiltered one would.
  public var outputRect: CGRect? {
    didSet {
      if outputRect != oldValue { resize() }
    }
  }

  private func resize() {
    let bounds = outputRect?.integral ?? Self.fitAspectRectIntoRect(aspectSize: aspectSize, size: drawableSize)
    if outputBounds == bounds {
      return
    }

    outputBounds = bounds
    let size = outputBounds.size

    outputFrame.viewport = MTLViewport(originX: outputBounds.origin.x,
                                       originY: outputBounds.origin.y,
                                       width: size.width,
                                       height: size.height,
                                       znear: 0,
                                       zfar: 1)
    outputFrame.outputSize = .init(width: size.width, height: size.height)

    if hasShader {
      renderTargetsNeedResize = true
    }
  }

  public func setSourceRect(_ rect: CGRect, aspect: CGSize) {
    if sourceRect == rect, aspectSize == aspect {
      return
    }

    renderTargetsNeedResize = true
    sourceRect = rect
    aspectSize = aspect
    resize()
  }

  public var drawableSize: CGSize = .zero {
    didSet {
      if oldValue != drawableSize { resize() }
    }
  }

  /// A list of textures to be cleared before rendering begins.
  var _clearTextures = [MTLTexture]()

  static func clearTextureLayout(width: Int, height: Int, bytesPerPixel: Int,
                                 maxBufferLength: Int) -> (bytesPerRow: Int, bytesPerImage: Int)? {
    guard width > 0, height > 0, bytesPerPixel > 0, maxBufferLength > 0 else { return nil }
    let row = width.multipliedReportingOverflow(by: bytesPerPixel)
    guard !row.overflow else { return nil }
    let image = height.multipliedReportingOverflow(by: row.partialValue)
    guard !image.overflow, image.partialValue <= maxBufferLength else { return nil }
    return (row.partialValue, image.partialValue)
  }

  private func clearTexturesWithCommandBuffer(_ commandBuffer: MTLCommandBuffer) -> Bool {
    guard !_clearTextures.isEmpty else { return true }

    guard #available(macOS 10.15, *) else { return false }

    // Preflight every copy layout before requesting storage. Even valid texture
    // dimensions can require a clear buffer larger than the device permits.
    let maxBufferLength = device.maxBufferLength
    var layouts: [(texture: MTLTexture, bytesPerRow: Int, bytesPerImage: Int)] = []
    var sizeMax = 0
    for t in _clearTextures {
      guard let layout = Self.clearTextureLayout(width: t.width, height: t.height,
                                                 bytesPerPixel: t.pixelFormat.bytesPerPixel,
                                                 maxBufferLength: maxBufferLength) else { return false }
      layouts.append((t, layout.bytesPerRow, layout.bytesPerImage))
      sizeMax = max(sizeMax, layout.bytesPerImage)
    }

    // Allocate before opening an encoder, so allocation failure cannot leave
    // encoding in progress when the caller draws the fallback frame.
    guard let buf = device.makeBuffer(length: sizeMax, options: [.storageModePrivate]),
          let bce = commandBuffer.makeBlitCommandEncoder() else { return false }
    defer { bce.endEncoding() }
    bce.fill(buffer: buf, range: 0 ..< sizeMax, value: 0)

    // Use the cleared buffer to clear the destination texture.
    for layout in layouts {
      let t = layout.texture
      let sourceSize = MTLSize(width: t.width, height: t.height, depth: 1)
      bce.copy(from: buf, sourceOffset: 0, sourceBytesPerRow: layout.bytesPerRow, sourceBytesPerImage: layout.bytesPerImage, sourceSize: sourceSize,
               to: t, destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init())
    }
    _clearTextures.removeAll(keepingCapacity: true)
    return true
  }

  private func fetchNextHistoryTexture() -> MTLTexture? {
    precondition(historyCount > 0, "Current shader does not require history")

    // either no history, or we moved a texture of a different size in the front slot
    if historyTextures[0].size.x != Float(sourceRect.width) || historyTextures[0].size.y != Float(sourceRect.height) {
      let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                        width: Int(sourceRect.width),
                                                        height: Int(sourceRect.height),
                                                        mipmapped: false)
      td.storageMode = .private
      td.usage = [.shaderRead, .shaderWrite]
      guard initTexture(&historyTextures[0], withDescriptor: td) else { return nil }
    }

    return historyTextures[0].view
  }

  private func prepareNextFrame(sourceTexture: MTLTexture, commandBuffer: MTLCommandBuffer) {
    shaderFrameReady = false
    fallbackTexture = sourceTexture
    defer {
      if !shaderFrameReady {
        // A partial allocation must not survive into the next frame as a valid
        // target, or keep accumulating textures waiting to be cleared.
        _clearTextures.removeAll(keepingCapacity: true)
        for i in 0 ..< passCount {
          pass[i].renderTarget = .init()
          pass[i].feedbackTarget = .init()
        }
        if historyCount > 0 {
          for i in 0 ... historyCount { historyTextures[i] = .init() }
          historyNeedsInit = true
        }
        renderTargetsNeedResize = true
      }
    }
    // Validate before converting to Int or submitting any allocation/copy to Metal.
    guard Self.textureDimensions(sourceRect.size, limit: maxTextureDimension2D) != nil,
          sourceRect.origin.x.isFinite, sourceRect.origin.y.isFinite,
          sourceRect.origin.x >= 0, sourceRect.origin.y >= 0,
          sourceRect.maxX <= CGFloat(sourceTexture.width),
          sourceRect.maxY <= CGFloat(sourceTexture.height),
          Self.textureDimensions(CGSize(width: outputFrame.viewport.width,
                                        height: outputFrame.viewport.height), limit: maxTextureDimension2D) != nil,
          resizeRenderTargets(), updateHistory() else { return }
    frameCount += 1
    guard clearTexturesWithCommandBuffer(commandBuffer) else { return }

    if historyCount == 0 {
      // No need to copy, set the sourceTexture to Original / OriginalHistory0 semantic
      initTexture(&historyTextures[0], withTexture: sourceTexture)
    } else {
      guard let texture = fetchNextHistoryTexture() else { return }

      let orig = MTLOrigin(x: Int(sourceRect.origin.x), y: Int(sourceRect.origin.y), z: 0)
      let size = MTLSize(width: Int(sourceRect.width), height: Int(sourceRect.height), depth: 1)
      let zero = MTLOrigin()

      guard let bce = commandBuffer.makeBlitCommandEncoder() else { return }
      bce.copy(from: sourceTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: orig, sourceSize: size,
               to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: zero)
      bce.endEncoding()
    }
    shaderFrameReady = true
  }

  @discardableResult
  private func initTexture(_ t: inout Texture, withDescriptor td: MTLTextureDescriptor) -> Bool {
    guard let texture = device.makeTexture(descriptor: td) else { return false }
    initTexture(&t, withTexture: texture)
    return true
  }

  private func initTexture(_ t: inout Texture, withTexture tex: MTLTexture) {
    t.view = tex
    t.size = .init(width: tex.width, height: tex.height)
  }

  private func initHistory() -> Bool {
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                      width: Int(sourceRect.width),
                                                      height: Int(sourceRect.height),
                                                      mipmapped: false)
    td.storageMode = .private
    td.usage = [.shaderRead, .shaderWrite]

    for i in 0 ... historyCount {
      guard initTexture(&historyTextures[i], withDescriptor: td),
            let view = historyTextures[i].view else { return false }
      _clearTextures.append(view)
    }
    historyNeedsInit = false
    return true
  }

  private func renderTexture(_ texture: MTLTexture, renderCommandEncoder rce: MTLRenderCommandEncoder) {
    rce.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: BufferIndex.uniforms.rawValue)
    rce.setRenderPipelineState(pipelineState)
    rce.setFragmentSamplerState(samplers[.nearest][.edge], index: SamplerIndex.draw.rawValue)
    rce.setViewport(outputFrame.viewport)
    rce.setFragmentTexture(texture, index: TextureIndex.color.rawValue)
    rce.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
  }

  /// Draw the game region directly into the TV tube with its original nearest sampling.
  func renderPlainPicture(_ source: MTLTexture, rect: CGRect, flip: Bool, commandBuffer: MTLCommandBuffer,
                          descriptor: MTLRenderPassDescriptor) -> Bool {
    guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return false }
    if flip {
      encoder.setVertexBytes(&vertexFlipped, length: vertexSizeBytes, index: BufferIndex.positions.rawValue)
    } else {
      encoder.setVertexBytes(&vertex, length: vertexSizeBytes, index: BufferIndex.positions.rawValue)
    }
    var region = SIMD4(UInt32(rect.minX), UInt32(rect.minY), UInt32(rect.width), UInt32(rect.height))
    encoder.setFragmentBytes(&region, length: MemoryLayout.size(ofValue: region), index: 0)
    renderTexture(source, renderCommandEncoder: encoder)
    encoder.endEncoding()
    return true
  }

  /// - Parameter background: drawn unfiltered over the whole drawable before the final pass. The caller passes
  ///   the full frame when `sourceTexture` is only the picture cut out of it, so what the frame holds beside
  ///   the picture (its bars, and any on-screen messages or counters the core drew there) is kept.
  @discardableResult
  public func render(sourceTexture: MTLTexture,
                     commandBuffer: MTLCommandBuffer,
                     renderPassDescriptor rpd: MTLRenderPassDescriptor,
                     flipVertically: Bool = false,
                     background: MTLTexture? = nil,
                     requiresShader: Bool = false) -> Bool {
    renderOffscreenPasses(sourceTexture: sourceTexture, commandBuffer: commandBuffer)
    guard !requiresShader || shaderFrameReady else { return false }
    if let rce = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
      if let background {
        renderBackground(background, renderCommandEncoder: rce, flipVertically: flipVertically)
      }
      if !didLogOnce {
        #if DEBUG
        // Log a compact summary only once per load
        if UserDefaults.standard.object(forKey: "shader_debug_log_once") as? Bool ?? true {
          var missingTotals = [Int](repeating: 0, count: passCount)
          var missingDetail: [String] = []
          for i in 0 ..< passCount {
            var present: Set<Int> = []
            let expected = (i < expectedTextureBindingsPerPass.count) ? expectedTextureBindingsPerPass[i] : []
            if let texs = pass[i].bindings?.textures {
              for t in texs { present.insert(Int(t.binding)) }
            }
            var m = 0
            var names: [String] = []
            for (b, n) in expected {
              if !present.contains(Int(b)) { m += 1
                names.append(n)
              }
            }
            missingTotals[i] = m
            if m > 0 {
              missingDetail.append("p\(i): \(names.joined(separator: ","))")
            }
          }
          os_log("[Shaders] First render: drawable=%gx%g src=%dx%d fmt out=%d src=%d missing=%{public}@ details=%{public}@", log: .default, type: .info,
                 Double(outputFrame.outputSize.x), Double(outputFrame.outputSize.y), sourceTexture.width, sourceTexture.height,
                 outputColorPixelFormat.rawValue, sourceTexture.pixelFormat.rawValue, String(describing: missingTotals),
                 missingDetail.joined(separator: " | "))
        }
        #endif
        didLogOnce = true
      }
      renderFinalPass(withCommandEncoder: rce, flipVertically: flipVertically)
      rce.endEncoding()
      return true
    }
    return false
  }

  private func renderBackground(_ texture: MTLTexture, renderCommandEncoder rce: MTLRenderCommandEncoder,
                                flipVertically: Bool) {
    guard Self.textureDimensions(drawableSize, limit: maxTextureDimension2D) != nil else { return }
    if flipVertically {
      rce.setVertexBytes(&vertexFlipped, length: vertexSizeBytes, index: BufferIndex.positions.rawValue)
    } else {
      rce.setVertexBytes(&vertex, length: vertexSizeBytes, index: BufferIndex.positions.rawValue)
    }
    rce.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: BufferIndex.uniforms.rawValue)
    rce.setRenderPipelineState(pipelineState)
    rce.setFragmentSamplerState(samplers[.nearest][.edge], index: SamplerIndex.draw.rawValue)
    rce.setViewport(MTLViewport(originX: 0, originY: 0, width: drawableSize.width, height: drawableSize.height,
                                znear: 0, zfar: 1))
    rce.setFragmentTexture(texture, index: TextureIndex.color.rawValue)
    rce.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
  }

  public func renderOffscreenPasses(sourceTexture: MTLTexture, commandBuffer: MTLCommandBuffer) {
    prepareNextFrame(sourceTexture: sourceTexture, commandBuffer: commandBuffer)
    guard shaderFrameReady else { return }
    updateBuffersForPasses()

    guard hasShader, passCount > 0 else { return }

    // swap feedback render targets
    for i in 0 ..< passCount where pass[i].hasFeedback {
      (pass[i].renderTarget, pass[i].feedbackTarget) = (pass[i].feedbackTarget, pass[i].renderTarget)
    }

    let rpd = MTLRenderPassDescriptor()
    rpd.colorAttachments[0].loadAction = .dontCare
    rpd.colorAttachments[0].storeAction = .store
    let lassPassIsDirect = pass[lastPassIndex].renderTarget.view == nil
    let count = lassPassIsDirect ? passCount - 1 : passCount

    for i in 0 ..< count {
      rpd.colorAttachments[0].texture = pass[i].renderTarget.view
      guard let rce = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { continue }
      rce.setVertexBytes(&vertex, length: vertexSizeBytes, index: BufferIndex.positions.rawValue)
      rce.setViewport(pass[i].viewport)
      renderPassIndex(i, renderCommandEncoder: rce)
      rce.endEncoding()
    }
  }

  // MARK: - Debug helpers

  public var debugPassCount: Int { passCount }

  public func debugRenderPass(index: Int,
                              commandBuffer: MTLCommandBuffer,
                              renderPassDescriptor rpd: MTLRenderPassDescriptor) -> Bool {
    guard index >= 0 && index < passCount else { return false }
    guard let view = pass[index].renderTarget.view else { return false }
    guard let rce = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return false }
    renderTexture(view, renderCommandEncoder: rce)
    rce.endEncoding()
    return true
  }

  private func updateBuffersForPasses() {
    for i in 0 ..< passCount {
      pass[i].frameDirection = Int32(frameDirection)
      pass[i].frameCount = UInt32(frameCount)
      if pass[i].frameCountMod != 0 {
        pass[i].frameCount %= pass[i].frameCountMod
      }

      for j in 0 ..< Constants.maxConstantBuffers {
        let sem = pass[i].bindings!.buffers[j]

        guard
          sem.bindingVert != nil || sem.bindingFrag != nil,
          !sem.uniforms.isEmpty
        else { continue }

        if let buffer = pass[i].buffers[j] {
          let data = buffer.contents()
          for uniform in sem.uniforms {
            data.advanced(by: uniform.offset).copyMemory(from: uniform.data, byteCount: uniform.size)
          }
          #if os(macOS)
          if !deviceHasUnifiedMemory {
            buffer.didModifyRange(0 ..< buffer.length)
          }
          #endif
        }
      }
    }
  }

  // these fields are used as temporary storage when rendering each pass
  private var _renderTextures: [MTLTexture?] = .init(repeating: nil, count: Constants.maxShaderBindings)
  private var _renderSamplers: [MTLSamplerState?] = .init(repeating: nil, count: Constants.maxShaderBindings)
  private var _renderbOffsets: [Int] = .init(repeating: 0, count: Constants.maxConstantBuffers)

  private func renderPassIndex(_ i: Int, renderCommandEncoder rce: MTLRenderCommandEncoder) {
    defer {
      // clear references from temporary buffers
      for i in 0 ..< Constants.maxShaderBindings {
        _renderTextures[i] = nil
        _renderSamplers[i] = nil
      }
    }

    for bind in pass[i].bindings!.textures {
      let binding = Int(bind.binding)
      _renderTextures[binding] = bind.texture.load(as: MTLTexture?.self)
      _renderSamplers[binding] = samplers[bind.filter][bind.wrap]
    }

    #if DEBUG
    // Debug: force previous pass output at binding 0 (for passes > 0)
    if i > 0, UserDefaults.standard.bool(forKey: "shader_debug_force_prev_output_binding0") {
      if let prev = pass[i - 1].renderTarget.view {
        _renderTextures[0] = prev
        if _renderSamplers[0] == nil { _renderSamplers[0] = samplers[.nearest][.edge] }
      }
    }

    // Debug: targeted mapping of 'source' semantics to expected binding
    if UserDefaults.standard.bool(forKey: "shader_debug_map_source_semantics") {
      let expected = (i < expectedTextureBindingsPerPass.count) ? expectedTextureBindingsPerPass[i] : []
      var targetBindings: [Int] = []
      for (b, n) in expected {
        let lower = n.lowercased()
        if lower.contains("source") || (i == 0 && lower.contains("original")) {
          targetBindings.append(b)
        }
      }
      if !targetBindings.isEmpty {
        if i == 0 {
          if let src = historyTextures[0].view {
            for b in targetBindings {
              _renderTextures[b] = src
              if _renderSamplers[b] == nil { _renderSamplers[b] = samplers[.nearest][.edge] }
            }
          }
        } else {
          if let prev = pass[i - 1].renderTarget.view {
            for b in targetBindings {
              _renderTextures[b] = prev
              if _renderSamplers[b] == nil { _renderSamplers[b] = samplers[.nearest][.edge] }
            }
          }
        }
      }
    }
    #endif

    // Compatibility fallback: ensure binding 0 carries a valid source
    let compatPass0 = (UserDefaults.standard.object(forKey: "shader_compat_pass0_source_b0") as? Bool) ?? true
    let compatPrev = (UserDefaults.standard.object(forKey: "shader_compat_prev_output_b0") as? Bool) ?? true
    if _renderTextures[0] == nil {
      if i == 0, compatPass0 {
        if let src = historyTextures[0].view { _renderTextures[0] = src }
        if _renderSamplers[0] == nil { _renderSamplers[0] = samplers[.nearest][.edge] }
      } else if i > 0, compatPrev {
        if let prev = pass[i - 1].renderTarget.view { _renderTextures[0] = prev }
        if _renderSamplers[0] == nil { _renderSamplers[0] = samplers[.nearest][.edge] }
      }
    }

    // Substitute missing textures with a known pattern for stability
    var missing = 0
    for idx in 0 ..< Constants.maxShaderBindings {
      if _renderTextures[idx] == nil {
        _renderTextures[idx] = checkers
        missing += 1
      }
    }
//        if missing > 0 {
//            os_log("pass %d: substituted %d missing textures with checker", log: .default, type: .debug, i, missing)
//        }

    #if DEBUG
    // Debug: force binding 0 to checkerboard for pass 0 to validate sampling
    if i == 0, UserDefaults.standard.bool(forKey: "shader_debug_binding0_checker") {
      _renderTextures[0] = checkers
      os_log("pass %d: forced binding 0 to checkerboard", log: .default, type: .debug, i)
    }

    // Debug: force all textures to checker and patch size uniforms
    if UserDefaults.standard.bool(forKey: "shader_debug_force_all_checker") {
      for idx in 0 ..< Constants.maxShaderBindings { _renderTextures[idx] = checkers }
      let w = Float(checkers.width)
      let h = Float(checkers.height)
      let sizeVec: [Float] = [w, h, 1.0 / max(1, w), 1.0 / max(1, h)]
      for j in 0 ..< Constants.maxConstantBuffers {
        guard let buf = pass[i].buffers[j] else { continue }
        let dest = buf.contents()
        for uni in pass[i].bindings!.buffers[j].uniforms {
          if uni.size == MemoryLayout<Float>.stride * 4, uni.name.lowercased().contains("size") {
            sizeVec.withUnsafeBytes { src in
              dest.advanced(by: uni.offset).copyMemory(from: src.baseAddress!, byteCount: uni.size)
            }
          }
        }
      }
      os_log("pass %d: forced all bindings to checker and patched size uniforms", log: .default, type: .debug, i)
    }
    #endif

    // enqueue commands
    rce.setRenderPipelineState(pass[i].state!)
    rce.label = pass[i].state!.label

    rce.setVertexBuffers(pass[i].vBuffers, offsets: _renderbOffsets, range: 0 ..< Constants.maxConstantBuffers)
    rce.setFragmentBuffers(pass[i].fBuffers, offsets: _renderbOffsets, range: 0 ..< Constants.maxConstantBuffers)
    rce.setFragmentTextures(_renderTextures, range: 0 ..< Constants.maxShaderBindings)
    rce.setFragmentSamplerStates(_renderSamplers, range: 0 ..< Constants.maxShaderBindings)
    rce.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
  }

  public func renderFinalPass(withCommandEncoder rce: MTLRenderCommandEncoder, flipVertically: Bool) {
    guard outputFrame.viewport.originX.isFinite, outputFrame.viewport.originY.isFinite,
          Self.textureDimensions(CGSize(width: outputFrame.viewport.width,
                                        height: outputFrame.viewport.height), limit: maxTextureDimension2D) != nil else { return }
    rce.setViewport(outputFrame.viewport)
    if flipVertically {
      rce.setVertexBytes(&vertexFlipped, length: vertexSizeBytes, index: BufferIndex.positions.rawValue)
    } else {
      rce.setVertexBytes(&vertex, length: vertexSizeBytes, index: BufferIndex.positions.rawValue)
    }

    if !shaderFrameReady {
      guard let texture = fallbackTexture else { return }
      return renderTexture(texture, renderCommandEncoder: rce)
    }

    if !hasShader || passCount == 0 {
      guard let texture = historyTextures[0].view else { return }
      return renderTexture(texture, renderCommandEncoder: rce)
    }

    if let view = pass[lastPassIndex].renderTarget.view {
      return renderTexture(view, renderCommandEncoder: rce)
    } else {
      // last pass renders directly to the final render target
      return renderPassIndex(lastPassIndex, renderCommandEncoder: rce)
    }
  }

  // Metal's published 2D limits, queried without requiring newer SDK enum cases.
  // https://developer.apple.com/metal/capabilities/
  private var maxTextureDimension2D: Int {
    if #available(iOS 26, tvOS 26, macOS 26, *),
       let apple10 = MTLGPUFamily(rawValue: 1010), device.supportsFamily(apple10) { return 32768 }
    return device.supportsFamily(.apple3) || device.supportsFamily(.mac2) ? 16384 : 8192
  }

  // MARK: - Render target memory budget

  /// One pass's render target, as the preset asks for it.
  struct RenderTargetRequest: Equatable {
    var size: CGSize
    var bytesPerPixel: Int
    /// 0 when the pass draws straight into the output, 2 when it also keeps a feedback copy.
    var copies: Int
    /// False for the last pass (the output's own size) and for a pass the preset sizes in pixels.
    var canShrink: Bool

    func bytes(at size: CGSize) -> Double {
      Double(copies) * Double(bytesPerPixel) * Double(size.width) * Double(size.height)
    }
  }

  /// The most memory one chain's render targets and history may take. Starts at
  /// `renderTargetBudget(physicalMemory:)` for this device.
  var renderTargetBudget = FilterChain.renderTargetBudget(physicalMemory: ProcessInfo.processInfo.physicalMemory) {
    didSet {
      guard renderTargetBudget != oldValue else { return }
      renderTargetsNeedResize = true
      didLogBudgetShrink = false
    }
  }

  private var didLogBudgetShrink = false

  /// An eighth of the device's memory, between 256 MB and 2 GB: about 700 MB on a 6 GB iPad.
  static func renderTargetBudget(physicalMemory: UInt64) -> Int {
    let mib: UInt64 = 1_048_576
    return Int(min(max(physicalMemory / 8, 256 * mib), 2048 * mib))
  }

  /// The sizes to allocate so the chain stays inside `budget` bytes, or `nil` when it cannot.
  ///
  /// Presets size their passes as multiples of the source, and they were written for 240-line
  /// pictures. This app hands them the display-sized frame, so a "4x" pass on an iPad Pro asks for
  /// 10928 x 8192 pixels, and one bundled preset's targets add up to 3.8 GB: iOS killed the app for
  /// memory within a second of the game starting (2026-11-25). Every dimension was inside Metal's
  /// limit, so the per-texture check let it through.
  ///
  /// Over budget, the targets that may shrink are scaled by one common factor, which keeps the
  /// ratio between consecutive passes. `fixedBytes` (the history copies) and targets that may not
  /// shrink are counted but left alone.
  static func fitRenderTargets(_ requests: [RenderTargetRequest], fixedBytes: Double, budget: Double) -> [CGSize]? {
    var fixed = fixedBytes
    var shrinkable = 0.0
    for request in requests {
      if request.canShrink { shrinkable += request.bytes(at: request.size) } else { fixed += request.bytes(at: request.size) }
    }
    guard fixed.isFinite, shrinkable.isFinite, budget.isFinite else { return nil }
    if fixed + shrinkable <= budget { return requests.map(\.size) }
    guard fixed < budget, shrinkable > 0 else { return nil }
    let available = budget - fixed
    func sizes(at factor: Double) -> [CGSize] {
      requests.map { request in
        guard request.canShrink else { return request.size }
        return CGSize(
          width: max(1, (request.size.width * factor).rounded(.down)),
          height: max(1, (request.size.height * factor).rounded(.down))
        )
      }
    }
    // Bytes go with the square of the linear factor, and rounding down keeps the total under
    // budget, except where a dimension is held at one pixel. Then the others shrink further.
    var factor = (available / shrinkable).squareRoot()
    for _ in 0 ..< 64 {
      let fitted = sizes(at: factor)
      let total = zip(requests, fitted).reduce(0.0) { $0 + ($1.0.canShrink ? $1.0.bytes(at: $1.1) : 0) }
      if total <= available { return fitted }
      let canShrinkFurther = zip(requests, fitted).contains { $0.canShrink && ($1.width > 1 || $1.height > 1) }
      guard canShrinkFurther else { return nil }
      factor *= available / total
    }
    return nil
  }

  static func textureDimensions(_ size: CGSize, limit: Int) -> (width: Int, height: Int)? {
    guard size.width.isFinite, size.height.isFinite,
          size.width >= 1, size.height >= 1,
          size.width <= CGFloat(limit), size.height <= CGFloat(limit) else { return nil }
    return (Int(size.width), Int(size.height))
  }

  private func resizeRenderTargets() -> Bool {
    guard renderTargetsNeedResize else { return true }

    var sourceSize = sourceRect.size
    let viewportSize = CGSize(width: outputFrame.viewport.width, height: outputFrame.viewport.height)
    var requests: [RenderTargetRequest] = []
    // Preflight the entire chain before modifying targets or asking Metal to allocate.
    for i in 0 ..< passCount {
      let p = pass[i]
      let size = p.isScaled ? p.getOutputSize(viewport: viewportSize, source: sourceSize)
        : (i == lastPassIndex ? viewportSize : sourceSize)
      guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1 else { return false }
      let isLast = i == lastPassIndex
      let drawsToOutput = isLast && size == viewportSize && p.format == .bgra8Unorm && !p.hasFeedback
      requests.append(RenderTargetRequest(size: size, bytesPerPixel: p.format.bytesPerPixel,
                                          copies: drawsToOutput ? 0 : (p.hasFeedback ? 2 : 1),
                                          canShrink: !isLast && !p.hasAbsoluteSize))
      sourceSize = size
    }
    // History keeps `historyCount + 1` BGRA copies of the source.
    let historyBytes = historyCount > 0
      ? Double(historyCount + 1) * Double(sourceRect.width) * Double(sourceRect.height) * 4 : 0
    guard let sizes = Self.fitRenderTargets(requests, fixedBytes: historyBytes,
                                            budget: Double(renderTargetBudget)) else { return false }
    for (request, size) in zip(requests, sizes) {
      guard Self.textureDimensions(size, limit: maxTextureDimension2D) != nil else { return false }
      if size != request.size, !didLogBudgetShrink {
        didLogBudgetShrink = true
        os_log("[Shaders] render targets shrunk to fit %d MB (a pass asked for %d x %d, gets %d x %d)",
               log: .default, type: .info, renderTargetBudget / 1_048_576,
               Int(request.size.width), Int(request.size.height), Int(size.width), Int(size.height))
      }
    }

    for i in 0 ..< passCount {
      let pass = pass[i]
      let passSize = sizes[i]

      // Ensure per-pass viewport matches the render target size
      self.pass[i].viewport = MTLViewport(originX: 0,
                                          originY: 0,
                                          width: passSize.width,
                                          height: passSize.height,
                                          znear: 0,
                                          zfar: 1)

      // os_log("pass %d, render target size %0.0f x %0.0f", log: .default, type: .debug, i, passSize.width, passSize.height)

      let fmt = self.pass[i].format
      if let tex = self.pass[i].renderTarget.view,
         tex.width == Int(passSize.width),
         tex.height == Int(passSize.height),
         !self.pass[i].hasFeedback ||
         (self.pass[i].feedbackTarget.view?.width == tex.width &&
           self.pass[i].feedbackTarget.view?.height == tex.height) {
        os_log("pass %d: 🏎️🔥 skip resize, tex (w: %d, h: %d) == pass (w: %d, h: %d)",
               log: .default, type: .debug,
               i, tex.width, tex.height, Int(passSize.width), Int(passSize.height))
        let size = TextureSize(width: Int(passSize.width), height: Int(passSize.height))
        self.pass[i].renderTarget.size = size
        if self.pass[i].hasFeedback {
          self.pass[i].feedbackTarget.size = size
        }
        continue
      }

      let width = Int(passSize.width)
      let height = Int(passSize.height)
      // If last pass fully matches the output viewport and BGRA8, render directly to final target
      if i == lastPassIndex, passSize == viewportSize, fmt == .bgra8Unorm, !pass.hasFeedback {
        self.pass[i].renderTarget.size = .init(width: width, height: height)
        self.pass[i].renderTarget.view = nil
      } else {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt,
                                                          width: width,
                                                          height: height,
                                                          mipmapped: false)
        td.storageMode = .private
        td.usage = [.shaderRead, .renderTarget]
        td.resourceOptions = .storageModePrivate
        td.allowGPUOptimizedContents = true
        guard initTexture(&self.pass[i].renderTarget, withDescriptor: td) else { return false }
        // textures should be cleared before first use
        if let view = self.pass[i].renderTarget.view { _clearTextures.append(view) }

        let label = String(format: "Pass %02d Output", i)
        self.pass[i].renderTarget.view?.label = label
        if self.pass[i].hasFeedback {
          guard initTexture(&self.pass[i].feedbackTarget, withDescriptor: td) else { return false }
          self.pass[i].feedbackTarget.view?.label = label
          if let fb = self.pass[i].feedbackTarget.view { _clearTextures.append(fb) }
        }
      }
    }

    renderTargetsNeedResize = false
    return true
  }

  private func freeShaderResources() {
    pass = .init(repeating: .init(), count: Constants.maxShaderPasses)
    luts = .init(repeating: .init(), count: Constants.maxTextures)
    historyTextures = .init(repeating: .init(), count: Constants.maxFrameHistory + 1)

    parameters = .init(repeating: 0, count: Constants.maxParameters)
    parametersMap = [:]
    parametersCount = 0

    historyCount = 0
    passCount = 0
    lastPassIndex = 0
    hasShader = false
    shaderFrameReady = false
    fallbackTexture = nil
  }

  public func setCompiledShader(_ container: CompiledShaderContainer, textures: [String: MTLTexture] = [:]) throws {
    freeShaderResources()

    _ = CACurrentMediaTime()

    let ss = container.shader

    passCount = ss.passes.count
    lastPassIndex = passCount - 1

    parametersCount = ss.parameters.count
    parametersMap = .init(uniqueKeysWithValues: ss.parameters.enumerated().map { index, param in (param.name, index) })
    parameters = .init(ss.parameters.map { ($0.initial as NSDecimalNumber).floatValue })

    let texStride = MemoryLayout<Texture>.stride
    let texViewOffset = MemoryLayout<Texture>.offset(of: \.view)!
    let texSizeOffset = MemoryLayout<Texture>.offset(of: \.size)!

    // Determine required frame history from usage to avoid under-allocation by containers missing historyCount metadata
    var requiredHistory = 0
    for pass in ss.passes {
      for t in pass.textures where t.semantic == .originalHistory {
        let needed = Int(t.index) + 1
        if needed > requiredHistory { requiredHistory = needed }
      }
    }

    // Prepare expected texture bindings map for diagnostics
    expectedTextureBindingsPerPass = Array(repeating: [], count: passCount)

    for passNumber in 0 ..< passCount {
      let sem = ShaderPassSemantics()

      withUnsafePointer(to: &historyTextures[0]) {
        let p = UnsafeRawPointer($0)
        sem.addTexture(p.advanced(by: texViewOffset),
                       size: p.advanced(by: texSizeOffset),
                       semantic: .original)

        sem.addTexture(p.advanced(by: texViewOffset), stride: texStride,
                       size: p.advanced(by: texSizeOffset), stride: texStride,
                       semantic: .originalHistory)

        if passNumber == 0 {
          // The source texture for first pass is the original input texture
          sem.addTexture(p.advanced(by: texViewOffset),
                         size: p.advanced(by: texSizeOffset),
                         semantic: .source)
        }
      }

      if passNumber > 0 {
        // The source texture for passes 1..<n is the output of the previous pass
        withUnsafePointer(to: &pass[passNumber - 1].renderTarget) {
          let p = UnsafeRawPointer($0)
          sem.addTexture(p.advanced(by: texViewOffset),
                         size: p.advanced(by: texSizeOffset),
                         semantic: .source)
        }
      }

      withUnsafePointer(to: &pass[0]) {
        let p = UnsafeRawPointer($0)

        let rt = p.advanced(by: MemoryLayout<Pass>.offset(of: \.renderTarget)!)
        sem.addTexture(rt.advanced(by: texViewOffset), stride: MemoryLayout<Pass>.stride,
                       size: rt.advanced(by: texSizeOffset), stride: MemoryLayout<Pass>.stride,
                       semantic: .passOutput)

        let ft = p.advanced(by: MemoryLayout<Pass>.offset(of: \.feedbackTarget)!)
        sem.addTexture(ft.advanced(by: texViewOffset), stride: MemoryLayout<Pass>.stride,
                       size: ft.advanced(by: texSizeOffset), stride: MemoryLayout<Pass>.stride,
                       semantic: .passFeedback)
      }

      withUnsafePointer(to: &luts[0]) {
        let p = UnsafeRawPointer($0)
        sem.addTexture(p.advanced(by: texViewOffset), stride: texStride,
                       size: p.advanced(by: texSizeOffset), stride: texStride,
                       semantic: .user)
      }

      if passNumber == lastPassIndex {
        withUnsafePointer(to: &uniforms.projectionMatrix) {
          sem.addUniformData(UnsafeRawPointer($0), semantic: .mvp)
        }
      } else {
        withUnsafePointer(to: &uniformsNoRotate.projectionMatrix) {
          sem.addUniformData(UnsafeRawPointer($0), semantic: .mvp)
        }
      }

      withUnsafePointer(to: &pass[passNumber]) {
        let p = UnsafeRawPointer($0)
        sem.addUniformData(p.advanced(by: MemoryLayout<Pass>.offset(of: \.renderTarget.size)!), semantic: .outputSize)
        sem.addUniformData(p.advanced(by: MemoryLayout<Pass>.offset(of: \.frameCount)!), semantic: .frameCount)
        sem.addUniformData(p.advanced(by: MemoryLayout<Pass>.offset(of: \.frameDirection)!), semantic: .frameDirection)
      }

      withUnsafePointer(to: &outputFrame.outputSize) {
        sem.addUniformData(UnsafeRawPointer($0), semantic: .finalViewportSize)
      }

      for i in 0 ..< parametersCount {
        withUnsafePointer(to: &parameters[i]) {
          sem.addUniformData(UnsafeRawPointer($0), forParameterAt: i)
        }
      }

      let bindings = ShaderPassBindings()
      let pass = ss.passes[passNumber]
      // Capture expected bindings for diagnostics (binding index and semantic name)
      expectedTextureBindingsPerPass[passNumber] = pass.textures.map { (Int($0.binding), $0.name) }
      updateBindings(passBindings: bindings,
                     forPassNumber: passNumber,
                     passSemantics: sem,
                     pass: pass)
      self.pass[passNumber].bindings = bindings
      self.pass[passNumber].format = .init(pass.format)
      #if DEBUG
      // Debug: force all pass formats to BGRA8Unorm
      if UserDefaults.standard.bool(forKey: "shader_debug_force_bgra8") {
        self.pass[passNumber].format = .bgra8Unorm
      }
      #endif
      self.pass[passNumber].frameCountMod = UInt32(pass.frameCountMod)

      // update scaling
      self.pass[passNumber].scaleX = .init(pass.scaleX)
      self.pass[passNumber].scaleY = .init(pass.scaleY)

      let vd = MTLVertexDescriptor()
      if let attr = vd.attributes[VertexAttribute.position.rawValue] {
        attr.offset = MemoryLayout<Vertex>.offset(of: \.position)!
        attr.format = .float4
        attr.bufferIndex = BufferIndex.positions.rawValue
      }
      if let attr = vd.attributes[VertexAttribute.texCoord.rawValue] {
        attr.offset = MemoryLayout<Vertex>.offset(of: \.texCoord)!
        attr.format = .float2
        attr.bufferIndex = BufferIndex.positions.rawValue
      }
      if let l = vd.layouts[BufferIndex.positions.rawValue] {
        l.stride = MemoryLayout<Vertex>.stride
      }

      let psd = MTLRenderPipelineDescriptor()
      if let alias = pass.alias {
        psd.label = "pass \(passNumber) (\(alias))"
      } else {
        psd.label = "pass \(passNumber)"
      }

      if let ca = psd.colorAttachments[0] {
        ca.pixelFormat = self.pass[passNumber].format
        ca.isBlendingEnabled = false
        ca.sourceAlphaBlendFactor = .sourceAlpha
        ca.sourceRGBBlendFactor = .sourceAlpha
        ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
      }

      // psd.sampleCount = 1
      psd.vertexDescriptor = vd

      let options = MTLCompileOptions()
      options.languageVersion = try MTLLanguageVersion(ss.languageVersion)
      do {
        let lib = try device.makeLibrary(source: pass.vertexSource, options: options)
        psd.vertexFunction = lib.makeFunction(name: "main0")
      }

      do {
        let lib = try device.makeLibrary(source: pass.fragmentSource, options: options)
        psd.fragmentFunction = lib.makeFunction(name: "main0")
      }

      self.pass[passNumber].state = try device.makeRenderPipelineState(descriptor: psd)

      for j in 0 ..< Constants.maxConstantBuffers {
        let sem = self.pass[passNumber].bindings!.buffers[j]

        let size = sem.size
        guard size > 0 else { continue }
        #if os(macOS)
        let opts: MTLResourceOptions = deviceHasUnifiedMemory ? .storageModeShared : .storageModeManaged
        #else
        let opts: MTLResourceOptions = .storageModeShared
        #endif
        let buf = device.makeBuffer(length: size, options: opts)
        self.pass[passNumber].buffers[j] = buf

        if let binding = sem.bindingVert {
          self.pass[passNumber].vBuffers[binding] = buf
        }
        if let binding = sem.bindingFrag {
          self.pass[passNumber].fBuffers[binding] = buf
        }
      }
    }

    // finalise remaining state
    historyCount = max(ss.historyCount, requiredHistory)
    for pass in ss.passes {
      self.pass[pass.index].hasFeedback = pass.isFeedback
    }

//        let end = CACurrentMediaTime() - start
//        os_log("Shader load completed in %{xcode:interval}f seconds", log: .default, type: .debug, end)

    loadLuts(container, textures: textures)
    hasShader = true
    renderTargetsNeedResize = true
    historyNeedsInit = true

    if historyCount > 0, historyTextures.count < (historyCount + 1) {
      historyTextures = .init(repeating: .init(), count: Constants.maxFrameHistory + 1)
    }

    if !didLogOnce {
      #if DEBUG
      if UserDefaults.standard.object(forKey: "shader_debug_log_once") as? Bool ?? true {
        let lutsCount = container.shader.luts.count
        os_log("[Shaders] Loaded: passes=%d history=%d luts=%d", log: .default, type: .info, passCount, historyCount, lutsCount)
      }
      #endif
    }
  }

  private func loadLuts(_ cc: CompiledShaderContainer, textures: [String: MTLTexture]) {
    let opts: [MTKTextureLoader.Option: Any] = [
      .generateMipmaps: false,
      .allocateMipmaps: false,
      .SRGB: false,
      .textureStorageMode: MTLStorageMode.private.rawValue
    ]

    let images = cc.shader.luts

    var i = 0
    for lut in images {
      if let texture = textures[lut.name] {
        initTexture(&luts[i], withTexture: texture)
        i += 1
        continue
      }
      let t: MTLTexture
      do {
        let data = try cc.getLUTByName(lut.name)
        if let cgImg = CGContext.makeForTexture(data: data)?.makeImage() {
          t = try loader.newTexture(cgImage: cgImg, options: opts)
        } else {
          t = checkers
        }
      } catch {
        os_log("Unable to load LUT texture, using default. Path '%{public}@: %{public}@", log: .default, type: .error,
               lut.url.absoluteString, error.localizedDescription)
        t = checkers
      }
      initTexture(&luts[i], withTexture: t)
      i += 1
    }
  }

  func updateBindings(passBindings: ShaderPassBindings, forPassNumber passNumber: Int, passSemantics: ShaderPassSemantics, pass: Compiled.ShaderPass) {
    func addUniforms(bufferIndex: Int) {
      let desc = pass.buffers[bufferIndex]
      guard desc.size > 0 else { return }

      let bind = passBindings.buffers[bufferIndex]
      bind.bindingVert = desc.bindingVert
      bind.bindingFrag = desc.bindingFrag
      bind.size = (desc.size + 0xF) & ~0xF // round up to nearest 16 bytes

      for u in desc.uniforms {
        switch u.semantic {
        case .floatParameter:
          guard let param = passSemantics.parameter(at: u.index!)
          else { fatalError("Unable to find parameter at index \(u.index!)") }
          bind.addUniformData(param.data,
                              size: u.size,
                              offset: u.offset,
                              name: u.name)

        case .mvp, .outputSize, .finalViewportSize, .frameCount, .frameDirection:
          bind.addUniformData(passSemantics.uniforms[u.semantic]!.data,
                              size: u.size,
                              offset: u.offset,
                              name: u.name)

        case .originalSize, .sourceSize, .originalHistorySize, .passOutputSize, .passFeedbackSize, .userSize:
          let tex = passSemantics.textureUniforms[u.semantic]!

          bind.addUniformData(tex.size.advanced(by: u.index! * tex.stride),
                              size: u.size,
                              offset: u.offset,
                              name: u.name)
        }
      }
    }

    // UBO
    addUniforms(bufferIndex: 0)
    // Push
    addUniforms(bufferIndex: 1)

    for t in pass.textures {
      let tex = passSemantics.textures[t.semantic]!
      let bind = passBindings.addTexture(tex.texture.advanced(by: t.index * tex.stride),
                                         binding: t.binding,
                                         name: t.name)
      bind.wrap = .init(t.wrap)
      bind.filter = .init(t.filter)
    }
  }

  public func setValue(_ value: CGFloat, forParameterName name: String) {
    if let index = parametersMap[name] {
      parameters[index] = Float(value)
    }
  }

  public func setValue(_ value: CGFloat, forParameterIndex index: Int) {
    if case 0 ..< parametersCount = index {
      parameters[index] = Float(value)
    }
  }

  public func getValue(forParameterIndex index: Int) -> CGFloat {
    if case 0 ..< parametersCount = index {
      return CGFloat(parameters[index])
    }
    return 0
  }

  typealias SamplerWrapArray<Element> = [Element]
  typealias SamplerFilterArray<Element> = [SamplerWrapArray<Element>]
}

extension FilterChain.SamplerWrapArray {
  subscript(x: ShaderPassWrap) -> Element {
    get { self[x.rawValue] }
    set { self[x.rawValue] = newValue }
  }
}

extension FilterChain.SamplerFilterArray {
  subscript(x: ShaderPassFilter) -> Element {
    get { self[x.rawValue] }
    set { self[x.rawValue] = newValue }
  }
}

// MARK: - Types shared between Metal shaders and Swift

extension FilterChain {
  enum BufferIndex: Int {
    case uniforms = 1
    case positions = 4
  }

  enum VertexAttribute: Int {
    case position = 0
    case texCoord = 1
  }

  enum TextureIndex: Int {
    case color = 0
  }

  enum SamplerIndex: Int {
    case draw = 0
  }

  @frozen @usableFromInline struct Vertex {
    let position: simd_float4
    let texCoord: simd_float2
  }

  @frozen @usableFromInline struct Uniforms {
    static let empty: Uniforms = .init(projectionMatrix: simd_float4x4(), outputSize: simd_float2(), time: 0)

    var projectionMatrix: simd_float4x4
    var outputSize: simd_float2
    var time: simd_float1
  }
}

private typealias TextureSize = SIMD4<Float>

extension TextureSize {
  static let zero: Self = .init(x: 0, y: 0, z: 0, w: 0)

  init(width w: Int, height h: Int) {
    self.init(width: CGFloat(w), height: CGFloat(h))
  }

  init(width w: CGFloat, height h: CGFloat) {
    let width = Float(w)
    let height = Float(h)
    self = .init(x: width, y: height, z: 1.0 / width, w: 1.0 / height)
  }
}

private struct Texture {
  var view: MTLTexture?
  var size: TextureSize = .zero
}

public enum MTLLangageVersionError: LocalizedError {
  case versionUnavailable

  public var errorDescription: String? {
    switch self {
    case .versionUnavailable:
      return "The specified Metal version is unavailable for this OS or version of OpenEmuShaders"
    }
  }
}

extension MTLLanguageVersion {
  init(_ languageVersion: Compiled.LanguageVersion) throws {
    switch languageVersion {
    case .version2_4:
      if #available(macOS 12.0, iOS 15.0, *) {
        self = .version2_4
      } else {
        throw MTLLangageVersionError.versionUnavailable
      }
    case .version2_3:
      if #available(macOS 11.0, iOS 14.0, *) {
        self = .version2_3
      } else {
        throw MTLLangageVersionError.versionUnavailable
      }
    case .version2_2:
      if #available(macOS 10.15, iOS 13.0, *) {
        self = .version2_2
      } else {
        throw MTLLangageVersionError.versionUnavailable
      }
    case .version2_1:
      self = .version2_1
    }
  }
}

extension MTLPixelFormat {
  // swiftlint:disable cyclomatic_complexity
  init(_ pixelFormat: Compiled.PixelFormat) {
    switch pixelFormat {
    case .r8Unorm:
      self = .r8Unorm
    case .r8Uint:
      self = .r8Uint
    case .r8Sint:
      self = .r8Sint
    case .rg8Unorm:
      self = .rg8Unorm
    case .rg8Uint:
      self = .rg8Uint
    case .rg8Sint:
      self = .rg8Sint
    case .rgba8Unorm:
      self = .rgba8Unorm
    case .rgba8Uint:
      self = .rgba8Uint
    case .rgba8Sint:
      self = .rgba8Sint
    case .rgba8Unorm_srgb:
      self = .rgba8Unorm_srgb
    case .rgb10a2Unorm:
      self = .rgb10a2Unorm
    case .rgb10a2Uint:
      self = .rgb10a2Uint
    case .r16Uint:
      self = .r16Uint
    case .r16Sint:
      self = .r16Sint
    case .r16Float:
      self = .r16Float
    case .rg16Uint:
      self = .rg16Uint
    case .rg16Sint:
      self = .rg16Sint
    case .rg16Float:
      self = .rg16Float
    case .rgba16Uint:
      self = .rgba16Uint
    case .rgba16Sint:
      self = .rgba16Sint
    case .rgba16Float:
      self = .rgba16Float
    case .r32Uint:
      self = .r32Uint
    case .r32Sint:
      self = .r32Sint
    case .r32Float:
      self = .r32Float
    case .rg32Uint:
      self = .rg32Uint
    case .rg32Sint:
      self = .rg32Sint
    case .rg32Float:
      self = .rg32Float
    case .rgba32Uint:
      self = .rgba32Uint
    case .rgba32Sint:
      self = .rgba32Sint
    case .rgba32Float:
      self = .rgba32Float
    case .bgra8Unorm_srgb:
      self = .bgra8Unorm_srgb
    case .bgra8Unorm:
      self = .bgra8Unorm
    }
  }

  /// Returns the number of bytes per pixel for the given format; otherwise, 0 if the format is not supported
  var bytesPerPixel: Int {
    switch self {
    case .a8Unorm, .r8Unorm, .r8Unorm_srgb, .r8Snorm, .r8Uint, .r8Sint:
      return 1

    case .r16Unorm, .r16Snorm, .r16Uint, .r16Sint, .r16Float:
      return 2

    case .rg8Unorm, .rg8Unorm_srgb, .rg8Snorm, .rg8Uint, .rg8Sint, .b5g6r5Unorm, .a1bgr5Unorm, .abgr4Unorm,
         .bgr5A1Unorm:
      return 2

    case .r32Uint, .r32Sint, .r32Float, .rg16Unorm, .rg16Snorm, .rg16Uint, .rg16Sint, .rg16Float, .rgba8Unorm,
         .rgba8Unorm_srgb, .rgba8Snorm, .rgba8Uint, .rgba8Sint, .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm,
         .rgb10a2Uint, .rg11b10Float, .rgb9e5Float, .bgr10a2Unorm, .bgr10_xr, .bgr10_xr_srgb:
      return 4

    case .rg32Uint, .rg32Sint, .rg32Float, .rgba16Unorm, .rgba16Snorm, .rgba16Uint, .rgba16Sint, .rgba16Float,
         .bgra10_xr, .bgra10_xr_srgb:
      return 8

    case .rgba32Uint, .rgba32Sint, .rgba32Float:
      return 16

    case .invalid:
      return 0
    default:
      return 0
    }
  }
}

extension CGContext {
  /// Returns a context using the dimensions and contents from the image identified by the data.
  /// The context data format is compatible with BGRA8
  /// - Parameter data: The data of the source image.
  /// - Returns: a new ``CGContext`` with dimensions and contents matching the source image.
  static func makeForTexture(data: Data) -> CGContext? {
    guard
      let src = CGImageSourceCreateWithData(data as CFData, nil),
      let img = CGImageSourceCreateImageAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil)
    else { return nil }

    guard let context = CGContext(data: nil,
                                  width: img.width, height: img.height,
                                  bitsPerComponent: 8, bytesPerRow: img.width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { return nil }

    context.interpolationQuality = .none
    context.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))

    return context
  }
}
