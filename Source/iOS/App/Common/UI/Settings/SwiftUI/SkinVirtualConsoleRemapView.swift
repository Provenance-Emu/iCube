// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SwiftUI

/// Skins -> NES buttons / SNES buttons (SkinKit#89): for each button a NES or SNES skin draws, which button of the
/// target pad it presses, per pad. Only the differences from the Virtual Console defaults are stored.
struct SkinVirtualConsoleRemapView: View {
  let family: SkinFamily
  @AppStorage(SkinVirtualConsoleRemap.defaultsKey) private var remapJSON = ""
  @State private var padKind: TouchOverlayPadKind

  init(family: SkinFamily) {
    self.family = family
    _padKind = State(initialValue: Self.padKinds(of: family).first ?? .gameCube)
  }

  private var remap: SkinVirtualConsoleRemap { SkinVirtualConsoleRemap(json: remapJSON) }

  var body: some View {
    let targets = SkinInputMap.remapTargets(padKind: padKind)
    List {
      Section {
        Picker(L("Controller"), selection: $padKind) {
          ForEach(Self.padKinds(of: family), id: \.self) { Text(Self.title(for: $0)).tag($0) }
        }
        .pickerStyle(.segmented)
      } footer: {
        Text(L("Choose which button of this controller each button on a skin presses. The D-pad and the menu, quick save and quick load buttons can't be changed."))
      }
      Section {
        ForEach(SkinInputMap.remappableButtons(family: family, padKind: padKind), id: \.self) { button in
          Picker(Self.title(forButton: button), selection: binding(for: button)) {
            ForEach(targets, id: \.name) { Text(Self.title(forTarget: $0.name)).tag($0.name) }
          }
        }
      }
      Section {
        Button(L("Reset to Virtual Console defaults"), role: .destructive) { reset() }
          .disabled(remap.overrides(family: family, padKind: padKind).isEmpty)
      }
    }
    .navigationTitle(String(format: L("%@ buttons"), family.title))
    .navigationBarTitleDisplayMode(.inline)
  }

  private func binding(for button: String) -> Binding<String> {
    Binding(
      get: { remap.target(for: button, family: family, padKind: padKind) ?? "" },
      set: { target in
        var updated = remap
        updated.set(target, for: button, family: family, padKind: padKind)
        store(updated)
      })
  }

  private func reset() {
    var updated = remap
    updated.reset(family: family, padKind: padKind)
    store(updated)
  }

  /// A running game's overlay watches the same key, so it rebuilds with the new table.
  private func store(_ updated: SkinVirtualConsoleRemap) {
    updated.save()
  }

  private static func padKinds(of family: SkinFamily) -> [TouchOverlayPadKind] {
    switch family {
    case .nes: return SkinGameType.nes.padKinds
    case .snes: return SkinGameType.snes.padKinds
    }
  }

  private static func title(for padKind: TouchOverlayPadKind) -> String {
    switch padKind {
    case .gameCube: return L("GameCube")
    case .wiiRemote: return L("Wii Remote")
    case .wiiRemoteSideways: return L("Sideways")
    case .wiiClassic: return L("Classic")
    }
  }

  private static func title(forButton button: String) -> String {
    switch button {
    case SkinInputName.start: return L("Start")
    case SkinInputName.select: return L("Select")
    default: return button.uppercased()
    }
  }

  private static func title(forTarget name: String) -> String {
    switch name {
    case SkinInputName.start: return L("Start")
    case SkinInputName.plus: return "+"
    case SkinInputName.minus: return "−"
    case SkinInputName.home: return L("Home")
    case SkinInputName.one: return "1"
    case SkinInputName.two: return "2"
    default: return name.uppercased()
    }
  }
}
#endif
