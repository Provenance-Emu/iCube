// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SkinCatalogKit
import SkinKitManager
import SwiftUI

extension ControllerSetupSystem {
  /// The pad kinds a player can pick a skin for on this screen: a GameCube hub offers the GameCube pad,
  /// a Wii hub the three Wii pads, and a hub that lists both offers all four.
  var skinPadKinds: [TouchOverlayPadKind] {
    switch self {
    case .gamecube: return [.gameCube]
    case .wii: return [.wiiRemote, .wiiRemoteSideways, .wiiClassic]
    case .both, .wiiAndGameCube: return TouchOverlayPadKind.allCases
    }
  }
}

/// Controllers hub -> On-Screen Controls -> Skins: choose the skin that replaces the on-screen controller
/// for a pad kind and orientation, import new ones, and delete ones no longer wanted.
struct SkinPickerDoneButton: View {
  @Environment(\.dismiss) private var dismiss
  var body: some View { Button(L("Done")) { dismiss() } }
}

struct SkinPickerView: View {
  private static let thumbnailHeight: CGFloat = 64
  private static let thumbnailCornerRadius: CGFloat = 8
  /// Logical screens the thumbnails lay a skin out on (an iPhone-sized landscape or portrait screen).
  private static let landscapeCanvas = CGSize(width: 844, height: 390)
  private static let portraitCanvas = CGSize(width: 390, height: 844)

  let padKinds: [TouchOverlayPadKind]
  @ObservedObject private var library: SkinLibrary
  @State private var padKind: TouchOverlayPadKind
  @State private var orientation: TouchOverlayOrientation
  @State private var gameFamily: SkinFamily?
  @AppStorage(VirtualConsoleFamily.enabledKey) private var virtualConsoleSkins = true
  @State private var showImporter = false
  @State private var showStore = false
  @State private var alertMessage: String?
  /// Store-installed skins' variant families, keyed by `InstalledSkin.id` (SkinKit#17). Skins missing here (imported by
  /// hand, or installed before families) are standalone.
  @State private var memberships: [String: SkinFamilyMembership] = [:]
  /// Families shown open. The one holding the current pick opens on load.
  @State private var expandedFamilies: Set<String> = []

  private let onPick: ((SkinFamily?, TouchOverlayPadKind, TouchOverlayOrientation) -> Void)?

  init(padKinds: [TouchOverlayPadKind], library: SkinLibrary = .shared, initialKind: TouchOverlayPadKind? = nil, initialOrientation: TouchOverlayOrientation? = nil, initialFamily: SkinFamily? = nil,
       onPick: ((SkinFamily?, TouchOverlayPadKind, TouchOverlayOrientation) -> Void)? = nil) {
    self.onPick = onPick
    _gameFamily = State(initialValue: initialFamily)
    self.padKinds = padKinds
    self.library = library
    _padKind = State(initialValue: initialKind ?? padKinds.first ?? .gameCube)
    _orientation = State(initialValue: initialOrientation ?? Self.currentOrientation())
  }

