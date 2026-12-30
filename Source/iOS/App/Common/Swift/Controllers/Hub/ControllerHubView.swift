// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
#if os(iOS)
import GamepadKit
#endif

/// The Controllers hub: the same screen from the pause menu, Settings and the top bar. The host
/// supplies the `NavigationStack`: every row below pushes into it.
///
/// Its state lives in a `@State` view model owned by this view, a real node in every host. No
/// presentation is attached inside the list, so nothing waits on a lazily built row (the old
/// "Profiles… only opens after a scroll" lockup).
@MainActor
struct ControllerHubView: View {
  private let onBack: (() -> Void)?
  private let page: ControllerHubPage

  @State private var viewModel: ControllerHubViewModel
  #if os(tvOS)
  @AppStorage(SiriRemoteMenuAction.defaultsKey) private var remoteMenuAction: SiriRemoteMenuAction = .pauseMenu
  #endif
  @Environment(\.dismiss) private var dismiss
  @Environment(\.icubeLeafParentTitle) private var parentTitle

  /// - Parameters:
  ///   - onBack: B (iOS) / Menu (tvOS) at the hub's root. nil pops or dismisses the hub. A host
  ///     that shows the hub as a pane rather than a push or sheet (the tvOS pause menu) must pass it.
  ///     `MenuScreen` handles tvOS Menu itself, so a nil handler would otherwise swallow it.
  ///   - page: The root, or Touch Controls (pushed from the root, which supplies no `onBack`).
  init(system: ControllerSetupSystem, page: ControllerHubPage = .root, onBack: (() -> Void)? = nil) {
    self.onBack = onBack
    self.page = page
    _viewModel = State(initialValue: ControllerHubViewModel(system: system))
  }

  var body: some View {
    MenuScreen(
      model: menuModel,
      style: .list,
      // Flush first: the host releases its pause claim right after this returns, and a change made
      // within the settle delay must land before the game resumes. `onDisappear` stays the backstop
      // for Done, Close and swipe-to-dismiss.
      onBack: {
        viewModel.flushPending()
        (onBack ?? { dismiss() })()
      },
      tvHeader: SettingsLeafScreen.header(title: page.title, parentTitle: parentTitle),
      tvInset: .xxl
    )
    // The menu has the request once this render is out; carrying it until then (not dropping it on
    // the next reload) is what lets a later reload in the same turn not lose it.
    .onChange(of: viewModel.state.focusRequest) { _, request in
      guard request != nil else { return }
      DispatchQueue.main.async { viewModel.consumeFocusRequest() }
    }
    #if os(iOS)
    .navigationTitle(page.title)
    #endif
    // A pushed player screen covers this one: stop on disappear, reload on the way back.
    .onAppear { viewModel.start() }
    .onDisappear { viewModel.stop() }
    #if os(iOS)
    // Attached to the hub, not a row: nothing waits on a lazily built row (see above).
    .fullScreenCover(isPresented: $viewModel.isLayoutEditorPresented) {
      TouchOverlayLayoutEditorView(padKind: TouchOverlayLayoutEditorView.lastPadKind(), overGame: false) {
        viewModel.isLayoutEditorPresented = false
      }
    }
    .fullScreenCover(isPresented: $viewModel.isIRAreaEditorPresented) {
      TouchOverlayLayoutEditorView(mode: .irArea, padKind: .wiiRemote, overGame: false) {
        viewModel.isIRAreaEditorPresented = false
      }
    }
    #endif
  }

  private var menuModel: MenuModel {
    var model = ControllerHubModelBuilder.make(state: viewModel.state, actions: viewModel.actions, platform: .current, page: page)
    #if os(iOS)
    if page == .root {
      let system = viewModel.state.system
      let systems = system == .gamecube ? [false] : system == .wii ? [true] : [system.wiiFirst, !system.wiiFirst]
      let rows = systems.map { wii in
        let layout = DesktopKeyboardLayout(wii: wii)
        let editor = KeyboardMappingEditor(base: layout.base, actions: layout.actions, label: layout.label)
        return MenuItem(id: wii ? "keyboard-wii" : "keyboard-gamecube", title: wii ? L("Wii") : L("GameCube"),
                        icon: "keyboard", role: .destination(AnyView(editor)),
                        description: PointerMode.usesMouse ? nil : L("The keyboard shares the Touchscreen player. Select Touchscreen for Player 1 to use it there."))
      }
      model.sections.append(MenuSection(id: "keyboard", header: L("Keyboard"), items: rows))
    }
    #endif
    #if os(tvOS)
    guard page == .root else { return model }
    let remote = MenuSection(id: "siri-remote", header: L("Siri Remote Menu Button"), items: [
      MenuItem(id: "siri-remote-menu-action", title: L("Menu Button Opens"), icon: "appletvremote.gen2",
               role: .picker(options: SiriRemoteMenuAction.allCases.map { (L($0.title), AnyHashable($0)) },
                             selection: Binding(get: { AnyHashable(remoteMenuAction) }, set: {
                               if let value = $0.base as? SiriRemoteMenuAction { remoteMenuAction = value }
                             })),
               description: L("What the Menu button does during a game. It does not make the Siri Remote a game input. Pause Menu stops the game. Live Performance adjusts settings while you play, and needs a connected controller; without one it opens Pause Menu. Back closes the live panel.")),
    ])
    model.sections.insert(remote, at: max(0, model.sections.count - 1))
    #endif
    #if os(iOS) && !targetEnvironment(macCatalyst)
    if page == .root, UIDevice.current.userInterfaceIdiom == .phone {
      let dock = MenuSection(id: "clamshell-dock", header: L("Physical Cases"), items: [
        MenuItem(id: "clamshell-clearance", title: L("Controller Covers Screen"),
                 role: .custom(AnyView(VStack(alignment: .leading, spacing: 12) {
                   ClamshellDockSettingsRows()
                 }))),
      ])
      model.sections.insert(dock, at: max(0, model.sections.count - 1))
    }
    #endif
    return model
  }
}
