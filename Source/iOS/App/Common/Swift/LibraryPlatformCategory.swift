import SkinKitWidgets

// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Library filter buckets for GameCube, Wii disc, and WiiWare (WAD).
enum LibraryPlatformCategory: String, CaseIterable, Identifiable, Codable {
  case all
  case gameCube
  case wii
  case wiiWare

  var id: String { rawValue }

  /// Segmented-control label (localized).
  var displayName: String {
    switch self {
    case .all: return L("All")
    case .gameCube: return L("GameCube")
    case .wii: return L("Wii")
    case .wiiWare: return L("WiiWare")
    }
  }

  var systemImage: String {
    switch self {
    case .all: return "square.grid.2x2"
    case .gameCube: return "gamecontroller"
    case .wii: return "wii.remote"
    case .wiiWare: return "app.badge"
    }
  }

  /// Categories shown in the filter bar (excludes `.all`).
  static var filterCases: [LibraryPlatformCategory] {
    [.gameCube, .wii, .wiiWare]
  }
}

extension LibraryPlatformCategory {
  /// The bucket for another library's game, from its platform slug (`ContinuityLibraryEntry.game.platform`).
  /// A remote catalog cannot tell WiiWare from Wii discs, so it has no WiiWare bucket.
  init?(remotePlatform: String) {
    switch remotePlatform {
    case "gc": self = .gameCube
    case "wii": self = .wii
    default: return nil
    }
  }

  /// How many of another library's games each platform holds.
  static func remoteCounts(_ platforms: [String]) -> [LibraryPlatformCategory: Int] {
    platforms.reduce(into: [:]) { counts, platform in
      if let category = LibraryPlatformCategory(remotePlatform: platform) { counts[category, default: 0] += 1 }
    }
  }
}

/// DiscIO::Platform raw values from Source/Core/DiscIO/Enums.h.
enum DiscIOPlatform: Int {
  case gameCubeDisc = 0
  case triforce = 1
  case wiiDisc = 2
  case wiiWAD = 3
  case elfOrDOL = 4
}

/// Persists per-file platform overrides set via multi-select.
enum LibraryPlatformOverrideStore {
  private static let key = "library_platform_overrides"

  static func load() -> [String: LibraryPlatformCategory] {
    guard let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: String] else { return [:] }
    var result: [String: LibraryPlatformCategory] = [:]
    for (path, value) in raw {
      if let cat = LibraryPlatformCategory(rawValue: value), cat != .all {
        result[path] = cat
      }
    }
    return result
  }

  static func save(_ overrides: [String: LibraryPlatformCategory]) {
    var raw: [String: String] = [:]
    for (path, cat) in overrides where cat != .all {
      raw[path] = cat.rawValue
    }
    UserDefaults.standard.set(raw, forKey: key)
  }

  static func setOverride(_ category: LibraryPlatformCategory?, forFilePath path: String) {
    var map = load()
    if let category, category != .all {
      map[path] = category
    } else {
      map.removeValue(forKey: path)
    }
    save(map)
  }

  static func batchSetOverride(_ category: LibraryPlatformCategory?, forFilePaths paths: [String]) {
    var map = load()
    for path in paths {
      if let category, category != .all {
        map[path] = category
      } else {
        map.removeValue(forKey: path)
      }
    }
    save(map)
  }
}

enum LibraryPlatformMapper {
  /// Maps a game to its library filter category, honoring an optional user override.
  static func category(for item: TVGameItem, override: LibraryPlatformCategory? = nil) -> LibraryPlatformCategory {
    if let override, override != .all { return override }
    return detectedCategory(for: item)
  }

  /// Detected category from DiscIO platform and file extension.
  static func detectedCategory(for item: TVGameItem) -> LibraryPlatformCategory {
    if let platform = DiscIOPlatform(rawValue: Int(item.platform)) {
      switch platform {
      case .gameCubeDisc, .triforce, .elfOrDOL:
        return .gameCube
      case .wiiDisc:
        return .wii
      case .wiiWAD:
        return .wiiWare
      }
    }
    if fileExtension(for: item) == "wad" { return .wiiWare }
    return .gameCube
  }

