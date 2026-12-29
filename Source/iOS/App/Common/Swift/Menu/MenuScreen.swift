// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import GameController
import SkinKitWidgets
import SwiftUI

/// iOS-only visual treatment for `MenuScreen`. tvOS ignores this and always
/// renders one `List` row per item (design doc §2's tvOS contract) — a
/// compound row is the one thing that reliably breaks tvOS focus, so the
/// tvOS renderer is not parameterized by style at all.
enum MenuStyle: Equatable {
  /// Pause-menu card grid — the §5 style-preservation token table
  /// (`menuButtonIOS`/`menuRowIOS`). Visual fidelity is unverified against a
  /// device/screenshot compare; see the design doc's Implementation Status.
  case grid
  /// A modal's single column of actions. Eager rows provide an intrinsic height;
  /// the host owns overflow scrolling instead of asking a GeometryReader to size itself.
  case actions
  /// Plain `List` of rows — the shape Settings/Cheats/Controllers already use.
  case list
  /// Pause-overlay tiles (unified menu UX spec §5): `columns` per row, an `InfoShelf` beneath, rendered
  /// natively on BOTH platforms (unlike `.grid`/`.list`, which tvOS flattens to a `List`).
  case tiles(columns: Int, compact: Bool = false)
  /// The iPhone and iPad pause screen: a headerless section is one row of prominent cards,
  /// each headed section a `columns`-wide grid under an accent header, with the help shelf beneath. `compact` is
  /// iPhone landscape. tvOS draws its pause screen with `TVPauseGridView` instead.
  case cards(columns: Int, compact: Bool = false)

  var columns: Int {
    switch self {
    case .tiles(let columns, _), .cards(let columns, _): return max(1, columns)
    case .grid, .actions, .list: return 1
    }
  }

  var isCompactTiles: Bool {
    switch self {
    case .tiles(_, let compact), .cards(_, let compact): return compact
    case .grid, .actions, .list: return false
    }
  }

  /// Tiles and cards: left/right always move focus, and A acts on release so a hold can open the long-press.
  var isTileGrid: Bool {
    switch self {
    case .tiles, .cards: return true
    case .grid, .actions, .list: return false
    }
  }

  var navConfig: MenuControllerNav.Config {
    var config = MenuControllerNav.Config()
    if isTileGrid { config.activateOnRelease = true }
    return config
  }
}

/// D18 engine gap: a generic hook so a native `.alert`/`.confirmationDialog`
/// presented by a `MenuScreen`'s HOST (e.g. `CheatsMenuView`'s "Enable
/// Cheats?" prompt) can be answered by a game controller on iOS, where
/// `MenuScreen` polls raw `GCController` state instead of going through the
/// UIKit responder chain a real alert view controller would otherwise
/// intercept. Without this, A/d-pad silently keeps acting on the rows
/// *behind* the alert while it is up.
///
/// While `MenuScreen.modal` is non-nil, the underlying model's rows are
/// frozen -- no move/section-jump/activate reaches them -- but A/B still
/// drive `onConfirm`/`onCancel` through the SAME per-pad `MenuFocusRouter`
/// latch state the row navigation already uses (not a reset/fresh one), so:
/// - the press that toggled a row and thereby opened the modal is still
///   latched down on the modal's first tick, so it does not replay as an
///   instant confirm;
/// - the press that confirms/cancels is latched too, so it does not replay
///   onto a row the instant the modal clears.
///
/// tvOS does not need this: its `.alert` is answered by the native focus
/// engine like any other tvOS UI, and `MenuScreen` installs no
/// `GCController` code there to begin with.
struct MenuModal {
  var onConfirm: () -> Void
  var onCancel: () -> Void
}

/// D18: one view that renders a `MenuModel`, owning focus and controller
/// navigation. See `docs/superpowers/specs/2026-09-24-data-driven-menus-design.md`.
///
/// - iOS drives a `focusedID` from raw `GCController` **polling** through
///   `MenuFocusRouter` — not a `valueChangedHandler`
///   install. That is a deliberate deviation from the design doc's §2 prose
///   (which describes a `valueChangedHandler`-based router): a handler is a
///   single process-wide slot, and `PauseMenuView.setupPauseControllerNav`
///   already owns it while the pause menu's main pane is up. Polling can
///   never contend for that slot, which is why it polls.
///   See the
///   Implementation Status section of the design doc.
/// - tvOS installs zero GameController code and uses only native focus
///   (`@FocusState`, `List`, `.defaultFocus`, `.onExitCommand`).
///
/// Every instance claims its own `ControllerFocusCoordinator` scope for its
/// on-screen lifetime (`.controllerScope(_:)`) so a `MenuScreen` presented
/// over another one silences the covered screen's input even though SwiftUI
/// does not fire `onDisappear` for a merely-covered view (design doc §2/§3).
struct MenuScreen: View {
  @Environment(\.appConsoleStyle) private var appConsole
  #if !os(tvOS)
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  #endif
  let model: MenuModel
  var style: MenuStyle
  /// Fires on B / tvOS `.onExitCommand`. `nil` for a screen with nothing to
  /// pop to. `MenuScreen` never calls `dismiss()` itself — the caller decides
  /// what "back" means (pop a nav pane, dismiss a sheet, flip a host's own
  /// `@State` pane enum, as `PauseMenuView`'s `CheatsMenuView(onBack:)` does).
  var onBack: (() -> Void)?
  /// tvOS only: the in-body leaf title drawn above the first section (spec §4.2). `nil` draws none.
  var tvHeader: ICubeLeafHeader?
  /// tvOS only: the horizontal inset of the list body. Leaves pass `.xxl`.
  var tvInset: ICubeDesign.Spacing
  /// tvOS only: take focus when the list appears. An overlay drawn over controls it disables needs this:
  /// `.defaultFocus` only applies when nothing has focus, and disabling the focused control does not move
  /// focus, so it stayed on the covered tile and the remote could not reach the overlay's rows.
  var tvClaimsFocus: Bool

  init(model: MenuModel, style: MenuStyle = .list, onBack: (() -> Void)? = nil, modal: MenuModal? = nil,
       tvHeader: ICubeLeafHeader? = nil, tvInset: ICubeDesign.Spacing = .l, tvClaimsFocus: Bool = false) {
    self.model = model
    self.style = style
    self.onBack = onBack
    self.modal = modal
    self.tvHeader = tvHeader
    self.tvInset = tvInset
    self.tvClaimsFocus = tvClaimsFocus
    #if os(iOS)
    _router = State(initialValue: MenuFocusRouter(config: style.navConfig))
    #endif
  }

