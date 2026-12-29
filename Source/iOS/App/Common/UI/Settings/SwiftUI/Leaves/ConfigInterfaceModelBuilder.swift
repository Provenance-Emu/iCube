// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SkinKitWidgets
import SwiftUI

/// Pure: snapshot in, changes out (it cannot write). Descriptions are the captions the hand-built screen showed.
enum ConfigInterfaceModelBuilder {
  /// tvOS always draws the animated room behind the library (`TVLibraryView.mainContent`), so the choice does nothing there.
  static let platformHasBackgroundChoice: Bool = {
    #if os(tvOS)
    return false
    #else
    return true
    #endif
  }()

  static func make(state: ConfigInterfaceState, showsBackgroundStyle: Bool = platformHasBackgroundChoice,
                   apply: @escaping (ConfigInterfaceChange) -> Void) -> MenuModel {
    let gameList = MenuSection(id: "game-list", header: L("Game List"), items: [
      SettingsRow.toggle("names-db", L("Use Built-In Database of Game Names"), state.useNamesDB,
                         L("Replaces raw disc IDs with proper game titles from the built-in database."),
                         set: { apply(.useNamesDB($0)) }),
      SettingsRow.toggle("covers", L("Download Game Covers from GameTDB.com for Use in Grid Mode"), state.useCovers,
                         L("Fetches box art from GameTDB.com over the network (once per game) for grid view. Turn off to stay fully offline."),
                         set: { apply(.useCovers($0)) }),
    ])

    var libraryItems: [MenuItem] = []
    if showsBackgroundStyle {
      libraryItems.append(
        SettingsRow.cycle("background-style", L("Background Style"), LibraryBackgroundStyle.allCases.map { ($0.label, $0) }, state.backgroundStyle,
                          L("Backdrop behind the game library. Animated adds full effects; Clean is the lightest."),
                          enabled: state.pauseStyle == .classic, icon: "paintbrush.fill",
                          disabledReason: L("The selected interface style supplies its own backdrop. Switch to Classic to change the background."),
                          set: { apply(.backgroundStyle($0)) }))
    }
    libraryItems += [
      SettingsRow.toggle("show-subtitles", L("Show Game ID Subtitles"), state.showSubtitles,
                         L("Shows each game's disc ID under its title in the library."),
                         icon: "textformat.123", set: { apply(.showSubtitles($0)) }),
      SettingsRow.toggle("show-patched-separately", L("Show Patched Versions as Separate Library Items"), state.showPatchedSeparately,
                         L("Gives each patched copy and saved mod its own tile. Off hides them from the grid; they stay in their game's Patches & Mods menu."),
                         icon: "square.stack.3d.up", set: { apply(.showPatchedSeparately($0)) }),
    ]
    let libraryUI = MenuSection(id: "library-ui", header: L("Library UI"), items: libraryItems)

    let general = MenuSection(id: "general", header: L("General"), items: [
      SettingsRow.cycle("pause-style", L("Interface Style"), PauseTileStyle.allCases.map { ($0.title, $0) }, state.pauseStyle,
                        L("Styles the library, settings and pause menu. Classic restores the original iCube controls."),
                        icon: "paintpalette", set: { apply(.pauseStyle($0)) }),
      SettingsRow.cycle("widget-scope", L("Custom Controls"), ConsoleWidgetScope.allCases.map { ($0.title, $0) }, state.widgetScope,
                        L("General styling keeps standard controls. Choose custom controls for pause or throughout the app."),
                        enabled: state.pauseStyle != .classic, icon: "switch.2",
                        disabledReason: L("Choose an interface style other than Classic to customize controls."),
                        set: { apply(.widgetScope($0)) }),
      SettingsRow.toggle("confirm-on-stop", L("Confirm on Stop"), state.confirmOnStop,
                         L("Asks before quitting a running game so you don't lose unsaved progress."),
                         set: { apply(.confirmOnStop($0)) }),
      SettingsRow.toggle("panic-handlers", L("Use Panic Handlers"), state.usePanicHandlers,
                         L("Shows a dialog when the core hits an internal error instead of failing silently."),
                         set: { apply(.usePanicHandlers($0)) }),
      SettingsRow.toggle("osd-messages", L("Show On-Screen Display Messages"), state.osdMessages,
                         L("Transient status overlays drawn over the game (save-state notices, performance toggles)."),
                         set: { apply(.osdMessages($0)) }),
    ])

    let recording = MenuSection(id: "recording", header: L("Recording"), items: [
      SettingsRow.toggle("recording-watermark", L("Recording Watermark"), state.recordingWatermark,
                         L("Draws the iCube badge and a QR code for icube-emu.com in the corner of recordings."),
                         icon: "qrcode", set: { apply(.recordingWatermark($0)) }),
    ])

    var sections = [gameList, libraryUI, general, recording]
    #if os(iOS)
    // Skins are iOS only. The test-skins switch sits in Debug; this one is for players.
    sections.append(MenuSection(id: "skin-store", header: L("Skin Store"), items: [
      SettingsRow.toggle("show-mature-skins", L("Show mature skins"), state.showMatureSkins,
                         L("Includes skins the catalog marks as mature in the Skin Store."),
                         icon: "eye.trianglebadge.exclamationmark", set: { apply(.showMatureSkins($0)) }),
    ]))
    #endif
    return MenuModel(sections: sections)
  }
}
