// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import GameController

/// A game binding takes priority over the app's pause shortcut. A port can mix controls
/// from multiple pads, even when its default device is a different controller.
struct OptionsButtonBinding {
  static let inputName = "Options"

  let device: String
  let control: String

  /// Bare and backquoted control names use the port default. A device-qualified
  /// control names its own device, regardless of which port contains the expression.
  func binds(_ expressions: [String], defaultDevice: String) -> Bool {
    guard !device.isEmpty else { return false }
    let isDefault = defaultDevice == device
    let qualified = device + ":" + control
    return expressions.contains { expression in
      // Backquoted control names are the odd pieces of a split on the backquote.
      expression.split(separator: "`", omittingEmptySubsequences: false).enumerated().contains { index, piece in
        if index % 2 == 1 { return piece == qualified || (isDefault && piece == control) }
        guard isDefault else { return false }
        // ExpressionParser::FetchWordChars accepts letters, digits and underscores.
        // Ignore single-quoted literals and keep $variables distinct from controls.
        return piece.split(separator: "'", omittingEmptySubsequences: false).enumerated().contains { part, text in
          guard part % 2 == 0 else { return false }
          return text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "$" })
            .contains { $0 == control }
        }
      }
    }
  }

  @MainActor
  static func isBoundInRunningGame(for controller: GCController, inputName: String = OptionsButtonBinding.inputName) -> Bool {
    guard TVEmulationBridge.isRunning() else { return false }
    let qualifier = TVControllerMappingBridge.qualifiedName(for: controller) as String
    guard !qualifier.isEmpty else { return false }
    let binding = OptionsButtonBinding(device: qualifier, control: inputName)
    let io = LivePlayerScreenIO()
    func bound(_ groups: [RemapGroup], port: Int, defaultDevice: String) -> Bool {
      groups.contains { group in
        let rows = io.controlRows(owner: group.owner, group: group.id, port: port)
        return binding.binds(rows.map(\.expression), defaultDevice: defaultDevice)
      }
    }

    let isWii = TVEmulationBridge.isCurrentSystemWii()
    for port in 1 ... 4 {
      let pad = TVControllerMappingBridge.defaultDevice(forGCPort: port) as String
      if bound(RemapGroup.gamecube, port: port, defaultDevice: pad) { return true }
      if isWii {
        let remote = TVControllerMappingBridge.defaultDevice(forWiimote: port) as String
        let attachment = WiimoteSlotOptions.selectedExtension(forWiimote: port)
        if bound(RemapGroup.groups(for: .wii, attachment: attachment), port: port, defaultDevice: remote) { return true }
      }
    }
    return false
  }
}