  /// Categories present in the library (excluding `.all`). Used to decide tab visibility.
  static func availableCategories(in games: [TVGameItem], overrides: [String: LibraryPlatformCategory] = LibraryPlatformOverrideStore.load()) -> Set<LibraryPlatformCategory> {
    var set = Set<LibraryPlatformCategory>()
    for item in games {
      let override = overrides[item.filePath]
      set.insert(category(for: item, override: override))
    }
    return set
  }

  static func count(in games: [TVGameItem], for filter: LibraryPlatformCategory, overrides: [String: LibraryPlatformCategory] = LibraryPlatformOverrideStore.load()) -> Int {
    if filter == .all { return games.count }
    return games.filter { category(for: $0, override: overrides[$0.filePath]) == filter }.count
  }

  private static func fileExtension(for item: TVGameItem) -> String {
    if let url = URL(string: item.filePath), !url.pathExtension.isEmpty {
      return url.pathExtension.lowercased()
    }
    return (item.filePath as NSString).pathExtension.lowercased()
  }
}

/// Cover-template system used by GameGridItem placeholders.
enum LibraryGameSystem {
  case gameCube
  case wii

  static func from(item: TVGameItem) -> LibraryGameSystem {
    switch LibraryPlatformMapper.category(for: item, override: LibraryPlatformOverrideStore.load()[item.filePath]) {
    case .wii, .wiiWare:
      return .wii
    case .all, .gameCube:
      return .gameCube
    }
  }

  var templateImageName: String {
    switch self {
    // Logo-free in every build: no GameCube, Wii or Nintendo marks, and screenshots match what ships.
    case .gameCube: return "GCCoverTemplate-NoLogo"
    case .wii: return "WiiCoverTemplate-NoLogo"
    }
  }
}

// MARK: - Shared pill/glass chrome

/// "Liquid glass" background shared by every platform-filter/search pill so
/// the tvOS-only bar and the iOS combined search+filter bar (see
/// `LibrarySearchFilterBar`) can never visually drift apart.
///
/// Glass starts at 26.1, not 26.0: on iOS 26.0 `glassEffect()` resolves to a
/// missing weak symbol and aborts at launch (Sentry ICUBE-86, issue #47). The
/// material fallback below serves 26.0 like every earlier OS.
@ViewBuilder
func libraryFilterGlassBackground<S: Shape>(_ shape: S) -> some View {
  if #available(iOS 26.1, tvOS 26.1, *) {
    shape
      .fill(.clear)
      .glassEffect()
  } else {
    shape
      .fill(.ultraThinMaterial)
      .overlay(
        shape.stroke(.white.opacity(0.12), lineWidth: 1)
      )
  }
}