  /// D18 engine gap #2 (see `MenuModal`'s doc comment): non-`nil` while a
  /// host-presented modal (e.g. a confirmation alert) must intercept A/B
  /// instead of the underlying rows. Defaulted and declared after `onBack`
  /// so existing `MenuScreen(model:style:onBack:)` call sites keep compiling
  /// unchanged.
  var modal: MenuModal?

  /// `.navigationDestination(item:)` requires `Hashable`, not just
  /// `Identifiable` — `MenuModel` itself can't be `Hashable` (it holds
  /// closures/`Binding`s), so identity is keyed on `id` alone.
  private struct PushedMenu: Identifiable, Hashable {
    let id = UUID()
    let model: MenuModel

    static func == (lhs: PushedMenu, rhs: PushedMenu) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
  }

  @State private var pushedChild: PushedMenu?

  /// A `.destination` row pushed by a controller's A (iOS) or a grid card tap. A list row's tap goes
  /// through the row's own `NavigationLink` instead. Before this, A on such a row did nothing.
  private struct PushedDestination: Identifiable, Hashable {
    let id = UUID()
    let view: AnyView

    static func == (lhs: PushedDestination, rhs: PushedDestination) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
  }

  @State private var pushedDestination: PushedDestination?
  /// The row a settings deep link asked for; the first list showing it takes it.
  @Environment(\.settingsRowTarget) private var rowTarget

  #if os(iOS)
  /// Owns one `MenuControllerNav` per connected extended gamepad (D18 engine
  /// gap #3: "MenuScreen listens only to the first connected extended
  /// gamepad"). A pad `tick()` has never fed to this router before -- true
  /// for every pad on the screen's very first tick, or for a controller that
  /// connects mid-session -- is `resync`ed rather than `update`d the first
  /// time, so a button already held the instant a pad is first observed
  /// (e.g. the A that pushed this screen from a parent `.navigation` item,
  /// still physically down on this screen's first tick) never reads as a
  /// fresh press. See `MenuFocusRouter.update(padInputs:...)`'s doc comment.
  @State private var router: MenuFocusRouter
  /// `nil` until a controller actually moves focus. Kept `nil` for a
  /// touch-only session so `.listRowBackground`'s focus tint never appears
  /// on a device with no controller connected — matching `PauseMenuView`,
  /// which only draws its ring while `pauseMenuControllerNavActive`.
  @State private var focusedID: String?
  @State private var scopeID = UUID()
  /// Skips every other tick while a game is running (see `PadPollThrottle`).
  @State private var pollThrottle = PadPollThrottle()
  /// `.grid` only: how many columns `gridBody` is drawing right now, so the d-pad moves through
  /// the grid as drawn (up/down a row, left/right within a row). 1 for `.list`.
  @State private var gridColumnCount = 1
  /// A settings deep link's row, tinted for a moment after it is scrolled into view (`revealRowTarget`).
  @State private var highlightedID: String?
  /// The deep-linked row: where a pad's focus starts when one first shows up (`tick`), instead of the first row.
  @State private var revealedRowID: String?
  /// `.cards`: the card touched last, which the help shelf describes when no controller has focus.
  @State private var lastTouchedID: String?
  private static let rowRevealDelay: TimeInterval = 0.35
  private static let rowHighlightDuration: TimeInterval = 1.6
  /// Single shared 60 Hz publisher rather than a per-instance `Timer`. This
  /// matters for correctness, not just efficiency: a `Timer(... ) { tick() }`
  /// closure captures `self` — and therefore `model`, a `let` — from
  /// whatever render created it, so it goes stale the instant a later render
  /// passes a different `model` (e.g. Cheats' list arriving after
  /// `loadCheats()` completes post-appear). `.onReceive` re-registers its
  /// action closure on every render, so `tick()` always sees the current one.
  private static let navTick = Timer.publish(every: 1.0 / 60, on: .main, in: .common).autoconnect()
  /// L2 / R2 on a pad (iOS): the host's previous / next tab, when it has tabs (`menuTabSwitch`).
  @Environment(\.menuTabSwitch) private var tabSwitch
  #else
  @FocusState private var tvFocusedID: String?
  #if os(tvOS)
  /// The last tile that had focus: the help shelf keeps describing it while focus is in an overlay above
  /// the grid (the Exit/Reset confirm), instead of going blank.
  @State private var tvShelfID: String?
  @Environment(\.settingsPaneHoldsLeft) private var paneHoldsLeft
  #endif
  #endif

  var body: some View {
    content
      .icubeInterfaceStyle()
      .navigationDestination(item: $pushedChild) { child in
        MenuScreen(model: child.model, style: style, onBack: { pushedChild = nil })
      }
      .navigationDestination(item: $pushedDestination) { destination in
        destination.view.clearingSettingsPaneBack()
      }
      #if os(iOS)
      .controllerScope(scopeID)
      .onReceive(Self.navTick) { _ in tick() }
      .onChange(of: model.focusableIDs) { oldOrder, _ in
        // Only reconciles a focus that already exists — a touch-only session
        // (focusedID still nil) must not be given one just because the model
        // was rebuilt.
        guard focusedID != nil else { return }
        focusedID = MenuFocusRouter.reconcile(focusedID: focusedID, previousOrder: oldOrder, model: model, requestedID: model.focusRequest)
      }
      #else
      .onExitCommand {
        guard !tvChoiceDismissalPending else { return }
        if longPressPicker != nil { closeLongPressPicker() } else { onBack?() }
      }
      // tvOS native focus has no router: move it to the host's requested row once the list changed,
      // but never off a focused row that still exists (the iOS reconcile rule).
      .onChange(of: model.focusRequest) { _, id in
        guard let id, model.focusableIDs.contains(id) else { return }
        if let focused = tvFocusedID, model.focusableIDs.contains(focused) { return }
        tvFocusedID = id
      }
      #endif
  }

  private var content: some View {
    ZStack {
      styleBody
        .disabled(longPressPicker != nil)
        .allowsHitTesting(longPressPicker == nil)
      longPressOverlay()
    }
  }

