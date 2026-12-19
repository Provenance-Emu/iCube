// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import PVSlangRuntime
import SkinKitBezels

/// Keep the original LUT provider and full-resolution picture. Only the three lighting
/// intermediates use successively smaller targets. Unknown preset layouts run unchanged.
struct RoomLightPreset: CompiledShaderContainer {
  static let fullSizeKey = "icube.fullSizeRoomLight"
  let base: CompiledShaderContainer
  let shader: Compiled.Shader

  func getLUTByName(_ name: String) throws -> Data { try base.getLUTByName(name) }

  init?(base: CompiledShaderContainer, scene: TVBezelScene) {
    guard scene.presetID == TVBezelShader.ambientID || scene.presetID == GameplayBezelRenderer.plainRoomLightID,
          let ratio = TVBezelRoomLightPasses.tubeOverScene(scene),
          let plan = TVBezelRoomLightPasses.plan(tubeOverScene: ratio),
          base.shader.passes.count == TVBezelRoomLightPasses.minimumPassCount else { return nil }

    var scales: [Compiled.PassRescale] = []
    for step in plan {
      guard base.shader.passes.indices.contains(step.index) else { return nil }
      let pass = base.shader.passes[step.index]
      guard pass.alias == step.alias, pass.scaleX == .source(scale: 1), pass.scaleY == .source(scale: 1) else { return nil }
      if step.readsOnlyTheOriginal {
        guard !pass.textures.isEmpty, pass.textures.allSatisfy({ $0.semantic == .original }) else { return nil }
      }
      switch step.scale {
      case let .source(scale):
        scales.append(.init(index: step.index, expectedAlias: step.alias, scale: .source(scale: CGFloat(scale))))
      case let .viewport(width, height):
        scales.append(.init(index: step.index, expectedAlias: step.alias, scaleX: .viewport(scale: CGFloat(width)),
                            scaleY: .viewport(scale: CGFloat(height))))
      @unknown default: return nil
      }
    }
    guard let resized = base.shader.rescalingPasses(scales) else { return nil }
    self.base = base
    shader = resized
  }
}
