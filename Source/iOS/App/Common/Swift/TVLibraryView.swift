import SkinKitWidgets
import PVOnboarding
import PVOnboardingCore
import SwiftUI
import UIKit
import GameController
import PVHelp
import PVLiveContainer
import PVWebServer
import UniformTypeIdentifiers
#if os(iOS)
#endif
import Combine

#if os(iOS) || targetEnvironment(macCatalyst)
import UniformTypeIdentifiers
#if canImport(TipKit)
import TipKit
#endif
private struct KeyCommandHostView: UIViewRepresentable {
  let onLeft: () -> Void
  let onRight: () -> Void
  let onUp: () -> Void
  let onDown: () -> Void
  let onEnter: () -> Void
  let onSpace: () -> Void
  var onPageUp: () -> Void = {}
  var onPageDown: () -> Void = {}
  var onHome: () -> Void = {}
  var onEnd: () -> Void = {}
  /// False while the search field has the keyboard. On a Mac, turning true again (search left) takes the
  /// keyboard back, so the arrow keys move the grid's highlight again without a click.
  var isActive = true
  func makeUIView(context: Context) -> KeyInputView {
    let v = KeyInputView()
    assignHandlers(to: v)
    v.wasActive = isActive
    DispatchQueue.main.async { _ = v.becomeFirstResponder() }
    return v
  }

  func updateUIView(_ uiView: KeyInputView, context: Context) {
    // Fresh closures: the ones made with the view captured the column count of the first layout.
    assignHandlers(to: uiView)
#if targetEnvironment(macCatalyst)
    if isActive && !uiView.wasActive { DispatchQueue.main.async { _ = uiView.becomeFirstResponder() } }
#endif
    uiView.wasActive = isActive
  }

  private func assignHandlers(to v: KeyInputView) {
    v.onLeft = onLeft
    v.onRight = onRight
    v.onUp = onUp
    v.onDown = onDown
    v.onEnter = onEnter
    v.onSpace = onSpace
    v.onPageUp = onPageUp
    v.onPageDown = onPageDown
    v.onHome = onHome
    v.onEnd = onEnd
  }
}
#endif // os(iOS) || targetEnvironment(macCatalyst)

// MARK: - Game Grid Item with Focus Management

enum LibraryLayout {
  /// GameGridItem has a 12 pt title gap and an optional caption with spacing and insets.
  static func pageRows(height: CGFloat, cover: CGFloat, spacing: CGFloat, headline: CGFloat, caption: CGFloat?) -> Int {
    let labels = labelHeight(headline, caption)
    return max(1, Int(height / max(1, cover + labels + spacing)))
  }

  static var cardSize: CGSize {
#if os(tvOS)
    return CGSize(width: 260, height: 390)
#else
    return CGSize(width: 140, height: 210)
#endif
  }
  /// Accessibility text sizes get a wide column whatever the grid zoom is.
  static func accessibilityColumns(availableWidth: CGFloat, spacing: CGFloat) -> Int {
    let fitting = Int((max(0, availableWidth) + spacing) / (accessibilityColumnWidth + spacing))
    return min(accessibilityMaxColumns, max(1, fitting))
  }

  private static let accessibilityColumnWidth: CGFloat = 240
  private static let accessibilityMaxColumns = 8
  /// Widest lone cover under accessibility text, which leaves room for the enlarged title and toolbar.
  private static let accessibilitySingleCoverWidth: CGFloat = 254

  /// Width of the cover when the grid shows one per row: no wider than a portrait phone's grid, and no
  /// taller than the part of the grid on screen, down to the standard cover size.
  static func singleCoverWidth(availableWidth: CGFloat, visibleHeight: CGFloat, accessibility: Bool) -> CGFloat {
    guard !accessibility else { return min(availableWidth, accessibilitySingleCoverWidth) }
    let fitting = min(LibraryGridZoom.referenceWidth, visibleHeight * cardSize.width / cardSize.height)
    return min(availableWidth, max(cardSize.width, fitting))
  }

  /// A wide phone can fit four large cases across but leave the first title
  /// below the dock. Fit the cover to the usable height before applying zoom.
  /// Keep a readable column width on short screens and for larger type.
  static func compactColumns(availableWidth: CGFloat, height: CGFloat, spacing: CGFloat,
                             headline: CGFloat, caption: CGFloat?) -> Int {
    let coverHeight = max(0, height - labelHeight(headline, caption))
    let target = max(100, min(cardSize.width, coverHeight * cardSize.width / cardSize.height))
    let fitting = Int((max(0, availableWidth) + spacing) / (target + spacing))
    return min(8, max(2, fitting))
  }

  private static func labelHeight(_ headline: CGFloat, _ caption: CGFloat?) -> CGFloat {
    12 + 2 * headline + (caption.map { $0 + 10 } ?? 0)
  }

  /// Fit cover artwork to its grid slot while preserving the standard case aspect ratio.
  static func cardSize(availableWidth: CGFloat, columns: Int, spacing: CGFloat) -> CGSize {
    let count = max(1, columns)
    let width = max(0, (availableWidth - CGFloat(count - 1) * spacing) / CGFloat(count))
    return CGSize(width: width, height: width * cardSize.height / cardSize.width)
  }
}