/// Shared pill chrome for a single platform-filter option, used by both the
/// tvOS-only `LibraryPlatformFilterBar` and the iOS `LibrarySearchFilterBar`.
@ViewBuilder
func libraryPlatformFilterPill(
  category: LibraryPlatformCategory,
  count: Int,
  isSelected: Bool,
  console: ConsoleStyle? = nil,
  action: @escaping () -> Void
) -> some View {
  Button(action: action) {
    HStack(spacing: 3) {
      Text(category.displayName)
        .font(.caption.weight(isSelected ? .semibold : .regular))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
      if count > 0 {
        Text("\(count)")
          .font(.caption2.weight(.medium))
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .fixedSize(horizontal: true, vertical: false)
    .consoleDockItem(console, selected: isSelected) {
      $0.foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        .background {
          if isSelected { Capsule(style: .continuous).fill(Color.accentColor.opacity(0.18)) }
        }
        .contentShape(Capsule(style: .continuous))
    }
  }
  .buttonStyle(.plain)
  .accessibilityLabel("\(category.displayName), \(count) \(L("games"))")
  .accessibilityAddTraits(isSelected ? .isSelected : [])
}

// MARK: - Platform filter tab bar (tvOS)

/// Floating segmented filter; hidden when only one platform exists. tvOS keeps
/// this standalone pill bar (its search is the native `.searchable` field via
/// the tvOS search sheet). iOS uses the combined `LibrarySearchFilterBar`
/// instead so the pills and search affordance always share one row.
struct LibraryPlatformFilterBar: View {
  @Binding var selection: LibraryPlatformCategory
  let games: [TVGameItem]
  let overrides: [String: LibraryPlatformCategory]
  var onSelectionChange: (() -> Void)?

  private var visibleCategories: [LibraryPlatformCategory] {
    let available = LibraryPlatformMapper.availableCategories(in: games, overrides: overrides)
    return [.all] + LibraryPlatformCategory.filterCases.filter { available.contains($0) }
  }

  var body: some View {
    if LibraryPlatformMapper.availableCategories(in: games, overrides: overrides).count > 1 {
      HStack(spacing: 4) {
        ForEach(visibleCategories) { cat in
          filterButton(for: cat)
        }
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 5)
      .background { libraryFilterGlassBackground(Capsule(style: .continuous)) }
      .clipShape(Capsule(style: .continuous))
      .padding(.horizontal, 16)
      .padding(.bottom, 4)
    }
  }

  @ViewBuilder
  private func filterButton(for cat: LibraryPlatformCategory) -> some View {
    let count = LibraryPlatformMapper.count(in: games, for: cat, overrides: overrides)
    let isSelected = selection == cat
    libraryPlatformFilterPill(category: cat, count: count, isSelected: isSelected) {
      selection = cat
      #if os(iOS)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      #endif
      onSelectionChange?()
    }
  }
}

// MARK: - Other libraries in the filter bar

/// A library that is not this device's: a nearby device sharing its games, an Emulation Server, or a RomM
/// server. The filter bar lists them after the platforms, and choosing one shows its games in the grid.
struct LibrarySourcePill: Identifiable, Equatable {
  let id: String
  let name: String
  /// SF Symbol for the kind of device or server.
  let glyph: String
  /// Games it holds, once that is known.
  var count: Int?
  /// Not paired or connected yet: choosing it starts that.
  var needsSetup = false

  /// What VoiceOver reads for the pill.
  var accessibilityLabel: String {
    if needsSetup { return String(format: L("%@, not connected"), name) }
    guard let count else { return name }
    return "\(name), \(count) \(L("games"))"
  }
}

// MARK: - Combined search + platform filter bar (iOS)

#if os(iOS) || targetEnvironment(macCatalyst)
/// Unified iOS library search + platform-filter bar, ported from iFly's
/// `searchFilterBar`/`activeFilterChip`/`searchTextField` pattern (see
/// iFly/Sources/UI/Views/LibraryView+Grid.swift). Replaces the previous
/// combination of a top nav-bar `.searchable` field (`LibrarySearchableModifier`)
/// and a separate bottom pill bar (`LibraryPlatformFilterBar`) — those lived in
/// two different containers (top vs. bottom), and pre-iOS-26 `.searchable`'s
/// `.navigationBarDrawer(displayMode: .always)` placement always forced the
/// search field onto its own row below the title bar, wasting vertical space
/// even on a wide iPad where the field could sit inline. That's the root cause
/// of the "search icon renders below when plenty of horizontal space exists"
/// report.
///
/// Collapsed: the horizontally-scrolling platform pills (hidden when only one
/// platform exists) and a standalone search button share ONE row, with the
/// search button pinned trailing. Expanded (tap the search button): both morph
/// into a single glass bar holding a menu-driven "active filter" chip (tap to
/// change platform without leaving search) and a full-width text field.
/// Collapsed and expanded states share the same row height so the library
/// grid's bottom inset never jumps between them.
///
/// Other libraries (`sources`: nearby devices, Emulation Servers, RomM) follow
/// the platform pills, after iFly's nearby pills. Choosing one sets
/// `sourceSelection` and the library shows that library's games in place;
/// choosing a platform clears it. The chosen library's own platform pills
/// (`sourcePlatforms`, from its catalog) follow its pill when it holds more
/// than one platform, as iFly's remote console pills do.
struct LibrarySearchFilterBar: View {
  @Environment(\.appConsoleStyle) private var console
  @Binding var selection: LibraryPlatformCategory
  @Binding var searchText: String
  @Binding var isExpanded: Bool
  var searchFieldFocus: FocusState<Bool>.Binding
  let games: [TVGameItem]
  let overrides: [String: LibraryPlatformCategory]
  var sources: [LibrarySourcePill] = []
  /// The id of the source the grid shows, or nil for this device's library.
  var sourceSelection: Binding<String?> = .constant(nil)
  /// The selected source's games per platform, read from its catalog.
  var sourcePlatforms: [LibraryPlatformCategory: Int] = [:]
  /// The platform pill chosen within the selected source.
  var sourcePlatformSelection: Binding<LibraryPlatformCategory> = .constant(.all)
  var onSelectionChange: (() -> Void)?

  private static let rowMinHeight: CGFloat = 30
  private static let barCornerRadius: CGFloat = 22
  private static let searchButtonDimension: CGFloat = 46
  /// A long device or server name truncates here instead of pushing the other pills away.
  private static let sourceNameMaxWidth: CGFloat = 140
  private static let sourceDividerHeight: CGFloat = 16

  /// More than one platform is present, so the platform pills are a real choice.
  private var hasPlatformChoice: Bool {
    LibraryPlatformMapper.availableCategories(in: games, overrides: overrides).count > 1
  }

  /// With a single platform and other libraries to switch to, "All" alone stands for this device's library.
  private var visibleCategories: [LibraryPlatformCategory] {
    guard hasPlatformChoice else { return [.all] }
    let available = LibraryPlatformMapper.availableCategories(in: games, overrides: overrides)
    return [.all] + LibraryPlatformCategory.filterCases.filter { available.contains($0) }
  }

  /// Pills matter once there is something to switch between: platforms, or another library.
  private var showsPillScroll: Bool {
    hasPlatformChoice || !sources.isEmpty
  }

  private var selectedSource: LibrarySourcePill? {
    sources.first { $0.id == sourceSelection.wrappedValue }
  }

  /// "All" and each platform the selected source holds, when it holds more than one; nothing otherwise.
  private var sourcePlatformChoices: [LibraryPlatformCategory] {
    let available = LibraryPlatformCategory.filterCases.filter { (sourcePlatforms[$0] ?? 0) > 0 }
    return available.count > 1 ? [.all] + available : []
  }

  private func sourcePlatformCount(_ category: LibraryPlatformCategory) -> Int {
    category == .all ? sourcePlatforms.values.reduce(0, +) : sourcePlatforms[category] ?? 0
  }

  private func selectSourcePlatform(_ category: LibraryPlatformCategory) {
    sourcePlatformSelection.wrappedValue = category
    onSelectionChange?()
  }

  /// The selected source's name, with its platform pill when one other than All is chosen.
  private var selectedSourceTitle: String? {
    guard let selectedSource else { return nil }
    let platform = sourcePlatformSelection.wrappedValue
    return platform == .all ? selectedSource.name : "\(selectedSource.name) · \(platform.displayName)"
  }

  private func select(_ category: LibraryPlatformCategory) {
    sourceSelection.wrappedValue = nil
    selection = category
    onSelectionChange?()
  }

  private func select(_ source: LibrarySourcePill) {
    sourceSelection.wrappedValue = source.id
    onSelectionChange?()
  }

  var body: some View {
    HStack(spacing: 10) {
      if isExpanded {
        expandedBar
      } else {
        collapsedBar
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 4)
    .animation(.easeInOut(duration: 0.25), value: isExpanded)
  }

  @ViewBuilder
  private var expandedBar: some View {
    HStack(spacing: 8) {
      if showsPillScroll {
        activeFilterChip
      }
      searchField
    }
    .frame(minHeight: Self.rowMinHeight)
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
    .consoleDock(console) { bar in
      let shape = RoundedRectangle(cornerRadius: Self.barCornerRadius, style: .continuous)
      bar.background { libraryFilterGlassBackground(shape) }
        .clipShape(shape)
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
  }

  @ViewBuilder
  private var collapsedBar: some View {
    if showsPillScroll {
      pillScroll
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: Self.rowMinHeight)
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .consoleDock(console) {
          $0.background { libraryFilterGlassBackground(Capsule(style: .continuous)) }
            .clipShape(Capsule(style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        }
    } else {
      Spacer(minLength: 0)
    }
    searchIconButton
  }

  private var pillScroll: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 4) {
          ForEach(visibleCategories) { cat in
            let count = LibraryPlatformMapper.count(in: games, for: cat, overrides: overrides)
            libraryPlatformFilterPill(category: cat, count: count, isSelected: selectedSource == nil && selection == cat, console: console) {
              select(cat)
              UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            .id(cat)
          }
          if !sources.isEmpty {
            Divider().frame(height: Self.sourceDividerHeight)
            ForEach(sources) { source in
              sourcePill(source)
                .id(source.id)
              if source.id == sourceSelection.wrappedValue, !sourcePlatformChoices.isEmpty {
                sourcePlatformPills(of: source)
              }
            }
          }
        }
      }
      .onChange(of: selection) { _, newValue in
        guard selectedSource == nil else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
          proxy.scrollTo(newValue, anchor: .center)
        }
      }
      .onChange(of: sourceSelection.wrappedValue) { _, id in
        guard let id else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
          proxy.scrollTo(id, anchor: .center)
        }
      }
    }
  }

  /// The selected library's own platform pills, right after its pill and set apart from it, as in iFly.
  @ViewBuilder
  private func sourcePlatformPills(of source: LibrarySourcePill) -> some View {
    Divider().frame(height: Self.sourceDividerHeight)
    ForEach(sourcePlatformChoices) { cat in
      libraryPlatformFilterPill(
        category: cat, count: sourcePlatformCount(cat), isSelected: sourcePlatformSelection.wrappedValue == cat, console: console
      ) {
        withAnimation(.easeInOut(duration: 0.2)) { selectSourcePlatform(cat) }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
      }
      .id(source.id + "/" + cat.rawValue)
    }
  }

  /// One other library: its kind, its name, and its game count, or a link mark while it is not connected.
  private func sourcePill(_ source: LibrarySourcePill) -> some View {
    let isSelected = sourceSelection.wrappedValue == source.id
    return Button {
      withAnimation(.easeInOut(duration: 0.2)) { select(source) }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    } label: {
      HStack(spacing: 4) {
        Image(systemName: source.glyph)
          .font(.caption2) // design-lint: allow same type as the platform chips beside it (in the baseline)
        Text(source.name)
          .font(.caption.weight(isSelected ? .semibold : .regular)) // design-lint: allow same type as the platform chips beside it (in the baseline)
          .lineLimit(1)
          .frame(maxWidth: Self.sourceNameMaxWidth)
          .fixedSize(horizontal: true, vertical: false)
        if source.needsSetup {
          Image(systemName: "link")
            .font(.caption2) // design-lint: allow same type as the platform chips beside it (in the baseline)
            .foregroundStyle(.secondary)
        } else if let count = source.count, count > 0 {
          Text("\(count)")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .consoleDockItem(console, selected: isSelected) {
        $0.foregroundStyle(isSelected ? Color.accentColor : Color.primary)
          .background {
            if isSelected { Capsule(style: .continuous).fill(Color.accentColor.opacity(0.18)) }
          }
          .contentShape(Capsule(style: .continuous))
      }
    }
    .buttonStyle(.plain)
    .accessibilityLabel(source.accessibilityLabel)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  /// Expanded-state chip showing the active platform filter; tap to pick another
  /// without collapsing the search field.
  private var activeFilterChip: some View {
    Menu {
      ForEach(visibleCategories) { cat in
        Button {
          withAnimation(.easeInOut(duration: 0.2)) { select(cat) }
        } label: {
          if selectedSource == nil, selection == cat {
            Label(cat.displayName, systemImage: "checkmark")
          } else {
            Text(cat.displayName)
          }
        }
      }
      if !sources.isEmpty {
        Section {
          ForEach(sources) { source in
            Button {
              withAnimation(.easeInOut(duration: 0.2)) { select(source) }
            } label: {
              Label(source.name, systemImage: selectedSource == source ? "checkmark" : source.glyph)
            }
          }
        }
      }
      if let selectedSource, !sourcePlatformChoices.isEmpty {
        Section(selectedSource.name) {
          ForEach(sourcePlatformChoices) { cat in
            Button {
              withAnimation(.easeInOut(duration: 0.2)) { selectSourcePlatform(cat) }
            } label: {
              if sourcePlatformSelection.wrappedValue == cat {
                Label(cat.displayName, systemImage: "checkmark")
              } else {
                Text(cat.displayName)
              }
            }
          }
        }
      }
    } label: {
      HStack(spacing: 4) {
        Text(selectedSourceTitle ?? selection.displayName)
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)
          .frame(maxWidth: Self.sourceNameMaxWidth)
          .fixedSize(horizontal: true, vertical: false)
        Image(systemName: "chevron.down")
          .font(.caption2.weight(.semibold))
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      .consoleDockItem(console, selected: true) {
        $0.foregroundStyle(.white).background(Capsule().fill(Color.accentColor))
      }
    }
    .buttonStyle(.plain)
    .fixedSize()
    .accessibilityLabel("\(L("Platform filter")): \(selectedSourceTitle ?? selection.displayName)")
  }

  /// Expanded-state full-width text field with leading magnifier and a clear (x).
  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(.secondary)
      TextField(L("Search Games"), text: $searchText)
        .textFieldStyle(.plain)
        .focused(searchFieldFocus)
        .submitLabel(.search)
        .autocorrectionDisabled(true)
        .textInputAutocapitalization(.never)
        .onSubmit { searchFieldFocus.wrappedValue = false }
      Button(action: clearOrDismiss) {
        Image(systemName: "xmark.circle.fill")
          .foregroundStyle(.secondary)
          .frame(width: 28, height: 28)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(searchText.isEmpty ? L("Dismiss search") : L("Clear search"))
    }
    .frame(maxWidth: .infinity)
  }

  /// Collapsed-state standalone search button (its own glass pill). Carries an
  /// accent badge when a query is active, so a filtering search stays visible
  /// even with the field shut.
  private var searchIconButton: some View {
    Button(action: expandSearch) {
      ZStack(alignment: .topTrailing) {
        Image(systemName: "magnifyingglass")
          .font(.title3)
          .foregroundStyle(searchText.isEmpty ? Color.primary : Color.accentColor)
        if !searchText.isEmpty {
          Circle()
            .fill(Color.accentColor)
            .frame(width: 7, height: 7)
            .offset(x: 5, y: -3)
        }
      }
      .frame(width: Self.searchButtonDimension, height: Self.searchButtonDimension)
      .contentShape(Rectangle())
      .consoleDock(console) {
        $0.background { libraryFilterGlassBackground(Circle()) }
          .clipShape(Circle())
          .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
      }
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      searchText.isEmpty
        ? L("Search games")
        : String(format: L("Search games (active query: %1$@)"), searchText)
    )
  }

  /// Open the inline search field and focus it. Focus is deferred one runloop
  /// turn: the `TextField` is inserted by the `isExpanded` flip above and
  /// doesn't exist yet this turn, so a synchronous focus assignment would
  /// target a not-yet-mounted view and no-op (expand, but no keyboard).
  private func expandSearch() {
    withAnimation(.easeInOut(duration: 0.25)) { isExpanded = true }
    DispatchQueue.main.async { searchFieldFocus.wrappedValue = true }
  }

  /// The x in the search field, two-step:
  /// - query present -> clear it, but keep the field open + focused so the
  ///   user can retype.
  /// - already empty -> dismiss: resign focus, which collapses the bar via
  ///   the caller's `onChange(of: searchFieldFocused)`.
  private func clearOrDismiss() {
    if searchText.isEmpty {
      searchFieldFocus.wrappedValue = false
    } else {
      searchText = ""
    }
  }
}
#endif

// MARK: - Multi-select action bar

/// The batch bar under the library while games are being selected. On tvOS it is a row of focusable chips the
/// remote reaches with Down from the grid; it stays up for the whole of selection mode, as iFly's does, so
/// Select All and Done are there before anything is picked.
struct LibrarySelectionActionBar: View {
  let state: LibrarySelectionBarState
  let onDelete: () -> Void
  let onFavorite: () -> Void
  let onUnfavorite: () -> Void
  let onPlatformOverride: (LibraryPlatformCategory?) -> Void
  let onSelectAll: () -> Void
  let onDeselectAll: () -> Void
  var onProperties: (() -> Void)?
  let onDone: () -> Void

  #if os(tvOS)
  @State private var showsPlatformChoices = false
  #endif

  /// How far a chip dims when it has nothing to act on.
  static let unavailableOpacity: Double = 0.4

  private var countText: String { "\(state.selectedCount) \(L("selected"))" }

  var body: some View {
    #if os(tvOS)
    tvBody
    #else
    touchBody
    #endif
  }

  #if os(tvOS)
  private var tvBody: some View {
    HStack(spacing: ICubeDesign.Spacing.m.rawValue) {
      Text(countText)
        .icubeText(.nav)
        .monospacedDigit()
        .foregroundStyle(ICubeDesign.color(.textPrimary))
        .fixedSize()
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: ICubeDesign.Spacing.s.rawValue) {
          actions
        }
        // Room for a focused chip's ring and lift inside the scroll view, which clips: chips scrolled out
        // must not draw over the count or Done.
        .padding(ICubeDesign.Spacing.s.rawValue)
      }
      .clipped()
      actionButton(L("Done"), systemImage: "checkmark", action: onDone)
        .accessibilityIdentifier("library.selection.done")
    }
    .buttonStyle(LibrarySelectionChipStyle())
    .padding(.horizontal, ICubeDesign.Spacing.l.rawValue)
    .padding(.vertical, ICubeDesign.Spacing.xs.rawValue)
    .icubePanel()
    .focusSection()
    .confirmationDialog(L("Platform"), isPresented: $showsPlatformChoices, titleVisibility: .visible) {
      platformChoices
    }
  }
  #else
  private var touchBody: some View {
    VStack(spacing: 8) {
      HStack {
        Text(countText)
          .font(.caption.weight(.semibold))
          .monospacedDigit()
        Spacer()
        Button(L("Done"), action: onDone)
          .font(.caption.weight(.semibold))
      }
      .padding(.horizontal, 4)

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 10) {
          actions
        }
        .padding(.horizontal, 4)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background { selectionBarBackground }
    .padding(.horizontal, 12)
    .padding(.bottom, 4)
  }

  @ViewBuilder
  private var selectionBarBackground: some View {
    if #available(iOS 26.1, *) {
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .fill(.clear)
        .glassEffect()
    } else {
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .fill(.ultraThinMaterial)
        .overlay(
          RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(.white.opacity(0.12), lineWidth: 1)
        )
    }
  }
  #endif

  /// On a TV Select All leads (the one action an empty selection can take) and Delete sits last, away from
  /// where focus lands. Touch keeps its order.
  @ViewBuilder
  private var actions: some View {
    #if os(tvOS)
    selectAllButtons
    selectionButtons
    deleteButton
    #else
    deleteButton
    selectionButtons
    selectAllButtons
    #endif
  }

  private var deleteButton: some View {
    actionButton(L("Delete"), systemImage: "trash", role: .destructive, action: onDelete)
      .disabled(!state.canActOnSelection)
  }

  @ViewBuilder
  private var selectionButtons: some View {
    actionButton(L("Favorite"), systemImage: "star", action: onFavorite)
      .disabled(!state.canActOnSelection)
    actionButton(L("Unfavorite"), systemImage: "star.slash", action: onUnfavorite)
      .disabled(!state.canActOnSelection)
    if state.canShowProperties, let onProperties {
      actionButton(L("Properties"), systemImage: "info.circle", action: onProperties)
    }
    platformMenu
      .disabled(!state.canActOnSelection)
  }

  @ViewBuilder
  private var selectAllButtons: some View {
    actionButton(L("Select All"), systemImage: "checkmark.circle", action: onSelectAll)
      .selectionAvailability(state.canSelectAll)
    actionButton(L("Deselect All"), systemImage: "circle", action: onDeselectAll)
      .selectionAvailability(state.canDeselectAll)
  }

  @ViewBuilder
  private var platformMenu: some View {
    #if os(tvOS)
    // A dialog, not a `Menu`: a menu inside the bar's scroll view is not dependable under the remote.
    actionButton(L("Platform"), systemImage: "arrow.left.arrow.right") { showsPlatformChoices = true }
    #else
    Menu {
      platformChoices
    } label: {
      actionLabel(L("Platform"), systemImage: "arrow.left.arrow.right")
    }
    #endif
  }

  @ViewBuilder
  private var platformChoices: some View {
    Button(L("Platform: Auto")) { onPlatformOverride(nil) }
    #if !os(tvOS)
    Divider()
    #endif
    ForEach(LibraryPlatformCategory.filterCases) { cat in
      Button(cat.displayName) { onPlatformOverride(cat) }
    }
  }

  private func actionButton(_ title: String, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
    Button(role: role, action: action) {
      actionLabel(title, systemImage: systemImage)
    }
  }

  private func actionLabel(_ title: String, systemImage: String) -> some View {
    #if os(tvOS)
    Label(title, systemImage: systemImage)
      .icubeText(.tag)
      .labelStyle(.titleAndIcon)
      .lineLimit(1)
      .fixedSize()
    #else
    Label(title, systemImage: systemImage)
      .font(.caption2.weight(.medium)) // design-lint: allow same type as the platform chips beside it (in the baseline)
      .labelStyle(.titleAndIcon)
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
    #endif
  }
}

