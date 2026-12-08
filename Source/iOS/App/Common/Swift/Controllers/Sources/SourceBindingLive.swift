// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The live writer: the Wii Remote config through `TVControllerMappingBridge`.
struct LiveSourceBindingWriter: SourceBindingWriting {
  private struct GroupKey: Hashable {
    let owner: SourceRow.Owner
    let group: Int
  }

  func rowStates(_ rows: [SourceRow], wiimote: Int) -> [SourceRow: SourceRowState] {
    var out: [SourceRow: SourceRowState] = [:]
    for (key, rows) in Dictionary(grouping: rows, by: { GroupKey(owner: $0.owner, group: $0.group) }) {
      let controls = TVControllerMappingBridge.wiimoteSourceRows(forWiimote: wiimote, nunchuk: key.owner == .nunchuk, group: key.group)
      for row in rows {
        guard let state = controls[row.control], state.count == 2, let expression = state[0] as? String else { continue }
        out[row] = SourceRowState(expression: expression, bindsInput: (state[1] as? NSNumber)?.boolValue ?? false)
      }
    }
    return out
  }

  func write(_ rows: [SourceRow: String], wiimote: Int) {
    for (key, group) in Dictionary(grouping: rows.keys, by: { GroupKey(owner: $0.owner, group: $0.group) }) {
      let expressions = Dictionary(uniqueKeysWithValues: group.map { ($0.control, rows[$0] ?? "") })
      TVControllerMappingBridge.setWiimoteSourceRows(expressions, forWiimote: wiimote, nunchuk: key.owner == .nunchuk, group: key.group)
    }
    TVControllerMappingBridge.saveWiimoteMappings()
  }

  func isIMUPointerEnabled(wiimote: Int) -> Bool {
    DOLControllerSettingsBridge.isGroupEnabled(owner: .wiimote, port: wiimote, group: AdvancedSettingGroups.imuPointGroup)
  }

  func setIMUPointerEnabled(_ enabled: Bool, wiimote: Int) {
    DOLControllerSettingsBridge.setGroupEnabled(enabled, owner: .wiimote, port: wiimote, group: AdvancedSettingGroups.imuPointGroup)
  }
}