private final class KeyInputView: UIView {
  var onLeft: (() -> Void)?
  var onRight: (() -> Void)?
  var onUp: (() -> Void)?
  var onDown: (() -> Void)?
  var onEnter: (() -> Void)?
  var onSpace: (() -> Void)?
  var onPageUp: (() -> Void)?
  var onPageDown: (() -> Void)?
  var onHome: (() -> Void)?
  var onEnd: (() -> Void)?
  /// `KeyCommandHostView.isActive` at the last update.
  var wasActive = true
  override var canBecomeFirstResponder: Bool { true }
  override var keyCommands: [UIKeyCommand]? {
    let commands = [
      UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handleLeft)),
      UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleRight)),
      UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(handleUp)),
      UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(handleDown)),
      UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(handleEnter)),
      UIKeyCommand(input: " ", modifierFlags: [], action: #selector(handleSpace)),
      UIKeyCommand(input: UIKeyCommand.inputPageUp, modifierFlags: [], action: #selector(handlePageUp)),
      UIKeyCommand(input: UIKeyCommand.inputPageDown, modifierFlags: [], action: #selector(handlePageDown)),
      UIKeyCommand(input: UIKeyCommand.inputHome, modifierFlags: [], action: #selector(handleHome)),
      UIKeyCommand(input: UIKeyCommand.inputEnd, modifierFlags: [], action: #selector(handleEnd)),
    ]
    // Since iOS 15 the scroll view's own arrow, space and page-key scrolling comes first unless asked
    // otherwise, so on a Mac these keys scrolled the grid instead of moving its highlight.
    for command in commands { command.wantsPriorityOverSystemBehavior = true }
    return commands
  }
  @objc private func handleLeft() { onLeft?() }
  @objc private func handleRight() { onRight?() }
  @objc private func handleUp() { onUp?() }
  @objc private func handleDown() { onDown?() }
  @objc private func handleEnter() { onEnter?() }
  @objc private func handleSpace() { onSpace?() }
  @objc private func handlePageUp() { onPageUp?() }
  @objc private func handlePageDown() { onPageDown?() }
  @objc private func handleHome() { onHome?() }
  @objc private func handleEnd() { onEnd?() }
}

// MARK: - Retro UI Helpers

extension TVGameItem: Identifiable {}

private extension View {
  func neonGlowBorder(active: Bool, cornerRadius: CGFloat = 16) -> some View {
    modifier(NeonGlowBorder(active: active, cornerRadius: cornerRadius))
  }

  func retroFocusScale(active: Bool) -> some View {
    self
      .scaleEffect(active ? 1.10 : 1.0)
      .animation(.spring(response: 0.35, dampingFraction: 0.75, blendDuration: 0.0), value: active)
  }
}

// MARK: - Clean Game Card Implementation
// All game card logic is now inline in GameGridItem for better control

@MainActor
final class TVLibraryViewModel: ObservableObject {
  /// Backing collection of games shown in the grid. Without "Show patched versions as separate library items"
  /// it leaves out patched copies and saved mods; `allGames` has them.
  @Published var games: [TVGameItem] = []
  @Published private(set) var receivedLocalScan = false
  /// Invalidates same-reference cards after a metadata projection changes.
  @Published private(set) var metadataRevision: UInt = 0
  /// Every game the library found, patched copies and saved mods included.
  @Published private(set) var allGames: [TVGameItem] = []
  /// Patched copies and saved mods by the game ID of the game they are made from.
  @Published private(set) var moddedVariantsByGameID: [String: [TVGameItem]] = [:]
  /// File paths of the patched copies and saved mods, worked out once per scan.
  private var moddedPaths: Set<String> = []
  private var isModded: ModdedLibrary.Classifier { { [moddedPaths] in moddedPaths.contains($0) } }
  /// Indicates whether a metadata rescan is in progress
  @Published var isRescanning: Bool = false
  /// Ensures the initial metadata kick-off runs once
  @Published var didKickoffInitialMetadata: Bool = false
  /// Holds a pending selection when a game is already running
  @Published var pendingSelection: TVGameItem?
  /// Controls the replace-running-game confirmation dialog
  @Published var showReplaceAlert: Bool = false
  /// The currently running or most recently launched game
  @Published var currentGame: TVGameItem?
  /// Grouped items by deduplication key
  @Published var groupsByKey: [String: [TVGameItem]] = [:]

  private var cancellables = Set<AnyCancellable>()
  private var showPatchedSeparately = ModdedLibrary.showsPatchedSeparately()

  init() {
    LibraryCoordinator.shared.$games
      .map { ($0, LibraryCoordinator.shared.hasScannedLocal) }
      .receive(on: RunLoop.main)
      .sink { [weak self] items, scanned in
        self?.groupAndDedup(items: items)
        if scanned { self?.receivedLocalScan = true }
      }
      .store(in: &cancellables)
    LibraryCoordinator.shared.start()
  }

  /// Loads the current game list from the bridge
  func load() {
    let items = LibraryCoordinator.shared.games
    groupAndDedup(items: items)
  }

  /// Initiates a rescan and metadata fetch, then reloads the list
  func rescan() {
    guard !isRescanning else { return }
    isRescanning = true
    LibraryCoordinator.shared.refreshAll { [weak self] in
      Task { @MainActor in
        self?.isRescanning = false
      }
    }
  }

  /// Triggers metadata fetch on first appearance to populate artwork
  func kickoffInitialMetadataIfNeeded() {
    guard !didKickoffInitialMetadata, !isRescanning else { return }
    didKickoffInitialMetadata = true
    LibraryCoordinator.shared.refreshLocalWhenIdle()
  }

  func loadGameCubeMainMenu() {
    TVLibraryBridge.loadGameCubeMainMenu()
  }

#if !APPSTORE
  func performOnlineSystemUpdate() {
    TVLibraryBridge.performOnlineSystemUpdate()
  }
#endif

  private func isLocal(_ item: TVGameItem) -> Bool {
    if let scheme = URL(string: item.filePath)?.scheme?.lowercased() { return scheme == "file" }
    return item.filePath.hasPrefix("/")
  }

  private func key(for item: TVGameItem) -> String {
    // Use filePath as fallback when gameID is empty (common for remote games still being processed).
    // A modded disc (patched copy, mod descriptor) keeps its base game's ID but is its own game: grouping it
    // with the base would hide one of the two tiles and offer the other as an alternate source.
    let gameID = item.gameID.isEmpty || moddedPaths.contains(item.filePath) ? item.filePath : item.gameID
    return "\(gameID)|\(item.discNumber)|\(item.revision)"
  }

  private func groupAndDedup(items: [TVGameItem]) {
    metadataRevision &+= 1
#if DEBUG
    print("TVLibraryViewModel.groupAndDedup(): processing \(items.count) items")
#endif
    // Resolving the folders behind `ModdedBoot.isModdedPath` costs file system calls, so it happens once per item.
    moddedPaths = Set(items.map(\.filePath).filter(ModdedLibrary.defaultClassifier))
    var grouped: [String: [TVGameItem]] = [:]
    for it in items {
      let itemKey = key(for: it)
      let isRemote = !isLocal(it)
#if DEBUG
      print("  Item: '\(it.title)' -> Key: '\(itemKey)' (gameID: '\(it.gameID)', discNumber: \(it.discNumber), revision: \(it.revision), isRemote: \(isRemote), titleEmpty: \(it.title.isEmpty))")
#endif
      grouped[itemKey, default: []].append(it)
    }
#if DEBUG
    print("TVLibraryViewModel.groupAndDedup(): created \(grouped.count) groups")
#endif
    groupsByKey = grouped
    var representatives: [TVGameItem] = []
    for (groupKey, group) in grouped {
#if DEBUG
      print("  Group '\(groupKey)': \(group.count) items")
      for (idx, item) in group.enumerated() {
        print("    [\(idx)]: '\(item.title)' (isLocal: \(isLocal(item)), titleEmpty: \(item.title.isEmpty))")
      }
#endif
      if let local = group.first(where: { isLocal($0) }) {
#if DEBUG
        print("    -> Using local representative: '\(local.title)'")
#endif
        representatives.append(local)
      } else if let any = group.first {
#if DEBUG
        print("    -> Using first representative: '\(any.title)' (titleEmpty: \(any.title.isEmpty))")
#endif
        representatives.append(any)
      } else {
#if DEBUG
        print("    -> No representative found (empty group)")
#endif
      }
    }
#if DEBUG
    print("TVLibraryViewModel.groupAndDedup(): found \(representatives.count) representatives")
#endif
    // Sort games alphabetically using fallback to filename when title is empty
    let sorted = representatives.sorted { (a: TVGameItem, b: TVGameItem) -> Bool in
      let at: String = {
        if !a.title.isEmpty { return a.title }
        if let url = URL(string: a.filePath) { return url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.lastPathComponent }
        return a.filePath
      }()
      let bt: String = {
        if !b.title.isEmpty { return b.title }
        if let url = URL(string: b.filePath) { return url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.lastPathComponent }
        return b.filePath
      }()
      return at.localizedCaseInsensitiveCompare(bt) == .orderedAscending
    }
    allGames = sorted
    moddedVariantsByGameID = ModdedLibrary.variantsByGameID(in: sorted, isModded: isModded)
    games = ModdedLibrary.visible(sorted, showPatchedSeparately: showPatchedSeparately, isModded: isModded)
#if DEBUG
    print("TVLibraryViewModel.groupAndDedup(): final games count: \(games.count)")
#endif
  }

  /// Applies the "Show patched versions as separate library items" setting to the grid.
  func setShowPatchedSeparately(_ value: Bool) {
    guard value != showPatchedSeparately else { return }
    showPatchedSeparately = value
    games = ModdedLibrary.visible(allGames, showPatchedSeparately: value, isModded: isModded)
  }

  /// The patched copies and saved mods made from `item`. A patched copy has none of its own.
  func moddedVariants(for item: TVGameItem) -> [TVGameItem] {
    moddedPaths.contains(item.filePath) ? [] : moddedVariantsByGameID[item.gameID] ?? []
  }

  /// How a patched copy or saved mod tile differs from its game; nil for a base game.
  func moddedInfo(for item: TVGameItem) -> ModdedTileInfo? {
    ModdedLibrary.tileInfo(path: item.filePath, title: item.title, isModded: isModded)
  }

  func sources(for item: TVGameItem) -> [TVGameItem] {
    groupsByKey[key(for: item)] ?? [item]
  }
}

/// The content menus in the library toolbar and rail. On iOS these are SwiftUI `Menu`s; on tvOS,
/// where `Menu` has no usable presentation, the same content is pushed as a sheet. Owning the
/// title and icon here keeps the two platforms labelled identically.
enum TVToolbarSheet: String, Identifiable, CaseIterable {
  case view
  case importGames
  case system
  case sort

  var id: String { rawValue }

  var systemImage: String {
    switch self {
    case .view: return "square.grid.3x3"
    case .importGames: return "square.and.arrow.down"
    case .system: return "gamecontroller"
    case .sort: return "arrow.up.arrow.down"
    }
  }

  var title: String {
    switch self {
    case .view: return L("View Options")
    case .importGames: return L("Import")
    case .system: return L("System")
    case .sort: return L("Sort")
    }
  }
}

/// ICUBE-1AD exhausted the stack while building the compact empty state inside the
/// navigation and destination builders. Store the builder so those frames unwind
/// before SwiftUI evaluates the empty state. Wrapping an already-built view is too late.
struct EmptyLibraryScene<Content: View>: View {
  let content: () -> Content

  var body: some View { content() }
}

struct TVLibraryView: View {
  @Environment(\.appConsoleStyle) private var appConsoleStyle

  // MARK: - UI Settings

  @AppStorage(ConfigInterfaceDefaultsKey.backgroundStyle) private var backgroundStyle: BackgroundStyle = .animated
  @AppStorage(ConfigInterfaceDefaultsKey.showSubtitles) private var showSubtitles: Bool = true
  @AppStorage(ConfigInterfaceDefaultsKey.showPatchedSeparately) private var showPatchedSeparately: Bool = true

  // MARK: - Sort settings (persisted)

  /// Field to sort the library by. Persisted via AppStorage.
  @AppStorage("library_sort_field") private var sortField: SortField = .name
  /// Sort direction. true == ascending. Persisted via AppStorage.
  @AppStorage("library_sort_ascending") private var sortAscending: Bool = true

  // MARK: - Platform filter & grid density (persisted)

  @AppStorage("library_platform_filter") private var platformFilter: LibraryPlatformCategory = .all
#if !os(tvOS)
  /// Cover zoom of the touch and Mac grid; the slider and the pinch both write it (`LibraryGridZoom`).
  @AppStorage(LibraryGridZoom.storageKey) private var gridZoom: Double = LibraryGridZoom.defaultValue
  /// Covers per row of a pinch in progress, stored as a zoom once the fingers lift. A column count, so
  /// the library redraws only when the pinch reaches another one.
  @State private var pinchColumns: Int?
  /// True while fingers are down in a pinch. SwiftUI resets it when a pinch is cancelled, which ends no
  /// gesture, so the grid never stays on a pinch's columns.
  @GestureState private var isPinching = false
  /// Share the currently fitted grid scale with the zoom slider.
  @State private var gridZoomLayout = LibraryGridZoom.Layout(availableWidth: LibraryGridZoom.referenceWidth)
  @State private var showsGridZoomBar = false
#endif
#if os(tvOS)
  /// Cover size on a TV, chosen in the View menu. The columns follow from it (`LibraryGridSize.tvMetrics`).
  @AppStorage(LibraryGridSize.storageKey) private var libraryGridSize: LibraryGridSize = .comfortable
#endif
#if os(tvOS)
  /// Home, all games, or one platform. The left rail writes this; the grid reads it.
  @State private var tvLibraryDestination: TVLibraryRailDestination = .home
  /// L1/R1 rail stepping owns this controller scope, so a sheet over the library silences it.
  @State private var tvShoulderScopeID = UUID()
  /// The library card holding focus. The fast-scroll index writes it to land on the letter it jumped to, and the
  /// rail to hand focus back to the content when a right press finds nothing beside it.
  @FocusState private var tvCardFocus: TVCardFocus?
  /// The last card that held focus, where a right press out of the rail returns to.
  @State private var tvLastCardFocus: TVCardFocus?
  /// The rail holds focus. The content is disabled meanwhile: the expanded rail lies over the cards, and a press
  /// past the rail's first or last row would otherwise drop into them.
  @State private var tvRailHasFocus = false
#endif

  // MARK: - Multi-select state

  @State private var isSelectionMode = false
  @State private var selectedFilePaths: Set<String> = []
  @State private var platformOverridesVersion: Int = 0
  @State private var showBatchDeleteConfirm = false
  @State private var pendingBatchDeletePaths: Set<String> = []

  enum SortField: String, CaseIterable {
    case name = "name"
    /// File creation date for local items (a.k.a. "Added" / import date).
    case added = "added"
    /// Disc apploader/build date (offset 0x2440, "YYYY/MM/DD"). The on-disc
    /// dates GameCube/Wii volumes carry — the closest thing iCube has to a
    /// release date. There is no GameTDB release-date field on TVGameItem.
    case discDate = "discDate"

    var displayName: String {
      switch self {
      case .name: return L("Name")
      case .added: return L("Date Added")
      case .discDate: return L("Disc Date")
      }
    }

    var systemImage: String {
      switch self {
      case .name: return "textformat"
      case .added: return "clock"
      case .discDate: return "calendar"
      }
    }
  }

  /// Display title used for sorting/searching, falling back to filename when title is empty.
  private static func sortTitle(for item: TVGameItem) -> String {
    if !item.title.isEmpty { return item.title }
    if let url = URL(string: item.filePath) {
      return url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
    }
    return item.filePath
  }

  /// Resolve a local filesystem path from a TVGameItem.filePath (handles both
  /// bare `/path` and `file://` URLs). Returns nil for remote (webdav/http) items.
  private static func localPath(for item: TVGameItem) -> String? {
    if item.filePath.hasPrefix("/") { return item.filePath }
    if let url = URL(string: item.filePath), url.isFileURL { return url.path }
    return nil
  }

  /// Precompute local file dates once per sort pass (never call FileManager inside a comparator).
  /// Uses explicit import timestamps first, then filesystem creation date (not mtime — ROM copies
  /// preserve the source file's modification time from the PC).
  private func addedDates(for items: [TVGameItem]) -> [String: Date] {
    var map: [String: Date] = [:]
    for item in items {
      guard let path = Self.localPath(for: item) else { continue }
      guard let date = LibraryAddedDateStore.resolvedAddedDate(forPath: path) else { continue }
      map[item.filePath] = date
      map[path] = date
    }
    return map
  }

  private var platformOverrides: [String: LibraryPlatformCategory] {
    _ = platformOverridesVersion
    return LibraryPlatformOverrideStore.load()
  }

  private var showPlatformFilterBar: Bool {
    LibraryPlatformMapper.availableCategories(in: model.games, overrides: platformOverrides).count > 1
  }

#if !os(tvOS)
  /// Covers per row from the grid zoom, or the wide accessibility columns. A TV takes its columns from
  /// `libraryGridSize`.
  private func effectiveColumnCount(availableWidth: CGFloat, spacing: CGFloat, layout: LibraryGridZoom.Layout) -> Int {
    if libraryTextSize.isAccessibilityCategory {
      return LibraryLayout.accessibilityColumns(availableWidth: availableWidth, spacing: spacing)
    }
    return pinchColumns ?? layout.columns(zoom: gridZoom)
  }
#endif

  /// Full library pipeline: platform filter → search → sort.
  private func filteredGames(from games: [TVGameItem]) -> [TVGameItem] {
    applySort(matchingGames(from: games))
  }

  /// Counts and empty states do not need date metadata or sorted results.
  private func matchingGames(from games: [TVGameItem]) -> [TVGameItem] {
    let overrides = platformOverrides
    var result = games
    if showPlatformFilterBar, platformFilter != .all {
      result = result.filter {
        LibraryPlatformMapper.category(for: $0, override: overrides[$0.filePath]) == platformFilter
      }
    }
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !q.isEmpty {
      let needle = q.lowercased()
      result = result.filter { item in
        let title = item.title.lowercased()
        if title.contains(needle) { return true }
        if Self.sortTitle(for: item).lowercased().contains(needle) { return true }
        if item.gameID.lowercased().contains(needle) { return true }
        if item.makerLong.lowercased().contains(needle) { return true }
        if item.countryName.lowercased().contains(needle) { return true }
        if item.gametdbID.lowercased().contains(needle) { return true }
        if item.filePath.lowercased().contains(needle) { return true }
        if item.libraryTags.contains(where: { $0.localizedCaseInsensitiveContains(q) }) { return true }
        return false
      }
    }
    return result
  }

  /// Apply the persisted sort to an already-filtered list of games.
  private func applySort(_ games: [TVGameItem]) -> [TVGameItem] {
    let asc = sortAscending
    switch sortField {
    case .name:
      return games.sorted { a, b in
        let r = Self.sortTitle(for: a).localizedCaseInsensitiveCompare(Self.sortTitle(for: b))
        if r == .orderedSame { return Self.sortTitle(for: a) < Self.sortTitle(for: b) }
        return asc ? (r == .orderedAscending) : (r == .orderedDescending)
      }
    case .added:
      let dates = addedDates(for: games)
      return games.sorted { a, b in
        let da = dates[a.filePath] ?? Self.localPath(for: a).flatMap { dates[$0] }
        let db = dates[b.filePath] ?? Self.localPath(for: b).flatMap { dates[$0] }
#if DEBUG
        // Lightweight audit: log first pass only when sorting by added with 3+ items.
        if games.count >= 3, games.first?.filePath == a.filePath {
          for item in games.prefix(5) {
            let d = dates[item.filePath] ?? Self.localPath(for: item).flatMap { dates[$0] }
            print("[LIB_SORT] added: '\(item.title)' date=\(d?.description ?? "nil")")
          }
        }
#endif
        // Items with no local date (remote) sort last regardless of direction.
        switch (da, db) {
        case let (x?, y?):
          if x == y { return Self.sortTitle(for: a).localizedCaseInsensitiveCompare(Self.sortTitle(for: b)) == .orderedAscending }
          return asc ? (x < y) : (x > y)
        case (nil, nil):
          return Self.sortTitle(for: a).localizedCaseInsensitiveCompare(Self.sortTitle(for: b)) == .orderedAscending
        case (_?, nil): return true   // a has a date, sorts before b
        case (nil, _?): return false  // b has a date, sorts before a
        }
      }
    case .discDate:
      // apploaderDateString is "YYYY/MM/DD" (disc offset 0x2440); lexicographic
      // order matches chronological order. Missing dates sort last.
      return games.sorted { a, b in
        let da = a.apploaderDateString
        let db = b.apploaderDateString
        switch (da, db) {
        case let (x?, y?):
          if x == y { return Self.sortTitle(for: a).localizedCaseInsensitiveCompare(Self.sortTitle(for: b)) == .orderedAscending }
          return asc ? (x < y) : (x > y)
        case (nil, nil):
          return Self.sortTitle(for: a).localizedCaseInsensitiveCompare(Self.sortTitle(for: b)) == .orderedAscending
        case (_?, nil): return true
        case (nil, _?): return false
        }
      }
    }
  }

  enum BackgroundStyle: String, CaseIterable {
    case clean = "clean"
    case gradient = "gradient"
    case animated = "animated"

    var displayName: String {
      switch self {
      case .clean: return "Clean"
      case .gradient: return "GameCube Gradient"
      case .animated: return "Animated (Full Effects)"
      }
    }
  }

  // MARK: - Enhanced Font Properties for iOS 16.0+ compatibility

  /// Enhanced title2 font with iOS version compatibility for favorites headers
  private var enhancedTitle2BoldFont: Font {
    return .system(.title2, design: .rounded, weight: .bold)
  }

  /// Enhanced caption medium font with iOS version compatibility
  private var enhancedCaptionMediumFont: Font {
    return .system(.caption, design: .rounded, weight: .medium)
  }

  /// Enhanced large title font with iOS version compatibility for tvOS favorites
  private var enhancedLargeTitleFont: Font {
    return .system(.largeTitle, design: .rounded, weight: .bold)
  }

  /// Enhanced title3 font with iOS version compatibility for tvOS favorites
  private var enhancedTitle3Font: Font {
    return .system(.title3, design: .rounded, weight: .medium)
  }

  @Environment(\.tipsService) private var tipsService

  @StateObject private var model = TVLibraryViewModel()
  /// Other devices sharing their library on this network.
  @ObservedObject private var nearby = NearbyLibrariesModel.shared
  /// A nearby library opened in a sheet from an iOS card.
  @State private var nearbySheet: NearbySheetRoute?
  @State private var resolvedInitialServer = false
  @State private var showEmulationServers = false
  @State private var showRomM = false
  @State private var pendingNearbyPlay: (TVGameItem, URL?)?
#if !os(tvOS)
  /// Another library chosen in the bottom filter bar (a nearby device or a server, by
  /// `NearbyLibrariesModel.Peer.id`); the grid shows its games in place. Nil is this device's library.
  @State private var librarySourceID: String?
  /// The platform pill chosen within that library; back to All whenever another library is chosen.
  @State private var librarySourcePlatform: LibraryPlatformCategory = .all
  @AppStorage("iCube.library.lastServerTab") private var lastServerTab = ""
  @ScaledMetric(relativeTo: .headline) private var headlineHeight: CGFloat = 21
  @ScaledMetric(relativeTo: .caption) private var captionHeight: CGFloat = 15
  @Environment(\.sizeCategory) private var libraryTextSize
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  /// The dashboard's route to pairing and handoff when no device is sharing a library.
  @State private var showNearbyDevices = false
  /// Bumped when the Save States browser closes, since saves may have been deleted or renamed in it.
  @State private var libraryDashboardRefresh = 0
#endif
#if os(tvOS)
  /// The nearby library's first control, where a right press out of the rail lands.
  @FocusState private var tvNearbyFocus: Bool
  /// Set when the empty state opens a nearby device: the rail appears with the column and takes the default focus
  /// after the hand-off was sent, so the first time it does, focus goes on into the column.
  @State private var tvNearbyFocusPending = false
#endif
  @State private var replacementAfterStop: PendingGameReplacement?
  @State private var networkPlayRequest: NetworkPlayRequest?
#if DEBUG
  @State private var didPresentNetworkPlayPreview = false
#endif
  @State private var showSettings = false
  @State private var didReloadOnce = false
  /// The library's notification observers, removed when it disappears so a reopened window does not
  /// run each handler twice.
  @State private var libraryObservers: [NSObjectProtocol] = []
  @State private var navigateTo: TVGameItem?
#if !APPSTORE
  @State private var showUpdateRegions = false
#else
  @State private var showWiiSystemFilesHelp = false
#endif
  @State private var showDSUSession = false
#if os(iOS)
  /// The one-tap "Play on Apple TV" session; also started from the URL route and the App Intent.
  @ObservedObject private var phoneControllerSession = PhoneControllerSession.Presentation.shared
#endif
  /// Presents the About iCube sheet (tapped via the toolbar Dolphin logo on iOS).
  @State private var showAbout = false
  /// Live Wi-Fi upload address shown on the empty-library screen. Empty while the server
  /// is still binding, so it is polled rather than read once.
  @State private var emptyLibraryWebURL: String = ""
  /// How often the empty-library screen re-reads the upload server's address.
  private static let uploadAddressPollInterval: TimeInterval = 2
#if os(tvOS)
  /// Which library toolbar menu is currently presented as a sheet. tvOS only: see TVToolbarSheet.
  @State private var tvToolbarSheet: TVToolbarSheet?
  /// Present the next destination only after SwiftUI finishes dismissing the menu sheet.
  @State private var pendingLibraryMenuAction: (() -> Void)?
#endif

  // MARK: - Navigation Configuration (extracted to prevent compiler timeout)

  @ViewBuilder
  private var libraryDestinations: some View {
    AnyView(mainContent)
#if os(iOS) || targetEnvironment(macCatalyst)
      .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
        handleDrop(providers: providers)
        return true
      }
#endif
      .modifier(iOS16NavigationStyleModifier())
      // Bind the game directly. A computed isPresented binding repeatedly invalidated
      // EmulationScreen during the navigation push on iOS 27.
      .navigationDestination(item: $navigateTo) { item in
        // Screenshot mode's demo entries have no backing GameFile and no file
        // on disk — booting one would fail (or worse). Show a placeholder so a
        // stray tap during a capture run cannot break the pass.
        if item.isDemoItem {
          ScreenshotDemoUnavailableView(title: item.title)
        } else {
          EmulationScreen(game: item)
            .onAppear { fileLog.debug("[INPUT] NavigationDestination -> EmulationScreen for game: \(String(describing: item.title))") }
        }
      }
      .onChange(of: navigateTo?.filePath) { previous, current in
        if let previous, previous != current { TemporaryServerGame.remove(containing: previous) }
        if current == nil { presentReplacementIfReady() }
      }
      .navigationDestinationItemCompat(item: $navigateToSaveStates) { route in
        SaveStateFilmstripView(gameID: route.id)
      }
  }

  private var navigationContent: some View {
    // Bound the generic type SwiftUI resolves when building library navigation (ICUBE-WF).
    AnyView(libraryDestinations)
      .workspaceSheet(isPresented: $showEmulationServers) { EmulationServerSettingsView(model: nearby, onConnect: showLibrarySource) }
      .workspaceSheet(isPresented: $showRomM) {
        NavigationStack {
          RomMServersView(model: nearby) { server in
            showRomM = false
            showLibrarySource(server.id)
          }
            .toolbar {
              ToolbarItem(placement: .confirmationAction) {
                Button(L("Done")) { showRomM = false }
              }
            }
        }
      }
      .workspaceSheet(item: $nearbySheet, onDismiss: {
        if let pendingNearbyPlay {
          self.pendingNearbyPlay = nil
          playNearbyGame(pendingNearbyPlay.0, state: pendingNearbyPlay.1)
        }
      }) { route in
        NearbyPeerLibrarySheet(peerID: route.id, ownedGameIDs: ownedGameIDs,
          onDone: { nearbySheet = nil }, onPlay: { game, state in
            pendingNearbyPlay = (game, state)
            nearbySheet = nil
          })
      }
#if !os(tvOS)
      .workspaceSheet(isPresented: $showNearbyDevices) {
        NavigationStack {
          ContinuityBrowseView()
            .toolbar {
              ToolbarItem(placement: .confirmationAction) {
                Button(L("Done")) { showNearbyDevices = false }
              }
            }
        }
        .claimsController()
      }
#endif
      .onAppear {
        // This child can reappear without the library's setup check running again.
        if setupEvaluated && (!showOnboarding || setupSession?.localNetworkAllowed == true) {
          nearby.setLibraryVisible(true)
        }
      }
      .onDisappear { nearby.setLibraryVisible(false) }
  }

  private struct NearbySheetRoute: Identifiable {
    let id: String
  }

  /// Disc IDs in this library, so a nearby library can mark what is already here.
  private var ownedGameIDs: Set<String> {
    Set(model.games.map(\.gameID).filter { !$0.isEmpty })
  }

  /// Another library fills the content area (the tvOS column, the iOS grid); it does so even with no local games.
  private var showsNearbyColumn: Bool {
#if os(tvOS)
    tvNearbyPeerID != nil
#else
    librarySourceID != nil
#endif
  }

  private var initialServerID: String? {
    guard !resolvedInitialServer, model.receivedLocalScan else { return nil }
    let saved = nearby.peers.filter { $0.isServer && $0.serverConnected }
    let reachable = saved.compactMap { peer -> String? in
      guard case .games = nearby.status(for: peer) else { return nil }
      return peer.id
    }
#if os(tvOS)
    guard tvLibraryDestination == .home else { return nil }
    let previous: String? = nil
    let current = tvNearbyPeerID
#else
    let previous = lastServerTab
    let current = librarySourceID
#endif
    return PairedLibraryRoute.destination(
      localIsEmpty: model.allGames.isEmpty, current: current,
      saved: Set(saved.map(\.id)), reachable: Set(reachable), previous: previous
    )
  }

  private func openConnectedServer(_ id: String) {
    showSources = false
    showLibrarySource(id)
  }

  private func showLibrarySource(_ id: String) {
    resolvedInitialServer = true
    if showOnboarding { finishOnboarding(chose: true) }
#if os(tvOS)
    tvLibraryDestination = .nearby(id)
    tvNearbyFocusPending = true
    focusNearbyColumn()
#else
    librarySourceID = id
#endif
  }

  @ViewBuilder
  private var libraryViewport: some View {
#if os(tvOS)
    navigationContent
#else
    // A safe-area inset still lets game labels scroll behind a floating bar.
    // Reserve a real viewport for opaque docks, including expanded search.
    if let appConsoleStyle {
      VStack(spacing: 8) {
        navigationContent.frame(maxHeight: .infinity).clipped()
        libraryBottomChrome
      }
      .background { ConsoleHousing(appConsoleStyle).ignoresSafeArea().allowsHitTesting(false) }
    } else {
      navigationContent.safeAreaInset(edge: .bottom, spacing: 8) { libraryBottomChrome }
    }
#endif
  }

  @ViewBuilder
  private var navigationConfiguration: some View {
    libraryViewport
#if os(tvOS)
      .toolbar(.hidden, for: .navigationBar)
#else
      .navigationTitle(usesScrollingLibraryTitle ? "" : "iCube Library")
      .consoleToolbar(appConsoleStyle) { libraryToolbar }
      .navigationBarTitleDisplayMode(usesScrollingLibraryTitle || appConsoleStyle != nil ? .inline : .large)
#endif
#if os(iOS) || targetEnvironment(macCatalyst)
      // Presented, not pushed: Settings brings its own NavigationStack, and inside the library's stack the
      // chevron on a leaf popped Settings along with it, straight back to the library.
      .fullScreenCover(isPresented: $navigateToSettings) {
        SettingsRootView(onClose: { navigateToSettings = false })
      }
      // Search moved into the combined bottom `LibrarySearchFilterBar` (see
      // `libraryBottomChrome`) so the platform pills and the search affordance
      // always share one row. The old `.searchable` field lived in the nav
      // bar; pre-iOS-26 that used `.navigationBarDrawer(displayMode: .always)`,
      // which always renders the field on its own row below the title —
      // wasting vertical space and putting the magnifying glass "below" even
      // when an iPad in landscape had plenty of width to fit it inline. The
      // custom bar below never wraps: it's a single HStack row regardless of
      // width.
      // Collapse the inline search field when it loses first-responder
      // (keyboard dismissed, submitted, or its own clear/dismiss button). The
      // query is kept, so a non-empty `searchText` re-expands the pills view
      // still filtered and badges the collapsed search button.
      .onChange(of: searchFieldFocused) { _, focused in
        if !focused {
          withAnimation(.easeInOut(duration: 0.25)) { isSearchExpanded = false }
        }
      }
#endif
#if targetEnvironment(macCatalyst)
      // Escape dismisses the keyboard while leaving the query intact.
      .onKeyPress(.escape) {
        guard searchFieldFocused else { return .ignored }
        searchFieldFocused = false
        return .handled
      }
#endif
#if !os(tvOS)
      .modifier(LibraryNavigationSubtitleModifier(subtitle: usesScrollingLibraryTitle ? "" : libraryNavigationSubtitle))
#endif
      .onReceive(NotificationCenter.default.publisher(for: Notification.Name("FavoritesChanged"))) { _ in
        favoritesVersion &+= 1
      }
      .onChange(of: initialServerID, initial: true) { _, id in
        // Loading, offline or ambiguous choices leave this attempt pending.
        if let id { showLibrarySource(id) }
      }
      .onChangeCompat(of: model.games.count) { _, _ in
        if !showPlatformFilterBar { platformFilter = .all }
      }
#if !os(tvOS)
      .onChange(of: nearby.peers.map(\.id), initial: true) { _, ids in
        if let id = librarySourceID, !ids.contains(id) { librarySourceID = nil }
      }
      .onChange(of: librarySourceID) { _, id in
        if id != nil { resolvedInitialServer = true }
        librarySourcePlatform = .all
        lastServerTab = id.flatMap { nearby.peer(withID: $0) }.flatMap { $0.isServer ? $0.id : nil } ?? ""
      }
      // A refreshed catalog without the chosen platform, or one still being read, shows all of its games.
      .onChange(of: librarySourceID.flatMap { nearby.catalogPlatforms[$0] }) { _, platforms in
        if librarySourcePlatform != .all, platforms?[librarySourcePlatform] == nil { librarySourcePlatform = .all }
      }
#endif
      .onChangeCompat(of: showPatchedSeparately) { _, show in
        model.setShowPatchedSeparately(show)
      }
  }
  /// Game to present in the SwiftUI properties sheet
  @State private var showPropertiesFor: TVGameItem?
  @State private var editLibraryMetadataFor: TVGameItem?
  @State private var showModsFor: TVGameItem?
  /// Game whose patched copies, saved mods and Riivolution packs are being managed
  @State private var manageModsFor: TVGameItem?
  /// Set by the "Play with Mods" sheet's empty state: the browser opens once that sheet is gone.
  @State private var findModsAfterSheet: TVGameItem?
  /// Game pending deletion confirmation
  @State private var itemPendingDelete: TVGameItem?
  /// Cheat input modal state
  @State private var cheatInputFor: (item: TVGameItem, type: CheatType)?
  @State private var cheatName: String = ""
  @State private var cheatCreator: String = ""
  @State private var cheatBody: String = ""
  @State private var cheatNotes: String = ""
  @State private var showCheatError: String?
  /// Cheat list modal state
  @State private var showCheatListFor: TVGameItem?
  /// UIKit cheats editors
  @State private var showGeckoEditorFor: TVGameItem?
  @State private var showAREditorFor: TVGameItem?

  /// Currently focused game's file path to drive zIndex and animations
  @State private var focusedFilePath: String?
#if !os(tvOS)
  /// The card under the mouse (Mac, or an iPad pointer), outlined more faintly than the highlight.
  @State private var hoveredFilePath: String?
#endif

  @State private var showSources = false
  /// Source picker modal state
  @State private var sourcePickerItems: [TVGameItem]? = nil
  /// Auto pre-cache progress state
  @State private var autoPreCacheProgress: [String: Double] = [:]
  @State private var autoPreCacheActive: Set<String> = []

  /// Storage alerts
  @State private var storageAlertMessage = ""
  @State private var itemPendingLaunch: TVGameItem?

  // Navigation to Save States views
  private struct GameIDRoute: Identifiable, Hashable { let id: String }
  @State private var navigateToSaveStates: GameIDRoute?
  @State private var showSaveStatesBrowser: Bool = false

  /// Separate alert states (SwiftUI works better with simple booleans)
  @State private var showStorageErrorAlert = false
  @State private var showLowStorageWarning = false
  @State private var showCacheInfoFor: TVGameItem?
  @State private var blockingPrecacheItem: TVGameItem?
  @State private var blockingPrecacheProgress: Double = 0

  /// Search text for library filtering
  @State private var searchText: String = ""
  @State private var favoritesVersion: Int = 0

#if os(iOS) || targetEnvironment(macCatalyst)
  /// Whether the combined search+filter bar (`LibrarySearchFilterBar`) is
  /// showing its expanded text field vs. its collapsed pills+button row.
  @State private var isSearchExpanded = false
  /// Drives the search field's first-responder state. Losing focus (keyboard
  /// dismissed, submitted, or the field's own clear/dismiss button) collapses
  /// the bar back to pills+button — see the `onChange` in `navigationConfiguration`.
  @FocusState private var searchFieldFocused: Bool
#endif

  /// Whether emulation is currently running (disables library input)
  @State private var emulationRunning = false
  /// Current grid columns (kept in state for controller navigation)
  @State private var gridColumnCount: Int = 3

  /// Wi-Fi upload guide. Available on every platform: the upload server itself runs on tvOS
  /// too (TVRootView starts it), and on tvOS it is the only practical way to add a game.
  @State private var showWebImportSheet = false
  /// iOS document pickers
#if os(iOS) || targetEnvironment(macCatalyst)
  @State private var showImportSoftwarePicker = false
  @State private var showImportNANDPicker = false
  @State private var showImportSkylanderPicker = false
  /// Settings, presented full screen on iOS
  @State private var navigateToSettings = false
  /// Controller navigation repeat throttle
  @State private var lastNavMoveTime: TimeInterval = 0
  @State private var navRepeatInterval: TimeInterval = 0.12
  @State private var emuStartObs: NSObjectProtocol?
  @State private var emuEndObs: NSObjectProtocol?
  /// Previous controller handlers to restore on teardown
  /// Identity of this screen's controller-ownership scope. The raw nav handlers
  /// below self-gate on it, so a covering surface (the emulation screen, a
  /// sheet) silences them even though SwiftUI never sends this view an
  /// `onDisappear` while it is merely covered.
  @State private var controllerScopeID = UUID()
  @State private var prevEGPHandlers: [ObjectIdentifier: (GCExtendedGamepad, GCControllerElement) -> Void] = [:]
  @State private var prevMGPHandlers: [ObjectIdentifier: (GCMicroGamepad, GCControllerElement) -> Void] = [:]
  @State private var dropTargeted: Bool = false
  // Library GCController observers
  @State private var libGCConnectObs: NSObjectProtocol?
  @State private var libGCDisconnectObs: NSObjectProtocol?
#endif

  /// Storage space management
  static let STORAGE_BUFFER_MB: Int64 = 100 * 1024 * 1024 // 100MB buffer
  static let LOW_STORAGE_THRESHOLD_MB: Int64 = 100 * 1024 * 1024 // 100MB warning threshold

  /// Check available storage space
  static func getAvailableStorageSpace() -> Int64 {
    guard let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
      return 0
    }

    do {
      let resourceValues = try cachesURL.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      return Int64(resourceValues.volumeAvailableCapacity ?? 0)
    } catch {
      fileLog.error("Error getting storage space: \(String(describing: error))")
      return 0
    }
  }

  /// Check if there's enough space for pre-caching (file size + 100MB buffer)
  static func hasEnoughSpaceForPreCache(fileSize: Int64) -> Bool {
    let availableSpace = getAvailableStorageSpace()
    let requiredSpace = fileSize + STORAGE_BUFFER_MB
    return availableSpace >= requiredSpace
  }

  /// Check if storage is critically low (< 100MB)
  static func isStorageCriticallyLow() -> Bool {
    return getAvailableStorageSpace() < LOW_STORAGE_THRESHOLD_MB
  }

  /// Format storage space for user display
  static func formatStorageSpace(_ bytes: Int64) -> String {
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  private enum CheatType { case gecko, ar }

  /// Helper function to check if a URL is a remote URL (HTTP/HTTPS/WebDAV)
  static func isRemoteURL(_ urlString: String) -> Bool {
    let lower = urlString.lowercased()
    return lower.hasPrefix("http://") ||
    lower.hasPrefix("https://") ||
    lower.hasPrefix("webdav://") ||
    lower.hasPrefix("webdavs://")
  }

  private enum Constants {
    static let gridVerticalSpacing: CGFloat = {
#if os(tvOS)
      return 40  // More breathing room for focus effects
#else
      return 20  // Enhanced spacing for iOS
#endif
    }()
    static let gridHorizontalSpacing: CGFloat = {
#if os(tvOS)
      return 52  // Better visual balance
#else
      return 16  // Modern iOS spacing
#endif
    }()
#if os(tvOS)
    static let gridNumberOfColumns = 5  // Better proportion for wide screens
#else
    static let gridNumberOfColumns = 3
#endif
    static let gridHorizontalPadding: CGFloat = {
#if os(tvOS)
      return 80  // More immersive padding
#else
      return 20  // Clean iOS margins
#endif
    }()
    static let gridVerticalPadding: CGFloat = {
#if os(tvOS)
      return 100  // Premium spacing for focus effects
#else
      return 28   // Modern iOS vertical rhythm
#endif
    }()
    static var columns: [GridItem] {
      return Array(repeating: GridItem(.flexible(), spacing: gridHorizontalSpacing, alignment: .top), count: gridNumberOfColumns)
    }
  }

  @ViewBuilder
  private var mainContent: some View {
    ZStack {
      // Beautiful GameCube/Wii inspired background. tvOS always uses the animated room
      // (orbs and gradient); the plain gradient reads as an empty void behind the rail.
#if os(tvOS)
      ICubeRoom(style: .animated)
#else
      ICubeRoom(style: LibraryBackgroundStyle(rawValue: backgroundStyle.rawValue) ?? .gradient)
#endif

      if showsNearbyColumn {
        libraryView
      } else if model.games.isEmpty {
        EmptyLibraryScene { emptyLibraryView }
      } else if matchingGames(from: model.games).isEmpty {
        filteredEmptyLibraryView
      } else {
        libraryView
      }
    }
    .task {
#if canImport(TipKit)
      if #available(iOS 17, tvOS 17, *), !didReloadOnce {
        // Wait for first load to complete before showing tips
        // Simple debounce: small delay after initial load to allow UI to settle
        try? await Task.sleep(nanoseconds: 300_000_000)
      }
#endif
    }
  }

  private var isSearching: Bool {
    !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  @ViewBuilder
  private var libraryView: some View {
    let _ = favoritesVersion
    let _ = platformOverridesVersion
    let displayGames = filteredGames(from: model.games)
#if os(iOS) || targetEnvironment(macCatalyst)
    libraryView_iOS(displayGames)
#else
    libraryView_tvOS(displayGames)
#endif
  }

  /// Shared grid item builder wired to selection mode and context actions.
  @ViewBuilder
  private func gameGridItem(for item: TVGameItem, platform: LibraryPlatformCategory? = nil, cardSize: CGSize = LibraryLayout.cardSize) -> some View {
    GameGridItem(
      item: item,
      select: selectGame,
      focusedFilePath: $focusedFilePath,
      showProperties: { showPropertiesFor = $0 },
      showCheatList: { showCheatListFor = $0 },
      downloadGeckoAction: { downloadGecko(for: $0) },
      presentCheatGecko: { showGeckoEditorFor = $0 },
      presentCheatAR: { showAREditorFor = $0 },
      requestDelete: { itemPendingDelete = $0 },
      showFavoriteToggle: { toggleFavorite(for: $0) },
      showStorageAlert: { message in
        storageAlertMessage = message
        showStorageErrorAlert = true
      },
      setDefaultISO: { item in
        if DOLConfigBridge.setMainDefaultISO(item.filePath) {
          showSnackbar(L("Default ISO set."))
        } else {
          storageAlertMessage = L("Choose a readable local GameCube or Wii disc image.")
          showStorageErrorAlert = true
        }
      },
      showCacheInfo: { showCacheInfoFor = $0 },
      showSaveStates: { item in
        let gid = item.gameID
        if !gid.isEmpty {
          navigateToSaveStates = GameIDRoute(id: gid)
        }
      },
      showMods: { showModsFor = $0 },
      showModManager: { manageModsFor = $0 },
      moddedVariants: model.moddedVariants(for: item),
      moddedInfo: model.moddedInfo(for: item),
      autoPreCacheProgress: autoPreCacheProgress[item.filePath] ?? 0.0,
      isAutoPreCaching: autoPreCacheActive.contains(item.filePath),
      showSubtitles: showSubtitles,
      selectionMode: isSelectionMode,
      isSelected: selectedFilePaths.contains(item.filePath),
      onToggleSelection: { toggleSelection(for: item) },
      onEnterSelectionMode: { enterSelectionMode(selecting: item) },
      editLibraryMetadata: { editLibraryMetadataFor = $0 },
      platform: platform,
      metadataRevision: model.metadataRevision,
      cardSize: libraryArtworkSize(in: cardSize)
    )
    #if os(iOS)
    .modifier(LocalLibraryDrag(path: Self.localPath(for: item), selecting: isSelectionMode,
                               rescanning: model.isRescanning))
    #endif
  }

  private func libraryArtworkSize(in slot: CGSize) -> CGSize {
    #if os(iOS)
    // Fixed-width artwork needs space for the console card rim on each side.
    if appConsoleStyle != nil, slot.width > 14 {
      let width = slot.width - 14
      return CGSize(width: width, height: slot.height * width / slot.width)
    }
    #endif
    return slot
  }

  #if os(tvOS)
  /// tvOS library geometry. The content column runs under the rail, which floats over it, so expanding the rail
  /// never reflows the grid and a card scrolled left fades out through the rail's glass instead of stopping at
  /// a hard edge.
  private enum TVLayout {
    /// Gap between the screen edge and the rail (and the column). The rail bleeds past the leading safe area,
    /// as in iFly.
    static let railInset = ICubeDesign.Spacing.s.rawValue
    /// The strip of the column the collapsed rail covers.
    static let railLane = ICubeDesign.Motion.railCollapsedWidth + ICubeDesign.Spacing.xs.rawValue
    /// Depth of the soft edge cards scroll out under, at the top, bottom and trailing edge.
    static let edgeFade = ICubeDesign.Spacing.xl.rawValue
    /// The leading fade spans the rail lane as well, so a card fades through the glass.
    static let leadingFade = railLane + edgeFade
    /// Inset of resting content from the trailing edge: clear of the fade, with room for the focus lift.
    static let contentInset = ICubeDesign.Spacing.xl.rawValue + ICubeDesign.Spacing.l.rawValue
    /// Inset of resting content from the column's leading edge: past the rail, then the same clearance.
    static let leadingInset = railLane + contentInset
    /// Room under the last row: the fade plus the bottom of the TV's safe area.
    static let bottomInset = ICubeDesign.Spacing.xxl.rawValue + ICubeDesign.Spacing.xl.rawValue
    /// Room under the selection bar: the bottom of the TV's safe area.
    static let selectionBarBottomInset = ICubeDesign.Spacing.xl.rawValue + ICubeDesign.Spacing.m.rawValue
    /// Gap between the fast-scroll index and the screen edge.
    static let indexTrailing = ICubeDesign.Spacing.xl.rawValue
    /// The index shows once the grid runs past this many rows.
    static let indexMinimumRows = 2
  }

  /// Platforms that have at least one game, in filter-bar order.
  private var tvRailPlatforms: [LibraryPlatformCategory] {
    let available = LibraryPlatformMapper.availableCategories(in: model.games, overrides: platformOverrides)
    return LibraryPlatformCategory.filterCases.filter { available.contains($0) }
  }

  private func applyTVLibraryDestination(_ destination: TVLibraryRailDestination) {
    switch destination {
    case .home, .all:
      platformFilter = .all
    case .platform(let category):
      platformFilter = category
    case .nearby:
      // Leaves the persisted platform filter alone; another device's library is not a filter on this one.
      break
    }
  }

  /// The nearby device the column shows, if any.
  private var tvNearbyPeerID: String? {
    if case .nearby(let id) = tvLibraryDestination { return id }
    return nil
  }

  private var tvRailNearbyPeers: [TVLibraryRailPeer] {
    nearby.peers.map {
      TVLibraryRailPeer(id: $0.id, name: $0.name, glyph: NearbyLibrariesModel.glyph(for: $0.deviceType))
    }
  }

  /// The column header's subtitle: the nearby device and its status, or the local view and count.
  private func tvHeaderSubtitle(count: Int) -> String {
    if let id = tvNearbyPeerID, let peer = nearby.peer(withID: id) {
      return "\(peer.name) · \(nearby.subtitle(for: peer))"
    }
    return Self.libraryHeaderSubtitle(destination: libraryHeaderDestination(), count: count)
  }

  /// Subtitle under the "iCube" title: the view's name, plus the game count on the grid views.
  static func libraryHeaderSubtitle(destination: TVLibraryRailDestination, count: Int) -> String {
    switch destination {
    case .home:
      return L("My Library")
    case .all:
      return "\(L("All Games")) · \(count)"
    case .platform(let category):
      return "\(category.displayName) · \(count)"
    case .nearby:
      return L("Nearby Library")
    }
  }

  /// A search shows the grid of matches even from Home, so it reads as All Games.
  private func libraryHeaderDestination() -> TVLibraryRailDestination {
    isSearching && tvLibraryDestination == .home ? .all : tvLibraryDestination
  }

  /// Scroll target for a grid card. Prefixed so a shelf copy of the same game is never the target.
  private static func tvGridScrollID(_ filePath: String) -> String {
    "grid:" + filePath
  }

  /// Letter stops for the fast-scroll index: only for a title sort, and only once the grid is long enough
  /// to need one.
  private func tvScrollIndex(for games: [TVGameItem], columns: Int) -> [LibraryIndexBucket] {
    guard sortField == .name, games.count > columns * TVLayout.indexMinimumRows else { return [] }
    let buckets = LibraryScrollIndex.buckets(titles: games.map { Self.sortTitle(for: $0) })
    return buckets.count > 1 ? buckets : []
  }

  /// Columns that fit beside the rail, and the gap that spreads them edge to edge of the inset column.
  private func tvGridMetrics(columnWidth: CGFloat) -> LibraryGridSize.Metrics {
    libraryGridSize.tvMetrics(
      availableWidth: columnWidth - TVLayout.leadingInset - TVLayout.contentInset,
      minSpacing: Constants.gridHorizontalSpacing,
      floorSpacing: ICubeDesign.Spacing.l.rawValue
    )
  }

  /// A focused library card. Home shows a game on a shelf and in the grid, so the two are told apart.
  enum TVCardFocus: Hashable {
    case shelf(id: String, filePath: String)
    case grid(filePath: String)
  }

  /// Home's shelves with their games resolved.
  private func tvHomeShelves() -> [(spec: LibraryShelfSpec, items: [TVGameItem])] {
    let refs = model.games.map { LibraryGameRef(id: $0.gameID) }
    let favDict = SharedDefaults.suite.dictionary(forKey: "favorites_by_gameid") ?? [:]
    let favoriteIDs = Set(favDict.compactMap { (key, value) in (value as? Bool) == true ? key : nil })
    let shelves = LibrarySectionBuilder.homeShelves(
      games: refs,
      favoriteIDs: favoriteIDs,
      lastPlayed: LastPlayedStore.all()
    )
    let byID = Dictionary(model.games.map { ($0.gameID, $0) }, uniquingKeysWith: { first, _ in first })
    return shelves.map { shelf in (shelf, shelf.gameIDs.compactMap { byID[$0] }) }
  }

  private var tvShowsHomeShelves: Bool {
    !isSearching && tvLibraryDestination == .home
  }

  /// Where a right press out of the rail lands when the focus engine finds nothing beside the row: the card
  /// focused last if it is still shown, otherwise the first card on screen at the top.
  private func tvRailExitTarget(_ displayGames: [TVGameItem]) -> TVCardFocus? {
    switch tvLastCardFocus {
    case .grid(let path) where displayGames.contains(where: { $0.filePath == path }):
      return tvLastCardFocus
    case .shelf(let id, let path) where tvShowsHomeShelves
      && tvHomeShelves().contains(where: { $0.spec.id == id && $0.items.contains { $0.filePath == path } }):
      return tvLastCardFocus
    default:
      break
    }
    if tvShowsHomeShelves, let shelf = tvHomeShelves().first(where: { !$0.items.isEmpty }), let item = shelf.items.first {
      return .shelf(id: shelf.spec.id, filePath: item.filePath)
    }
    return displayGames.first.map { .grid(filePath: $0.filePath) }
  }

  /// Remembers the card focused last. A modifier, so reading the focus value does not tie the whole library
  /// body to every focus move.
  private struct TVCardFocusMemory: ViewModifier {
    let focus: FocusState<TVCardFocus?>.Binding
    @Binding var last: TVCardFocus?

    func body(content: Content) -> some View {
      content.onChange(of: focus.wrappedValue) { _, value in
        if let value { last = value }
      }
    }
  }

  /// Scroll target for a library card, so the card exists (lazy grid) before focus is sent to it.
  private static func tvScrollID(for focus: TVCardFocus) -> String {
    switch focus {
    case .shelf(let id, _): return "shelf:" + id
    case .grid(let path): return tvGridScrollID(path)
    }
  }

  private func libraryView_tvOS(_ displayGames: [TVGameItem]) -> some View {
    ScrollViewReader { scroller in
      ZStack(alignment: .topLeading) {
        GeometryReader { proxy in
          VStack(alignment: .leading, spacing: 0) {
            ICubeLeafHeader(
              title: "iCube",
              subtitle: tvHeaderSubtitle(count: displayGames.count)
            )
            .padding(.leading, TVLayout.leadingInset)
            .animation(ICubeDesign.Motion.selection, value: tvLibraryDestination)
            .animation(ICubeDesign.Motion.selection, value: displayGames.count)
            tvLibraryScroller(displayGames, columnWidth: proxy.size.width, scroller: scroller)
            // Under the scroller, not over it: the grid ends above the bar, so no row sits behind it. The
            // column runs to the screen's edges, so the bar takes the same insets as the cards.
            libraryBottomChrome
              .padding(.leading, TVLayout.leadingInset)
              .padding(.trailing, TVLayout.contentInset)
              .padding(.bottom, isSelectionMode ? TVLayout.selectionBarBottomInset : 0)
          }
          .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
          .focusSection()
          .disabled(tvRailHasFocus)
        }
        .padding(.leading, TVLayout.railInset)
        // Drawn after the column so the expanded rail lies over the faded cards beneath it.
        TVLibraryRail(
          destination: $tvLibraryDestination,
          searchText: $searchText,
          presentedMenu: $tvToolbarSheet,
          platforms: tvRailPlatforms,
          nearbyPeers: tvRailNearbyPeers,
          isSelecting: isSelectionMode,
          onToggleSelect: {
            if isSelectionMode {
              exitSelectionMode()
            } else {
              // Selecting is for this device's games: leave a nearby library first.
              if tvNearbyPeerID != nil { tvLibraryDestination = .all }
              isSelectionMode = true
            }
          },
          onNetworkPlay: { networkPlayRequest = NetworkPlayRequest(game: nil) },
          onSettings: { showSettings = true },
          // The content is disabled while the rail holds focus, so every right press out of the rail lands
          // here: on the card focused last, or the first one.
          onStuckRight: {
            if tvNearbyPeerID != nil {
              focusNearbyColumn()
              return
            }
            guard let target = tvRailExitTarget(displayGames) else { return }
            tvRailHasFocus = false
            scroller.scrollTo(Self.tvScrollID(for: target))
            // Next runloop: the content has to be enabled, and a lazy card realised, before it can take focus.
            DispatchQueue.main.async { tvCardFocus = target }
          },
          onFocusChange: { railFocused in
            if railFocused, tvNearbyFocusPending, tvNearbyPeerID != nil {
              tvNearbyFocusPending = false
              focusNearbyColumn()
              return
            }
            tvRailHasFocus = railFocused
          }
        )
        .padding(.leading, TVLayout.railInset)
        .padding(.bottom, ICubeDesign.Spacing.xl.rawValue)
      }
    }
    // The column runs to the screen's side and bottom edges so its fade lands there; `TVLayout` restores the
    // safe-area margins inside it.
    .ignoresSafeArea(.container, edges: [.leading, .trailing, .bottom])
    .onAppear {
      if tvNearbyPeerID == nil, platformFilter != .all {
        tvLibraryDestination = .platform(platformFilter)
      }
    }
    .onChange(of: tvLibraryDestination) { _, destination in
      if destination != .home { resolvedInitialServer = true }
      if case .nearby = destination, isSelectionMode { exitSelectionMode() }
      applyTVLibraryDestination(destination)
    }
    .onChange(of: nearby.peers.map(\.id)) { _, ids in
      // The device left the network: back to this library rather than a dead column.
      if let id = tvNearbyPeerID, !ids.contains(id) { tvLibraryDestination = .home }
    }
    // The hand-off landed (or the user left the device): a later move into the rail is the user's own.
    .onChange(of: tvNearbyFocus) { _, focused in if focused { tvNearbyFocusPending = false } }
    .onChange(of: tvNearbyPeerID) { _, id in if id == nil { tvNearbyFocusPending = false } }
    .modifier(TVCardFocusMemory(focus: $tvCardFocus, last: $tvLastCardFocus))
    .controllerScope(tvShoulderScopeID)
    .onReceive(ControllerFocusCoordinator.shared.$activeScope) { active in
      if active == tvShoulderScopeID { DispatchQueue.main.async { installTVShoulderStepping() } }
    }
    .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
      installTVShoulderStepping()
    }
    .onChange(of: navigateTo == nil) { _, gameClosed in
      guard gameClosed else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.shoulderReinstallDelay) { installTVShoulderStepping() }
    }
  }

  /// The scrolling part of the column, with the fast-scroll index beside it when the grid is long. Nothing
  /// inside clips: the scroll view draws past its bounds and the edge-fade mask is its only edge, so a focused
  /// card's lift and glow fade out instead of stopping at a box.
  private func tvLibraryScroller(_ displayGames: [TVGameItem], columnWidth: CGFloat, scroller: ScrollViewProxy) -> some View {
    let metrics = tvGridMetrics(columnWidth: columnWidth - TVLibraryScrollIndex.width - TVLayout.indexTrailing)
    let buckets = tvNearbyPeerID != nil ? [] : tvScrollIndex(for: displayGames, columns: metrics.count)
    let gridMetrics = buckets.isEmpty ? tvGridMetrics(columnWidth: columnWidth) : metrics
    // One read of the override store per render, not one per card.
    let overrides = platformOverrides
    let platform: (TVGameItem) -> LibraryPlatformCategory = {
      LibraryPlatformMapper.category(for: $0, override: overrides[$0.filePath])
    }
    let indexLabels = buckets.isEmpty ? [:] : Dictionary(
      displayGames.map { ($0.filePath, LibraryScrollIndex.label(for: Self.sortTitle(for: $0))) },
      uniquingKeysWith: { first, _ in first }
    )
    return HStack(alignment: .center, spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xl.rawValue) {
          if let peerID = tvNearbyPeerID {
            tvNearbyColumn(peerID, scroller: scroller)
          } else {
            if tvShowsHomeShelves {
              libraryHomeShelves(tvHomeShelves(), metrics: gridMetrics, platform: platform)
            }
            tvLibraryGrid(displayGames, metrics: gridMetrics, platform: platform)
          }
        }
      }
      .scrollClipDisabled()
      .contentMargins(.top, TVLayout.edgeFade, for: .scrollContent)
      .contentMargins(.bottom, TVLayout.bottomInset, for: .scrollContent)
      .mask { TVLibraryEdgeFade(leading: TVLayout.leadingFade, depth: TVLayout.edgeFade) }
      .focusSection()
      .onAppear { gridColumnCount = gridMetrics.count }
      .onChangeCompat(of: gridMetrics.count) { _, newVal in gridColumnCount = newVal }

      if !buckets.isEmpty {
        TVLibraryScrollIndex(
          buckets: buckets,
          // A binding, so only the index redraws as focus moves through the grid.
          focusedPath: $focusedFilePath,
          label: { indexLabels[$0] },
          onFocusBucket: { bucket in
            // Skim: the grid follows the letter under focus while focus stays on the index.
            withAnimation(ICubeDesign.Motion.selection) {
              scroller.scrollTo(Self.tvGridScrollID(displayGames[bucket.firstIndex].filePath), anchor: .top)
            }
          },
          onSelectBucket: { bucket in
            let path = displayGames[bucket.firstIndex].filePath
            scroller.scrollTo(Self.tvGridScrollID(path), anchor: .top)
            // Next runloop: the scroll has to realise the lazy cell before it can take focus.
            DispatchQueue.main.async { tvCardFocus = .grid(filePath: path) }
          }
        )
        .padding(.trailing, TVLayout.indexTrailing)
        .focusSection()
      }
    }
  }

  /// A nearby device's library in the column, with pairing inline when this device is not paired yet.
  @ViewBuilder
  private func tvNearbyColumn(_ peerID: String, scroller: ScrollViewProxy) -> some View {
    Group {
      if let peer = nearby.peer(withID: peerID) {
        NearbyPeerLibraryView(peer: peer, ownedGameIDs: ownedGameIDs, showsHeader: false, initialFocus: $tvNearbyFocus,
          onShowStatus: {
            withAnimation { scroller.scrollTo(NearbyPeerLibraryView.statusID, anchor: .top) }
            focusNearbyColumn()
          }, onPlay: { playNearbyGame($0, state: $1) })
          .id(peer.id)
      } else {
        tvEmptyStateRow(L("Back to My Library"), systemImage: "house.fill") { tvLibraryDestination = .home }
          .frame(maxWidth: ICubeDesign.Motion.railExpandedWidth * 2)
      }
    }
    .focusSection()
    .padding(.leading, TVLayout.leadingInset)
    .padding(.trailing, TVLayout.contentInset)
  }

  /// Home: Recently Played and Favorites as shelves above the full library grid.
  private func libraryHomeShelves(
    _ shelves: [(spec: LibraryShelfSpec, items: [TVGameItem])],
    metrics: LibraryGridSize.Metrics,
    platform: @escaping (TVGameItem) -> LibraryPlatformCategory
  ) -> some View {
    VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xl.rawValue) {
      ForEach(shelves, id: \.spec.id) { shelf in
        let items = shelf.items
        VStack(alignment: .leading, spacing: ICubeDesign.Spacing.l.rawValue) {
          TVLibrarySectionHeader(title: L(shelf.spec.titleKey))
            .padding(.leading, TVLayout.leadingInset)
            .padding(.trailing, TVLayout.contentInset)
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: metrics.spacing) {
              ForEach(items, id: \.filePath) { item in
                gameGridItem(for: item, platform: platform(item), cardSize: metrics.cardSize)
                  .focused($tvCardFocus, equals: .shelf(id: shelf.spec.id, filePath: item.filePath))
              }
            }
          }
          // Cards rest clear of the fade and slide out under it; nothing clips them on the way.
          .scrollClipDisabled()
          .contentMargins(.leading, TVLayout.leadingInset, for: .scrollContent)
          .contentMargins(.trailing, TVLayout.contentInset, for: .scrollContent)
        }
        // Each shelf is its own focus section so a Down press from a card further right than the
        // next shelf's last card still enters that shelf (landing on its nearest card) instead of
        // dead-ending: without this the engine only accepts a card directly below.
        .focusSection()
        .id(Self.tvScrollID(for: .shelf(id: shelf.spec.id, filePath: "")))
      }
    }
  }

  /// Shelf and grid title for the tvOS library, after iFly's: a glowing bar, then the title in the title
  /// gradient. A platform view takes that platform's colour.
  private struct TVLibrarySectionHeader: View {
    /// Already-localized shelf title.
    let title: String
    var accent: Color = ICubeDesign.color(.accent)

    private static let glowOpacity: Double = 0.8

    var body: some View {
      HStack(spacing: ICubeDesign.Spacing.s.rawValue) {
        ZStack {
          bar.blur(radius: ICubeDesign.Spacing.xs.rawValue).opacity(Self.glowOpacity)
          bar
        }
        Text(title)
          .icubeText(.section)
          .foregroundStyle(
            LinearGradient(colors: [ICubeDesign.color(.textPrimary), accent], startPoint: .top, endPoint: .bottom)
          )
        Spacer(minLength: 0)
      }
      .zIndex(1)
    }

    private var bar: some View {
      Capsule()
        .fill(accent)
        .frame(width: ICubeDesign.Line.focus.rawValue + ICubeDesign.Line.hairline.rawValue, height: ICubeDesign.Spacing.l.rawValue)
    }
  }

  /// Title above the All Games and per-platform grids.
  private func libraryGridSectionTitle() -> String {
    switch libraryHeaderDestination() {
    case .home, .all: return L("All Games")
    case .platform(let category): return category.displayName
    case .nearby: return L("Nearby Library")
    }
  }

  private func libraryGridSectionAccent() -> Color {
    switch libraryHeaderDestination() {
    case .home, .all, .nearby: return ICubeDesign.color(.accent)
    case .platform(let category): return ICubeDesign.platformAccent(category)
    }
  }

  /// The library as a vertical grid: every game on Home and All Games, one platform's on a platform view.
  @ViewBuilder
  private func tvLibraryGrid(
    _ displayGames: [TVGameItem],
    metrics: LibraryGridSize.Metrics,
    platform: @escaping (TVGameItem) -> LibraryPlatformCategory
  ) -> some View {
    let columns = Array(
      repeating: GridItem(.fixed(metrics.cardSize.width), spacing: metrics.spacing, alignment: .top),
      count: metrics.count
    )
    // A focused card lifts and glows into the gap, so the header gets the larger one.
    VStack(alignment: .leading, spacing: ICubeDesign.Spacing.l.rawValue) {
      TVLibrarySectionHeader(title: libraryGridSectionTitle(), accent: libraryGridSectionAccent())
      LazyVGrid(columns: columns, alignment: .leading, spacing: Constants.gridVerticalSpacing) {
        ForEach(displayGames, id: \.filePath) { item in
          gameGridItem(for: item, platform: platform(item), cardSize: metrics.cardSize)
            .focused($tvCardFocus, equals: .grid(filePath: item.filePath))
            .id(Self.tvGridScrollID(item.filePath))
        }
      }
    }
    // Same as the shelves: a Down press from the last shelf's far-right card lands on the grid.
    .focusSection()
    .padding(.leading, TVLayout.leadingInset)
    .padding(.trailing, TVLayout.contentInset)
  }
  #endif // os(tvOS)

  #if !os(tvOS)
  /// A full-size iPad window. Not a Plus or Max iPhone in landscape, which is regular only across, and not an iPad
  /// narrowed by multitasking: both keep the phone layout.
  private var usesLibraryDashboardLayout: Bool {
    horizontalSizeClass == .regular && verticalSizeClass == .regular
  }

  private func libraryDashboard(_ displayGames: [TVGameItem], size: CGSize, cardSize: CGSize) -> some View {
    let filtered = showPlatformFilterBar && platformFilter != .all
    let overrides = platformOverrides
    // Keep the first shelf in view on wide, shallow tablets. Scale both axes
    // together, and leave the user's chosen main grid density untouched.
    let compactShelf = appConsoleStyle != nil && size.width > size.height && !libraryTextSize.isAccessibilityCategory
    let scale = compactShelf ? min(1, max(174, size.height * 0.24) / max(1, cardSize.height)) : 1
    let shelfSize = CGSize(width: cardSize.width * scale, height: cardSize.height * scale)
    return LibraryDashboardView(
      games: displayGames,
      isWide: size.width > size.height && size.width >= ICubeDesign.LibraryDashboard.sideBySideMinimumWidth,
      horizontalInset: Constants.gridHorizontalPadding,
      shelfSpacing: Constants.gridHorizontalSpacing,
      activity: .init(isScanning: model.isRescanning, cachingCount: autoPreCacheActive.count),
      refreshToken: libraryDashboardRefresh,
      gridTitle: filtered ? platformFilter.displayName : L("All Games"),
      platformName: { LibraryPlatformMapper.category(for: $0, override: overrides[$0.filePath]).displayName },
      onPlay: selectGame,
      onBootSave: bootIntoSave,
      onOpenPeer: { nearbySheet = NearbySheetRoute(id: $0.id) },
      onBrowseNearby: { showNearbyDevices = true },
      onShowSaves: { showSaveStatesBrowser = true },
      onShowActivity: { showSources = true }
    ) { game in
      gameGridItem(for: game, cardSize: shelfSize)
    }
  }

  /// Boots the base game straight into `state`: patched copies and mod descriptors share its ID but do not own
  /// its states, so this skips the source picker `selectGame` offers.
  private func bootIntoSave(_ state: SaveStateInfo) {
    guard state.isCompatible,
          let item = ModdedLibrary.baseGame(withGameID: state.gameID, in: model.games) else { return }
    SaveStateService.pendingBootStatePath = state.path.path
    emulationRunning = true
    teardownControllerNavigation()
    launchGame(item)
  }

  /// The other libraries the filter bar lists, in the model's order.
  private var librarySourcePills: [LibrarySourcePill] {
    nearby.peers.map { peer in
      var pill = LibrarySourcePill(id: peer.id, name: peer.name, glyph: NearbyLibrariesModel.glyph(for: peer.deviceType))
      switch nearby.status(for: peer) {
      case .games(let count): pill.count = count
      case .notPaired, .notConnected: pill.needsSetup = true
      case .loading, .unavailable: break
      }
      return pill
    }
  }

  /// Another library's games where this device's grid would be, with pairing or sign-in inline when it needs it.
  private func librarySourceView_iOS(_ id: String) -> some View {
    ScrollViewReader { scroller in
      ScrollView {
        Group {
          if let peer = nearby.peer(withID: id) {
            NearbyPeerLibraryView(peer: peer, ownedGameIDs: ownedGameIDs, searchText: searchText,
              platformFilter: librarySourcePlatform,
              onShowStatus: { withAnimation { scroller.scrollTo(NearbyPeerLibraryView.statusID, anchor: .top) } },
              onPlay: { playNearbyGame($0, state: $1) })
              .id(peer.id)
          }
        }
        .padding(.horizontal, Constants.gridHorizontalPadding)
        .padding(.top, Constants.gridVerticalSpacing)
        .padding(.bottom, libraryBottomInsetPadding)
      }
    }
  }

  @ViewBuilder
  private func libraryView_iOS(_ displayGames: [TVGameItem]) -> some View {
    if let librarySourceID {
      librarySourceView_iOS(librarySourceID)
    } else {
      localLibraryView_iOS(displayGames)
    }
  }

  private var usesScrollingLibraryTitle: Bool {
    libraryTextSize.isAccessibilityCategory && !usesLibraryDashboardLayout && librarySourceID == nil &&
      !storeForBanner.isScanning && !matchingGames(from: model.games).isEmpty
  }

  @ViewBuilder
  private func localLibraryView_iOS(_ displayGames: [TVGameItem]) -> some View {
    GeometryReader { proxy in
      let paddingH = Constants.gridHorizontalPadding
      let spacingH = Constants.gridHorizontalSpacing
      let available = max(0, proxy.size.width - (paddingH * 2))
      let compact = verticalSizeClass == .compact && !libraryTextSize.isAccessibilityCategory
      let gridPadding = compact ? Constants.gridVerticalSpacing / 2 : Constants.gridVerticalSpacing
      // The parent has already placed the dock outside this view or reserved it as a
      // safe-area inset. Extra scroll padding belongs only to the last row.
      let viewport = max(0, proxy.size.height - proxy.safeAreaInsets.top - proxy.safeAreaInsets.bottom)
      let fitted = compact
        ? LibraryLayout.compactColumns(
          availableWidth: available, height: viewport - gridPadding * 2,
          spacing: spacingH, headline: headlineHeight, caption: showSubtitles ? captionHeight : nil)
        : nil
      let zoomLayout = LibraryGridZoom.Layout(availableWidth: available, fitting: fitted)
      let count = effectiveColumnCount(availableWidth: available, spacing: spacingH, layout: zoomLayout)
      let columns = Array(repeating: GridItem(.flexible(), spacing: spacingH, alignment: .top), count: count)
      let coverWidth = count == 1
        ? LibraryLayout.singleCoverWidth(
          availableWidth: available, visibleHeight: viewport,
          accessibility: libraryTextSize.isAccessibilityCategory)
        : available
      let cardSize = LibraryLayout.cardSize(availableWidth: coverWidth, columns: count, spacing: spacingH)
      // Page Up / Page Down move the highlight by about a screen of rows.
      let pageStep = count * LibraryLayout.pageRows(
        height: max(0, viewport), cover: cardSize.height,
        spacing: Constants.gridVerticalSpacing, headline: headlineHeight, caption: showSubtitles ? captionHeight : nil)
      ScrollViewReader { scr in
        ScrollView {
          if usesScrollingLibraryTitle {
            VStack(alignment: .leading, spacing: 4) {
              Text("iCube Library").icubeText(.title).accessibilityAddTraits(.isHeader)
              Text(libraryNavigationSubtitle).icubeText(.body).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, paddingH)
            .padding(.top, 12)
          }
          if usesLibraryDashboardLayout {
            if !isSearching, !isSelectionMode {
              libraryDashboard(displayGames, size: proxy.size, cardSize: cardSize)
            }
          } else if !isSearching, !nearby.peers.isEmpty {
            NearbyLibrariesStrip(model: nearby) { nearbySheet = NearbySheetRoute(id: $0.id) }
              .padding(.horizontal, paddingH)
              .padding(.top, Constants.gridVerticalSpacing / 2)
          }
          if !isSearching, let favs = favorites(), !favs.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
              Group {
                if appConsoleStyle != nil {
                  Label("Favorites", systemImage: "star.fill").consoleSectionLabel()
                } else {
                  HStack {
                    VStack(alignment: .leading, spacing: 4) {
                      Text("⭐ Favorites")
                        .font(enhancedTitle2BoldFont)
                        .foregroundStyle(
                          LinearGradient(
                            colors: [Color.primary, Color.primary.opacity(0.8)],
                            startPoint: .leading,
                            endPoint: .trailing
                          )
                        )

                      Text("Your most-loved games")
                        .font(enhancedCaptionMediumFont)
                        .foregroundColor(.secondary)
                    }
                    Spacer()

                    // Subtle floating sparkle
                    Image(systemName: "sparkles")
                      .font(.system(size: 16, weight: .light))
                      .foregroundColor(.yellow.opacity(0.7))
                      .scaleEffect(0.9)
                  }
                }
              }
              .padding(.horizontal, paddingH)

              ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: spacingH) {
                  ForEach(favs, id: \.filePath) { fav in
                    gameGridItem(for: fav, cardSize: cardSize)
                  }
                }
                .padding(.horizontal, paddingH)
                .padding(.vertical, Constants.gridVerticalSpacing)
              }
              .background(
                // Refined material backdrop for favorites with proper clipping
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                  .fill(.ultraThinMaterial.opacity(0.2))
                  .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                      .stroke(.white.opacity(0.1), lineWidth: 1)
                  )
                  .padding(.horizontal, 12)
                  .clipped()
              )
            }
          }
          LazyVGrid(columns: columns, spacing: Constants.gridVerticalSpacing) {
            ForEach(displayGames, id: \.filePath) { item in
              gameGridItem(for: item, cardSize: cardSize)
              .id(item.filePath)
              .overlay(
                RoundedRectangle(cornerRadius: 14)
                  .stroke(focusedFilePath == item.filePath ? Color.accentColor
                            : hoveredFilePath == item.filePath ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 3)
              )
              .onHover { inside in
                if inside { hoveredFilePath = item.filePath }
                else if hoveredFilePath == item.filePath { hoveredFilePath = nil }
              }
            }
          }
          // One observer for the grid, not one per card: every card's observer ran on each step.
          // Scroll only as far as brings the highlighted card into view (anchor nil); centring it on
          // every step moved the whole grid under the highlight.
          .onChangeCompat(of: focusedFilePath) { [focusedFilePath] oldVal, newVal in
            // iOS 16 passes no previous value, but its closure captures the previous view.
            let previous: String? = oldVal ?? focusedFilePath
            guard previous != nil else { return }
            guard let newVal, displayGames.contains(where: { $0.filePath == newVal }) else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            scr.scrollTo(newVal, anchor: nil)
          }
          .padding(.horizontal, paddingH)
          .padding(.vertical, gridPadding)
          .padding(.bottom, libraryBottomInsetPadding)
        }
        // A pinch can end with both fingers over the same enlarged game button.
        // Let magnification win that touch sequence before a tile can launch or select.
        .highPriorityGesture(
          MagnifyGesture()
            .updating($isPinching) { _, pinching, _ in pinching = true }
            .onChanged { value in
              guard !libraryTextSize.isAccessibilityCategory else { return }
              let columns = pinchedColumns(value.magnification, layout: zoomLayout)
              guard columns != pinchColumns else { return }
              withAnimation(ICubeDesign.Motion.selection) { pinchColumns = columns }
            }
            .onEnded { value in
              guard !libraryTextSize.isAccessibilityCategory else { return }
              // Store the zoom of the columns on screen, so the next pinch starts from what is shown. A
              // pinch that changed nothing keeps the stored zoom, which may sit between two stops.
              let columns = pinchedColumns(value.magnification, layout: zoomLayout)
              if columns != zoomLayout.columns(zoom: gridZoom) {
                gridZoom = zoomLayout.zoom(forColumns: columns)
              }
              pinchColumns = nil
            }
        )
        .onChangeCompat(of: isPinching) { _, pinching in
          if !pinching { pinchColumns = nil }
        }
        .background((!emulationRunning) ? AnyView(KeyCommandHostView(
          onLeft: {
            let idx = displayGames.firstIndex(where: { $0.filePath == focusedFilePath }) ?? 0
            let newIndex = max(0, idx - 1)
            focusedFilePath = (displayGames.indices.contains(newIndex) ? displayGames[newIndex].filePath : displayGames.first?.filePath)
            if UserDefaults.standard.bool(forKey: "input_debug") { print("[INPUT][LIB] DPad Left -> index=\(newIndex)") }
          },
          onRight: {
            let idx = displayGames.firstIndex(where: { $0.filePath == focusedFilePath }) ?? 0
            let newIndex = min(displayGames.count - 1, idx + 1)
            focusedFilePath = (displayGames.indices.contains(newIndex) ? displayGames[newIndex].filePath : displayGames.last?.filePath)
            if UserDefaults.standard.bool(forKey: "input_debug") { print("[INPUT][LIB] DPad Right -> index=\(newIndex)") }
          },
          onUp: {
            let idx = displayGames.firstIndex(where: { $0.filePath == focusedFilePath }) ?? 0
            let newIndex = max(0, idx - count)
            focusedFilePath = (displayGames.indices.contains(newIndex) ? displayGames[newIndex].filePath : displayGames.first?.filePath)
            if UserDefaults.standard.bool(forKey: "input_debug") { print("[INPUT][LIB] DPad Up -> index=\(newIndex)") }
          },
          onDown: {
            let idx = displayGames.firstIndex(where: { $0.filePath == focusedFilePath }) ?? 0
            let newIndex = min(displayGames.count - 1, idx + count)
            focusedFilePath = (displayGames.indices.contains(newIndex) ? displayGames[newIndex].filePath : displayGames.last?.filePath)
          },
          onEnter: {
            if let fp = focusedFilePath, let item = displayGames.first(where: { $0.filePath == fp }) { selectGame(item) }
          },
          onSpace: {
            showSources = true
          },
          onPageUp: { moveKeyboardFocus(in: displayGames, by: -pageStep) },
          onPageDown: { moveKeyboardFocus(in: displayGames, by: pageStep) },
          onHome: { moveKeyboardFocus(in: displayGames, by: -displayGames.count) },
          onEnd: { moveKeyboardFocus(in: displayGames, by: displayGames.count) },
          isActive: !searchFieldFocused
        )) : AnyView(EmptyView()))
        .controllerScope(controllerScopeID)
        .onAppear {
          emulationRunning = false
          if UserDefaults.standard.bool(forKey: "input_debug") { print("[INPUT][LIB] onAppear: controllers=\(GCController.controllers().count)") }
          // The controller observer is app-wide (started in MainDisplaySceneDelegate)
          // so hotplug auto-assign stays live in the library. The library re-binds its
          // own nav handlers below and on controllerConnectedPublisher, which runs
          // after the manager's connect handler, so nav still wins for grid navigation.
          GCController.shouldMonitorBackgroundEvents = false
          // The manager's list, so a pad adapted from its physical profile is seen as its wrapper:
          // the Switch Online SNES pad's own micro gamepad would put Start on the pause route.
          for c in ControllerManager.shared.controllers {
            c.extendedGamepad?.valueChangedHandler = nil
            c.microGamepad?.valueChangedHandler = nil
            // Keep the app's Menu/Options handlers installed rather than a bare
            // swallow closure: they still absorb the press (so Game Center never
            // opens) but route to the pause menu when a game IS running, which is
            // what makes Menu reachable from the Siri Remote during gameplay.
            installPauseMenuHandlers(c)
            if UserDefaults.standard.bool(forKey: "input_debug") { print("[INPUT][LIB] cleared handlers for \(c.vendorName ?? "(nil)")") }
            // Ensure microGamepad behaves sanely for library nav
            if let mg = c.microGamepad { mg.reportsAbsoluteDpadValues = true; mg.allowsRotation = true }
          }
          if GCController.controllers().isEmpty { GCController.startWirelessControllerDiscovery(completionHandler: {}) }
          if focusedFilePath == nil, let first = displayGames.first?.filePath { focusedFilePath = first }
          setupControllerNavigation(columns: count)
          emuStartObs = NotificationCenter.default.addObserver(forName: Notification.Name("DOLEmulationDidStartNotification"), object: nil, queue: .main) { _ in
            emulationRunning = true
            teardownControllerNavigation()
          }
          emuEndObs = NotificationCenter.default.addObserver(forName: Notification.Name("DOLEmulationDidEndNotification"), object: nil, queue: .main) { _ in emulationRunning = false }
        }
        .onChangeCompat(of: zoomLayout, initial: true) { _, newVal in
          gridZoomLayout = newVal
        }
        .task {
          gridColumnCount = count
          if !emulationRunning { setupControllerNavigation(columns: count) }
        }
        .onChangeCompat(of: count) { _, newVal in
          gridColumnCount = newVal
          if !emulationRunning { setupControllerNavigation(columns: newVal) }
        }
        .onReceive(ControllerManager.shared.controllerConnectedPublisher) { _ in
          ControllerStyleManager.shared.refreshDetection()
          if !emulationRunning { setupControllerNavigation(columns: count) }
        }
        .onReceive(ControllerManager.shared.controllerDisconnectedPublisher) { _ in
          ControllerStyleManager.shared.refreshDetection()
          if !emulationRunning { setupControllerNavigation(columns: count) }
        }
        .onChangeCompat(of: displayGames.count) { _, newCount in
          if newCount > 0 && focusedFilePath == nil {
            DispatchQueue.main.async { focusedFilePath = displayGames.first?.filePath }
          }
        }
        .onDisappear {
          if let t = emuStartObs { NotificationCenter.default.removeObserver(t); emuStartObs = nil }
          if let t = emuEndObs { NotificationCenter.default.removeObserver(t); emuEndObs = nil }
          if let t = libGCConnectObs { NotificationCenter.default.removeObserver(t); libGCConnectObs = nil }
          if let t = libGCDisconnectObs { NotificationCenter.default.removeObserver(t); libGCDisconnectObs = nil }
          teardownControllerNavigation()
        }
      }
    }
  }
  #endif // !os(tvOS)

  @ViewBuilder
  private var emptyLibraryView: some View {
    ZStack {
      // Ambient swimming dolphins in the background
      SwimmingDolphinsView(count: 3, direction: .leftToRight, maxSize: 120, opacity: 0.22)
      SwimmingDolphinsView(count: 2, direction: .rightToLeft, maxSize: 100, opacity: 0.16)

      #if !os(tvOS)
      if horizontalSizeClass == .compact && verticalSizeClass == .regular {
        compactEmptyLibrary
      } else {
        emptyLibraryContent
      }
      #else
      emptyLibraryContent
      #endif
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onAppear { emptyLibraryWebURL = PVWebServer.shared.urlString ?? "" }
    .onReceive(
      Timer.publish(every: Self.uploadAddressPollInterval, on: .main, in: .common).autoconnect()
    ) { _ in
      guard !EmulationState.shared.isActive else { return }
      emptyLibraryWebURL = PVWebServer.shared.urlString ?? ""
    }
  }

  private var emptyLibraryContent: some View {
    VStack(spacing: 20) {
      LibraryEmptyHeader(
        title: L("Library Empty"),
        message: L("No games found. Add GameCube & Wii ROMs to your library to get started with iCube! 🎮")
      )
      emptyLibraryUploadAddress
      emptyLibraryActions
    }
    .padding()
  }

  #if !os(tvOS)
  private var compactEmptyLibrary: some View {
    VStack(alignment: .leading, spacing: ICubeDesign.Spacing.m.rawValue) {
      HStack(spacing: ICubeDesign.Spacing.s.rawValue) {
        ICubeAnimatedLogo(height: 48)
        VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xxs.rawValue) {
          Text(L("Library Empty"))
            .icubeText(.title)
            .foregroundStyle(ICubeDesign.titleGradient)
          Text(L("Add GameCube and Wii games to get started."))
            .icubeText(.detail)
            .foregroundStyle(ICubeDesign.color(.textSecondary))
        }
      }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: ICubeDesign.Spacing.s.rawValue) { compactEmptyLibraryButtons }
        VStack(alignment: .leading, spacing: ICubeDesign.Spacing.s.rawValue) { compactEmptyLibraryButtons }
      }
      emptyLibraryActions
      if !emptyLibraryWebURL.isEmpty {
        Button(L("Upload via Wi-Fi…"), systemImage: "wifi") { showWebImportSheet = true }
          .buttonStyle(.borderless)
      }
    }
    .tint(ICubeDesign.color(.accent))
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  @ViewBuilder private var compactEmptyLibraryButtons: some View {
    Button(L("Import Game"), systemImage: "square.and.arrow.down") { showImportSoftwarePicker = true }
      .buttonStyle(.borderedProminent) // design-lint: allow the system's primary button; ICubeDesign has no primary button style yet
    Button(L("Add Remote Source"), systemImage: "externaldrive.badge.plus") { showSources = true }
      .buttonStyle(.bordered)
  }
  #endif

  /// The Wi-Fi upload address, shown inline so a first-run user can start copying files
  /// without navigating anywhere. Empty until the server finishes binding; see WS-3.
  @ViewBuilder
  private var emptyLibraryUploadAddress: some View {
    if !emptyLibraryWebURL.isEmpty {
      VStack(spacing: ICubeDesign.Spacing.xxs.rawValue) {
        Text(L("Open this address in a browser on the same Wi-Fi:"))
          .icubeText(.detail)
          .foregroundStyle(ICubeDesign.color(.textSecondary))
        Text(emptyLibraryWebURL)
          .icubeText(.body)
          .fontWeight(.semibold)
          .foregroundStyle(ICubeDesign.color(.accent))
          .lineLimit(2)
          .multilineTextAlignment(.center)
      }
    }
  }

  /// tvOS: focusable rows for every way in, nearby libraries first. iOS: the nearby cards only; the rest of the iOS
  /// empty state is unchanged, and the tvOS rows are too wide for a phone.
  @ViewBuilder
  private var emptyLibraryActions: some View {
#if os(tvOS)
    VStack(spacing: ICubeDesign.Spacing.s.rawValue) {
      ForEach(nearby.peers) { peer in
        tvEmptyStateRow(
          String(format: L("Browse %@"), peer.name),
          systemImage: NearbyLibrariesModel.glyph(for: peer.deviceType)
        ) {
          tvLibraryDestination = .nearby(peer.id)
          // The rail appears with the column and takes focus; the user chose this device, so hand focus to its
          // library (the code field, or its first cover).
          tvNearbyFocusPending = true
          focusNearbyColumn()
        }
      }
      tvEmptyStateRow(L("Upload via Wi-Fi…"), systemImage: "wifi") { showWebImportSheet = true }
      tvEmptyStateRow(L("Emulation Server"), systemImage: "server.rack") { showEmulationServers = true }
      tvEmptyStateRow("RomM", systemImage: "server.rack") { showRomM = true }
      tvEmptyStateRow(L("Manage Sources"), systemImage: "externaldrive.badge.plus") { showSources = true }
      tvEmptyStateRow(L("Rescan"), systemImage: "arrow.clockwise") { model.rescan() }
        .disabled(model.isRescanning)
    }
    .frame(maxWidth: ICubeDesign.Motion.railExpandedWidth * 2)
#else
    if !nearby.peers.isEmpty {
      NearbyLibrariesStrip(model: nearby) { peer in
        if peer.isServer {
          showLibrarySource(peer.id)
        } else {
          nearbySheet = NearbySheetRoute(id: peer.id)
        }
      }
        .frame(maxWidth: Self.emptyNearbyMaxWidth)
    }
#endif
  }