private extension View {
  /// Select All and Deselect All each end their own availability when pressed. On a TV a chip that turned
  /// unfocusable under the remote would throw focus out of the bar, so there it only dims and a press does
  /// nothing; touch disables it.
  @ViewBuilder
  func selectionAvailability(_ available: Bool) -> some View {
    #if os(tvOS)
    opacity(available ? 1 : LibrarySelectionActionBar.unavailableOpacity)
    #else
    disabled(!available)
    #endif
  }
}

#if os(tvOS)
/// One chip of the tvOS batch bar: a quiet capsule that fills with the accent and lifts under focus.
private struct LibrarySelectionChipStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    LibrarySelectionChip(label: configuration.label, isPressed: configuration.isPressed)
  }
}

/// Focus is read here: a `ButtonStyle` property's `@Environment(\.isFocused)` does not update on tvOS.
private struct LibrarySelectionChip<Label: View>: View {
  let label: Label
  let isPressed: Bool
  @Environment(\.isFocused) private var isFocused
  @Environment(\.isEnabled) private var isEnabled

  private static var pressedScale: CGFloat { 0.97 }

  var body: some View {
    let accent = ICubeDesign.color(.accent)
    label
      .foregroundStyle(ICubeDesign.color(.textPrimary))
      .padding(.horizontal, ICubeDesign.Spacing.m.rawValue)
      .padding(.vertical, ICubeDesign.Spacing.s.rawValue)
      .background(Capsule().fill(isFocused ? ICubeDesign.color(.selectedFill) : ICubeDesign.color(.rowSurface)))
      .overlay(Capsule().strokeBorder(isFocused ? accent : ICubeDesign.color(.hairline),
                                      lineWidth: isFocused ? ICubeDesign.Line.hairline.rawValue * 2 : ICubeDesign.Line.hairline.rawValue))
      .opacity(isEnabled ? 1 : LibrarySelectionActionBar.unavailableOpacity)
      .scaleEffect(isPressed ? Self.pressedScale : (isFocused ? ICubeDesign.Motion.rowFocusScale : 1))
      .animation(ICubeDesign.Motion.focusSpring, value: isFocused)
      .focusEffectDisabled()
  }
}
#endif
