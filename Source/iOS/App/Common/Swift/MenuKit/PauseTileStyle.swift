// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SkinKitWidgets
import SwiftUI

/// One preference for library, menus, settings and pause. Existing installs and unknown preferences keep the native face.
enum PauseTileStyle: String, CaseIterable {
  case classic, afterglow, workbench, bubble2000, walnut76, studioRGB, atomicViolet, aquaGT
  case woodgrain, win31, win98, starship, aqua, nextstep, platinum

  static let key = "pauseTileStyle"

  /// The style a stored preference names. A missing or unknown value is Classic, as `@AppStorage` reads it.
  static func from(stored: String?) -> PauseTileStyle { stored.flatMap(PauseTileStyle.init(rawValue:)) ?? .classic }

  var title: String {
    switch self {
    case .classic: L("Classic")
    case .afterglow: "Afterglow"
    case .workbench: "Workbench"
    case .bubble2000: "Bubble 2000"
    case .walnut76: "Walnut 76"
    case .studioRGB: "Studio RGB"
    case .atomicViolet: "Atomic Violet"
    case .aquaGT: "Aqua GT"
    case .woodgrain: "Woodgrain"
    case .win31: "Program Manager 3.1"
    case .win98: "Desktop 95/98"
    case .starship: "Enterprise Console"
    case .aqua: "Aqua Desktop"
    case .nextstep: "NeXT Desktop"
    case .platinum: "Platinum 8/9"
    }
  }

  var theme: WidgetTheme? {
    switch self {
    case .classic: nil
    case .afterglow: .afterglow
    case .workbench: .workbench
    case .bubble2000: .bubble2000
    case .walnut76: .walnut76
    case .studioRGB: .studioRGB
    case .atomicViolet: .atomicViolet
    case .aquaGT: .aquaGT
    case .woodgrain: .woodgrain
    case .win31: .win31
    case .win98: .win98
    case .starship: .starship
    case .aqua: .aqua
    case .nextstep: .nextstep
    case .platinum: .platinum
    }
  }
}

/// Preserve the view tree and controller focus when the user switches styles.
private struct InterfaceStyleModifier: ViewModifier {
  @Environment(\.skinKitWidgetTheme) private var inherited
  @Environment(\.colorScheme) private var scheme
  @AppStorage(PauseTileStyle.key) private var style = PauseTileStyle.classic

  func body(content: Content) -> some View {
    let deck = ConsoleStyle(style.theme)
    var design = ICubeDesign.standard
    design.interfaceFont = deck?.type
    design.tileAccent = deck?.accent ?? .accentColor
    return content
      .environment(\.icube, design)
      .environment(\.skinKitWidgetTheme, style.theme?.resolved(for: scheme) ?? inherited)
      .fontDesign(deck?.type)
      .tint(deck?.accent ?? Color("DolphinTint"))
  }
}

extension View {
  func icubeInterfaceStyle() -> some View { modifier(InterfaceStyleModifier()) }
}