#if !os(tvOS)
  /// The empty library's nearby cards stay a readable width on an iPad.
  private static let emptyNearbyMaxWidth: CGFloat = 600
#endif

#if os(tvOS)
  /// Long enough for the column to be enabled (and, from the empty state, on screen) before focus is sent into it.
  /// A request on the same runloop as `tvRailHasFocus = false` is rejected: the column is still disabled then.
  private static let nearbyFocusDelay: TimeInterval = 0.15

  /// Moves focus out of the rail into the nearby device's column: its code field, or its first cover.
  private func focusNearbyColumn() {
    tvRailHasFocus = false
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.nearbyFocusDelay) { tvNearbyFocus = true }
  }

  /// One focusable row of the tvOS empty states.
  private func tvEmptyStateRow(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label(title, systemImage: systemImage)
        .icubeText(.body)
        .foregroundStyle(ICubeDesign.color(.textPrimary))
    }
    .buttonStyle(ICubeRowButtonStyle())
  }
#endif

  @ViewBuilder
  private var filteredEmptyLibraryView: some View {
    ZStack {
      SwimmingDolphinsView(count: 2, direction: .leftToRight, maxSize: 100, opacity: 0.18)
      VStack(spacing: 16) {
        DolphinErrorView(
          title: L("No Matching Games"),
          message: filteredEmptyMessage
        )
        if showPlatformFilterBar, platformFilter != .all {
#if os(tvOS)
          tvEmptyStateRow(L("Show All Games"), systemImage: "square.grid.2x2") {
            platformFilter = .all
            tvLibraryDestination = .home
          }
          .frame(maxWidth: ICubeDesign.Motion.railExpandedWidth * 2)
#else
          Button(L("Show All Games")) {
            platformFilter = .all
          }
          .buttonStyle(.borderedProminent)
#endif
        } else if isSearching {
#if os(tvOS)
          tvEmptyStateRow(L("Clear Search"), systemImage: "xmark.circle") { searchText = "" }
            .frame(maxWidth: ICubeDesign.Motion.railExpandedWidth * 2)
#else
          Button(L("Clear Search")) { searchText = "" }
            .buttonStyle(.borderedProminent)
#endif
        }
      }
      .padding()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var filteredEmptyMessage: String {
    if isSearching, platformFilter != .all {
      return String(format: L("No %1$@ games match your search."), platformFilter.displayName)
    }
    if platformFilter != .all {
      return String(format: L("No %1$@ games in your library."), platformFilter.displayName)
    }
    return L("No games match your search.")
  }

  #if os(tvOS)
  @ToolbarContentBuilder
  private var libraryToolbar_tvOS: some ToolbarContent {
    ToolbarItem(placement: .navigationBarTrailing) {
      let store = RemoteSourcesStore.shared
      if store.isScanning {
        VStack(spacing: 2) {
          DolphinProgressView(
            progress: store.scanningProgress,
            width: 80,
            direction: .leftToRight
          )
          Text("Refreshing…")
            .font(.caption2)
            .foregroundColor(.secondary)
        }
      }
    }
    ToolbarItem(placement: .navigationBarTrailing) {
      tvToolbarButton(.view)
        .focusable(true)
    }
    ToolbarItem(placement: .navigationBarTrailing) {
      tvToolbarButton(.importGames)
        .focusable(true)
    }
    ToolbarItem(placement: .navigationBarTrailing) {
      tvToolbarButton(.system)
        .focusable(true)
    }
    ToolbarItem(placement: .navigationBarTrailing) {
      librarySettingsButton
        .focusable(true)
    }
  }
  #else // iOS
  @ToolbarContentBuilder
  private var libraryToolbar_iOS: some ToolbarContent {
    ToolbarItem(placement: .topBarLeading) {
      let store = RemoteSourcesStore.shared
      if store.isScanning {
        // Show swimming dolphin progress instead of static logo
        DolphinProgressView(
          progress: store.scanningProgress,
          width: 140,
          direction: .leftToRight
        )
      } else {
        // Show static dolphin logo when not scanning — tappable to open About.
        // Single glass circle on iOS 26; plain framed button on older OSes.
        aboutDolphinToolbarButton
      }
    }
    #if os(iOS)
    ToolbarItem(placement: .navigationBarTrailing) {
      playOnAppleTVButton
    }
    #endif
    ToolbarItem(placement: .navigationBarTrailing) {
      libraryViewMenu
    }
    ToolbarItem(placement: .navigationBarTrailing) {
      libraryImportMenu
        .tipAttachCompat(.importGame)
    }
    ToolbarItem(placement: .navigationBarTrailing) {
      librarySystemMenu
    }
    ToolbarItem(placement: .navigationBarTrailing) {
      librarySettingsButton
    }

  }
  #endif

  @ToolbarContentBuilder
  private var libraryToolbar: some ToolbarContent {
    #if os(tvOS)
    libraryToolbar_tvOS
    #else
    libraryToolbar_iOS
    #endif
  }

#if !os(tvOS)
  /// View controls: selection, sort, grid zoom, rescan.
  @ViewBuilder
  private var libraryViewMenu: some View {
    Menu {
      libraryViewMenuSection
    } label: {
      Image(systemName: TVToolbarSheet.view.systemImage).consoleToolLabel()
    }
    .accessibilityLabel(TVToolbarSheet.view.title)
  }

  /// Import paths: files, NAND, Skylanders, sources, Wi-Fi upload guide.
  @ViewBuilder
  private var libraryImportMenu: some View {
    Menu {
      libraryImportMenuSection
    } label: {
      Image(systemName: TVToolbarSheet.importGames.systemImage).consoleToolLabel()
    }
    .accessibilityLabel(TVToolbarSheet.importGames.title)
  }

  /// System boot / update / DSU actions.
  @ViewBuilder
  private var librarySystemMenu: some View {
    Menu {
      librarySystemMenuSection
    } label: {
      Image(systemName: TVToolbarSheet.system.systemImage).consoleToolLabel()
    }
    .accessibilityLabel(TVToolbarSheet.system.title)
  }
#endif

#if os(tvOS)
  /// A plain focusable Button standing in for a toolbar `Menu`, which tvOS cannot present.
  @ViewBuilder
  private func tvToolbarButton(_ kind: TVToolbarSheet) -> some View {
    Button(action: { tvToolbarSheet = kind }) {
      Image(systemName: kind.systemImage)
    }
    .accessibilityLabel(kind.title)
  }

  @ViewBuilder
  private func tvToolbarSheetBody(_ kind: TVToolbarSheet) -> some View {
    VStack(alignment: .leading, spacing: ICubeDesign.Spacing.l.rawValue) {
      ICubeLeafHeader(title: kind.title, subtitle: L("My Library"))
      ScrollView {
        VStack(alignment: .leading, spacing: ICubeDesign.Spacing.m.rawValue) {
          switch kind {
          case .view: libraryViewMenuSection
          case .importGames: libraryImportMenuSection
          case .system: librarySystemMenuSection
          case .sort: sortMenuItems
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Focus scales the row and draws a ring/glow outside its layout bounds.
        .padding(ICubeDesign.Spacing.l.rawValue)
      }
      HStack {
        Spacer()
        Button(L("Done")) { tvToolbarSheet = nil }
          .fixedSize(horizontal: true, vertical: false)
      }
    }
    .icubeText(.nav)
    .foregroundStyle(ICubeDesign.color(.textPrimary))
    .buttonStyle(ICubeRowButtonStyle())
    .padding(ICubeDesign.Spacing.xxl.rawValue)
    .background { ICubeRoom(style: .gradient) }
    .onExitCommand { tvToolbarSheet = nil }
  }
#endif

  /// Runs a library-menu action. On tvOS a toolbar sheet has to dismiss before the
  /// next presentation. Toolbar and rail buttons use the same sheet on tvOS.
  private func libraryMenuAction(_ action: @escaping () -> Void) {
#if os(tvOS)
    if tvToolbarSheet != nil {
      pendingLibraryMenuAction = action
      tvToolbarSheet = nil
    } else {
      action()
    }
#else
    action()
#endif
  }

#if os(iOS)
  /// One tap: this iPhone becomes a Wii Remote for iCube on the Apple TV.
  private var playOnAppleTVButton: some View {
    Button(action: { PhoneControllerSession.begin() }) {
      Image(systemName: "appletv").consoleToolLabel()
    }
    .accessibilityLabel(L("Play on Apple TV"))
  }
#endif

  @ViewBuilder
  private var librarySettingsButton: some View {
    Button(action: openLibrarySettings) {
      Image(systemName: "gearshape").consoleToolLabel()
    }
    .accessibilityLabel(L("Settings"))
  }

  private func openLibrarySettings() {
#if os(iOS) || targetEnvironment(macCatalyst)
    navigateToSettings = true
#elseif os(tvOS)
    showSettings = true
#endif
  }

  @ViewBuilder
  private var libraryViewMenuSection: some View {
    Section(L("View")) {
#if !os(tvOS)
      // On Apple TV Network Play is its own rail row.
      if NetworkPlayLibrary.isAvailable {
        Button {
          libraryMenuAction { networkPlayRequest = NetworkPlayRequest(game: nil) }
        } label: {
          Label(L("Network Play"), systemImage: "network")
        }
      }
#endif

#if os(tvOS)
      // Select, Search and Sort are their own rail rows. Cover size is this menu's choice, as in iFly.
      gridSizeMenuItems
#else
      Button(action: {
        if isSelectionMode {
          exitSelectionMode()
        } else {
          isSelectionMode = true
        }
      }) {
        Label(
          isSelectionMode ? L("Done Selecting") : L("Select Games"),
          systemImage: isSelectionMode ? "checkmark.circle.fill" : "checkmark.circle"
        )
      }
      Menu {
        sortMenuItems
      } label: {
        Label(L("Sort"), systemImage: "arrow.up.arrow.down")
      }
      Button(action: { withAnimation(ICubeDesign.Motion.selection) { showsGridZoomBar.toggle() } }) {
        Label(L("Grid Size"), systemImage: "square.grid.3x3")
      }
      .disabled(libraryTextSize.isAccessibilityCategory || librarySourceID != nil)
#endif
      Button(action: { libraryMenuAction { model.rescan() } }) {
        Label(L("Rescan"), systemImage: "arrow.clockwise")
      }
      .disabled(model.isRescanning)
    }
#if os(tvOS)
    librarySystemMenuSection
#endif
  }

  /// Retain the native glass group outside app-wide widgets.
  @ViewBuilder
  private var aboutDolphinToolbarButton: some View {
    Button(action: { showAbout = true }) {
      Image("DolphinLogo")
        .resizable()
        .scaledToFit()
        .frame(width: 28, height: 28)
        .padding(appConsoleStyle == nil ? 6 : 0)
        .consoleToolLabel()
    }
    .buttonStyle(.plain)
    .accessibilityLabel(L("About iCube"))
  }

  @ViewBuilder
  private var librarySystemMenuSection: some View {
    Section(L("System")) {
      Button(action: { libraryMenuAction { model.loadGameCubeMainMenu() } }) {
        Label(L("GameCube: Load Main Menu"), systemImage: "gamecontroller")
      }
#if !APPSTORE
#if os(tvOS)
      Button(action: { libraryMenuAction { showUpdateRegions = true } }) {
        Label(L("Wii: Online System Update"), systemImage: "arrow.triangle.2.circlepath")
      }
#else
      Button(action: { model.performOnlineSystemUpdate() }) {
        Label(L("Wii: Online System Update"), systemImage: "arrow.triangle.2.circlepath")
      }
#endif
#else
      // The App Store build never downloads Nintendo firmware; point at installing your own files.
      Button(action: { libraryMenuAction { showWiiSystemFilesHelp = true } }) {
        Label(L("Install Wii System Files…"), systemImage: "questionmark.circle")
      }
#endif
#if os(iOS)
      Divider()
      Button(action: {
        if DSUSettings.role() == .receiver {
          NotificationCenter.default.post(
            name: NSNotification.Name("DOLShowSnackbar"),
            object: nil,
            userInfo: ["text": L("Switch role to Sender to start DSU Controller")]
          )
        } else {
          showDSUSession = true
        }
      }) {
        Label(L("Start DSU Controller"), systemImage: "dot.radiowaves.left.and.right")
      }
#endif
    }
  }

  @ViewBuilder
  private var libraryImportMenuSection: some View {
    Section(L("Import")) {
#if os(iOS) || targetEnvironment(macCatalyst)
      // Document pickers: iOS/Catalyst only, there is no Files picker on tvOS.
      Button(action: { showImportSoftwarePicker = true }) {
        Label(L("Import Game"), systemImage: "doc.badge.plus")
      }
      Button(action: { showImportNANDPicker = true }) {
        Label(L("Import BootMii NAND Backup…"), systemImage: "tray.and.arrow.down")
      }
#endif
#if os(iOS)
      if DOLConfigBridge.mainEmulateSkylanderPortal() {
        Button(action: { showImportSkylanderPicker = true }) {
          Label(L("Import Skylander Figure…"), systemImage: "figure.stand")
        }
      }
      Divider()
#endif
      Button(action: { libraryMenuAction { showWebImportSheet = true } }) {
        Label(L("Upload via Wi-Fi…"), systemImage: "wifi")
      }
#if os(iOS)
      Divider()
#endif
      Button(action: { libraryMenuAction { showEmulationServers = true } }) {
        Label(L("Emulation Server"), systemImage: "server.rack")
      }
      Button(action: { libraryMenuAction { showRomM = true } }) {
        Label("RomM", systemImage: "server.rack")
      }
      Button(action: { libraryMenuAction { showSources = true } }) {
        Label(L("Manage Sources"), systemImage: "externaldrive.badge.plus")
      }
      if ModBrowser.isEnabled {
        Button(action: { libraryMenuAction { ModBrowserPresenter.shared.open() } }) {
          Label(L("Find Mods Online…"), systemImage: "puzzlepiece.extension")
        }
      }
      if HomebrewBrowser.isEnabled {
        Button(action: { libraryMenuAction { HomebrewBrowserPresenter.shared.open() } }) {
          Label(L("Get Homebrew…"), systemImage: "arrow.down.app")
        }
      }
    }
  }

  @ViewBuilder
  private var sortMenuItems: some View {
    Section(L("Sort By")) {
      ForEach(SortField.allCases, id: \.self) { field in
          Button(action: {
            if sortField == field {
              sortAscending.toggle()
            } else {
              sortField = field
              // Names default A→Z; dates default newest-first.
              sortAscending = (field == .name)
            }
          }) {
          if sortField == field {
            Label(field.displayName, systemImage: sortAscending ? "arrow.up" : "arrow.down")
          } else {
            Label(field.displayName, systemImage: field.systemImage)
          }
        }
      }
    }
    Section(L("Direction")) {
      Button(action: { sortAscending = true }) {
        Label(L("Ascending"), systemImage: sortAscending ? "checkmark" : "arrow.up")
      }
      Button(action: { sortAscending = false }) {
        Label(L("Descending"), systemImage: !sortAscending ? "checkmark" : "arrow.down")
      }
    }
    Section(L("Quick Sort")) {
      Button(action: {
        sortField = .added
        sortAscending = false
      }) {
        Label(L("Newest First"), systemImage: "clock.arrow.circlepath")
      }
    }
  }

#if os(tvOS)
  /// The three cover sizes, the current one ticked. Choosing one closes the menu, so the grid behind it is
  /// seen at its new size at once.
  @ViewBuilder
  private var gridSizeMenuItems: some View {
    ForEach(LibraryGridSize.allCases) { size in
      Button {
        libraryMenuAction {
          withAnimation(ICubeDesign.Motion.selection) { libraryGridSize = size }
        }
      } label: {
        HStack(spacing: ICubeDesign.Spacing.s.rawValue) {
          Label(L(size.titleKey), systemImage: size.systemImage)
          Spacer(minLength: ICubeDesign.Spacing.m.rawValue)
          if libraryGridSize == size {
            Image(systemName: "checkmark")
              .foregroundStyle(ICubeDesign.color(.accent))
              .accessibilityLabel(L("Selected"))
          }
        }
      }
      .accessibilityIdentifier("library.view.size.\(size.rawValue)")
    }
  }
#endif

  /// A TV keeps the bar up for all of selection mode: it holds Select All and Done, and the remote has no
  /// other way to them from the grid. Touch shows it once something is selected, as before.
  private var showsSelectionBar: Bool {
#if os(tvOS)
    // The batch actions act on this device's games, never on a nearby library's.
    isSelectionMode && tvNearbyPeerID == nil
#else
    isSelectionMode && !selectedFilePaths.isEmpty
#endif
  }

  private var selectionBarState: LibrarySelectionBarState {
    let visible = filteredGames(from: model.games)
    return LibrarySelectionBarState(
      selectedCount: selectedFilePaths.count,
      visibleCount: visible.count,
      selectedVisibleCount: visible.count(where: { selectedFilePaths.contains($0.filePath) })
    )
  }

  @ViewBuilder
  private var libraryBottomChrome: some View {
    VStack(spacing: 6) {
      if showsSelectionBar {
        LibrarySelectionActionBar(
          state: selectionBarState,
          onDelete: { pendingBatchDeletePaths = selectedFilePaths; showBatchDeleteConfirm = true },
          onFavorite: { batchSetFavorite(true) },
          onUnfavorite: { batchSetFavorite(false) },
          onPlatformOverride: { batchSetPlatformOverride($0) },
          onSelectAll: { selectAllVisibleGames() },
          onDeselectAll: { selectedFilePaths.removeAll() },
          onProperties: {
            if let path = selectedFilePaths.first,
               let item = model.games.first(where: { $0.filePath == path }) {
              showPropertiesFor = item
            }
          },
          onDone: { exitSelectionMode() }
        )
      }
#if os(iOS) || targetEnvironment(macCatalyst)
      if storeForBanner.isScanning {
        RemoteScanProgressView()
      }
      if showsGridZoomSlider {
        LibraryGridZoomBar(
          columns: pinchColumns ?? gridZoomLayout.columns(zoom: gridZoom),
          columnRange: gridZoomLayout.columnRange,
          onChange: { columns in withAnimation(ICubeDesign.Motion.selection) { gridZoom = gridZoomLayout.zoom(forColumns: columns) } },
          onReset: { withAnimation(ICubeDesign.Motion.selection) { gridZoom = LibraryGridZoom.defaultValue } },
          onClose: { withAnimation(ICubeDesign.Motion.selection) { showsGridZoomBar = false } }
        )
      }
      // Combined search + platform-filter bar. Shown whenever the library has
      // games — not gated on `showPlatformFilterBar` — because search moved
      // here from the old top nav-bar `.searchable` field and needs to stay
      // reachable even in a single-platform library. Another library to switch
      // to shows it too, so an empty device can still reach a server's games.
      if showsLibraryFilterBar {
        LibrarySearchFilterBar(
          selection: $platformFilter,
          searchText: $searchText,
          isExpanded: $isSearchExpanded,
          searchFieldFocus: $searchFieldFocused,
          games: model.games,
          overrides: platformOverrides,
          sources: librarySourcePills,
          sourceSelection: $librarySourceID,
          sourcePlatforms: librarySourceID.flatMap { nearby.catalogPlatforms[$0] } ?? [:],
          sourcePlatformSelection: $librarySourcePlatform
        )
      }
#else
      // tvOS platform pills are a sibling under the grid in `libraryView_tvOS`.
#endif
    }
    .animation(.easeInOut(duration: 0.25), value: storeForBanner.isScanning)
  }

#if !os(tvOS)
  private var showsLibraryFilterBar: Bool {
    !model.games.isEmpty || !nearby.peers.isEmpty
  }
#endif

  private static func gameCountText(_ count: Int) -> String {
    count == 1 ? L("1 game") : String(format: L("%d games"), count)
  }

  private var libraryNavigationSubtitle: String {
#if !os(tvOS)
    if let id = librarySourceID, let peer = nearby.peer(withID: id) {
      if librarySourcePlatform != .all {
        return "\(peer.name) · \(librarySourcePlatform.displayName)"
      }
      return "\(peer.name) · \(nearby.subtitle(for: peer))"
    }
#endif
    let count = Self.gameCountText(matchingGames(from: model.games).count)
    if showPlatformFilterBar, platformFilter != .all {
      return "\(platformFilter.displayName) · \(count)"
    }
    return count
  }

  /// Extra scroll padding so the last grid row clears bottom filter/selection chrome.
  private var libraryBottomInsetPadding: CGFloat {
    var pad: CGFloat = 0
#if os(iOS) || targetEnvironment(macCatalyst)
    // The combined search+filter bar is shown whenever there are games or another library (see
    // `libraryBottomChrome`), not just when the platform pills apply.
    if appConsoleStyle != nil { return 0 }
    if showsLibraryFilterBar { pad += 56 }
    if showsGridZoomSlider { pad += LibraryGridZoomBar.height + 6 }
#else
    // Platform pills and the selection bar sit under the scroller.
#endif
#if os(iOS) || targetEnvironment(macCatalyst)
    if isSelectionMode && !selectedFilePaths.isEmpty { pad += 92 }
#endif
    return pad
  }

#if !os(tvOS)
  /// The slider shows over the local grid only, and never under accessibility text, which sets its own columns.
  private var showsGridZoomSlider: Bool {
    showsGridZoomBar && !libraryTextSize.isAccessibilityCategory && librarySourceID == nil
  }

  /// Covers per row a pinch of `magnification` shows, starting from the stored zoom.
  private func pinchedColumns(_ magnification: CGFloat, layout: LibraryGridZoom.Layout) -> Int {
    layout.columns(zoom: LibraryGridZoom.zoom(from: gridZoom, magnification: magnification))
  }
#endif

  var body: some View {
    NavigationStack {
      navigationConfiguration
    }
    // SaveStatesBrowserView presention
#if os(tvOS)
    .sheet(isPresented: $showSaveStatesBrowser) {
      NavigationStack { SaveStatesBrowserView() }
        .claimsController()
    }
#else
    .workspaceSheet(isPresented: $showSaveStatesBrowser, onDismiss: { libraryDashboardRefresh += 1 }) {
      NavigationStack {
        SaveStatesBrowserView()
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button(L("Done")) { showSaveStatesBrowser = false }
            }
          }
      }
      .claimsController()
    }
#endif
    // About iCube sheet (presented from the tappable toolbar Dolphin logo on iOS)
#if os(iOS) || targetEnvironment(macCatalyst)
    .workspaceSheet(isPresented: $showAbout) {
      NavigationStack {
        AboutView()
          .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
              Button(L("Done")) { showAbout = false }
            }
          }
      }
      .claimsController()
    }
#endif
    // DSU controller session (iOS only)
#if os(iOS)
    .fullScreenCover(isPresented: Binding(
      get: { phoneControllerSession.isRequested && !showOnboarding },
      set: { if !$0 { PhoneControllerSession.end() } }
    ), onDismiss: presentSetupIfNeeded) {
      PhoneControllerSessionView()
        .claimsController()
    }
    .workspaceSheet(isPresented: $showDSUSession) {
      Group {
        if #available(iOS 17.0, *) {
          DSUSessionView()
        } else {
          // Fallback on earlier versions
        }
      }
      .claimsController()
    }