  @ViewBuilder
  private var styleBody: some View {
    #if os(iOS)
    switch style {
    case .grid: gridBody
    case .actions: actionsBody
    case .list: listBody
    case .tiles: tilesBody
    case .cards: cardsBody
    }
    #else
    if style.isTileGrid {
      if let first = tvInitialFocusID {
        tvTilesBody.defaultFocus($tvFocusedID, first)
      } else {
        tvTilesBody
      }
    } else {
      tvListBody
    }
    #endif
  }

  // MARK: Long-press picker (tiles)

  /// A long-press picker up over the tiles. Rows are frozen underneath: the nested `MenuScreen`
  /// claims the controller scope on iOS; on tvOS the tiles are disabled while the picker is up.
  private struct LongPressPicker: Identifiable {
    let id: String // the item id
    let title: String
    let options: [(String, AnyHashable)]
    let selection: Binding<AnyHashable>
  }

  @State private var longPressPicker: LongPressPicker?
  #if os(tvOS)
  @State private var tvChoiceDismissalPending = false
  #endif
  /// Set by a touch/remote long-press so the Button action that fires on the same release is ignored once.
  @State private var suppressActivateFor: String?

  private func runLongPress(_ item: MenuItem) {
    guard item.isEnabled, let longPress = item.effectiveLongPress else { return }
    suppressActivateFor = item.id
    switch longPress {
    case .action(let run):
      run()
      // The sheet cancels the touch, so the Button action never fires to consume the flag.
      suppressActivateFor = nil
    case .options(let title, let options, let selection):
      longPressPicker = LongPressPicker(id: item.id, title: title, options: options, selection: selection)
    }
  }

  private func activateFromButton(_ item: MenuItem) {
    if suppressActivateFor == item.id {
      suppressActivateFor = nil
      return
    }
    performActivate(item)
  }

  private func closeLongPressPicker() {
    #if os(tvOS)
    let origin = longPressPicker?.id
    tvChoiceDismissalPending = true
    #endif
    longPressPicker = nil
    suppressActivateFor = nil
    #if os(tvOS)
    paneHoldsLeft?(false)
    DispatchQueue.main.async {
      if let origin { tvFocusedID = origin }
      tvChoiceDismissalPending = false
    }
    #endif
  }

  private var longPressPickerModel: MenuModel {
    guard let picker = longPressPicker else { return MenuModel() }
    return MenuModel.optionsPicker(itemID: picker.id, options: picker.options, selection: picker.selection,
                                   onPick: closeLongPressPicker)
  }

