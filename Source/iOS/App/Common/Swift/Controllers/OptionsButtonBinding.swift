// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import GameController

/// Whether a pad's port gives its Options button (Xbox View, PlayStation Share / Create, Switch
/// "−") to the game. Options is the app's pause button on an extended gamepad; the per-family Wii
/// profiles bind Wii "−" to it, and then one press must not do both
/// (`PauseGestureTracker.optionsTapBelongsToGame`).
enum OptionsButtonBinding {
  /// The MFi backend's name for the button (`MFiController.mm`).
  static let inputName = "Options"

  /// True when any of `expressions` reads the named input, bare (`` `Options` ``) or qualified
  /// (`` `MFi/0/Xbox Wireless Controller:Options` ``).
  static func binds(_ expressions: [String], inputName: String = OptionsButtonBinding.inputName) -> Bool {
    expressions.contains { expression in
      // Backquoted control names are the odd pieces of a split on the backquote.
      expression.split(separator: "`", omittingEmptySubsequences: false).enumerated().contains { index, piece in
        index % 2 == 1 && (piece == inputName || piece.hasSuffix(":" + inputName))
      }
    }
  }

  /// Reads the mapping of every port `controller` is bound to: the GameCube ports always, the Wii
  /// Remotes in a Wii title. False when nothing is running, so the button pauses as it always did.
  @MainActor
  static func isBoundInRunningGame(for controller: GCController, inputName: String = OptionsButtonBinding.inputName) -> Bool {
    guard TVEmulationBridge.isRunning() else { return false }
    let qualifier = TVControllerMappingBridge.qualifiedName(for: controller) as String
    guard !qualifier.isEmpty else { return false }
    let io = LivePlayerScreenIO()
    var expressions: [String] = []
    for port in 1 ... 4 {
      if (TVControllerMappingBridge.defaultDevice(forGCPort: port) as String) == qualifier {
        expressions += RemapGroup.gamecube.flatMap { io.controlRows(owner: $0.owner, group: $0.id, port: port) }.map(\.expression)
      }
      if TVEmulationBridge.isCurrentSystemWii(), (TVControllerMappingBridge.defaultDevice(forWiimote: port) as String) == qualifier {
        let attachment = WiimoteSlotOptions.selectedExtension(forWiimote: port)
        expressions += RemapGroup.groups(for: .wii, attachment: attachment)
          .flatMap { io.controlRows(owner: $0.owner, group: $0.id, port: port) }.map(\.expression)
      }
    }
    return binds(expressions, inputName: inputName)
  }
}