#endif
    .onAppear {
      // Tips setup
      if #available(iOS 17, tvOS 17, *) {
        tipsService.configure()
      }
      // Date Added sort should default to newest-first; migrate once for existing installs.
      if sortField == .added,
         !UserDefaults.standard.bool(forKey: "library_sort_added_direction_migrated_v1") {
        sortAscending = false
        UserDefaults.standard.set(true, forKey: "library_sort_added_direction_migrated_v1")
      }
      // Initialize shared remote sources store to start querying immediately
      fileLog.debug("TVLibraryView: initializing RemoteSourcesStore.shared")
      let store = RemoteSourcesStore.shared
      fileLog.debug("TVLibraryView: RemoteSourcesStore has \(store.sources.count) sources")

      // Store hydration already starts sources; avoid redundant boot-time refresh triggers

      model.load()
      model.kickoffInitialMetadataIfNeeded()
      if !didReloadOnce {
        didReloadOnce = true
        DispatchQueue.main.async { model.load() }
      }

      // A reappearing library replaces its observers rather than adding a second set.
      for token in libraryObservers { NotificationCenter.default.removeObserver(token) }
      libraryObservers.removeAll()
      // Deep link from Spotlight: launch by GameID
      libraryObservers.append(NotificationCenter.default.addObserver(
        forName: NSNotification.Name("DOLLaunchGameByGameID"),
        object: nil,
        queue: .main
      ) { note in
        guard let gameID = note.userInfo?["gameID"] as? String else { return }
        spotlightLaunchByGameID(gameID, attempts: 10)
      })

      // A disc outside the library (a cached patched copy): `DiscPatchFlow.launch(path:)`.
      libraryObservers.append(NotificationCenter.default.addObserver(forName: .DOLLaunchGameAtPath, object: nil, queue: .main) { note in
        if let item = DiscPatchFlow.claimLaunch(note) { selectGame(item) }
      })

      // The mod browser installed a Riivolution pack: offer "Play with Mods" for its game.
      libraryObservers.append(NotificationCenter.default.addObserver(forName: .DOLShowModsForGame, object: nil, queue: .main) { note in
        guard let gameID = note.userInfo?[ModBrowserPresenter.gameIDKey] as? String else { return }
        Task { @MainActor in
          if let item = ModdedLibrary.baseGame(withGameID: gameID, in: model.allGames) { showModsFor = item }
        }
      })

      // Quick actions
      libraryObservers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("DOLShowImportGame"), object: nil, queue: .main) { _ in
#if os(iOS) || targetEnvironment(macCatalyst)
        showImportSoftwarePicker = true
#endif
      })
      libraryObservers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("DOLShowSettings"), object: nil, queue: .main) { _ in
#if os(iOS) || targetEnvironment(macCatalyst)
        navigateToSettings = true
#endif
      })
