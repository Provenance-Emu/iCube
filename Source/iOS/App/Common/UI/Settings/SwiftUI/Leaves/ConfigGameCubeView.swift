// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// GameCube settings. Unset language uses the core’s locale-derived default.
struct ConfigGameCubeView: View {
  @State private var state = ConfigGameCubeState()

  var body: some View {
    SettingsLeafScreen(model: ConfigGameCubeModelBuilder.make(state: state, apply: apply), title: L("GameCube"), sync: sync)
  }

  private func sync() {
    var s = ConfigGameCubeState()
    s.loadMainMenu = !DOLConfigBridge.mainSkipIPL()
    s.language = ConfigGameCubeState.displayedLanguage(stored: DOLConfigBridge.mainGCLanguage())
    s.slotBMicrophone = DOLConfigBridge.mainSlotBMicrophone()
    s.biosRegions = GameCubeBIOSInstaller.installedRegions()
    state = s
    scanForBIOS()
  }

  /// Off the main thread: a candidate is a 2 MiB read and checksum.
  private func scanForBIOS() {
    Task.detached(priority: .userInitiated) {
      GameCubeBIOSInstaller.adoptFromSoftwareFolder()
      let regions = GameCubeBIOSInstaller.installedRegions()
      await MainActor.run { state.biosRegions = regions }
    }
  }

  private func apply(_ change: ConfigGameCubeChange) {
    switch change {
    case .loadMainMenu(let v): state.loadMainMenu = v
      DOLConfigBridge.setMainSkipIPL(!v)
    case .language(let v): state.language = v
      DOLConfigBridge.setMainGCLanguage(v)
    case .slotBMicrophone(let v): state.slotBMicrophone = v
      DOLConfigBridge.setMainSlotBMicrophone(v)
    case .scanForBIOS: scanForBIOS()
    }
  }
}
