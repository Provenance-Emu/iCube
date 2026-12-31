// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UIKit

/// Debug, on the menu engine. `sync()` reads Config and UserDefaults into the snapshot and writes nothing; `apply(_:)` is the only writer.
/// The JIT, fastmem and user-folder facts are refreshed on return (reading them rechecks JIT) and carried forward by `sync()`.
struct DebugRootView: View {
  var scope: DebugLeafScope = .full
  @State private var state = DebugRootState()

  var body: some View {
    SettingsLeafScreen(model: DebugRootModelBuilder.make(state: state, scope: scope, apply: apply), title: L("Debug"), sync: sync)
      // UIKit hosts the root view, so SwiftUI scenePhase does not track the return.
      .task { state.hydrated = Self.readHydratedState() }
      .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
        state.hydrated = Self.readHydratedState()
      }
      .onReceive(NotificationCenter.default.publisher(for: StikDebugLauncher.handoffFinished)) { _ in
        state.hydrated = Self.readHydratedState()
      }
  }

  private static func readHydratedState() -> DebugHydratedState {
    let manager = JitManager.shared()
    manager.recheckIfJitIsAcquired()
    return DebugHydratedState(
      userFolder: UserFolderUtil.getUserFolder(),
      fastmemAvailable: FastmemManager.shared().fastmemAvailable,
      jitAcquired: manager.acquiredJit,
      jitError: manager.acquisitionError ?? "",
      debuggerAttached: manager.debuggerAttached,
      txmAuthorized: manager.txmAuthorized,
      txmHandshakeBlocked: manager.txmHandshakeBlocked,
      deviceHasTxm: manager.deviceHasTxm,
      jitSupported: manager.jitSupported,
      stikDebugInstalled: StikDebugLauncher.isStikDebugInstalled,
      liveContainer: StikDebugLauncher.isLiveContainer,
      approvedClients: BenchAccessApproval.shared.rememberedAddresses)
  }

  private func sync() {
    let defaults = UserDefaults.standard
    var s = DebugRootState()
    #if !os(iOS)
    s.isIOS = false
    #endif
    // sync builds a fresh state, so what the task read would otherwise vanish on every Config change.
    s.hydrated = state.hydrated
    s.fastmem = DOLConfigBridge.mainFastmem()
    s.launchTimes = defaults.integer(forKey: DebugDefaultsKey.launchTimes)
    s.stallMetrics = DOLConfigBridge.stallMetrics()
    s.frameHitchTiming = DOLConfigBridge.frameHitchTiming()
    s.benchEnabled = defaults.bool(forKey: DebugDefaultsKey.benchEnabled)
    s.benchToken = defaults.string(forKey: DebugDefaultsKey.benchToken) ?? ""
    s.wireframe = DOLConfigBridge.gfxWireframe()
    s.loggingEnabled = defaults.bool(forKey: DebugDefaultsKey.loggingEnabled)
    s.loggingVerbosity = DebugRootState.normalizedVerbosity(defaults.integer(forKey: DebugDefaultsKey.loggingVerbosity))
    s.inputDebug = defaults.bool(forKey: DebugDefaultsKey.inputDebug)
    s.instantReplay = defaults.bool(forKey: DebugDefaultsKey.instantReplay)
    s.disableArtwork = defaults.bool(forKey: DebugDefaultsKey.disableArtwork)
    s.showTestSkins = defaults.bool(forKey: DebugDefaultsKey.showTestSkins)
    state = s
  }

  private func apply(_ change: DebugRootChange) {
    let defaults = UserDefaults.standard
    switch change {
    case .fastmem(let v): state.fastmem = v
      DOLConfigBridge.setMainFastmem(v)
    case .instantReplay(let v): state.instantReplay = v
      defaults.set(v, forKey: DebugDefaultsKey.instantReplay)
    case .stallMetrics(let v): state.stallMetrics = v
      DOLConfigBridge.setStallMetrics(v)
    case .frameHitchTiming(let v): state.frameHitchTiming = v
      DOLConfigBridge.setFrameHitchTiming(v)
    case .perfBench(let v): state.benchEnabled = v
      defaults.set(v, forKey: DebugDefaultsKey.benchEnabled)
    case .wireframe(let v): state.wireframe = v
      DOLConfigBridge.setGfxWireframe(v)
    case .consoleLogging(let v): state.loggingEnabled = v
      defaults.set(v, forKey: DebugDefaultsKey.loggingEnabled)
    case .loggingVerbosity(let v): state.loggingVerbosity = v
      defaults.set(v, forKey: DebugDefaultsKey.loggingVerbosity)
    case .inputDebug(let v): state.inputDebug = v
      defaults.set(v, forKey: DebugDefaultsKey.inputDebug)
    case .templateCovers(let v): state.disableArtwork = v
      defaults.set(v, forKey: DebugDefaultsKey.disableArtwork)
    case .showTestSkins(let v): state.showTestSkins = v
      defaults.set(v, forKey: DebugDefaultsKey.showTestSkins)
    case .resetLaunchTimes: state.launchTimes = 0
      defaults.set(0, forKey: DebugDefaultsKey.launchTimes)
    case .retryJitAuthorization:
      JitManager.shared().clearTXMHandshakeCookie()
      state.hydrated.txmHandshakeBlocked = false
    case .forgetApprovedDevices:
      BenchAccessApproval.shared.forgetAll()
      state.hydrated.approvedClients = []
    case .enableJitViaStikDebug:
      #if os(iOS)
      StikDebugLauncher.enableJIT()
      #endif
    }
  }
}

/// The full installation path is support information, not a settings writer.
struct DebugUserFolderView: View {
  let path: String
  @Environment(\.dismiss) private var dismiss

  private var pathText: some View {
    Text(verbatim: path)
      .icubeText(.body)
      .foregroundStyle(ICubeDesign.color(.textPrimary))
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityIdentifier("user-folder-path")
      #if os(iOS)
      .textSelection(.enabled)
      #endif
  }

  var body: some View {
    SettingsLeafScreen(model: MenuModel(sections: [MenuSection(id: "user-folder", items: items)]),
                       title: L("User Folder"), sync: {})
  }

  private var items: [MenuItem] {
    let description = L("Where iCube keeps its settings, saves and game data.")
    var rows = [SettingsRow.custom("path", L("User Folder"), AnyView(pathText), description, enabled: false)]
    #if os(iOS)
    rows.append(SettingsRow.action("copy-path", L("Copy"), description) { UIPasteboard.general.string = path })
    #else
    rows.append(SettingsRow.action("done", L("Done"), description) { dismiss() })
    #endif
    return rows
  }
}

/// The bench token, with the caption that explains it. A custom row renders only its view, so the view carries the title, the
/// value and the caption; the token is selectable on iOS so it can be copied into tooling.
struct DebugBenchTokenRow: View {
  let token: String
  let caption: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(L("Bench Token"))
      Text(token)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .lineLimit(2)
        #if os(iOS)
        .textSelection(.enabled)
        #endif
      Text(caption)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
