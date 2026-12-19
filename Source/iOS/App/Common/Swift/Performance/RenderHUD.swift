// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// Display-only. No preset names or frame samples enter telemetry or preferences.
struct RenderHUD: View {
  nonisolated static let key = "icube.renderDiagnostics"

  @Environment(\.icube) private var icube

  var body: some View {
    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
      Text(verbatim: report())
        .font(icube.font(.tag))
        .foregroundStyle(.primary)
        .padding(.horizontal)
        .background(.background)
        .padding()
        .accessibilityHidden(true)
    }
  }

  nonisolated static func milliseconds(_ value: Double) -> String {
    value.isFinite && value > 0 ? String(format: "%.2f ms", value) : "—"
  }

  private func report() -> String {
    let perf = DOLPerfBridge.snapshot()
    let settings = DOLPerfBridge.settingsSnapshot()
    let host = EmulationCoordinator.shared()
    let size = host.renderDrawableSize
    let resolution = settings["efb_scale"] ?? "?"
    let scale = resolution == "0" ? "Auto" : resolution + "×"
    let gpu = Self.milliseconds(perf["gpuFrameMs"]?.doubleValue ?? 0)
    let fx = settings["metalfx"] == "on" ? Self.milliseconds(perf["gpuUpscaleMs"]?.doubleValue ?? 0) : "Off"
    let speed = (perf["speed"]?.doubleValue ?? 0) * 100
    let fps = perf["fps"]?.doubleValue ?? 0
    let rate = fps > 0 ? String(format: "%.1f FPS", fps) : "— FPS"
    let progress = speed > 0 ? String(format: "%.0f%%", speed) : "—"
    let summary = rate + " · " + progress + " · GPU " + gpu
    let surface = String(format: "%.0f×%.0f @%.2f · Set %@", size.width, size.height, host.currentRenderSurfaceScale(), scale)
    let thermal: String
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: thermal = "Nominal"
    case .fair: thermal = "Fair"
    case .serious: thermal = "Serious"
    case .critical: thermal = "Critical"
    @unknown default: thermal = "—"
    }
    return [summary, surface, "MetalFX " + fx + " · " + thermal, DOLShaderPostProcessor.shared.sampleRenderSummary()].joined(separator: "\n")
  }
}