  var body: some View {
    let gameFamilies = SkinFamily.allCases.filter { family in
      library.skins.contains { SkinFamily(gameType: $0.gameType) == family && $0.gameType.padKinds.contains(padKind) }
    }
    let selected = library.selectedSkin(for: padKind, orientation: orientation, family: gameFamily)
    let skins = library.skins.filter {
      SkinFamily(gameType: $0.gameType) == gameFamily && $0.gameType.padKinds.contains(padKind) &&
        (gameFamily == nil || $0 == selected || hasLayout($0))
    }
    List {
      Section {
        if padKinds.count > 1 {
          Picker(L("Controller"), selection: $padKind) {
            ForEach(padKinds, id: \.self) { Text(Self.title(for: $0)).tag($0) }
          }
          .pickerStyle(.segmented)
        }
        Picker(L("Orientation"), selection: $orientation) {
          Text(L("Portrait")).tag(TouchOverlayOrientation.portrait)
          Text(L("Landscape")).tag(TouchOverlayOrientation.landscape)
        }
        .pickerStyle(.segmented)
        if !gameFamilies.isEmpty {
          Picker(L("Game type"), selection: $gameFamily) {
            Text(L("All games")).tag(nil as SkinFamily?)
            ForEach(gameFamilies, id: \.self) { family in
              Text(family.title).tag(Optional.some(family))
            }
          }
          .pickerStyle(.segmented)
        }
      }
      Section {
        row(title: gameFamily == nil ? L("Swift-drawn (default)") : L("Same as all games"), subtitle: nil, isSelected: selected == nil, onSelect: { select(nil) }, thumbnail: {
          Image(systemName: "gamecontroller")
            .font(.title2)
            .frame(width: Self.thumbnailHeight, height: Self.thumbnailHeight)
        })
        // Variants of one pack sit under a disclosure group; each variant is still picked on its own.
        ForEach(families(of: skins)) { family in
          if family.isMultiMember {
            DisclosureGroup(isExpanded: expansion(for: family.id)) {
              ForEach(Array(family.members.enumerated()), id: \.element.id) { index, skin in
                skinRow(skin, title: family.labels[index], selected: selected)
              }
            } label: {
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text(family.name).foregroundStyle(.primary)
                  Text(String(format: L("%ld variants"), family.members.count)).icubeText(.detail).foregroundStyle(.secondary)
                }
                Spacer()
                if let selected, family.members.contains(selected) { Image(systemName: "checkmark").foregroundStyle(.tint) }
              }
            }
          } else {
            skinRow(family.members[0], title: family.members[0].name, selected: selected)
          }
        }
      } footer: {
        if onPick != nil {
          Text(L("Bezels use default or clear-background controls. Choosing a framed skin hides the bezel for this game."))
        }
        if skins.isEmpty {
          if gameFamily == nil {
            Text(L("No skins imported for this controller yet. Use Import… to add a .deltaskin or .manicskin file."))
          } else {
            Text(L("No skins for this controller and orientation."))
          }
        }
      }
      Section {
        Toggle(L("Virtual Console skins"), isOn: $virtualConsoleSkins)
        ForEach(SkinFamily.allCases, id: \.self) { family in
          NavigationLink(String(format: L("%@ buttons"), family.title)) { SkinVirtualConsoleRemapView(family: family) }
        }
      }
    }
    .onChange(of: gameFamilies, initial: true) { _, available in
      if let gameFamily, !available.contains(gameFamily) {
        self.gameFamily = nil
      }
    }
    .navigationTitle(L("Skins"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        HStack {
          Button(L("Browse Catalog…")) { showStore = true }
          Button(L("Import…")) { showImporter = true }
        }
      }
    }
    .sheet(isPresented: $showStore) {
      NavigationStack { SkinStoreView(showsDoneButton: true) }
    }
    .fileImporter(isPresented: $showImporter, allowedContentTypes: SkinLibrary.archiveContentTypes, allowsMultipleSelection: false) { result in
      handleImport(result)
    }
    .alert(L("Skins"), isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
      Button(L("OK"), role: .cancel) {}
    } message: {
      Text(alertMessage ?? "")
    }
    // A running game forgets picks whose files are gone here, not while it draws.
    .onAppear { SkinMount.forgetDeadSelections(in: library) }
    .task(id: library.skins.count) { await loadMemberships() }
  }

  /// Installed skins grouped into variant families by their stored membership; a lone skin is a family of one.
  private func families(of skins: [InstalledSkin]) -> [SkinInstalledFamily<InstalledSkin>] {
    SkinInstalledFamily.families(skins, key: { $0.id }, name: { $0.name }, membership: { memberships[$0.id] })
  }

  private func expansion(for id: String) -> Binding<Bool> {
    Binding(get: { expandedFamilies.contains(id) },
            set: { isOpen in if isOpen { expandedFamilies.insert(id) } else { expandedFamilies.remove(id) } })
  }

  /// Reads which family each store-installed skin belongs to. Records from before families migrate against the cached
  /// catalog (never a network fetch); with no cache they stay standalone until one exists.
  private func loadMemberships() async {
    let catalog = await SkinCatalogService.shared.cachedCatalog()
    let loaded = SkinStoreInstaller.shared.installedRecord.membershipsBySkinIdentifier(migratingWith: catalog)
    memberships = loaded
    for kind in padKinds {
      for orientation in [TouchOverlayOrientation.portrait, .landscape] {
        let gameFamilies: [SkinFamily?] = [nil] + SkinFamily.allCases.map(Optional.some)
        for family in gameFamilies {
          if let pick = library.selectedSkin(for: kind, orientation: orientation, family: family),
             let groupId = loaded[pick.id]?.groupId {
            expandedFamilies.insert("group:\(groupId)")
          }
        }
      }
    }
  }

  private func select(_ skin: InstalledSkin?) {
    library.select(skin, for: padKind, orientation: orientation, family: gameFamily)
    onPick?(gameFamily, padKind, orientation)
  }

  private func skinRow(_ skin: InstalledSkin, title: String, selected: InstalledSkin?) -> some View {
    row(title: title, subtitle: hasLayout(skin) ? nil : L("No layout for this orientation"), isSelected: selected == skin, onSelect: { select(skin) }, thumbnail: {
      SkinThumbnail(skin: skin, padKind: padKind, orientation: orientation,
                    canvas: orientation == .portrait ? Self.portraitCanvas : Self.landscapeCanvas,
                    height: Self.thumbnailHeight, cornerRadius: Self.thumbnailCornerRadius)
    })
    // Per row rather than `.onDelete`, so deleting inside a family removes that variant only.
    .swipeActions {
      Button(role: .destructive) { delete([skin]) } label: { Label(L("Delete"), systemImage: "trash") }
    }
  }

  /// The orientation the app's window is in. The device orientation reads unknown when the phone lies flat.
  private static func currentOrientation() -> TouchOverlayOrientation {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    guard let interfaceOrientation = scene?.interfaceOrientation, interfaceOrientation != .unknown else { return .portrait }
    return TouchOverlayOrientation(isPortrait: interfaceOrientation.isPortrait)
  }

  private func hasLayout(_ skin: InstalledSkin) -> Bool {
    SkinMount.supports(skin, orientation: orientation, isPad: UIDevice.current.userInterfaceIdiom == .pad)
  }

  private func row<Thumbnail: View>(title: String, subtitle: String?, isSelected: Bool, onSelect: @escaping () -> Void,
                                    @ViewBuilder thumbnail: () -> Thumbnail) -> some View {
    Button(action: onSelect) {
      HStack(spacing: 12) {
        thumbnail()
        VStack(alignment: .leading, spacing: 2) {
          Text(title).foregroundStyle(.primary)
          if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
        Spacer()
        if isSelected { Image(systemName: "checkmark").foregroundStyle(.tint) }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private static func title(for padKind: TouchOverlayPadKind) -> String {
    switch padKind {
    case .gameCube: return L("GameCube")
    case .wiiRemote: return L("Wii Remote")
    case .wiiRemoteSideways: return L("Sideways")
    case .wiiClassic: return L("Classic")
    }
  }

  private func delete(_ skins: [InstalledSkin]) {
    for skin in skins {
      do {
        try library.delete(skin)
      } catch {
        alertMessage = String(format: L("Couldn't delete skin: %@"), error.localizedDescription)
      }
    }
  }

  private func handleImport(_ result: Result<[URL], Error>) {
    switch result {
    case .success(let urls):
      for url in urls {
        // The importer also lets through whatever type the system resolves a skin's extension to, so vet the pick here.
        guard SkinLibrary.isImportableArchive(url) else {
          alertMessage = String(format: L("Couldn't import skin: %@"), SkinImportError.describe(SkinImportError.unreadableArchive))
          continue
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
          try library.importSkin(from: url)
        } catch {
          alertMessage = String(format: L("Couldn't import skin: %@"), SkinImportError.describe(error))
        }
      }
    case .failure(let error):
      alertMessage = String(format: L("Couldn't import skin: %@"), SkinImportError.describe(error))
    }
  }
}

/// A skin drawn small on a stand-in screen, input off. A skin with no layout for the orientation says so instead.
private struct SkinThumbnail: View {
  let skin: InstalledSkin
  let padKind: TouchOverlayPadKind
  let orientation: TouchOverlayOrientation
  let canvas: CGSize
  let height: CGFloat
  let cornerRadius: CGFloat

  private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

  var body: some View {
    let scale = height / canvas.height
    ZStack {
      Color.black
      if SkinMount.supports(skin, orientation: orientation, isPad: isPad) {
        SkinOverlayView(skin: skin, padKind: padKind, deviceId: 0, previewDevice: isPad ? .ipad : .iphone, onAction: { _ in })
          .frame(width: canvas.width, height: canvas.height)
          .scaleEffect(scale)
          .frame(width: canvas.width * scale, height: height)
          .allowsHitTesting(false)
      } else {
        Image(systemName: "rectangle.slash")
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: canvas.width * scale, height: height)
    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    .accessibilityHidden(true)
  }
}
#endif
