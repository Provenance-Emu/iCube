// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Metal
import PVSlangRuntime
import XCTest
@testable import iCube

/// Exercises the shared Metal runtime with a shader preset from the shipping app bundle.
final class ShaderPipelineTests: XCTestCase {
  func testFilterChainStarts() throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    XCTAssertNoThrow(try FilterChain(device: device))
  }

  func testABundledPresetLoadsIntoTheChain() throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let chain = try FilterChain(device: device)
    let preset = try XCTUnwrap(Bundle.main.url(
      forResource: "gameboy-advance-dot-matrix", withExtension: "oecompiledshader",
      subdirectory: "compiled_shaders/handheld"))
    let container = try ZipCompiledShaderContainer.Decoder(url: preset)
    defer { container.removeExtractedFiles() }
    XCTAssertNoThrow(try chain.setCompiledShader(container))
  }
}