  @ViewBuilder
  private func longPressOverlay() -> some View {
    if let picker = longPressPicker {
      ZStack {
        Color.black.opacity(0.55).ignoresSafeArea()
        VStack(alignment: .leading, spacing: 8) {
          Text(picker.title).font(.headline).foregroundStyle(.white)
          MenuScreen(model: longPressPickerModel, style: .list, onBack: { closeLongPressPicker() }, tvClaimsFocus: true)
            #if os(tvOS)
            .environment(\.settingsPaneHoldsLeft, { _ in paneHoldsLeft?(longPressPicker != nil) })
            #endif
            #if os(tvOS)
            .frame(maxHeight: min(CGFloat(picker.options.count) * 64 + 24, 560))
            #else
            .frame(maxHeight: CGFloat(picker.options.count) * 64 + 24)
            #endif
        }
        .padding(16)
        #if os(tvOS)
        .frame(maxWidth: 720)
        #else
        .frame(maxWidth: 420)
        #endif
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial))
        .padding(24)
        #if os(tvOS)
        .focusSection()
        #endif
      }
      #if os(tvOS)
      .accessibilityIdentifier("menu.choice-panel.\(picker.id)")
      #endif
      .transition(.opacity)
    }
  }

  // MARK: Tiles (both platforms)

  private func tile(_ item: MenuItem, focused: Bool, prominent: Bool = false) -> some View {
    let isDestructive: Bool = { if case .destructive = item.role { return true } else { return false } }()
    return Button { activateFromButton(item) } label: {
      TileFace(
        icon: item.icon, title: item.title, badge: item.currentValueTitle ?? item.badge,
        tint: item.tint ?? .accentColor, isDestructive: isDestructive, isEnabled: item.isEnabled, isCompact: style.isCompactTiles,
        isProminent: prominent)
    }
    #if os(tvOS)
    .buttonStyle(ICubeTileButtonStyle(isFocusedOverride: focused, minHeight: prominent ? Self.tvPrimaryTileHeight : Self.tvTileHeight))
    #else
    .buttonStyle(FocusButtonStyle(isFocusedOverride: focused))
    #endif
    .disabled(!item.isEnabled)
    .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in runLongPress(item) })
    .id(item.id)
  }

  // MARK: Shared row content

  @ViewBuilder
  private func footerView(_ section: MenuSection) -> some View {
    if let footer = section.footer { Text(footer) }
  }

  private func rowLabel(
    title: String, subtitle: String?, icon: String?, tint: Color?, badge: String?,
    value: String? = nil, description: String? = nil, showsChevron: Bool = false
  ) -> some View {
    #if os(tvOS)
    tvRowLabel(title: title, subtitle: subtitle, icon: icon, tint: tint, badge: badge,
               value: value, description: description, showsChevron: showsChevron)
    #else
    touchRowLabel(title: title, subtitle: subtitle, icon: icon, tint: tint, badge: badge,
                  value: value, description: description, showsChevron: showsChevron)
    #endif
  }

  #if os(tvOS)
  /// How a trailing value is coloured (spec §4.3): a live choice in accent, Off/neutral in secondary.
  private enum TVValueStyle { case accent, neutral }

  /// Settings and list rows on the iFly anatomy: tinted icon badge, nav title, trailing value, chevron.
  private func tvRowLabel(
    title: String, subtitle: String?, icon: String?, tint: Color?, badge: String?,
    value: String?, valueStyle: TVValueStyle = .neutral, description: String?, showsChevron: Bool,
    isDestructive: Bool = false
  ) -> some View {
    HStack(spacing: ICubeDesign.Spacing.m.rawValue) {
      if let icon {
        Image(systemName: icon)
          .font(ICubeDesign.symbolFont(.shelf))
          .foregroundStyle(isDestructive ? ICubeDesign.color(.destructive) : (tint ?? ICubeDesign.color(.accent)))
          .frame(width: ICubeDesign.IconBadge.size, height: ICubeDesign.IconBadge.size)
          .background(
            RoundedRectangle(cornerRadius: ICubeDesign.Radius.small.rawValue, style: .continuous)
              .fill((tint ?? ICubeDesign.color(.accent)).opacity(ICubeDesign.IconBadge.tintOpacity)))
      }
      VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xxs.rawValue) {
        Text(title)
          .icubeText(.nav)
          .foregroundStyle(isDestructive ? ICubeDesign.color(.destructive) : ICubeDesign.color(.textPrimary))
          .lineLimit(1)
        if let subtitle {
          Text(subtitle).icubeText(.detail).foregroundStyle(ICubeDesign.color(.textSecondary)).lineLimit(1)
        }
        if let description {
          Text(description).icubeText(.detail).foregroundStyle(ICubeDesign.color(.textSecondary)).lineLimit(1)
        }
      }
      Spacer(minLength: ICubeDesign.Spacing.m.rawValue)
      if let value {
        Text(value)
          .icubeText(.body)
          .foregroundStyle(valueStyle == .accent ? ICubeDesign.color(.accent) : ICubeDesign.color(.textSecondary))
          .lineLimit(1)
      }
      if let badge {
        Text(badge).icubeText(.tag).foregroundStyle(ICubeDesign.color(.textSecondary))
      }
      if showsChevron {
        Image(systemName: "chevron.right").foregroundStyle(ICubeDesign.color(.textTertiary))
      }
    }
  }

  private func rowLabel(
    _ item: MenuItem, value: String?, valueStyle: TVValueStyle, isDestructive: Bool = false
  ) -> some View {
    VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xxs.rawValue) {
      HStack(spacing: ICubeDesign.Spacing.xs.rawValue) {
        tvRowLabel(title: item.title, subtitle: item.subtitle, icon: item.icon, tint: item.tint, badge: item.badge,
                   value: value, valueStyle: valueStyle, description: item.description, showsChevron: item.showsChevron,
                   isDestructive: isDestructive)
        if item.isModified {
          Circle().fill(ICubeDesign.color(.accent)).frame(width: 6, height: 6)
            .accessibilityHidden(true)
        }
      }
      if !item.isEnabled, let reason = item.disabledReason {
        Text(L("Unavailable") + ": " + reason)
          .icubeText(.detail).foregroundStyle(ICubeDesign.color(.textPrimary))
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityValue([value, item.isModified ? L("Changed from default") : nil].compactMap { $0 }.joined(separator: ", "))
  }
  #endif

  #if !os(tvOS)
  private func touchRowLabel(
    title: String, subtitle: String?, icon: String?, tint: Color?, badge: String?,
    value: String? = nil, description: String? = nil, showsChevron: Bool = false
  ) -> some View {
    HStack(spacing: 12) {
      if let icon {
        Image(systemName: icon)
          .foregroundStyle(tint ?? .accentColor)
          .frame(width: 44, height: 44)
          .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .fill((tint ?? .accentColor).opacity(0.15))
          )
      }
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        if let subtitle {
          Text(subtitle).icubeText(.detail).foregroundColor(appConsole?.ink.opacity(0.8) ?? .secondary)
        }
        if let description {
          Text(description).icubeText(.detail).foregroundColor(appConsole?.ink.opacity(0.8) ?? .secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer()
      if let value {
        Text(value).foregroundStyle(.secondary)
      }
      if let badge {
        Text(badge).font(.caption).foregroundStyle(.secondary)
      }
      if showsChevron {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
      }
    }
  }
  #endif

  private func rowLabel(_ item: MenuItem) -> some View {
    #if os(tvOS)
    rowLabel(item, value: nil, valueStyle: .neutral)
    #else
    rowLabel(
      title: item.title, subtitle: item.subtitle, icon: item.icon, tint: item.tint, badge: item.badge,
      description: item.description, showsChevron: item.showsChevron)
    #endif
  }

  /// A `.cycle` row: description, current value and the override badge ("Auto"/"Game") all show.
  private func cycleRowLabel(_ item: MenuItem) -> some View {
    rowLabel(
      title: item.title, subtitle: item.subtitle, icon: item.icon, tint: item.tint, badge: item.badge,
      value: item.currentValueTitle, description: item.description)
  }

  /// Shared by every renderer: what happens when an item is activated,
  /// whether by a controller `.activate` edge or (on tvOS/for `.navigation`)
  /// a direct tap. `.destination` pushes its view (a list row's tap goes through its `NavigationLink` instead, so
  /// this path is the controller's A and grid cards). `.custom` owns its own gestures; a controller's
  /// A runs its `onCustomActivate`, if it has one.
  private func performActivate(_ item: MenuItem) {
    guard item.isEnabled, !item.activateInPlace() else { return }
    switch item.role {
    case .action, .destructive, .toggle, .picker, .cycle:
      break // `activateInPlace` ran it.
    case .navigation(let makeChild):
      pushedChild = PushedMenu(model: makeChild())
    case .destination(let destinationView):
      pushedDestination = PushedDestination(view: destinationView)
    case .stepper:
      break // A does nothing here; left/right adjust.
    case .custom:
      item.onCustomActivate?()
    }
  }

  // MARK: iOS — list style

  #if os(iOS)
  private var listBody: some View {
    ScrollViewReader { proxy in
      List {
        ForEach(model.sections) { section in
          listSection(section)
        }
      }
      .scrollContentBackground(appConsole == nil ? .automatic : .hidden)
      .background {
        if let appConsole { ConsoleHousing(appConsole).ignoresSafeArea().allowsHitTesting(false) }
      }
      .onChange(of: focusedID) { _, id in
        if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
      }
      .onAppear { revealRowTarget(proxy) }
    }
    .consoleScreen("iCube")
  }

  /// A settings deep link's row (`settingsRowTarget`): scroll it to the middle and tint it for a moment. The delay
  /// lets a just-pushed list lay its rows out first. With a pad connected the row also takes the pad's focus, as on
  /// tvOS; otherwise the first poll would seed focus on the first row and scroll back up to it.
  private func revealRowTarget(_ proxy: ScrollViewProxy) {
    guard let id = rowTarget?.take(from: model.allItems.map(\.id)) else { return }
    revealedRowID = id
    if !connectedGamepads().isEmpty { focusedID = id }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.rowRevealDelay) {
      withAnimation { proxy.scrollTo(id, anchor: .center) }
      highlightedID = id
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.rowHighlightDuration) {
        withAnimation { if highlightedID == id { highlightedID = nil } }
      }
    }
  }

  @ViewBuilder
  private func listSection(_ section: MenuSection) -> some View {
    if let header = section.header {
      Section(header: Text(header).consoleSectionLabel(), footer: footerView(section)) {
        ForEach(section.items) { item in listRow(item) }
      }
    } else {
      Section(footer: footerView(section)) {
        ForEach(section.items) { item in listRow(item) }
      }
    }
  }

  @ViewBuilder
  private func listRow(_ item: MenuItem) -> some View {
    Group {
      switch item.role {
      case .toggle(let binding):
        if appConsole != nil {
          Toggle(isOn: binding) { rowLabel(item) }.toggleStyle(.skinKit)
        } else {
          Toggle(isOn: binding) { rowLabel(item) }
        }
      case .picker(let options, let selection):
        menuPicker(item, options: options, selection: selection)
      case .cycle(let options, let selection) where item.role.showsAsMenuInIOSList:
        menuPicker(item, options: options, selection: selection)
      case .destination(let destinationView):
        NavigationLink { destinationView.clearingSettingsPaneBack() } label: { rowLabel(item) }
      case .custom(let customView):
        customView
      case .cycle:
        Button { activateFromButton(item) } label: { cycleRowLabel(item) }
          .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in runLongPress(item) })
      case .stepper(let stepper):
        VStack(alignment: .leading, spacing: 6) {
          rowLabel(item)
          ValueStepper(stepper: stepper, title: item.title, isEnabled: item.isEnabled)
        }
      case .navigation, .action, .destructive:
        Button { performActivate(item) } label: { rowLabel(item) }
      }
    }
    .disabled(!item.isEnabled)
    .id(item.id)
    .listRowSeparator(appConsole == nil ? .automatic : .hidden)
    .listRowBackground(rowBackground(for: item))
  }

  private func rowBackground(for item: MenuItem) -> AnyView? {
    let active = focusedID == item.id || highlightedID == item.id
    guard let appConsole else {
      return active ? AnyView(Color.accentColor.opacity(0.22)) : nil
    }
    return AnyView(Color.clear.consoleSettingsGroup(appConsole)
      .overlay(active ? appConsole.accent.opacity(0.14) : Color.clear)
      .allowsHitTesting(false))
  }

  @ViewBuilder
  private func menuPicker(_ item: MenuItem, options: [(String, AnyHashable)], selection: Binding<AnyHashable>) -> some View {
    let choices = ForEach(options, id: \.1) { option in Text(option.0).tag(option.1) }
    if let appConsole {
      VStack(alignment: .leading, spacing: 6) {
        rowLabel(item)
        ConsolePicker(appConsole, title: item.title, value: item.currentValueTitle ?? "—", selection: selection) {
          choices
        }
      }
    } else {
      Picker(selection: selection) { choices } label: { rowLabel(item) }
        .pickerStyle(.menu)
    }
  }

  // MARK: iOS — tiles style

  private var tilesBody: some View {
    let columns = style.columns
    return ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          ForEach(model.sections) { section in
            if let header = section.header {
              Text(header).font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 12) {
              ForEach(section.items) { item in tile(item, focused: focusedID == item.id) }
            }
          }
        }
        .padding(16)
      }
      // Inset, not a sibling: the last row scrolls clear of the shelf instead of sitting under it.
      .safeAreaInset(edge: .bottom, spacing: 12) {
        InfoShelf(text: focusedItem?.description, value: focusedItem?.currentValueTitle)
          .padding(.horizontal, 16)
          .padding(.bottom, 12)
      }
      .onChange(of: focusedID) { _, id in
        if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
      }
    }
  }

  private var focusedItem: MenuItem? { focusedID.flatMap { model.item(id: $0) } }

  // MARK: iOS — cards style (pause screen)

  private var cardsBody: some View {
    let columns = style.columns
    typealias Touch = ICubeDesign.PauseCard.Touch
    typealias ConsoleSection = PauseMenuModelBuilder.ConsoleSection
    // Keep the console's exit controls reachable even on a short landscape screen.
    // They stay in the model so controller navigation uses the same order as touch.
    let footer = model.sections.first { $0.id == ConsoleSection.footer.rawValue }
    let scrolling = model.sections.filter { $0.id != ConsoleSection.footer.rawValue }
    return VStack(spacing: Touch.gridSpacing) {
      GeometryReader { viewport in
        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: Touch.sectionSpacing) {
              ForEach(scrolling) { section in
                if let header = section.header {
                  VStack(alignment: .leading, spacing: Touch.sectionLabelSpacing) {
                    if section.id != ConsoleSection.actions.rawValue {
                      Text(header)
                        .font(Touch.sectionFont)
                        .foregroundStyle(ICubeDesign.color(.textSecondary))
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Touch.gridSpacing), count: columns),
                              spacing: Touch.rowSpacing) {
                      ForEach(section.items) { item in
                        card(item, prominent: false, isLead: false)
                      }
                    }
                  }
                } else {
                  if ConsoleSection(rawValue: section.id) != nil {
                    HStack(spacing: Touch.gridSpacing) {
                      ForEach(section.items) { item in
                        card(item, prominent: true, isLead: item.id == ConsoleSection.resumeID)
                      }
                    }
                  } else {
                    primaryRow(section, spacing: Touch.gridSpacing)
                  }
                }
              }
            }
            // Room for the focus scale and glow inside the scroll view's clip, cancelled outside so the cells stay put.
            .padding(Touch.scrollInset)
            .padding(.bottom, Touch.scrollFadeHeight)
            // An iPad has height to spare: the cells sit in the middle of it instead of leaving it all below them.
            .frame(minHeight: viewport.size.height, alignment: horizontalSizeClass == .regular ? .center : .top)
          }
          .mask {
            VStack(spacing: 0) {
              LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: Touch.scrollInset)
              Rectangle()
              LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: Touch.scrollFadeHeight)
            }
          }
          .onChange(of: focusedID) { _, id in
            if let id, footer?.items.contains(where: { $0.id == id }) != true { withAnimation { proxy.scrollTo(id, anchor: .center) } }
          }
        }
      }
      .padding(.horizontal, -Touch.scrollInset)
      .padding(.vertical, footer == nil ? -Touch.scrollInset : 0)
      if let footer {
        HStack(spacing: Touch.gridSpacing) {
          ForEach(footer.items) { item in
            card(item, prominent: true, isLead: item.id == ConsoleSection.resumeID)
          }
        }
        .padding(.bottom, Touch.gridSpacing)
      } else {
        PauseHintLine(text: (focusedItem ?? lastTouchedID.flatMap { model.item(id: $0) })?.description
          ?? L("Tap a tile to use it. Long-press for all of its options."))
      }
    }
  }

  /// A headerless section's row. Resume takes half of it and the other cells share the rest, which lines them up
  /// with an even-columned grid below; a row with no Resume (the Audio pane's) shares it equally.
  private func primaryRow(_ section: MenuSection, spacing: CGFloat) -> some View {
    let lead = section.items.first { $0.id == PauseMenuModelBuilder.touchPrimaryIDs.first }
    return HStack(spacing: spacing) {
      if let lead { card(lead, prominent: true, isLead: true) }
      HStack(spacing: spacing) {
        ForEach(section.items.filter { $0.id != lead?.id }) { item in
          card(item, prominent: true, isLead: false)
        }
      }
    }
  }

  private func card(_ item: MenuItem, prominent: Bool, isLead: Bool) -> some View {
    Button {
      lastTouchedID = item.id
      activateFromButton(item)
    } label: {
      PauseCardFace(item: item, prominent: prominent, isLead: isLead, compact: style.isCompactTiles)
    }
    .buttonStyle(ICubeCardButtonStyle(isFocusedOverride: focusedID == item.id))
    .disabled(!item.isEnabled)
    .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
      lastTouchedID = item.id
      runLongPress(item)
    })
    .id(item.id)
    .accessibilityIdentifier("pause.tile.\(item.id)")
    .accessibilityHint(Text(item.description ?? ""))
  }

  // MARK: iOS — grid style (pause-menu card look, §5 token table)

  private var actionsBody: some View {
    VStack(alignment: .leading, spacing: MenuGridLayout.spacing) {
      ForEach(model.sections) { section in
        if let header = section.header {
          Text(header).icubeText(.section).foregroundStyle(ICubeDesign.color(.textPrimary))
        }
        ForEach(section.items) { item in gridCard(item) }
      }
    }
  }

  /// Fixed columns from `MenuGridLayout` rather than `GridItem(.adaptive(...))`, so the d-pad
  /// navigation (`tick()`) knows the real column count for the current width.
  private var gridBody: some View {
    GeometryReader { proxy in
      let columnCount = MenuGridLayout.columnCount(forWidth: proxy.size.width)
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          ForEach(model.sections) { section in
            if let header = section.header {
              Text(header).font(.headline).foregroundStyle(.white)
            }
            LazyVGrid(
              columns: Array(repeating: GridItem(.flexible(), spacing: MenuGridLayout.spacing), count: columnCount),
              spacing: MenuGridLayout.spacing
            ) {
              ForEach(section.items) { item in gridCard(item) }
            }
          }
        }
        .padding(MenuGridLayout.padding)
      }
      .onChange(of: columnCount, initial: true) { _, count in gridColumnCount = count }
    }
  }

  @ViewBuilder
  private func gridCard(_ item: MenuItem) -> some View {
    Button { performActivate(item) } label: {
      if let appConsole {
        HStack(spacing: 12) {
          if let icon = item.icon {
            Image(systemName: icon).frame(width: 44, height: 44)
          }
          VStack(alignment: .leading, spacing: 2) {
            Text(item.title)
            if let subtitle = item.subtitle { Text(subtitle).font(.caption) }
          }
          Spacer(minLength: 0)
          if let badge = item.badge { Text(badge).font(.caption) }
        }
        .padding(12)
        .consoleKey(item.role.isDestructive ? .quit : .secondary, style: appConsole,
                    focused: focusedID == item.id)
      } else {
        rowLabel(
          title: item.title, subtitle: item.subtitle, icon: item.icon, tint: item.tint, badge: item.badge
        )
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.08)))
        }
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(Color.accentColor, lineWidth: 3)
            .opacity(focusedID == item.id ? 1 : 0)
        )
      }
    }
    .buttonStyle(.plain)
    .disabled(!item.isEnabled)
    .id(item.id)
  }

  // MARK: iOS — controller polling

  /// Every connected extended gamepad, not just the first (D18 engine gap
  /// #3) — keyed by `ObjectIdentifier(GCController)` for `MenuFocusRouter`'s
  /// per-pad latch state.
  private func connectedGamepads() -> [(AnyHashable, GCExtendedGamepad)] {
    ControllerManager.shared.controllers.compactMap { controller in
      guard let pad = controller.extendedGamepad else { return nil }
      return (AnyHashable(ObjectIdentifier(controller)), pad)
    }
  }

  private func navInput(_ pad: GCExtendedGamepad) -> MenuControllerNav.Input {
    MenuControllerNav.Input(
      up: pad.dpad.up.isPressed,
      down: pad.dpad.down.isPressed,
      stickY: pad.leftThumbstick.yAxis.value,
      a: pad.buttonA.isPressed,
      b: pad.buttonB.isPressed,
      leftShoulder: pad.leftShoulder.isPressed,
      rightShoulder: pad.rightShoulder.isPressed,
      leftTrigger: pad.leftTrigger.isPressed,
      rightTrigger: pad.rightTrigger.isPressed,
      left: pad.dpad.left.isPressed,
      right: pad.dpad.right.isPressed
    )
  }

  private func tick() {
    guard pollThrottle.shouldRun(at: CACurrentMediaTime(), emulating: PadPollThrottle.gameIsRunning) else { return }
    let pads = connectedGamepads()
    guard !pads.isEmpty else { return }
    let padInputs = pads.map { padID, pad in (padID, navInput(pad)) }
    let time = CACurrentMediaTime()

    let isActive = ControllerFocusCoordinator.isActiveScope(scopeID)
    let columnCount: Int
    switch style {
    case .grid: columnCount = gridColumnCount
    case .tiles, .cards: columnCount = style.columns
    case .actions, .list: columnCount = 1
    }
    let stepsPickersInGrid = !style.isTileGrid
    let headerlessSectionIsOneRow: Bool
    if case .cards = style { headerlessSectionIsOneRow = true } else { headerlessSectionIsOneRow = false }

    if let modal {
      // Rows are frozen; A/B drive the modal instead, through the SAME
      // per-pad latch state row navigation uses (see `MenuModal`'s doc
      // comment for why this must not resync/reset at the modal boundary).
      // Still gated on `isActive`: if some other coordinator scope owns the
      // controller (e.g. this screen is itself covered), the modal is not
      // answered either -- `router.update` just resyncs every pad instead.
      let result = router.update(padInputs: padInputs, at: time, model: model, focusedID: focusedID, isActive: isActive)
      if result.activatedID != nil { modal.onConfirm() }
      if result.didGoBack { modal.onCancel() }
      return
    }

    let result = router.update(
      padInputs: padInputs, at: time, model: model, focusedID: focusedID, isActive: isActive,
      columns: columnCount, stepsPickersInGrid: stepsPickersInGrid, headerlessSectionIsOneRow: headerlessSectionIsOneRow)
    // Focus only ever appears once a controller is actually present — never
    // seeded in `.onAppear`, so a touch-only session shows no tint. A brand
    // new pad emits no events on its first tick (it gets `resync`ed, see
    // `MenuFocusRouter.update(padInputs:...)`), so `result.focusedID` stays
    // whatever was passed in; fall back to a deep-linked row, else the model's first item exactly
    // once, the same moment the single-pad path used to seed it.
    focusedID = result.focusedID ?? revealedRowID ?? model.focusableIDs.first
    if let id = result.longActivatedID, let item = model.item(id: id) {
      runLongPress(item)
      // The nav path never fires the Button action, so nothing consumes the suppression.
      suppressActivateFor = nil
    }
    if let activatedID = result.activatedID, let item = model.item(id: activatedID) {
      performActivate(item)
    }
    if let adjust = result.adjust {
      model.applyAdjust(id: adjust.id, step: adjust.step)
    }
    if result.didGoBack {
      onBack?()
    }
    if result.tabSwitch != 0 {
      tabSwitch?(result.tabSwitch)
    }
  }
  #endif

  // MARK: tvOS — native focus only

  #if os(tvOS)
  /// A headerless section is the primary row (the pause menu's Resume/Save States/Reset/Exit) and draws taller.
  /// Badge (`ICubeDesign.TileBadge`) + one title line + tile padding. With the pause menu's margins, four option
  /// rows (15 tiles), this row and the help shelf fit inside the tvOS safe area at 1080p without scrolling.
  private static let tvPrimaryTileHeight: CGFloat = 136
  private static let tvTileHeight: CGFloat = 116

  private var tvInitialFocusID: String? { model.focusableIDs.first }

  private var tvTileRows: some View {
    let columns = style.columns
    return VStack(alignment: .leading, spacing: ICubeDesign.Spacing.m.rawValue) {
      ForEach(model.sections) { section in
        let items = section.items
        if !items.isEmpty {
          if let header = section.header {
            tvTileSectionHeader(header)
          }
          ForEach(Array(items.chunked(into: columns).enumerated()), id: \.offset) { _, row in
            HStack(spacing: ICubeDesign.Spacing.l.rawValue) {
              ForEach(row) { item in
                tvTile(item, prominent: section.header == nil)
              }
              ForEach(0 ..< max(0, columns - row.count), id: \.self) { _ in
                Color.clear.frame(maxWidth: .infinity).focusable(false)
              }
            }
          }
        }
      }
    }
    .padding(.horizontal, ICubeDesign.Spacing.l.rawValue)
    .padding(.vertical, ICubeDesign.Spacing.m.rawValue)
  }

  private var tvTilesBody: some View {
    VStack(spacing: ICubeDesign.Spacing.l.rawValue) {
      if case .tiles(_, true) = style {
        // The quick menu's two rows give the bottom panel its intrinsic height.
        tvTileRows
          .fixedSize(horizontal: false, vertical: true)
          .onAppear { if tvFocusedID == nil { tvFocusedID = tvInitialFocusID } }
      } else {
        ScrollViewReader { proxy in
          ScrollView { tvTileRows }
            .frame(maxHeight: .infinity)
            .onAppear {
              if tvFocusedID == nil { tvFocusedID = tvInitialFocusID }
              if let id = tvFocusedID { proxy.scrollTo(id, anchor: .top) }
            }
        }
      }
      InfoShelf(text: tvFocusedItem?.description, value: tvFocusedItem?.currentValueTitle,
                title: tvFocusedItem?.title, icon: tvFocusedItem?.icon)
        .padding(.horizontal, ICubeDesign.Spacing.l.rawValue)
    }
    .focusSection()
    .onChange(of: tvFocusedID) { _, id in
      if let id { tvShelfID = id }
    }
  }

  private func tvTileSectionHeader(_ header: String) -> some View {
    ICubeAccentHeader(text: header)
      .padding(.top, ICubeDesign.Spacing.xs.rawValue)
  }

  private var tvFocusedItem: MenuItem? { (tvFocusedID ?? tvShelfID ?? tvInitialFocusID).flatMap { model.item(id: $0) } }

  /// A tile. All four directions are left to the focus engine; A cycles a `.cycle` tile and a long-press lists it.
  private func tvTile(_ item: MenuItem, prominent: Bool = false) -> some View {
    tile(item, focused: tvFocusedID == item.id, prominent: prominent)
      .focused($tvFocusedID, equals: item.id)
  }

  @ViewBuilder
  private var tvListBody: some View {
    let list = ScrollView {
      VStack(alignment: .leading, spacing: ICubeDesign.Spacing.s.rawValue) {
        if let tvHeader { tvHeader }
        ForEach(model.sections) { section in
          if let header = section.header {
            tvListSectionHeader(header)
          }
          tvSectionRows(section)
          if let footer = section.footer {
            Text(footer)
              .icubeText(.detail)
              .foregroundStyle(ICubeDesign.color(.textSecondary))
              .padding(.horizontal, ICubeDesign.Spacing.m.rawValue)
              .padding(.top, ICubeDesign.Spacing.xs.rawValue)
          }
        }
      }
      .padding(.vertical, ICubeDesign.Spacing.l.rawValue)
      .padding(.horizontal, tvInset.rawValue)
    }
    .buttonStyle(ICubeRowButtonStyle())
    // A row that left/right adjust keeps a left press: the settings shell takes its sidebar out of focus.
    .onChange(of: tvFocusedID) { _, id in paneHoldsLeft?(longPressPicker != nil || model.adjustsWithLeftRight(focusID: id)) }
    .onDisappear { paneHoldsLeft?(false) }
    // A screen whose rows arrive after it appears (the Controllers hub reads its state in its own
    // `onAppear`) takes a pending deep-link row once the row exists.
    .onChange(of: model.allItems.map(\.id)) { _, ids in
      guard let target = rowTarget?.take(from: ids), let item = model.item(id: target) else { return }
      let id = tvFocusID(for: item)
      DispatchQueue.main.async { tvFocusedID = id }
    }
    .onAppear {
      // A settings deep link's row takes focus (the shell leaves the sidebar alone while one is pending).
      if let target = rowTarget?.take(from: model.allItems.map(\.id)), let item = model.item(id: target) {
        let id = tvFocusID(for: item)
        DispatchQueue.main.async { tvFocusedID = id }
        return
      }
      // Next runloop: the rows must exist before focus can be assigned to one. A picker opens on its current value.
      let requested = model.focusRequest.flatMap { model.focusableIDs.contains($0) ? $0 : nil }
      guard tvClaimsFocus, let first = requested ?? defaultTVFocusID else { return }
      DispatchQueue.main.async { tvFocusedID = first }
    }
    if let first = defaultTVFocusID {
      list.defaultFocus($tvFocusedID, first)
    } else {
      list
    }
  }

  /// Group header for settings rows: accent bar plus the section role.
  private func tvListSectionHeader(_ header: String) -> some View {
    HStack(spacing: ICubeDesign.Spacing.xs.rawValue) {
      Capsule()
        .fill(ICubeDesign.color(.accent))
        .frame(width: ICubeDesign.Line.focus.rawValue, height: ICubeDesign.Spacing.l.rawValue)
      Text(header)
        .icubeText(.section)
        .foregroundStyle(ICubeDesign.color(.textPrimary))
    }
    .padding(.top, ICubeDesign.Spacing.l.rawValue)
  }

  @ViewBuilder
  private func tvSectionRows(_ section: MenuSection) -> some View {
    ForEach(section.items) { item in
      tvRow(item).accessibilityIdentifier("menu.row.\(item.id)")
    }
  }

  /// Each tvOS item owns exactly one focusable row.
  private var defaultTVFocusID: String? {
    guard let firstID = model.focusableIDs.first, let item = model.item(id: firstID) else { return nil }
    return tvFocusID(for: item)
  }

  /// The stable row id also restores focus after dismissing a choice panel.
  private func tvFocusID(for item: MenuItem) -> String {
    return item.id
  }

  @ViewBuilder
  private func tvSection(_ section: MenuSection) -> some View {
    if let header = section.header {
      Section(header: Text(header), footer: footerView(section)) {
        ForEach(section.items) { item in
          tvRow(item).accessibilityIdentifier("menu.row.\(item.id)")
        }
      }
    } else {
      Section(footer: footerView(section)) {
        ForEach(section.items) { item in
          tvRow(item).accessibilityIdentifier("menu.row.\(item.id)")
        }
      }
    }
  }

  /// Choices open a scrollable panel; browsing its rows never changes the selection.
  @ViewBuilder
  private func tvRow(_ item: MenuItem) -> some View {
    switch item.role {
    case .picker(let options, let selection), .cycle(let options, let selection):
      Button {
        guard item.isEnabled else { return }
        longPressPicker = LongPressPicker(id: item.id, title: item.title, options: options, selection: selection)
        paneHoldsLeft?(true)
      } label: {
        rowLabel(item, value: item.currentValueTitle ?? "—", valueStyle: .accent)
      }
      .disabled(!item.isEnabled)
      .focused($tvFocusedID, equals: item.id)
    case .toggle(let binding):
      let on = binding.wrappedValue
      Button {
        binding.wrappedValue.toggle()
      } label: {
        rowLabel(item, value: on ? L("On") : L("Off"), valueStyle: on ? .accent : .neutral)
      }
      .disabled(!item.isEnabled)
      .focused($tvFocusedID, equals: item.id)
    case .destination(let destinationView):
      NavigationLink {
        destinationView.clearingSettingsPaneBack().environment(\.icubeLeafParentTitle, tvHeader?.title)
      } label: { rowLabel(item) }
        .disabled(!item.isEnabled)
        .focused($tvFocusedID, equals: item.id)
    case .custom(let customView):
      VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xxs.rawValue) {
        customView
        if !item.isEnabled, let reason = item.disabledReason {
          Text(L("Unavailable") + ": " + reason)
            .icubeText(.detail)
            .foregroundStyle(ICubeDesign.color(.textPrimary))
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .disabled(!item.isEnabled)
      .opacity(item.isEnabled || item.disabledReason == nil ? 1 : 0.65)
    case .stepper(let stepper):
      tvSteppedRow(item, valueTitle: stepper.format(stepper.value.wrappedValue)) { direction in
        stepper.value.wrappedValue = stepper.stepped(stepper.value.wrappedValue, by: direction)
      }
    case .navigation, .action:
      Button { performActivate(item) } label: { rowLabel(item) }
        .disabled(!item.isEnabled)
        .focused($tvFocusedID, equals: item.id)
    case .destructive:
      Button { performActivate(item) } label: {
        rowLabel(item, value: nil, valueStyle: .neutral, isDestructive: true)
      }
      .disabled(!item.isEnabled)
      .focused($tvFocusedID, equals: item.id)
    }
  }

  /// A numeric row edits with left/right while retaining its current focus.
  private func tvSteppedRow(_ item: MenuItem, valueTitle: String, step: @escaping (Int) -> Void) -> some View {
    HStack(spacing: ICubeDesign.Spacing.m.rawValue) {
      rowLabel(item)
      Spacer(minLength: 0)
      Image(systemName: "chevron.left").foregroundStyle(ICubeDesign.color(.textTertiary))
      Text(valueTitle).icubeText(.tag).foregroundStyle(ICubeDesign.color(.accent)).monospacedDigit()
      Image(systemName: "chevron.right").foregroundStyle(ICubeDesign.color(.textTertiary))
    }
    .contentShape(Rectangle())
    .focusable(item.isEnabled)
    .focused($tvFocusedID, equals: item.id)
    .icubeRowChrome(focused: tvFocusedID == item.id)
    .opacity(item.isEnabled ? 1 : 0.65)
    .onMoveCommand { direction in
      guard item.isEnabled else { return }
      switch direction {
      case .left: step(-1)
      case .right: step(1)
      default: break
      }
    }
  }

  #endif
}

private extension Array {
  func chunked(into size: Int) -> [[Element]] {
    stride(from: 0, to: count, by: Swift.max(1, size)).map { Array(self[$0 ..< Swift.min($0 + size, count)]) }
  }
}