#if targetEnvironment(macCatalyst)
      // Edit > Search (⌘F): open the search field and give it the keyboard, as tapping its button does.
      libraryObservers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("ICubeLibraryFocusSearch"), object: nil, queue: .main) { _ in
        withAnimation(.easeInOut(duration: 0.25)) { isSearchExpanded = true }
        DispatchQueue.main.async { searchFieldFocused = true }
      })
#endif
      libraryObservers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("DOLShowSnackbar"), object: nil, queue: .main) { note in
        if let text = note.userInfo?["text"] as? String { snackbarText = text; withAnimation { snackbarVisible = true };
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { snackbarVisible = false } }
        }
      })
      // Rescan library when a file import completes
      libraryObservers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("DOLImportFileFinishedNotification"), object: nil, queue: .main) { _ in
        Task { @MainActor in
          // The scan walks the software folder; it blocked main for seconds (ICUBE-18S).
          await LibraryAddedDateStore.recordRecentImportsInSoftwareFolderOffMain()
          model.rescan()
        }
      })
      // Global DSU approval toast
      libraryObservers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("DSUNewClientApproval"), object: nil, queue: .main) { note in
#if os(iOS)
        // The one-tap session asks on its own screen; the banner would only show up behind it.
        if MainActor.assumeIsolated({ PhoneControllerSession.isActive }) { return }
#endif
        if let addr = note.userInfo?["address"] as? String { approvalBannerAddr = addr }
      })
      // Requests made from the Mac menu bar before this window existed.
      LibraryObserverQueue.flush()
      presentSetupIfNeeded()
    }
    .onDisappear {
      for token in libraryObservers { NotificationCenter.default.removeObserver(token) }
      libraryObservers.removeAll()
    }
