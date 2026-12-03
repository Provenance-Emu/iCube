// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Metal
import PVSlangRuntime
import SkinKitBezels
import XCTest
@testable import iCube

@MainActor
final class MetalOutputBaselineTests: XCTestCase {
  private func texture(_ device: MTLDevice, width: Int, height: Int) throws -> MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = [.shaderRead, .renderTarget]
    return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
  }

  private func source(_ device: MTLDevice) throws -> MTLTexture {
    let texture = try texture(device, width: 32, height: 24)
    var bytes: [UInt8] = []
    for y in 0 ..< texture.height {
      for x in 0 ..< texture.width {
        bytes += [UInt8(x * 7), UInt8(y * 9), UInt8((x ^ y) * 8), 255]
      }
    }
    bytes.withUnsafeBytes {
      texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0,
                      withBytes: $0.baseAddress!, bytesPerRow: texture.width * 4)
    }
    return texture
  }

  private func pixels(_ texture: MTLTexture) -> Data {
    var bytes = Data(count: texture.width * texture.height * 4)
    bytes.withUnsafeMutableBytes {
      texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                       from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return bytes
  }

  private func capture(_ name: String, target: MTLTexture, buffer: MTLCommandBuffer) throws -> Data {
    buffer.commit()
    buffer.waitUntilCompleted()
    if let error = buffer.error { throw error }
    XCTAssertEqual(buffer.status, .completed)
    let data = pixels(target)
    XCTAssertGreaterThan(Set(data).count, 16)
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.data")
    attachment.name = "\(name)-\(target.width)x\(target.height).bgra"
    attachment.lifetime = .keepAlways
    add(attachment)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    print("iCube Metal baseline \(attachment.name ?? name) \(digest)")
    let referenceURL = try XCTUnwrap(Bundle(for: Self.self).url(
      forResource: "\(name)-\(target.width)x\(target.height)", withExtension: "bgra", subdirectory: "MetalOutput"
    ))
    let expected = try Data(contentsOf: referenceURL)
    guard data.count == expected.count else {
      XCTFail("Unexpected byte count for \(name): \(data.count), expected \(expected.count)")
      return data
    }
    if data != expected {
      if name == "plain" {
        XCTFail("Plain picture copy changed, SHA-256 \(digest)")
      } else {
        // GPU shader arithmetic may round differently. CI also compares every byte on the reference GPU.
        let errors = zip(data, expected).map { abs(Int($0.0) - Int($0.1)) }
        XCTAssertLessThanOrEqual(errors.reduce(0, +), errors.count, "Mean channel error exceeds one level for \(name)")
        XCTAssertLessThanOrEqual(errors.filter { $0 > 4 }.count, errors.count / 1000, "Too many differing channels for \(name)")
      }
    }
    return data
  }

  private func pass(_ target: MTLTexture) -> MTLRenderPassDescriptor {
    let descriptor = MTLRenderPassDescriptor()
    descriptor.colorAttachments[0].texture = target
    descriptor.colorAttachments[0].loadAction = .clear
    descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    descriptor.colorAttachments[0].storeAction = .store
    return descriptor
  }

  func testPlainMultipassAndResize() throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let queue = try XCTUnwrap(device.makeCommandQueue())
    let game = try source(device)
    let rect = CGRect(x: 0, y: 0, width: game.width, height: game.height)
    let plain = try MetalPictureCompositor(device: device, pixelFormat: .bgra8Unorm)
    let target = try texture(device, width: game.width, height: game.height)
    let buffer = try XCTUnwrap(queue.makeCommandBuffer())
    XCTAssertTrue(plain.render(game, sourceRect: rect, destination: rect, commandBuffer: buffer, renderPassDescriptor: pass(target)))
    let plainPixels = try capture("plain", target: target, buffer: buffer)
    XCTAssertEqual(plainPixels, pixels(game))

    let chain = try FilterChain(device: device)
    let url = try XCTUnwrap(Bundle.main.url(forResource: "dual_filter_2_pass", withExtension: "oecompiledshader",
                                            subdirectory: "compiled_shaders/blurs"))
    let container = try ZipCompiledShaderContainer.Decoder(url: url)
    defer { container.removeExtractedFiles() }
    XCTAssertGreaterThan(container.shader.passes.count, 1)
    try chain.setCompiledShader(container)
    chain.setOutputPixelFormat(.bgra8Unorm)
    chain.setSourceRect(rect, aspect: rect.size)
    for (name, width, height) in [("multipass", 32, 24), ("resized", 80, 48)] {
      let output = try texture(device, width: width, height: height)
      chain.drawableSize = CGSize(width: width, height: height)
      let command = try XCTUnwrap(queue.makeCommandBuffer())
      XCTAssertTrue(chain.render(sourceTexture: game, commandBuffer: command, renderPassDescriptor: pass(output), requireCompleteFrame: true))
      let bytes = try capture(name, target: output, buffer: command)
      if name == "multipass" { XCTAssertNotEqual(bytes, plainPixels) }
    }
  }

  func testRoomLightChangesPixelsOutsideTheGamePicture() async throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let queue = try XCTUnwrap(device.makeCommandQueue())
    let game = try source(device)
    let cabinet = try XCTUnwrap(TVBezelCatalog.bundled.first { $0.id == "studio-monitor" })
    let target = try texture(device, width: 320, height: 180)
    let renderer = GameplayBezelRenderer()

    func draw(lightsRoom: Bool) async throws -> (Data, CGRect) {
      let ready = expectation(description: "Studio Monitor lighting \(lightsRoom)")
      let request = GameplayBezelRenderer.Request(bezel: cabinet, canvas: TVBezelArtwork.canvas,
                                                  viewport: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                  surfaceAspect: 16.0 / 9.0, pixelWidth: 640, shape: .standard,
                                                  lightsRoom: lightsRoom, flatGlass: true)
      XCTAssertTrue(renderer.update(request, redrawImmediately: false) { ready.fulfill() })
      await fulfillment(of: [ready], timeout: 15)
      let buffer = try XCTUnwrap(queue.makeCommandBuffer())
      XCTAssertTrue(renderer.render(game: game, sourceRect: CGRect(x: 0, y: 0, width: game.width, height: game.height),
                                    target: target, pictureFilter: nil, commandBuffer: buffer, flip: false))
      let picture = try XCTUnwrap(renderer.pictureInViewport(encodedOn: buffer))
      buffer.commit()
      buffer.waitUntilCompleted()
      XCTAssertEqual(buffer.status, .completed)
      return (pixels(target), picture)
    }

    let (unlit, picture) = try await draw(lightsRoom: false)
    let (lit, litPicture) = try await draw(lightsRoom: true)
    XCTAssertEqual(picture, litPicture)
    var changed = 0
    for y in 0 ..< target.height {
      for x in 0 ..< target.width {
        let center = CGPoint(x: (CGFloat(x) + 0.5) / CGFloat(target.width), y: (CGFloat(y) + 0.5) / CGFloat(target.height))
        guard !picture.contains(center) else { continue }
        let offset = (y * target.width + x) * 4
        if unlit[offset ..< offset + 3] != lit[offset ..< offset + 3] { changed += 1 }
      }
    }
    XCTAssertGreaterThan(changed, 0, "Room Light must change the cabinet outside the game picture")
  }

  func testCabinetComposite() async throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let queue = try XCTUnwrap(device.makeCommandQueue())
    let game = try source(device)
    let cabinet = try XCTUnwrap(TVBezelCatalog.bundled.first { $0.id == "vga-monitor" })
    let renderer = GameplayBezelRenderer()
    let ready = expectation(description: "Cabinet loaded")
    renderer.didFail = { _ in XCTFail("Cabinet failed to load")
      ready.fulfill()
    }
    let request = GameplayBezelRenderer.Request(bezel: cabinet, canvas: TVBezelArtwork.canvas,
                                                viewport: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                surfaceAspect: 16.0 / 9.0, pixelWidth: 640, shape: .standard,
                                                lightsRoom: false, flatGlass: true, screenEffect: .none)
    XCTAssertTrue(renderer.update(request, redrawImmediately: false) { ready.fulfill() })
    await fulfillment(of: [ready], timeout: 15)
    let target = try texture(device, width: 320, height: 180)
    let buffer = try XCTUnwrap(queue.makeCommandBuffer())
    XCTAssertTrue(renderer.render(game: game, sourceRect: CGRect(x: 0, y: 0, width: game.width, height: game.height),
                                  target: target, pictureFilter: nil, commandBuffer: buffer, flip: false))
    let aperture = try XCTUnwrap(renderer.pictureInViewport(encodedOn: buffer))
    XCTAssertGreaterThan(aperture.width, 0)
    XCTAssertLessThan(aperture.width, 1)
    _ = try capture("vga-monitor", target: target, buffer: buffer)
  }
}
