// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SkinKitWidgets

/// Local to pause tiles. Existing installs and unknown preferences keep the native face.
enum PauseTileStyle: String, CaseIterable {
  case classic, afterglow, workbench, bubble2000

  static let key = "pauseTileStyle"

  /// The style a stored preference names. A missing or unknown value is Classic, as `@AppStorage` reads it.
  static func from(stored: String?) -> PauseTileStyle { stored.flatMap(PauseTileStyle.init(rawValue:)) ?? .classic }

  var title: String {
    switch self {
    case .classic: L("Classic")
    case .afterglow: "Afterglow"
    case .workbench: "Workbench"
    case .bubble2000: "Bubble 2000"
    }
  }

  var theme: WidgetTheme? {
    switch self {
    case .classic: nil
    case .afterglow: .afterglow
    case .workbench: .workbench
    case .bubble2000: .bubble2000
    }
  }
}