#if os(tvOS)
    .fullScreenCover(isPresented: $showSettings) { SettingsRootView().interactiveDismissDisabled(true) }
    .sheet(item: $tvToolbarSheet, onDismiss: {
      let action = pendingLibraryMenuAction
      pendingLibraryMenuAction = nil
      action?()
    }) { tvToolbarSheetBody($0) }
    .sheet(isPresented: $showSearchSheet) {
      NavigationStack {
        Form {
          Section(header: Text(L("Search Games"))) {
            TextField(L("Search by title, maker, ID, filename…"), text: $searchText)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled(true)
          }
          if !searchText.isEmpty {
            Text(String(format: L("%1$ld results"), model.games.filter { item in
              let q = searchText.lowercased()
              let title = item.title.lowercased()
              let maker = item.makerLong.lowercased()
              let gid = item.gameID.lowercased()
              let gtdb = item.gametdbID.lowercased()
              let country = item.countryName.lowercased()
              let filename: String = {
                if let url = URL(string: item.filePath) {
                  return (url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.lastPathComponent).lowercased()
                }
                return item.filePath.lowercased()
              }()
              return title.contains(q) || maker.contains(q) || gid.contains(q) || gtdb.contains(q) || country.contains(q) || filename.contains(q) || item.filePath.lowercased().contains(q)
            }.count))
            .foregroundStyle(.secondary)
          }
        }
        .navigationTitle(L("Search"))
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(L("Done")) { showSearchSheet = false } } }
      }
    }
#endif
#if !APPSTORE
    .confirmationDialog(L("Select Region"), isPresented: $showUpdateRegions, titleVisibility: .visible) {
      Button(L("Europe")) { TVLibraryBridge.performOnlineSystemUpdate(withRegion: "EUR") }
      Button(L("Japan")) { TVLibraryBridge.performOnlineSystemUpdate(withRegion: "JPN") }
      Button(L("Korea")) { TVLibraryBridge.performOnlineSystemUpdate(withRegion: "KOR") }
      Button(L("United States")) { TVLibraryBridge.performOnlineSystemUpdate(withRegion: "USA") }
      Button(L("Cancel"), role: .cancel) {}
    }
#else
    .sheet(isPresented: $showWiiSystemFilesHelp) {
      NavigationStack {
        WikiPageView(path: ICubeWiki.Paths.wiiSystemFiles, title: L("Install Wii System Files"))
#if os(iOS)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button(L("Close")) { showWiiSystemFilesHelp = false }
            }
          }
#endif
      }
      .claimsController()
    }
#endif
    .confirmationDialog(L("A game is already running."), isPresented: $model.showReplaceAlert, titleVisibility: .visible) {
      Button(L("Replace Game"), role: .destructive) {
        guard let item = model.pendingSelection else { return }
        model.pendingSelection = nil
        if EmulationState.shared.isActive || TVEmulationBridge.isRunning() {
          if let superseded = replacementAfterStop?.item.filePath,
             superseded != item.filePath, superseded != navigateTo?.filePath {
            TemporaryServerGame.remove(containing: superseded)
          }
          let canStop = GameLaunchRequest.canStopForReplacement
          replacementAfterStop = PendingGameReplacement(item: item, waitsForStartup: !canStop)
          if canStop { TVEmulationBridge.stop() }
        } else {
          model.currentGame = item
          navigateTo = item
        }
      }
      Button(L("Continue Current Game"), role: .cancel) {
        cancelReplacement()
        if let current = model.currentGame { navigateTo = current }
      }
      Button(L("Cancel")) { cancelReplacement() }
    } message: { Text(L("Do you want to stop the current game and launch the new one?")) }
      .task(id: replacementAfterStop?.startupRequestID) {
        guard let id = replacementAfterStop?.startupRequestID else { return }
        let ready = await GameLaunchRequest.waitForReplacementStartup()
        guard !Task.isCancelled, replacementAfterStop?.startupRequestID == id else { return }
        if !ready {
          discardQueuedReplacement()
          if model.pendingSelection == nil { cancelPendingGameLaunch(nil) }
        } else if GameLaunchRequest.canStopForReplacement {
          replacementAfterStop?.waitsForStartup = false
          // A startup replacement must preserve the player's existing resume state.
          TVEmulationBridge.stopWithoutSaving()
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: EmulationState.didEndName, object: EmulationCoordinator.shared()).receive(on: DispatchQueue.main)) { note in
        guard EmulationState.shared.matchesBoot(note), replacementAfterStop != nil else { return }
        replacementAfterStop?.sessionEnded = true
        replacementAfterStop?.waitsForStartup = false
        presentReplacementIfReady()
      }
      .onChange(of: model.showReplaceAlert) { _, shown in
        guard !shown else { return }
        afterDialogButtons {
          if !model.showReplaceAlert, model.pendingSelection != nil { cancelReplacement() }
        }
      }
      .workspaceSheet(item: $showPropertiesFor) { TVSoftwarePropertiesView(item: $0).claimsController() }
      #if os(tvOS)
      .fullScreenCover(item: $editLibraryMetadataFor) { LibraryMetadataEditor(item: $0).claimsController() }
      #else
      .workspaceSheet(item: $editLibraryMetadataFor) { LibraryMetadataEditor(item: $0).claimsController() }
      #endif
      .workspaceSheet(item: $showModsFor, onDismiss: openPendingModBrowser) { item in
        RiivolutionLaunchView(
          item: item,
          onPlay: playModded(descriptor:),
          onAddedToLibrary: modAddedToLibrary(descriptor:),
          onFindMods: { findModsAfterSheet = item }
        )
        .claimsController()
      }
      .workspaceSheet(item: $manageModsFor) { item in
        ModManageView(item: item, variants: model.moddedVariants(for: item), onChanged: { model.rescan() })
          .claimsController()
      }
      .workspaceSheet(item: $showCheatListFor) { item in
        CheatsMenuView(game: item, onBack: { showCheatListFor = nil }).claimsController()
      }
      // D17: while this sheet is up, `.claimsController()` pushes a new
      // controller-ownership scope, which makes the library's own
      // `extendedGamepad.valueChangedHandler` (gated on
      // `ControllerFocusCoordinator.isActiveScope`) stop moving grid focus or
      // relaunching whatever was focused underneath. `SourcePickerView` installs
      // its own d-pad/A/B handling so the sheet remains fully controller-navigable.
      .sheet(isPresented: Binding(get: { sourcePickerItems != nil }, set: { if !$0 { sourcePickerItems = nil } })) {
        if let items = sourcePickerItems {
          SourcePickerView(items: items) { chosen in
            sourcePickerItems = nil
            launchGame(chosen)
          }
          .claimsController()
        }
      }
    // Sources sheet
#if os(tvOS)
      // Full screen: tvOS draws a `.sheet` as a small centred card.
      .fullScreenCover(isPresented: $showSources) { SourcesView(onServerConnected: openConnectedServer).claimsController() }
#else
      .workspaceSheet(isPresented: $showSources) { SourcesView(onServerConnected: openConnectedServer).claimsController() }
#endif
      .modBrowserSheet(libraryGames: model.games)
      .homebrewBrowserSheet()
#if os(tvOS)
      // Full screen: tvOS 26 draws a `.sheet` as a small centred card, which truncated this screen.
      .fullScreenCover(isPresented: $showWebImportSheet) {
        AddGamesView()
          .claimsController()
      }
#else
      .workspaceSheet(isPresented: $showWebImportSheet) {
        LibraryWebImportView()
          .claimsController()
      }
#endif
#if os(iOS)
      .fileImporter(
        isPresented: $showImportSkylanderPicker,
        allowedContentTypes: [.data],
        allowsMultipleSelection: true
      ) { result in
        if case .success(let urls) = result {
          var loadedCount = 0
          for url in urls {
            let started = url.startAccessingSecurityScopedResource()
            defer { if started { url.stopAccessingSecurityScopedResource() } }
            let slot = DOLConfigBridge.skylanderLoad(fromPath: url.path)
            if slot > 0 { loadedCount += 1 }
          }
          if loadedCount > 0 {
            let text = loadedCount == 1
              ? L("Skylander loaded in portal")
              : String(format: L("Loaded %1$ld Skylander figures"), loadedCount)
            NotificationCenter.default.post(
              name: NSNotification.Name("DOLShowSnackbar"),
              object: nil,
              userInfo: ["text": text]
            )
          }
        }
      }
#endif
#if os(iOS) || targetEnvironment(macCatalyst)
    // iOS Document Pickers
      .sheet(isPresented: $showImportSoftwarePicker) {
        let useCopies = LiveContainer.isGuest
        NavigationStack {
          LibraryDocumentPicker(
            types: ImportableFileTypes.documentPickerTypes,
            allowsMultipleSelection: true,
            asCopy: useCopies,
            finish: { urls in
              showImportSoftwarePicker = false
              guard !urls.isEmpty else { return }
              ImportFileManager.shared().importFiles(at: urls as [NSURL], pickerCopies: useCopies)
            }
          )
          .navigationTitle(L("Import Game"))
        }
        .safeAreaInset(edge: .bottom) {
          if useCopies, let guide = LiveContainer.appSettingsGuide {
            VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xxs.rawValue) {
              Text(L("Files are copied. If Open does nothing, press and hold iCube in LiveContainer, enable Fix File Picker in Settings, then reopen iCube."))
              Link(L("LiveContainer App Settings Guide"), destination: guide)
            }
            .icubeText(.detail)
            .padding()
          }
        }
        .claimsController()
      }
      .sheet(isPresented: $showImportNANDPicker) {
        NavigationStack {
          LibraryDocumentPicker(
            types: [ImportableFileTypes.binPickerType],
            allowsMultipleSelection: false,
            asCopy: false,
            finish: { urls in
              showImportNANDPicker = false
              guard let url = urls.first else { return }
              NANDImportManager.importNAND(from: url)
            }
          )
          .navigationTitle(L("Import BootMii NAND Backup"))
        }
        .claimsController()
      }
#endif
    /// Delete confirmation and action
      .alert(L("Delete Game?"), isPresented: Binding(get: { itemPendingDelete != nil }, set: { if !$0 { itemPendingDelete = nil } })) {
        Button(L("Delete"), role: .destructive) {
          if let toDelete = itemPendingDelete {
            deleteLocalGame(toDelete)
            itemPendingDelete = nil
          }
        }
        Button(L("Cancel"), role: .cancel) { itemPendingDelete = nil }
      } message: { if let item = itemPendingDelete { Text(String(format: L("This will delete %@. This action cannot be undone."), item.title)) } }
      .alert(L("Delete Selected Games?"), isPresented: $showBatchDeleteConfirm) {
        Button(L("Delete"), role: .destructive) {
          performBatchDelete(paths: pendingBatchDeletePaths)
          pendingBatchDeletePaths.removeAll()
        }
        Button(L("Cancel"), role: .cancel) {
          pendingBatchDeletePaths.removeAll()
        }
      } message: {
        Text("\(pendingBatchDeletePaths.count) \(L("selected games will be deleted. This cannot be undone."))")
      }
    // Storage error alert
      .alert(L("Storage Error"), isPresented: $showStorageErrorAlert) {
        Button(L("OK")) {}
      } message: { Text(storageAlertMessage) }
    // Low storage warning - using confirmationDialog instead of alert to avoid conflicts
      .confirmationDialog(L("Low Storage Warning"), isPresented: $showLowStorageWarning, titleVisibility: .visible) {
        Button(L("Continue Anyway")) {
          guard let item = itemPendingLaunch else { return }
          itemPendingLaunch = nil
          proceedWithGameLaunch(item)
        }
        Button(L("Cancel"), role: .cancel) { cancelLowStorageLaunch() }
      } message: { Text(storageAlertMessage) }
      .onChange(of: showLowStorageWarning) { _, shown in
        guard !shown else { return }
        afterDialogButtons {
          if !showLowStorageWarning, itemPendingLaunch != nil { cancelLowStorageLaunch() }
        }
      }
      .sheet(item: $showCacheInfoFor) { item in
        CacheInfoView(item: item, showSubtitles: showSubtitles)
          .claimsController()
      }
      .overlay(blockingPrecacheOverlay)
      .overlay(offlineBanner)
#if os(iOS) || targetEnvironment(macCatalyst)
      .overlay(dropHighlight.allowsHitTesting(false))
#endif
      .overlay(searchHintBanner)
      .overlay(snackbar)
      .overlay(dsuApprovalBanner)
      .fullScreenCover(item: $networkPlayRequest) { request in
        NetworkPlayView(items: model.games, initialGame: request.game)
          .claimsController()
      }
      .onReceive(NotificationCenter.default.publisher(for: .iCubeShowNetworkPlay)) { note in
        guard NetworkPlayLibrary.isAvailable, let item = note.object as? TVGameItem else { return }
        networkPlayRequest = NetworkPlayRequest(game: item)
      }
      .task {
#if DEBUG
        if !didPresentNetworkPlayPreview, ProcessInfo.processInfo.arguments.contains("-ICubeNetworkPlayPreview") {
          didPresentNetworkPlayPreview = true
          networkPlayRequest = NetworkPlayRequest(game: nil)
        }
#endif
      }
      .fullScreenCover(isPresented: $showOnboarding, onDismiss: {
        finishOnboarding(chose: pendingWelcomeAction != nil)
        let action = pendingWelcomeAction
        pendingWelcomeAction = nil
        action?()
      }) {
        if let setupSession {
          ICubeSetup(session: setupSession, discover: { nearby.setLibraryVisible(true) },
                     onImport: {
                       #if os(tvOS)
                       pendingWelcomeAction = { showWebImportSheet = true }
                       #else
                       pendingWelcomeAction = { showImportSoftwarePicker = true }
                       #endif
                     },
                     onSource: { pendingWelcomeAction = { showSources = true } },
                     onFinish: { showOnboarding = false })
#if os(iOS)
          // A link received mid-setup presents from the visible cover, preserving progress.
          .fullScreenCover(isPresented: Binding(
            get: { phoneControllerSession.isRequested && showOnboarding },
            set: { if !$0 { PhoneControllerSession.end() } }
          )) {
            PhoneControllerSessionView().claimsController()
          }
#endif
        }
      }
#if os(iOS)
      .sheet(isPresented: Binding(get: { showGeckoEditorFor != nil }, set: { if !$0 { showGeckoEditorFor = nil } })) {
        if let item = showGeckoEditorFor { GeckoCodesModal(item: item).claimsController() }
      }
      .sheet(isPresented: Binding(get: { showAREditorFor != nil }, set: { if !$0 { showAREditorFor = nil } })) {
        if let item = showAREditorFor { ActionReplayCodesModal(item: item).claimsController() }
      }
#endif
  }

  @State private var snackbarText: String = ""
  @State private var snackbarVisible: Bool = false
  @State private var showOnboarding: Bool = false
  @State private var setupEvaluated = false
  @State private var setupSession: FlowCoordinator?
  @State private var pendingWelcomeAction: (() -> Void)?
  @StateObject private var storeForBanner = RemoteSourcesStore.shared
  @State private var offlineBannerDismissed: Bool = false
  // DSU approval banner state
  @State private var approvalBannerAddr: String? = nil
#if os(tvOS)
  @State private var showSearchSheet: Bool = false
#endif

  @ViewBuilder private var snackbar: some View {
    if snackbarVisible {
      VStack {
        Spacer()
        HStack {
          Text(snackbarText).foregroundStyle(.white).font(.subheadline)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color.black.opacity(0.8))
        .clipShape(Capsule())
        .padding(.bottom, 16)
      }
      .transition(.move(edge: .bottom).combined(with: .opacity))
    }
  }

  @ViewBuilder private var dsuApprovalBanner: some View {
    if let addr = approvalBannerAddr {
      VStack {
        HStack(spacing: 12) {
          Image(systemName: "antenna.radiowaves.left.and.right").foregroundColor(.white)
          VStack(alignment: .leading, spacing: 2) {
            Text(L("Receiver requests input")).foregroundColor(.white).font(.subheadline)
            Text(addr).foregroundColor(.white.opacity(0.9)).font(.caption)
          }
          Spacer()
          Button(L("Always Allow")) {
            DSUServerBridge.setClient(addr, allowed: true)
            approvalBannerAddr = nil
            NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": String(format: L("Always allowed %@"), addr)])
          }
          .buttonStyle(.borderedProminent)
          Button(L("Block")) {
            DSUServerBridge.setClient(addr, allowed: false)
            approvalBannerAddr = nil
            NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": String(format: L("Blocked %@"), addr)])
          }
          .buttonStyle(.bordered)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.top, 8)
        .padding(.horizontal, 12)
        Spacer()
      }
      .contentShape(Rectangle())
      .onTapGesture {
        // Open DSU Controller sheet for details
#if os(iOS)
        showDSUSession = true
#endif
        // Dismiss the banner after opening
        approvalBannerAddr = nil
      }
      .transition(.move(edge: .top).combined(with: .opacity))
    }
  }

  @ViewBuilder private var offlineBanner: some View {
    // Only surface a source that is reachable (the host answered our probe) but returning errors —
    // e.g. bad auth, wrong path, a 5xx. A source that's simply unreachable because we're off its
    // network is NOT worth nagging about every boot, so it's excluded (serverReachable == false).
    let anyServerError = storeForBanner.sources.contains { (src) -> Bool in
      guard let w = src as? WebDAVSource else { return false }
      return w.isOnline == false && w.serverReachable
    }
    if anyServerError && !offlineBannerDismissed {
      VStack {
        HStack(spacing: 10) {
          Image(systemName: "exclamationmark.icloud").foregroundStyle(.white)
          Text(L("A remote source is reachable but returning errors. Retrying…")).foregroundStyle(.white)
            .lineLimit(2)
          Spacer(minLength: 8)
          Button(action: { withAnimation { offlineBannerDismissed = true } }) {
            Image(systemName: "xmark").foregroundStyle(.white)
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .onAppear {
          DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            withAnimation { offlineBannerDismissed = true }
          }
        }
        Spacer()
      }
      .transition(.move(edge: .top).combined(with: .opacity))
    } else if !anyServerError && offlineBannerDismissed {
      EmptyView()
        .onAppear { offlineBannerDismissed = false }
    } else {
      EmptyView()
    }
  }

  @ViewBuilder private var searchHintBanner: some View {
#if os(tvOS)
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !q.isEmpty {
      let needle = q.lowercased()
      let filenameLower: (String) -> String = { path in
        if let url = URL(string: path) {
          return (url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.lastPathComponent).lowercased()
        }
        return path.lowercased()
      }
      let hasMatches = model.games.contains { item in
        let title = item.title.lowercased()
        if title.contains(needle) { return true }
        if filenameLower(item.filePath).contains(needle) { return true }
        if item.gameID.lowercased().contains(needle) { return true }
        if item.makerLong.lowercased().contains(needle) { return true }
        if item.countryName.lowercased().contains(needle) { return true }
        if item.gametdbID.lowercased().contains(needle) { return true }
        if item.filePath.lowercased().contains(needle) { return true }
        return false
      }
      if !hasMatches {
        VStack {
          Spacer().frame(height: 8)
          HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.white)
            Text(L("No results. Try title, maker, Game ID, or filename."))
              .foregroundStyle(.white)
              .lineLimit(2)
            Spacer(minLength: 8)
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 10)
          .background(Color.gray.opacity(0.85))
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          .padding(.horizontal, 12)
          .padding(.top, 8)
          Spacer()
        }
        .transition(.move(edge: .top).combined(with: .opacity))
      } else { EmptyView() }
    } else { EmptyView() }
