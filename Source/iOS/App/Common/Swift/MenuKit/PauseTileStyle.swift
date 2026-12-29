// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import PVInterfaceStyles
import SkinKitWidgets
import SwiftUI

/// One preference for library, menus, settings and pause. Existing installs and unknown preferences keep the native face.
typealias PauseTileStyle = PVInterfaceStyles.InterfaceStyle

extension PauseTileStyle {
  static let key = "pauseTileStyle"
  static func from(stored: String?) -> PauseTileStyle { Self(storedValue: stored) }
  var title: String { title(classic: L("Classic")) }
  var theme: WidgetTheme? { consoleID.flatMap { SkinKitWidgets.ConsoleStyle(rawValue: $0)?.theme } }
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
      .consoleAppWidgets(deck)
      .environment(\.icube, design)
      .environment(\.skinKitWidgetTheme, style.theme?.resolved(for: scheme) ?? inherited)
      .fontDesign(deck?.type)
      .tint(deck?.accent ?? Color("DolphinTint"))
  }
}

extension View {
  func icubeInterfaceStyle() -> some View { modifier(InterfaceStyleModifier()) }
}
