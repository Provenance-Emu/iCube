// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

struct NearbyLibraryMirrorView: View {
  @ObservedObject private var manager = ContinuityManager.shared
  @ObservedObject private var mirror = ContinuityManager.shared.libraryMirror
  @State private var plusAccess = SharedPlusEntitlement.Access.unknown
  @State private var showPlus = false
  @State private var iFlyAvailable = SharedAppAvailability.iFlyAvailable

  var body: some View {
    SettingsLeafScreen(model: model, title: L("Automatic Game Copying"), sync: mirror.environmentChanged)
      .sheet(isPresented: $showPlus) { PlusPurchaseView() }
      .task { await manager.refreshTrustedPeers() }
      .continuityLibraryPullPrompt()
      .onAppear {
        plusAccess = SharedPlusEntitlement.shared.access
        iFlyAvailable = SharedAppAvailability.iFlyAvailable
      }
      .onReceive(NotificationCenter.default.publisher(for: .sharedPlusEntitlementDidChange)) { _ in
        plusAccess = SharedPlusEntitlement.shared.access
      }
      .onReceive(NotificationCenter.default.publisher(for: .sharedAppAvailabilityDidChange)) { _ in
        iFlyAvailable = SharedAppAvailability.iFlyAvailable
      }
  }

  /// Shown only once StoreKit has answered and Plus is not active. Loading never shows a lock.
  private var needsPlus: Bool { plusAccess == .inactive }

  private var model: MenuModel {
    let rows = manager.libraryPeers.map { peer in
      SettingsRow.toggle("mirror-\(peer.id)", peer.name, mirror.enabledPeerIDs.contains(peer.id),
                         L("Automatically copy new games from this paired device while both apps are open nearby."),
                         icon: "arrow.down.circle", set: { mirror.setEnabled($0, for: peer.id) })
    }
    var sections = [MenuSection(
      id: "sources", header: L("Copy From These Devices"),
      footer: L("Copies games only. Saves stay on the other device. Removing a game there does not delete your local copy. Both apps must remain open on the same network."),
      items: rows.isEmpty ? [SettingsRow.caption("no-peers", L("No paired devices yet."))] : rows)]
    if needsPlus {
      sections.insert(MenuSection(
        id: "plus", header: L("Provenance Plus"),
        footer: L("Your choices here are kept. Copying a game yourself from Nearby stays free."),
        items: [SettingsRow.action("plus-get", L("Get Provenance Plus"), PlusWording.automaticCopying(iFlyAvailable: iFlyAvailable),
                                   icon: "sparkles", run: { showPlus = true })]), at: 0)
    }
    var status = [SettingsRow.caption("status", statusText)]
    if let progress = mirror.progress {
      let formatter = ByteCountFormatter()
      formatter.countStyle = .file
      status.append(SettingsRow.caption("progress", String(format: L("%@ of %@"),
                                                           formatter.string(fromByteCount: progress.bytesTransferred), formatter.string(fromByteCount: progress.totalBytes))))
    }
    if !mirror.enabledPeerIDs.isEmpty, !needsPlus {
      status.append(SettingsRow.action("retry", L("Check Now"), L("Check paired nearby devices for games to copy."),
                                       icon: "arrow.clockwise", run: mirror.retry))
    }
    if !mirror.enabledPeerIDs.isEmpty {
      status.append(SettingsRow.action("disable", L("Turn Off Automatic Copying"),
                                       L("Stop automatic copying from every device. Existing local games are kept."),
                                       icon: "stop.circle", run: mirror.disableAll))
    }
    sections.append(MenuSection(id: "status", header: L("Status"), footer: ContinuityManager.transportSecurityNotice, items: status))
    return MenuModel(sections: sections)
  }

  private var statusText: String {
    if needsPlus, !mirror.enabledPeerIDs.isEmpty {
      // A copy that was already running is allowed to finish, so keep showing it.
      if case .copying = mirror.state {} else { return L("Automatic game copying is paused until Provenance Plus is active.") }
    }
    switch mirror.state {
    case .disabled: return L("Automatic game copying is off.")
    case .waiting: return L("Waiting for a paired device with both apps open. Copying pauses during gameplay.")
    case .checking(let peer): return String(format: L("Checking %@…"), mirror.peerName(peer))
    case .copying(let peer, let entry):
      return String(format: L("Copying %1$@ from %2$@…"), mirror.entryName(peer: peer, entry: entry), mirror.peerName(peer))
    case .upToDate: return L("All available games have been copied.")
    case .failed(_, let message): return message
    }
  }
}