#else
    EmptyView()
#endif
  }

  @ViewBuilder
  private var blockingPrecacheOverlay: some View {
    if let current = blockingPrecacheItem {
      ZStack {
        Color.black.opacity(0.6).ignoresSafeArea()
        VStack(spacing: 14) {
          Image(systemName: "arrow.down.circle.fill")
            .font(.system(size: 44, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 2)

          Text(L("Preparing cache"))
            .font(.title3).fontWeight(.semibold)
            .foregroundStyle(.white)

          Text(current.title)
            .font(.callout)
            .foregroundStyle(.white.opacity(0.85))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .frame(maxWidth: 280)

          DolphinCircularSpinner(
            size: 64,
            lineWidth: 8,
            dolphinSize: 20,
            progress: blockingPrecacheProgress
          )
          .padding(.top, 6)

          Text("\(Int(blockingPrecacheProgress * 100))%")
            .font(.footnote).fontWeight(.semibold)
            .foregroundStyle(.white)
            .monospacedDigit()

          HStack(spacing: 12) {
            Button(role: .cancel) {
              if let url = URL(string: current.filePath), let source = getMatchingWebDAVSource(for: url) {
                let remoteItem = RemoteLibraryItem(url: url, name: current.title, size: Int64(current.fileSize))
                Task { await source.cancelPreCache(remoteItem) }
              }
              blockingPrecacheItem = nil
              blockingPrecacheProgress = 0
              emulationRunning = false
              // Restore controller navigation if we were in library
#if os(iOS) || targetEnvironment(macCatalyst)
              Task { @MainActor in
                // Re-setup navigation using the last known grid column count
                setupControllerNavigation(columns: max(2, gridColumnCount))
              }
#endif
            } label: {
              Text(L("Cancel"))
                .font(.callout).fontWeight(.semibold)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(Color.white.opacity(0.15), in: Capsule())
            }
          }
          .padding(.top, 4)
        }
        .padding(.vertical, 22)
        .padding(.horizontal, 24)
        .background(
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(.ultraThinMaterial)
            .shadow(color: .black.opacity(0.25), radius: 18, x: 0, y: 10)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
      }
      .transition(.opacity)
      .zIndex(10)
    }
  }

  private func presentSetupIfNeeded() {
#if os(iOS)
    // A controller link has a short presentation deadline. Resume setup on dismissal.
    guard !phoneControllerSession.isRequested, !phoneControllerSession.isActive else { return }
#endif
    if setupSession == nil, !showsNearbyColumn,
       !nearby.peers.contains(where: { $0.isServer && $0.serverConnected }),
       !EmulationState.shared.isActive, !TVEmulationBridge.isRunning(), FlowEngine.shouldPresentAutomatically() {
      setupSession = ICubeSetup.makeSession(hasGames: !model.games.isEmpty)
    }
    setupEvaluated = true
    if setupSession?.isPresenting == true {
      showOnboarding = true
    } else {
      nearby.setLibraryVisible(true)
      LibraryTipsState.welcomeFinished(choseAnAction: false)
    }
  }

  /// Records that the welcome was seen. The Import tip waits for this; it is spent if the user already chose a route.
  private func finishOnboarding(chose: Bool) {
    setupSession?.skipAll()
    nearby.setLibraryVisible(true)
    UserDefaults.standard.set(true, forKey: "onboarding_seen_v1")
    LibraryTipsState.welcomeFinished(choseAnAction: chose)
    withAnimation { showOnboarding = false }
  }

  private func downloadGecko(for item: TVGameItem) {
    TVCheatsBridge.downloadGeckoCodes(forGameId: item.gameID, revision: item.revision, gametdbId: item.gametdbID) { success, _, _ in
      if !success { showCheatError = L("Failed to download Gecko codes.") }
    }
  }

  private func presentCheatInput(for item: TVGameItem, type: CheatType) {
    cheatName = ""; cheatCreator = ""; cheatBody = ""; cheatNotes = ""
    cheatInputFor = (item, type); showCheatError = nil
  }

  private func saveCheat(_ ctx: (item: TVGameItem, type: CheatType)) {
#if os(tvOS)
    if ctx.type == .gecko {
      if !TVCheatsBridge.addGeckoCode(forGameId: ctx.item.gameID, revision: ctx.item.revision, name: cheatName, creator: cheatCreator, codeText: cheatBody, notesText: cheatNotes, enabled: false) { showCheatError = L("Failed to add Gecko code"); return }
    } else {
      if !TVCheatsBridge.addActionReplayCode(forGameId: ctx.item.gameID, revision: ctx.item.revision, name: cheatName, codeText: cheatBody, enabled: false) { showCheatError = L("Failed to add AR code"); return }
    }
    cheatInputFor = nil
#endif
  }

  /// Use the normal storage, replacement and profile gates, but honour the explicit boot choice.
  private func playNearbyGame(_ item: TVGameItem, state: URL?) {
    SaveStateService.pendingBootStatePath = state?.path
    SaveStateService.skipResumeOnce = state == nil
    emulationRunning = true
    teardownControllerNavigation()
    launchGame(item)
  }

  private func selectGame(_ item: TVGameItem) {
    let sources = model.sources(for: item)
    if sources.count > 1 {
      sourcePickerItems = sources
      return
    }
    emulationRunning = true
    teardownControllerNavigation()
    launchGame(item)
  }

  /// Boots a mod descriptor written for one play. It goes through `selectGame` like any library tile, so the
  /// replace-running-game prompt, the storage check and the game's profile all apply.
  private func playModded(descriptor url: URL) {
    guard let item = RiivolutionBridge.gameItemForDescriptor(atPath: url.path) else {
      postSnackbar(L("The modded game couldn't be started."))
      return
    }
    selectGame(item)
  }

  private func openPendingModBrowser() {
    guard let item = findModsAfterSheet else { return }
    findModsAfterSheet = nil
    ModBrowserPresenter.shared.open(game: ModLibraryGame(item: item))
  }

  private func modAddedToLibrary(descriptor url: URL) {
    LibraryAddedDateStore.record(path: url.path)
    postSnackbar(String(format: L("Added %@ to your library."), url.deletingPathExtension().lastPathComponent))
    model.rescan()
  }

  private func postSnackbar(_ text: String) {
    NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": text])
  }

  /// How long "the dialog closed and nobody chose" waits before it cleans up.
  private static let dialogButtonGrace: TimeInterval = 1

  /// SwiftUI does not promise that a dialog button's action runs before the dialog reports itself
  /// closed. Without this wait, the cleanup for a dismissed dialog could cancel the pending game,
  /// and delete a temporary one, just before "Continue Anyway" or "Replace Game" launched it.
  /// A button that proceeds clears the pending game, so the cleanup then finds nothing to do.
  private func afterDialogButtons(_ cleanup: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.dialogButtonGrace, execute: cleanup)
  }

  private func discardQueuedReplacement() {
    if let queued = replacementAfterStop?.item.filePath,
       queued != model.pendingSelection?.filePath, queued != navigateTo?.filePath {
      TemporaryServerGame.remove(containing: queued)
    }
    replacementAfterStop = nil
  }

  private func cancelReplacement() {
    discardQueuedReplacement()
    cancelPendingGameLaunch(model.pendingSelection)
    model.pendingSelection = nil
  }

  private func cancelLowStorageLaunch() {
    cancelPendingGameLaunch(itemPendingLaunch)
    itemPendingLaunch = nil
  }

  private func cancelPendingGameLaunch(_ item: TVGameItem?) {
    SaveStateService.pendingBootStatePath = nil
    SaveStateService.skipResumeOnce = false
    if let path = item?.filePath, path != navigateTo?.filePath {
      TemporaryServerGame.remove(containing: path)
    }
  }

  private func presentReplacementIfReady() {
    guard let item = replacementAfterStop?.destination(outgoingScreenPresented: navigateTo != nil) else { return }
    replacementAfterStop = nil
    model.currentGame = item
    navigateTo = item
  }

  private func launchGame(_ item: TVGameItem) {
    // Check for critically low storage before launching any game
    if TVLibraryView.isStorageCriticallyLow() {
      let availableSpace = TVLibraryView.getAvailableStorageSpace()
      itemPendingLaunch = item
      storageAlertMessage = """
            Warning: Low Storage Space

            Available space: \(TVLibraryView.formatStorageSpace(availableSpace))

            The emulator may act erratically with low storage space. Consider freeing up some space before playing.

            Do you want to continue anyway?
            """
      showLowStorageWarning = true
      return
    }

    // If remote and auto-precache enabled, ensure cache exists before launch
    if let url = URL(string: item.filePath), Self.isRemoteURL(item.filePath) {
      for source in RemoteSourcesStore.shared.sources {
        if let webdav = source as? WebDAVSource, webdav.isPreCachingEnabled {
          let remoteItem = RemoteLibraryItem(url: url, displayName: item.title, sizeBytes: Int64(item.fileSize), etag: nil, lastModified: nil)
          if !webdav.isCached(remoteItem) {
            blockingPrecacheItem = item
            blockingPrecacheProgress = 0
            Task {
              do {
                let _ = try await webdav.preCacheItem(remoteItem) { progress in
                  DispatchQueue.main.async { blockingPrecacheProgress = progress }
                }
                DispatchQueue.main.async {
                  blockingPrecacheItem = nil
                  proceedWithGameLaunch(item)
                }
              } catch {
                DispatchQueue.main.async {
                  blockingPrecacheItem = nil
                  proceedWithGameLaunch(item) // fallback
                }
              }
            }
            return
          }
          break
        }
      }
    }

    proceedWithGameLaunch(item)
  }

  /// Actually launch the game (called after low storage warning is dismissed)
  private func proceedWithGameLaunch(_ item: TVGameItem) {
    if EmulationState.shared.isActive || TVEmulationBridge.isRunning() {
      model.pendingSelection = item
      model.showReplaceAlert = true
    } else {
      fileLog.debug("[INPUT] TVLibraryView selecting game: \(String(describing: item.title))")

      // Auto pre-cache if enabled and not already cached
      if let url = URL(string: item.filePath),
         Self.isRemoteURL(item.filePath) {
        // This is a remote game - check for auto pre-caching
        for source in RemoteSourcesStore.shared.sources {
          if let webdavSource = source as? WebDAVSource,
             webdavSource.isPreCachingEnabled {
            // Start background pre-caching with progress tracking
            let gameKey = item.filePath
            autoPreCacheActive.insert(gameKey)
            autoPreCacheProgress[gameKey] = 0.0

            Task {
              do {
                // Use the file size from TVGameItem (which comes from WebDAV PROPFIND)
                let fileSize = Int64(item.fileSize)

                // Skip auto pre-cache if insufficient storage space
                if !TVLibraryView.hasEnoughSpaceForPreCache(fileSize: fileSize) {
                  let availableSpace = TVLibraryView.getAvailableStorageSpace()
                  fileLog.debug("Auto pre-cache skipped for \(item.title): insufficient space. Available: \(TVLibraryView.formatStorageSpace(availableSpace)), Required: \(TVLibraryView.formatStorageSpace(fileSize + TVLibraryView.STORAGE_BUFFER_MB))")
                  DispatchQueue.main.async {
                    autoPreCacheActive.remove(gameKey)
                    autoPreCacheProgress.removeValue(forKey: gameKey)
                  }
                  return
                }

                let remoteItem = RemoteLibraryItem(url: url, name: item.title, size: fileSize)

                // Check if already cached with correct size
                if !webdavSource.isCached(remoteItem) {
                  let _ = try await webdavSource.preCacheItem(remoteItem) { progress in
                    DispatchQueue.main.async {
                      autoPreCacheProgress[gameKey] = progress
                    }
                  }
                }
                DispatchQueue.main.async {
                  autoPreCacheActive.remove(gameKey)
                  autoPreCacheProgress.removeValue(forKey: gameKey)
                }
              } catch {
                fileLog.error("Auto pre-cache failed: \(String(describing: error))")
                DispatchQueue.main.async {
                  autoPreCacheActive.remove(gameKey)
                  autoPreCacheProgress.removeValue(forKey: gameKey)
                }
              }
            }
            break
          }
        }
      }

      model.currentGame = item
      navigateTo = item
    }
  }

  private func spotlightLaunchByGameID(_ gameID: String, attempts: Int) {
    let match = ModdedLibrary.baseGame(withGameID: gameID, in: model.games)
    ?? ModdedLibrary.baseGame(withGameID: gameID, in: TVLibraryBridge.currentGames())
    guard let item = match else {
      if attempts > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
          spotlightLaunchByGameID(gameID, attempts: attempts - 1)
        }
      }
      return
    }
    if let url = URL(string: item.filePath), Self.isRemoteURL(item.filePath) {
      if let webdav = getMatchingWebDAVSource(for: url), webdav.isPreCachingEnabled {
        let remoteItem = RemoteLibraryItem(url: url, name: item.title, size: 0)
        if !webdav.isCached(remoteItem) {
          blockingPrecacheItem = item
          blockingPrecacheProgress = 0
          Task {
            do {
              let _ = try await webdav.preCacheItem(remoteItem) { progress in
                DispatchQueue.main.async { blockingPrecacheProgress = progress }
              }
              DispatchQueue.main.async {
                blockingPrecacheItem = nil
                navigateTo = item
              }
            } catch {
              DispatchQueue.main.async {
                blockingPrecacheItem = nil
                navigateTo = item // fallback to stream
              }
            }
          }
          return
        }
      }
    }
    navigateTo = item
  }

  /// Page Up, Page Down, Home and End: the same highlight the arrow keys move, through `games` as the grid shows them.
  private func moveKeyboardFocus(in games: [TVGameItem], by delta: Int) {
    guard !games.isEmpty else { return }
    let index = games.firstIndex(where: { $0.filePath == focusedFilePath }) ?? 0
    focusedFilePath = games[max(0, min(index + delta, games.count - 1))].filePath
  }

  /// Steps the pad's highlight through the games the grid shows (`filteredGames`, the grid's own
  /// order), not `model.games`: stepping the unfiltered list landed on games the filter hides (no
  /// highlight) and then jumped. With nothing highlighted, or a highlighted game the filter now hides,
  /// the press highlights the first game shown instead of moving.
  private func moveLibraryFocus(by delta: Int) {
    let shown = filteredGames(from: model.games)
    guard !shown.isEmpty else { return }
    guard let current = focusedFilePath, let index = shown.firstIndex(where: { $0.filePath == current }) else {
      focusedFilePath = shown[0].filePath
      return
    }
    focusedFilePath = shown[max(0, min(index + delta, shown.count - 1))].filePath
  }

  private func setupControllerNavigation(columns: Int) {
#if !os(tvOS)
    let scope = controllerScopeID
    GCController.shouldMonitorBackgroundEvents = false
    for c in ControllerManager.shared.controllers {
      installPauseMenuHandlers(c)

      if let egp = c.extendedGamepad {
        let cid = ObjectIdentifier(c)
        if prevEGPHandlers[cid] == nil { prevEGPHandlers[cid] = egp.valueChangedHandler }
        egp.valueChangedHandler = { (gamepad: GCExtendedGamepad, element: GCControllerElement) in
          guard ControllerFocusCoordinator.isActiveScope(scope) else { return }
          // Start / Menu opens Settings: the toolbar's gear is a touch target, so a pad had no way in.
          // Before the empty-library guard, because Settings is where an empty library gets its games.
          // One event per press: the handler also runs on release, when `isPressed` is false.
          if element == gamepad.buttonMenu, gamepad.buttonMenu.isPressed {
            DispatchQueue.main.async { openLibrarySettings() }
            return
          }
          guard !model.games.isEmpty else { return }
          func move(_ delta: Int, dir: String) {
            let now = Date().timeIntervalSince1970
            if now - lastNavMoveTime < navRepeatInterval { return }
            lastNavMoveTime = now
            DispatchQueue.main.async { moveLibraryFocus(by: delta) }
          }
          let dpad = gamepad.dpad
          if element == dpad.up, dpad.up.isPressed { move(-columns, dir: "up") }
          if element == dpad.down, dpad.down.isPressed { move(columns, dir: "down") }
          if element == dpad.left, dpad.left.isPressed { move(-1, dir: "left") }
          if element == dpad.right, dpad.right.isPressed { move(1, dir: "right") }
          if element == dpad {
            let vx = dpad.xAxis.value
            let vy = dpad.yAxis.value
            if vy > 0.5 { move(-columns, dir: "up") }
            if vy < -0.5 { move(columns, dir: "down") }
            if vx < -0.5 { move(-1, dir: "left") }
            if vx > 0.5 { move(1, dir: "right") }
          }
          // Left thumbstick support
          let lx = gamepad.leftThumbstick.xAxis.value
          let ly = gamepad.leftThumbstick.yAxis.value
          if element == gamepad.leftThumbstick {
            if ly > 0.6 { move(-columns, dir: "up") }
            if ly < -0.6 { move(columns, dir: "down") }
            if lx < -0.6 { move(-1, dir: "left") }
            if lx > 0.6 { move(1, dir: "right") }
          }
          if element == gamepad.buttonA, gamepad.buttonA.isPressed {
            if let fp = focusedFilePath, let item = model.games.first(where: { $0.filePath == fp }) { DispatchQueue.main.async { selectGame(item) } }
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.impactOccurred()
          }
          // B2: L1/R1 step the system filter backward/forward. Shares the same
          // physical `leftShoulder`/`rightShoulder` buttons that `installExtraInputHandlers`
          // (Controllers/ControllerExtensions.swift) already wires via their per-button
          // `pressedChangedHandler` for the fast-forward shoulder chord — that slot is
          // separate from this whole-gamepad `valueChangedHandler`, so both fire on the
          // same press without either overwriting the other.
          if element == gamepad.leftShoulder, gamepad.leftShoulder.isPressed {
            DispatchQueue.main.async { stepPlatformFilter(-1) }
          }
          if element == gamepad.rightShoulder, gamepad.rightShoulder.isPressed {
            DispatchQueue.main.async { stepPlatformFilter(1) }
          }
        }
      }
      if let mgp = c.microGamepad {
        mgp.reportsAbsoluteDpadValues = true
        mgp.allowsRotation = true
        let cid = ObjectIdentifier(c)
        if prevMGPHandlers[cid] == nil { prevMGPHandlers[cid] = mgp.valueChangedHandler }
        mgp.valueChangedHandler = {(gamepad: GCMicroGamepad, element: GCControllerElement) in
          guard ControllerFocusCoordinator.isActiveScope(scope) else { return }
          guard !model.games.isEmpty else { return }
          func move(_ delta: Int, dir: String) {
            let now = Date().timeIntervalSince1970
            if now - lastNavMoveTime < navRepeatInterval { return }
            lastNavMoveTime = now
            DispatchQueue.main.async { moveLibraryFocus(by: delta) }
          }
          if element == gamepad.dpad {
            let vx = gamepad.dpad.xAxis.value, vy = gamepad.dpad.yAxis.value
            if vy > 0.5 { move(-columns, dir: "up") }
            if vy < -0.5 { move(columns, dir: "down") }
            if vx < -0.5 { move(-1, dir: "left") }
            if vx > 0.5 { move(1, dir: "right") }
          }
          if element == gamepad.buttonA, gamepad.buttonA.isPressed {
            if let fp = focusedFilePath, let item = model.games.first(where: { $0.filePath == fp }) { DispatchQueue.main.async { selectGame(item) } }
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.impactOccurred()
          }
        }
      }
    }
#endif
  }

  private func teardownControllerNavigation() {
#if !os(tvOS)
    for c in ControllerManager.shared.controllers {
      let cid = ObjectIdentifier(c)
      if let egp = c.extendedGamepad {
        if let prev = prevEGPHandlers[cid] {
          egp.valueChangedHandler = prev
        } else {
          egp.valueChangedHandler = nil
        }
      }
      if let mgp = c.microGamepad {
        if let prev = prevMGPHandlers[cid] {
          mgp.valueChangedHandler = prev
        } else {
          mgp.valueChangedHandler = nil
        }
      }
      // Re-install (never nil): a nil handler hands Menu back to the system.
      installPauseMenuHandlers(c)
      prevEGPHandlers.removeValue(forKey: cid)
      prevMGPHandlers.removeValue(forKey: cid)
    }
#endif
  }

#if os(tvOS)
  /// The focus engine moves through the grid; only L1/R1 need a raw handler, to step the rail (iOS steps its filter
  /// bar from its own nav handler). The game screen clears every `valueChangedHandler` when it closes, so this is
  /// reinstalled on scope regain, controller connect and game end. It stays quiet under a sheet (scope) and while a
  /// game runs, since the tvOS game screen claims no scope of its own.
  private func installTVShoulderStepping() {
    let scope = tvShoulderScopeID
    for controller in ControllerManager.shared.controllers {
      controller.extendedGamepad?.valueChangedHandler = { (gamepad: GCExtendedGamepad, element: GCControllerElement) in
        guard ControllerFocusCoordinator.isActiveScope(scope), !TVEmulationBridge.isRunning() else { return }
        if element == gamepad.leftShoulder, gamepad.leftShoulder.isPressed {
          DispatchQueue.main.async { stepTVLibraryDestination(-1) }
        }
        if element == gamepad.rightShoulder, gamepad.rightShoulder.isPressed {
          DispatchQueue.main.async { stepTVLibraryDestination(1) }
        }
      }
    }
  }

  /// After the game's pop animation: its `onDisappear` clears the handlers on the way out.
  private static let shoulderReinstallDelay: TimeInterval = 0.6

  /// L1/R1: the next rail destination (`TVLibraryRailDestination.stepped`), with the same snackbar as iOS.
  private func stepTVLibraryDestination(_ delta: Int) {
    let platforms = tvRailPlatforms
    tvLibraryDestination = tvLibraryDestination.stepped(by: delta, platforms: platforms)
    let destination = tvLibraryDestination
    let title: String
    let count: Int
    switch destination {
    case .home:
      title = L("My Library")
      count = model.games.count
    case .all:
      title = L("All Games")
      count = model.games.count
    case .platform(let category):
      title = category.displayName
      count = LibraryPlatformMapper.count(in: model.games, for: category, overrides: platformOverrides)
    case .nearby:
      // `stepped` never lands on a nearby library.
      return
    }
    NotificationCenter.default.post(
      name: NSNotification.Name("DOLShowSnackbar"),
      object: nil,
      userInfo: ["text": "\(title) · \(Self.gameCountText(count))"]
    )
  }
