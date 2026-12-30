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

  /// Disabled ports retain their mappings. Read expressions only for devices
  /// that consume emulated inputs, even when a binding names a different pad.
  enum Port: Equatable { case gamecube(Int), wiimote(Int) }

  static func anyActivePort(
    isWii: Bool,
    padDevice: (Int) -> Int,
    remoteSource: (Int) -> Int,
    matches: (Port) -> Bool
  ) -> Bool {
    for port in 1 ... 4 {
      // Raw SIDevices from SI_Device.h: standard pad, wheel, dance mat,
      // bongos and baseboard. The USB adapter reads GCAdapter::Input directly.
      switch padDevice(port) {
      case 6, 8, 9, 10, 11:
        if matches(.gamecube(port)) { return true }
      default:
        break
      }
      if isWii, remoteSource(port) == 1, matches(.wiimote(port)) { return true }
    }
    return false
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

    return anyActivePort(
      isWii: TVEmulationBridge.isCurrentSystemWii(),
      padDevice: { DOLConfigBridge.gcPortDevice(forPort: $0) },
      remoteSource: { DOLConfigBridge.wiimoteSource(for: $0) },
      matches: { slot in
        switch slot {
        case let .gamecube(port):
          let pad = TVControllerMappingBridge.defaultDevice(forGCPort: port) as String
          return bound(RemapGroup.gamecube, port: port, defaultDevice: pad)
        case let .wiimote(port):
          let remote = TVControllerMappingBridge.defaultDevice(forWiimote: port) as String
          let attachment = WiimoteSlotOptions.selectedExtension(forWiimote: port)
          return bound(RemapGroup.groups(for: .wii, attachment: attachment), port: port, defaultDevice: remote)
        }
      }
    )
  }
}
