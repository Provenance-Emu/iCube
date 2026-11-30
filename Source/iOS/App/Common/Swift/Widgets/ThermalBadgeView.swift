// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SwiftUI

struct ThermalBadgeView: View {
  @ObservedObject private var pressure = ThermalPressureMonitor.shared
  private func icon() -> String {
    switch pressure.state {
    case .fair: return "thermometer"
    case .serious: return "thermometer.sun"
    case .critical: return "thermometer.high"
    default: return "thermometer"
    }
  }

  private func color() -> Color {
    switch pressure.state {
    case .fair: return .yellow
    case .serious: return .orange
    case .critical: return .red
    default: return .green
    }
  }

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: icon()).foregroundStyle(color())
    }
  }
}
#endif
