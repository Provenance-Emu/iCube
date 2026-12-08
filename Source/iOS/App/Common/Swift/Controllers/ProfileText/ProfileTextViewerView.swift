// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// The profile text view on Apple TV: a port's mapping as the lines of a Dolphin profile, to read,
/// with Load, Save and Reset. Nothing is typed on the TV: a profile is written on a computer and
/// sent through the Wi-Fi upload page (`ProfileTransfer`), and Save puts this one where that page
/// and Finder can fetch it. iOS has `ProfileTextEditorView` instead.
///
/// tvOS focus: every row is one focus target, the text's lines included, so the list scrolls.
@MainActor
struct ProfileTextViewerView: View {
  let slot: PlayerSlot
  private let io: any ProfileTextIO
  private let softwareFolder: () -> URL
  /// Pushes Load Profile…, which lists the uploaded profiles with the bundled ones.
  private let loadDestination: () -> AnyView
  /// Loads the bound device's default profile; false when the port has no device.
  private let onReset: () -> Bool

  @State private var text: String?
  @State private var isConfirmingReset = false
  @State private var notice: String?
  @Environment(\.dismiss) private var dismiss

  /// `init` reads nothing: the player screen builds its destinations on every render.
  init(
    slot: PlayerSlot, io: any ProfileTextIO = LiveProfileTextIO(),
    softwareFolder: @escaping () -> URL = { URL(fileURLWithPath: UserFolderUtil.getSoftwareFolder(), isDirectory: true) },
    loadDestination: @escaping () -> AnyView, onReset: @escaping () -> Bool
  ) {
    self.slot = slot
    self.io = io
    self.softwareFolder = softwareFolder
    self.loadDestination = loadDestination
    self.onReset = onReset
  }

  var body: some View {
    MenuScreen(
      model: ProfileTextViewerModelBuilder.make(
        text: text ?? "",
        actions: .init(loadDestination: loadDestination, save: save, reset: { isConfirmingReset = true })),
      style: .list,
      onBack: { dismiss() },
      modal: isConfirmingReset ? MenuModal(onConfirm: reset, onCancel: { isConfirmingReset = false }) : nil)
      .navigationTitle(L("View as Text"))
      // Again on the way back from Load Profile…, which changed the mapping.
      .onAppear { text = io.profileText(for: slot) }
      .alert(L("Reset to Default Profile?"), isPresented: $isConfirmingReset) {
        Button(L("Reset"), role: .destructive) { reset() }
        Button(L("Cancel"), role: .cancel) {}
      }
      .alert(notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
        Button(L("OK"), role: .cancel) {}
      }
  }

  private func save() {
    let device = ProfileTextLinter.deviceName(io.boundQualifier(for: slot))
    let kind = ProfileTransfer.Kind(slot.kind)
    do {
      let url = try ProfileTransfer.export(
        text: io.profileText(for: slot), named: device.isEmpty ? slot.title : "\(slot.title) - \(device)",
        kind: kind, softwareFolder: softwareFolder())
      notice = String(
        format: L("Saved as “%1$@” in the %2$@ folder. Download it from the Wi-Fi upload page in Add Games."),
        url.lastPathComponent, "\(ProfileTransfer.exportFolderName)/\(kind.folderName)")
    } catch {
      notice = L("The profile could not be saved.")
    }
  }

  private func reset() {
    isConfirmingReset = false
    if onReset() {
      text = io.profileText(for: slot)
    } else {
      notice = L("Choose a device for this player first.")
    }
  }
}

/// Pure: the viewer's rows. The three actions, then the profile a line a row: a key with its value
/// beneath it, a section or a comment by itself. Blank lines are left out.
enum ProfileTextViewerModelBuilder {
  struct Actions {
    var loadDestination: () -> AnyView
    var save: () -> Void
    var reset: () -> Void
  }

  static let loadID = "profile-text-load"
  static let saveID = "profile-text-save"
  static let resetID = "profile-text-reset"

  static func make(text: String, actions: Actions) -> MenuModel {
    let ns = text as NSString
    let lines: [MenuItem] = ProfileTextDocument.lines(of: text).compactMap { line in
      let id = "profile-text-line-\(line.number)"
      switch line.content {
      case .blank:
        return nil
      case .entry(let key, let value, _, _, _):
        // Enabled no-ops: tvOS focus needs a row to land on to scroll the text.
        return MenuItem(id: id, title: key, subtitle: value.isEmpty ? L("Not bound") : value, role: .action({}))
      case .section, .comment, .malformed:
        return MenuItem(id: id, title: ns.substring(with: ProfileTextDocument.trimmed(line.range, in: ns)), role: .action({}))
      }
    }
    var sections = [
      MenuSection(
        id: "profile-text-actions",
        footer: L("To add a profile, drop its .ini on the Wi-Fi upload page in Add Games, then load it here."),
        items: [
          MenuItem(
            id: loadID, title: L("Load Profile…"), subtitle: PlayerScreenHelp.loadProfile, icon: "tray.and.arrow.down",
            role: .destination(actions.loadDestination())),
          MenuItem(
            id: saveID, title: L("Save to Profiles Folder"),
            subtitle: L("Writes this text as an .ini you can download from the Wi-Fi upload page."),
            icon: "square.and.arrow.up", role: .action(actions.save)),
          MenuItem(
            id: resetID, title: L("Reset to Default Profile"), subtitle: PlayerScreenHelp.resetProfile,
            icon: "arrow.counterclockwise", role: .action(actions.reset)),
        ]),
    ]
    if !lines.isEmpty {
      sections.append(MenuSection(id: "profile-text-lines", header: L("Profile"), items: lines))
    }
    return MenuModel(sections: sections)
  }
}
