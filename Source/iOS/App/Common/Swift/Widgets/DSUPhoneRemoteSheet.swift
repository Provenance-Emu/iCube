// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SwiftUI

/// The phone remote screen's options: what the phone sends, the touch area's size, and, while a
/// TV is linked, the TV's own pointer settings.
struct DSUPhoneRemoteSheet: View {
  let layout: DSUControllerLayout
  /// The layout showing has a touch area to resize.
  let canResizeTouchArea: Bool
  /// Puts the remote screen's touch area in its resize mode.
  let resizeTouchArea: () -> Void

  @ObservedObject private var link = PhoneLinkServer.shared
  @AppStorage(PhoneRemoteSettings.mirrorButtonsKey) private var mirrorButtons = true
  @AppStorage(PhoneRemoteSettings.motionTargetKey) private var motionTargetRaw = PhoneRemoteSettings.MotionTarget.remote.rawValue
  @AppStorage(DSUTouchAreaSizes.storageKey) private var touchAreaStorage = ""
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        if link.isLinked {
          phoneSection
          if let settings = link.tvSettings { tvSection(settings) }
        } else {
          Section {
            Text(L("Not linked to an Apple TV. Allow this iPhone on the Apple TV, then allow the Apple TV here."))
              .foregroundStyle(.secondary)
          }
        }
        touchAreaSection
      }
      .navigationTitle(L("Remote Options"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(L("Done")) { dismiss() } } }
    }
  }

  private var phoneSection: some View {
    Section {
      // Shows the TV's value while it has set one; a change here is the user's own and replaces it.
      Toggle(L("Mirror Buttons"), isOn: Binding(
        get: { PhoneRemoteSettings.mirrorButtons(stored: mirrorButtons, setByTV: link.tvMirrorButtons) },
        set: {
          mirrorButtons = $0
          link.forgetTVMirrorButtons()
        }
      ))
      #if !targetEnvironment(macCatalyst)
      Picker(L("Motion Moves"), selection: $motionTargetRaw) {
        ForEach(PhoneRemoteSettings.MotionTarget.allCases) { target in
          Text(target.title).tag(target.rawValue)
        }
      }
      #endif
    } header: {
      Text(PhoneRemoteSettings.statusLine(role: link.role, tvName: link.peerName))
    } footer: {
      Text(L("Mirror Buttons lets the buttons on this screen act for the player this iPhone is attached to. Off, the iPhone sends motion and the pointer only. It applies once the Apple TV has attached this iPhone to a player."))
    }
  }

  private func tvSection(_ settings: PhoneLinkMessage.TVSettings) -> some View {
    Section {
      if let game = settings.game, !game.isEmpty {
        LabeledContent(L("Playing"), value: game)
      }
      Picker(L("Pointer Sensitivity"), selection: Binding(
        get: { PointerMotionState.snapped(settings.pointerSensitivity ?? 1, to: PointerMotionState.gyroSensitivityChoices) },
        set: { link.changeTV(PhoneLinkMessage.TVSettings(pointerSensitivity: $0)) }
      )) {
        ForEach(PointerMotionState.gyroSensitivityChoices, id: \.self) { choice in
          Text(String(format: "%g×", choice)).tag(choice)
        }
      }
      Toggle(L("Invert Left and Right"), isOn: Binding(
        get: { settings.invertX ?? false },
        set: { link.changeTV(PhoneLinkMessage.TVSettings(invertX: $0)) }
      ))
      Toggle(L("Invert Up and Down"), isOn: Binding(
        get: { settings.invertY ?? false },
        set: { link.changeTV(PhoneLinkMessage.TVSettings(invertY: $0)) }
      ))
      Button(L("Recenter Pointer")) {
        // This iPhone's own pointer takes how it is held now as the middle, and the TV is told.
        #if canImport(CoreMotion)
        TCDeviceMotion.requestPointerRecenter()
        #endif
        link.changeTV(PhoneLinkMessage.TVSettings(recenter: true))
      }
    } header: {
      Text(link.peerName.map { $0.isEmpty ? L("Apple TV") : $0 } ?? L("Apple TV"))
    } footer: {
      Text(L("These are the Apple TV's own pointer settings. Changing them here changes them there."))
    }
  }

  @ViewBuilder
  private var touchAreaSection: some View {
    if canResizeTouchArea {
      Section {
        Button(L("Resize Touch Area")) {
          resizeTouchArea()
          dismiss()
        }
        Button(L("Reset Touch Area Size")) {
          var sizes = DSUTouchAreaSizes(storage: touchAreaStorage)
          sizes.reset(layout: layout.rawValue)
          touchAreaStorage = sizes.storage
        }
        .disabled(!DSUTouchAreaSizes(storage: touchAreaStorage).hasSize(layout: layout.rawValue))
      } footer: {
        Text(L("While resizing, drag the touch area's right or bottom edge, then tap Done. The size is kept for each layout, upright and sideways."))
      }
    }
  }
}
#endif
