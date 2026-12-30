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
    return expressions.contains {
      $0.contains(control) && matches($0, qualified: qualified, isDefault: isDefault)
    }
  }

  /// Read tokens in order. Dolphin treats block comments and single-quoted
  /// literals as opaque, even if they contain a backquoted control name.
  private func matches(_ expression: String, qualified: String, isDefault: Bool) -> Bool {
    var rest = expression[...]
    while let token = rest.first {
      if rest.hasPrefix("/*") {
        guard let end = rest.dropFirst(2).firstRange(of: "*/") else { return false }
        rest = rest[end.upperBound...]
      } else if token == "'" || token == "`" {
        rest.removeFirst()
        guard let end = rest.firstIndex(of: token) else { return false }
        let name = rest[..<end]
        if token == "`", name == qualified || (isDefault && name == control) { return true }
        rest = rest[rest.index(after: end)...]
      } else if token == "$" || Self.isWordCharacter(token) {
        if token == "$" { rest.removeFirst() }
        let word = rest.prefix(while: Self.isWordCharacter)
        if token != "$", isDefault, word == control { return true }
        rest = rest[word.endIndex...]
      } else {
        rest.removeFirst()
      }
    }
    return false
  }

  private static func isWordCharacter(_ character: Character) -> Bool {
    character.isASCII && (character.isLetter || character.isNumber || character == "_")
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