#endif

#if !os(tvOS)
  /// B2: steps `platformFilter` through the same visible-category list
  /// `LibraryPlatformFilterBar` shows (all categories present in the library,
  /// `.all` first), wrapping around. No-ops when the bar itself would be
  /// hidden (0 or 1 categories present) so a controller press never surprises
  /// the user with a filter bar that isn't on screen. Called only from the
  /// library's own `extendedGamepad.valueChangedHandler`, which already
  /// no-ops while a sheet is up (`ControllerFocusCoordinator.isActiveScope`),
  /// so this never fires behind a presented sheet.
  private func stepPlatformFilter(_ delta: Int) {
    guard showPlatformFilterBar else { return }
    // The shoulders page through this device's games, so they leave another library first.
    librarySourceID = nil
    let overrides = platformOverrides
    let available = LibraryPlatformMapper.availableCategories(in: model.games, overrides: overrides)
    let visible = [LibraryPlatformCategory.all] + LibraryPlatformCategory.filterCases.filter { available.contains($0) }
    guard visible.count > 1 else { return }
    let currentIndex = visible.firstIndex(of: platformFilter) ?? 0
    let newIndex = (currentIndex + delta + visible.count) % visible.count
    platformFilter = visible[newIndex]
    let count = LibraryPlatformMapper.count(in: model.games, for: platformFilter, overrides: overrides)
    NotificationCenter.default.post(
      name: NSNotification.Name("DOLShowSnackbar"),
      object: nil,
      userInfo: ["text": "\(platformFilter.displayName) · \(Self.gameCountText(count))"]
    )
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }
#endif

  // MARK: - Selection & batch actions

  private func enterSelectionMode(selecting item: TVGameItem) {
    isSelectionMode = true
    selectedFilePaths.insert(item.filePath)
  }

  private func toggleSelection(for item: TVGameItem) {
    if selectedFilePaths.contains(item.filePath) {
      selectedFilePaths.remove(item.filePath)
    } else {
      selectedFilePaths.insert(item.filePath)
    }
  }

  private func exitSelectionMode() {
    isSelectionMode = false
    selectedFilePaths.removeAll()
  }

  private func selectAllVisibleGames() {
    let visible = filteredGames(from: model.games)
    selectedFilePaths = Set(visible.map(\.filePath))
  }

  private func batchSetFavorite(_ favorite: Bool) {
    var favDict = SharedDefaults.suite.dictionary(forKey: "favorites_by_gameid") ?? [:]
    let items = model.games.filter { selectedFilePaths.contains($0.filePath) }
    for item in items where !item.gameID.isEmpty {
      favDict[item.gameID] = favorite
      item.isFavorite = favorite
    }
    SharedDefaults.suite.set(favDict, forKey: "favorites_by_gameid")
    favoritesVersion &+= 1
    NotificationCenter.default.post(name: Notification.Name("FavoritesChanged"), object: nil)
  }

  private func batchSetPlatformOverride(_ category: LibraryPlatformCategory?) {
    LibraryPlatformOverrideStore.batchSetOverride(category, forFilePaths: Array(selectedFilePaths))
    platformOverridesVersion &+= 1
    showSnackbar(L("Platform assignment updated"))
  }

  /// The file removal runs in `LocalGameDeleter`, off the main thread (ICUBE-2F: a multi-GB image
  /// or a Wii folder title blocked the delete alert's action for 3-4 s); the rescan and snackbar
  /// follow on main.
  private func deleteLocalGame(_ item: TVGameItem) {
    guard let path = Self.localPath(for: item) else {
      showSnackbar(L("Remote games cannot be deleted from the library."))
      return
    }
    Task { @MainActor in
      let outcome = await LocalGameDeleter.delete(paths: [path])
      if !outcome.deleted.isEmpty { model.rescan() }
      if let failure = outcome.failures.first {
        showSnackbar(String(format: L("Delete failed: %1$@"), failure.message))
      }
    }
  }

  private func performBatchDelete(paths: Set<String>) {
    let items = paths.compactMap { path in model.games.first(where: { $0.filePath == path }) }
    let localPaths = items.compactMap(Self.localPath(for:))
    let skippedRemote = items.count - localPaths.count
    exitSelectionMode()
    Task { @MainActor in
      let outcome = await LocalGameDeleter.delete(paths: localPaths)
      if !outcome.deleted.isEmpty { model.rescan() }
      if let failure = outcome.failures.first {
        showSnackbar(String(format: L("Delete failed: %1$@"), failure.message))
      } else if skippedRemote > 0 {
        showSnackbar("\(skippedRemote) \(L("remote items could not be deleted."))")
      } else if !outcome.deleted.isEmpty {
        showSnackbar("\(L("Deleted")) \(outcome.deleted.count) \(L("games."))")
      }
    }
  }

  private func showSnackbar(_ text: String) {
    snackbarText = text
    withAnimation { snackbarVisible = true }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
      withAnimation { snackbarVisible = false }
    }
  }

  private func favorites() -> [TVGameItem]? {
    let favDict = SharedDefaults.suite.dictionary(forKey: "favorites_by_gameid") ?? [:]
    let set = Set(favDict.compactMap { (k, v) in (v as? Bool) == true ? k : nil })
    guard !set.isEmpty else { return [] }
    var items = model.games.filter { set.contains($0.gameID) }
    if showPlatformFilterBar, platformFilter != .all, !isSearching {
      let overrides = platformOverrides
      items = items.filter {
        LibraryPlatformMapper.category(for: $0, override: overrides[$0.filePath]) == platformFilter
      }
    }
    return items
  }

  private func toggleFavorite(for item: TVGameItem) {
    item.isFavorite = !item.isFavorite
    // Nudge UI to update favorites row
    // Reload lightweight by touching state
  }
}

// MARK: - Source Picker

@MainActor
func getMatchingWebDAVSource(for url: URL) -> WebDAVSource? {
  func defaultPort(for scheme: String?) -> Int { (scheme?.lowercased() == "https" || scheme?.lowercased() == "webdavs") ? 443 : 80 }
  guard let urlHost = url.host?.lowercased() else { return nil }
  let urlPort = url.port ?? defaultPort(for: url.scheme)
  for source in RemoteSourcesStore.shared.sources {
    guard let w = source as? WebDAVSource else { continue }
    let base = w.baseURL
    guard let baseHost = base.host?.lowercased() else { continue }
    let basePort = base.port ?? defaultPort(for: base.scheme)
    if baseHost == urlHost && basePort == urlPort { return w }
  }
  return nil
}


private struct SourcePickerView: View {
  let items: [TVGameItem]
  let onPick: (TVGameItem) -> Void
  @Environment(\.dismiss) private var dismiss

#if !os(tvOS)
  // D17: this sheet is presented over the library with `.claimsController()`,
  // which silences the library's own raw GCController handlers, but that alone
  // leaves the picker with no nav of its own — iOS does not drive SwiftUI focus
  // from a game controller. So the picker installs its own dpad/A/B handling,
  // the same self-contained pattern PauseMenuView uses
  // (setupPauseControllerNav/teardownPauseControllerNav): up/down step
  // `focusIndex`, A picks the focused source, B cancels.
  @State private var focusIndex: Int = 0
  @State private var controllerNavActive: Bool = false
  @State private var prevEGPHandlers: [ObjectIdentifier: (GCExtendedGamepad, GCControllerElement) -> Void] = [:]
  @State private var lastMoveTime: TimeInterval = 0
#endif

  private func label(for item: TVGameItem) -> String {
    if let scheme = URL(string: item.filePath)?.scheme?.lowercased() {
      switch scheme {
      case "file": return L("Local")
      case "webdav", "webdavs":
        let host = URL(string: item.filePath)?.host ?? "WebDAV"
        return "WebDAV — \(host)"
      case "http", "https":
        let host = URL(string: item.filePath)?.host ?? "HTTP"
        return "HTTP — \(host)"
      default:
        return scheme.uppercased()
      }
    }
    return L("Local")
  }

  var body: some View {
    NavigationStack {
      List {
        Section(L("Choose Source")) {
          ForEach(Array(items.enumerated()), id: \.element.filePath) { idx, item in
            Button(action: { onPick(item) }) {
              HStack {
                Text(label(for: item))
                Spacer()
                Text(URL(string: item.filePath)?.lastPathComponent ?? "")
                  .foregroundStyle(.secondary)
              }
            }
#if !os(tvOS)
            .listRowBackground(
              (controllerNavActive && focusIndex == idx) ? Color.accentColor.opacity(0.18) : Color.clear
            )
#endif
          }
        }
      }
      .navigationTitle(L("Select Source"))
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button(L("Cancel"), role: .cancel) {
            dismiss()
          }
        }
      }
    }
#if !os(tvOS)
    .onAppear { refreshControllerNav() }
    .onReceive(ControllerManager.shared.controllerConnectedPublisher) { _ in refreshControllerNav() }
    .onReceive(ControllerManager.shared.controllerDisconnectedPublisher) { _ in refreshControllerNav() }
    .onDisappear { teardownControllerNav() }
#endif
  }

#if !os(tvOS)
  private func refreshControllerNav() {
    teardownControllerNav()
    let active = ControllerManager.shared.controllers.contains { $0.extendedGamepad != nil }
    controllerNavActive = active
    guard active else { return }
    focusIndex = min(focusIndex, max(0, items.count - 1))
    GCController.shouldMonitorBackgroundEvents = false
    for c in ControllerManager.shared.controllers {
      guard let egp = c.extendedGamepad else { continue }
      let cid = ObjectIdentifier(c)
      if prevEGPHandlers[cid] == nil { prevEGPHandlers[cid] = egp.valueChangedHandler }
      egp.valueChangedHandler = { gamepad, element in
        func move(_ delta: Int) {
          let now = Date().timeIntervalSince1970
          if now - lastMoveTime < 0.18 { return }
          lastMoveTime = now
          guard !items.isEmpty else { return }
          DispatchQueue.main.async {
            focusIndex = max(0, min(focusIndex + delta, items.count - 1))
          }
        }
        let dpad = gamepad.dpad
        if element == dpad.up, dpad.up.isPressed { move(-1) }
        if element == dpad.down, dpad.down.isPressed { move(1) }
        if element == gamepad.leftThumbstick {
          let vy = gamepad.leftThumbstick.yAxis.value
          if vy > 0.6 { move(-1) }
          if vy < -0.6 { move(1) }
        }
        if element == gamepad.buttonA, gamepad.buttonA.isPressed {
          guard items.indices.contains(focusIndex) else { return }
          let chosen = items[focusIndex]
          DispatchQueue.main.async { onPick(chosen) }
        }
        if element == gamepad.buttonB, gamepad.buttonB.isPressed {
          DispatchQueue.main.async { dismiss() }
        }
      }
    }
  }

  private func teardownControllerNav() {
    for c in ControllerManager.shared.controllers {
      guard let egp = c.extendedGamepad else { continue }
      let cid = ObjectIdentifier(c)
      if let prev = prevEGPHandlers[cid] {
        egp.valueChangedHandler = prev
      } else {
        egp.valueChangedHandler = nil
      }
      prevEGPHandlers.removeValue(forKey: cid)
    }
  }
#endif
}

#if os(iOS)
/// Minimal share sheet wrapper
struct ShareSheet: UIViewControllerRepresentable {
  let activityItems: [Any]
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
  }
  func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

// MARK: - Remote scan progress view (toolbar)
private struct RemoteScanProgressView: View {
  @StateObject private var store = RemoteSourcesStore.shared
  var body: some View {
    if store.isScanning {
      DolphinProgressView(
        progress: store.scanningProgress,
        width: 200,
        showPercentage: true,
        direction: .leftToRight
      )
      .frame(maxWidth: .infinity)
    }
  }
}

// MARK: - Safe index helper
private extension Array {
  subscript(safe index: Int) -> Element? {
    return indices.contains(index) ? self[index] : nil
  }
}

#if os(iOS) || targetEnvironment(macCatalyst)
extension TVLibraryView {
  private var dropHighlight: some View {
    if dropTargeted {
      return AnyView(
        VStack {
          Spacer().frame(height: 8)
          HStack(spacing: 10) {
            Image(systemName: "square.and.arrow.down").foregroundStyle(.white)
            Text(L("Drop files to import")).foregroundStyle(.white)
            Spacer(minLength: 8)
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 10)
          .background(Color.accentColor.opacity(0.9))
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          .padding(.horizontal, 12)
          .padding(.top, 8)
          Spacer()
        }
          .transition(.move(edge: .top).combined(with: .opacity))
      )
    }
    return AnyView(EmptyView())
  }

  private func handleDrop(providers: [NSItemProvider]) {
    var pendingURLs = [URL?](repeating: nil, count: providers.count)
    let group = DispatchGroup()
    for (index, provider) in providers.enumerated() {
      group.enter()
      LibraryFileDrop.loadURL(from: provider) { url in
        // Providers finish concurrently. Preserve Finder order and publish on one queue.
        DispatchQueue.main.async {
          pendingURLs[index] = url
          group.leave()
        }
      }
    }
    group.notify(queue: .main) {
      let files = ImportableFileTypes.filterImportURLs(pendingURLs.compactMap { $0 })
      guard !files.isEmpty else {
        NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": L("No supported files to import")])
        return
      }
      NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": String(format: L("Importing %1$ld files…"), files.count)])
      ImportFileManager.shared().importFiles(at: files as [NSURL])
    }
  }
}
#endif

private let fileLog = ICubeLog.logger("TVLibraryView")

#if canImport(TipKit)
import TipKit

@available(iOS 17, tvOS 17, *)
private struct AttachTipModifier: ViewModifier {
  enum Kind { case importGame }
  let kind: Kind
  static func tip(_ kind: Kind) -> AttachTipModifier { AttachTipModifier(kind: kind) }
  func body(content: Content) -> some View {
    switch kind {
    case .importGame:
      content.popoverTip(ImportGameTip())
    }
  }
}
#endif

// MARK: - Compatibility Helpers (iOS 16)

private enum TipKind { case importGame }

private extension View {
  @ViewBuilder
  func onChangeCompat<T: Equatable>(of value: T, initial: Bool = false,
                                    _ handler: @escaping (_ old: T?, _ new: T) -> Void) -> some View {
    if #available(iOS 17, tvOS 17, *) {
      self.onChange(of: value, initial: initial, handler)
    } else {
      self.onChange(of: value) { new in handler(nil, new) }
    }
  }

  @ViewBuilder
  func navigationDestinationItemCompat<Item: Identifiable & Hashable, Destination: View>(
    item: Binding<Item?>,
    @ViewBuilder destination: @escaping (Item) -> Destination
  ) -> some View {
    self.navigationDestination(item: item, destination: destination)
  }

  @ViewBuilder
  func tipAttachCompat(_ kind: TipKind) -> some View {
#if canImport(TipKit)
    if #available(iOS 17, tvOS 17, *) {
      let mapped: AttachTipModifier.Kind = {
        switch kind {
        case .importGame: return .importGame
        }
      }()
      self.modifier(AttachTipModifier.tip(mapped))
    } else {
      self
    }
#else
    self
#endif
  }
}

/// iOS 16.0+ tracking modifier for backward compatibility
struct iOS16TrackingModifier: ViewModifier {
  let tracking: CGFloat

  func body(content: Content) -> some View {
    content.tracking(tracking)
  }
}

/// iOS 16.0+ navigation styling modifier for backward compatibility
struct iOS16NavigationStyleModifier: ViewModifier {
  func body(content: Content) -> some View {
    content
      .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
      // No .toolbarColorScheme(.dark): the library has light-mode backgrounds now, and a forced
      // dark bar made the status bar white on them (clock unreadable on Clean/Gradient light).
#if !os(tvOS)
      .scrollContentBackground(.hidden)
#endif
  }
}

#if !os(tvOS)
/// Applies navigationSubtitle on iOS 17+; no-op on earlier OS versions.
private struct LibraryNavigationSubtitleModifier: ViewModifier {
  let subtitle: String

  func body(content: Content) -> some View {
    if #available(iOS 26.0, *) {
      content.navigationSubtitle(subtitle)
    } else {
      content
    }
  }
}
#endif

/// Stand-in for `EmulationScreen` when a screenshot-mode demo entry is opened.
/// Demo entries are synthetic (see `TVLibraryBridge.isScreenshotDemoMode`) and
/// have nothing to boot; this is never reachable in a Release build because
/// `isDemoItem` is always false there.
struct ScreenshotDemoUnavailableView: View {
  let title: String

  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "photo.on.rectangle.angled")
        .font(.system(size: 48, weight: .light))
        .foregroundStyle(.secondary)
      Text(title)
        .font(.title2.weight(.semibold))
      Text("Demo entry — screenshot mode has no disc image to boot.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
    .padding(40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

#if os(iOS)
/// Read file providers using Foundation's URL decoder before trying Finder's raw URL bytes.
enum LibraryFileDrop {
  static func loadURL(from provider: NSItemProvider, completion: @escaping (URL?) -> Void) {
    let fileType = UTType.fileURL.identifier
    guard provider.hasItemConformingToTypeIdentifier(fileType) else {
      completion(nil)
      return
    }
    // UIKit can encode a dragged file URL as a binary property list in loadItem.
    _ = provider.loadObject(ofClass: URL.self) { url, _ in
      if let url, url.isFileURL {
        completion(url)
        return
      }
      provider.loadItem(forTypeIdentifier: fileType, options: nil) { item, _ in
        completion(ImportableFileTypes.droppedFileURL(item))
      }
    }
  }
}

/// A library drag can provide only one file, so exclude images that require companion files.
enum LibraryDragPolicy {
  /// Without a name, Files can substitute the shared software type's display name and first extension (.iso).
  static func provider(for file: URL) -> NSItemProvider {
    let provider = NSItemProvider(contentsOf: file) ?? NSItemProvider(object: file as NSURL)
    provider.suggestedName = file.lastPathComponent
    return provider
  }

  static func canExport(_ file: URL, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
    let ext = file.pathExtension.lowercased()
    guard ImportableFileTypes.softwareExtensions.contains(ext) else { return false }
    let path = file.path
    if ext == "wbfs" {
      // WbfsFileReader changes only the last character. The volume decides case sensitivity.
      return !fileExists(String(path.dropLast()) + "1")
    }
    if path.hasSuffix("/sys/main.dol") {
      return !fileExists(file.deletingLastPathComponent().appendingPathComponent("boot.bin", isDirectory: false).path)
    }
    // SplitPlainFileReader starts at the literal .part0.iso and needs at least two parts.
    if ext == "iso", path.hasSuffix(".iso") {
      let stem = file.deletingPathExtension()
      let suffix = stem.pathExtension
      if suffix.hasPrefix("part"), let index = UInt(suffix.dropFirst(4)), suffix == "part\(index)" {
        let base = String(path.dropLast(suffix.count + 4))
        if index == 0 { return !fileExists(base + "part1.iso") }
        if fileExists(base + "part0.iso") && (index == 1 || fileExists(base + "part1.iso")) { return false }
      }
    }
    return true
  }

  static func available(_ file: URL) -> Bool {
    let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
    return attributes?[.type] as? FileAttributeType == .typeRegular && canExport(file)
  }
}

/// Observe each visible folder once, even when many cards share it. No polling or directory creation.
actor LibraryDragFiles {
  static let shared = LibraryDragFiles()

  private struct Folder {
    var source: DispatchSourceFileSystemObject?
    var watchID: UUID?
    var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
  }

  private var folders: [URL: Folder] = [:]

  /// Watch the nearest existing parent while an import is replacing a game directory.
  private func attach(_ directory: URL) {
    folders[directory]?.source?.cancel()
    folders[directory]?.source = nil
    folders[directory]?.watchID = nil
    var target = directory
    var missingChild: URL?
    var fd = open(target.path, O_EVTONLY | O_DIRECTORY)
    while fd < 0 {
      guard errno == ENOENT || errno == ENOTDIR, target.path != "/" else { return }
      missingChild = target
      target = target.deletingLastPathComponent()
      fd = open(target.path, O_EVTONLY | O_DIRECTORY)
    }

    let id = UUID()
    let watchingParent = target != directory
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility))
    source.setEventHandler { [weak self] in
      let reattach = watchingParent || !source.data.isDisjoint(with: [.rename, .delete])
      Task { await self?.changed(directory, watchID: id, reattach: reattach) }
    }
    source.setCancelHandler { [fd] in close(fd) }
    folders[directory]?.watchID = id
    folders[directory]?.source = source
    source.resume()

    // The missing child could have appeared before its parent was armed.
    if let missingChild {
      var isFolder: ObjCBool = false
      if FileManager.default.fileExists(atPath: missingChild.path, isDirectory: &isFolder), isFolder.boolValue {
        Task { changed(directory, watchID: id, reattach: true) }
      }
    }
  }

  func observe(_ file: URL, update: @escaping @MainActor @Sendable (Bool) -> Void) async {
    let directory = file.deletingLastPathComponent()
    if folders[directory] == nil { folders[directory] = Folder() }
    if folders[directory]?.source == nil { attach(directory) }
    let id = UUID()
    let (events, listener) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    folders[directory]?.listeners[id] = listener
    defer {
      folders[directory]?.listeners[id] = nil
      if folders[directory]?.listeners.isEmpty == true {
        folders.removeValue(forKey: directory)?.source?.cancel()
      }
    }
    listener.yield()
    for await _ in events {
      if Task.isCancelled { break }
      await update(LibraryDragPolicy.available(file))
    }
  }

  private func changed(_ directory: URL, watchID: UUID, reattach: Bool) {
    guard let folder = folders[directory], folder.watchID == watchID else { return }
    if reattach { attach(directory) }
    for listener in folder.listeners.values {
      listener.yield()
    }
  }
}

/// Only vend an existing local image. Remote catalogue items never start a download on drag.
private struct LocalLibraryDrag: ViewModifier {
  let path: String?
  let selecting: Bool
  let rescanning: Bool

  @State private var availablePath: String?

  @ViewBuilder
  func body(content: Content) -> some View {
    // iCube's UIKit scene hosts this view with a SwiftUI phase of .background even on screen.
    // Tie observation to the card's task, which is cancelled on disappearance or a path change.
    if let path, !selecting, !rescanning {
      let file = URL(fileURLWithPath: path, isDirectory: false)
      Group {
        if availablePath == path {
          content.onDrag {
            // The file or its companions may have changed since the last notification.
            guard LibraryDragPolicy.available(file) else { return NSItemProvider() }
            return LibraryDragPolicy.provider(for: file)
          }
        } else {
          content
        }
      }
      .task(id: path) {
        await LibraryDragFiles.shared.observe(file) { eligible in
          guard !Task.isCancelled else { return }
          availablePath = eligible ? path : nil
        }
      }
    } else {
      content
    }
  }
}
#endif
