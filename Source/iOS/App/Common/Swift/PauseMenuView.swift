// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SkinKitWidgets
import SwiftUI

internal enum PlatformKind { case ios, tvos }

/// The television submenu stays inside the pause session and its existing pause token.
enum PausePerfHUDRoute {
  static func open(platform: PlatformKind, openSubmenu: () -> Void,
                   closePause: () -> Void, openTouchOverlay: () -> Void) {
    switch platform {
    case .tvos: openSubmenu()
    case .ios: closePause()
      openTouchOverlay()
    }
  }
}

/// Save thumbnails may reuse a previous frame. The game window requires a write
/// from this pause, without the thumbnail cache's one-second clock tolerance.
struct PauseWindowRequest: Equatable {
  let session: UInt64
  let started: Date

  static func captureBeforePause(session: UInt64, capture: () -> Void, claim: () -> Void) -> Self {
    let request = Self(session: session, started: Date())
    capture()
    claim()
    return request
  }

  func handedOff(to runningSession: UInt64) -> Self? {
    session == runningSession ? self : nil
  }

  func accepts(modified: Date, runningSession: UInt64) -> Bool {
    session == runningSession && modified >= started
  }
}

/// Keep and Cancel share the same destination. The strip owns the original
/// capture request while the pause cover is gone and the core stays paused.
enum BezelStripReturn {
  case gameplay
  case pause(PauseWindowRequest?)

  func finish(session: UInt64, reopen: (PauseWindowRequest?) -> Void) {
    if case let .pause(request) = self {
      reopen(request?.handedOff(to: session))
    }
  }
}

internal struct PauseMenuView: View {
  var earlyWindowRequest: PauseWindowRequest?
  @State private var windowRequest: PauseWindowRequest?
  @AppStorage(PauseTileStyle.key) private var pauseStyle = PauseTileStyle.classic
  @Environment(\.colorScheme) private var hostScheme

  // Classic uses the dark room. Older SkinKit releases still own their fixed
  // scheme inside consolePanel, so opt in only when the palette is available.
  private var gridScheme: ColorScheme {
    guard let appearance = pauseStyle.theme?.document.appearance,
          appearance.light != nil, appearance.dark != nil else { return .dark }
    return hostScheme
  }

  @AppStorage(ConsoleWidgetScope.defaultsKey) private var widgetScope = ConsoleWidgetScope.pause
  private var deck: ConsoleStyle? { widgetScope.usesPauseWidgets ? ConsoleStyle(pauseStyle.theme) : nil }

  @Binding var selectedSlot: Int
  @AppStorage("quick_save_mode") private var quickSaveMode: QuickSaveMode = .history
  let onClose: () -> Void
  var onResume: () -> Void = {}
  var onShowPerfOverlay: () -> Void = {}
  let platform: PlatformKind
  let game: TVGameItem
  var onReopenSaveBrowser: (() -> Void)? = nil
  var startsInSettings = false
  var startsInSaveBrowser = false
  var startsInPerformance = false
  /// Opens on the Controllers hub (tvOS: the no-controller notice's Controllers button).
  var startsInControllers = false
  var skinPicker: (() -> AnyView)?
  @State private var showSkinPicker = false
  /// The quick menu's Shaders and Exit tiles: open on the shader picker, or on the exit confirmation.
  var startsInShaders = false
  var startsInExitConfirm = false
  /// The Mac menu bar's Reset System: open on the reset confirmation.
  var startsInResetConfirm = false
  /// Shows the TV switcher over the paused game. Set by the emulation screen only where a TV could show now; the
  /// screen closes this menu for it, since a cover hides the game the strip previews on. `nil` hides the item.
  var onOpenBezels: ((PauseWindowRequest?) -> Void)? = nil
  @State private var initialPerformancePaneConsumed = false
  @State private var initialControllersPaneConsumed = false
  @State private var initialQuickHandoffConsumed = false
  @State private var initialSaveBrowserConsumed = false
  @State private var showSharedSaveBrowser = false
  @State private var openingSaveSession: UInt64?

  @FocusState private var focused: FocusField?
  internal enum FocusField: Hashable {
    case back, slot(Int), save, load
    /// D10: the tvOS saves pane's "View All States" button, into the redesigned
    /// grid (`SaveStateFilmstripView`) -- previously iOS-only.
    case filmstrip
  }

  private enum Pane: Equatable {
    case main, saves, cheats, controllers, discs, perfHUD
    /// The Audio tile's grid (volume, mute, output, effects), and one effect's parameter page under it.
    case audio
    case audioEffect(AudioEffectPage)
  }

  /// The quick-slot picker's slots, numbered as the UI shows them.
  static let saveSlots = 1 ... PauseMenuModelBuilder.slotCount
  @State private var pane: Pane = .main
  #if DEBUG
  /// `-ICubePausePane <saves|cheats|controllers|audio|continuity|reset|exit>`: open a sub-pane for simulator screenshots.
  var debugInitialPane: String?
  /// onAppear re-runs after every child sheet closes; the debug pane applies once.
  @State private var debugInitialPaneConsumed = false
  /// `-ICubePauseFocus <slot-N|view-all>`: where the Save States pane's focus lands, so a screenshot can show a
  /// focused tile (simctl cannot press the remote). Parsed by `TVSaveSlotsPane.debugFocus`.
  var debugInitialFocus: String?
  /// `-ICubePauseLongPress <tileID>`: run that tile's long-press once the menu is up (e.g. Upscaling opens Settings on
  /// its row), so a simulator screenshot shows the real sheet path.
  var debugLongPressTileID: String?
  #endif
  @State private var showExitDialog: Bool = false
  @State private var showResetDialog: Bool = false
  @State private var quitSaveFailure: UserQuitSaveFailure?
  @State private var quitProgress = PauseQuitProgress()
  private var quitRequestInFlight: Bool { quitProgress.isBusy }
  @State private var quitExpectedGameID = ""
  @State private var quitExpectedSessionIdentifier: UInt64 = 0
  @State private var showShaders: Bool = false
  /// Settings over the pause menu (a sheet on iOS, a cover on tvOS), opened by the Settings tile or a tile's
  /// long-press. The menu presents it itself: a second cover from `EmulationScreen` cannot show while this one is up.
  @State private var showSettings: Bool = false
  /// Where Settings opens; nil opens the root.
  @State private var settingsLink: SettingsDeepLink?
  @State private var showControllersSheet: Bool = false
  #if os(iOS)
  @AppStorage(VirtualConsoleFamily.enabledKey) private var virtualConsoleSkins = true
  @State private var showControlsLayout = false
  @State private var controlsLayout: SkinFamilyOverrideStore.Choice = .auto
  #endif
  /// Recenter Pointer is offered for a running Wii title on iOS, where touch or the gyro drives it,
  /// and on tvOS while the Siri Remote's motion is Wii Remote 1's pointer (`RemotePointerBinding`).
  @MainActor private static var showsRecenterPointer: Bool {
    guard TVEmulationBridge.isRunning(), TVEmulationBridge.isCurrentSystemWii() else { return false }
    #if os(iOS)
    return true
    #else
    return RemotePointerBinding.shared.isActive
    #endif
  }

  @State private var showFilmstripSheet: Bool = false
  /// tvOS: the pause tile focused last, so Back from a pane lands on the tile that opened it.
  @State private var tvLastFocusID: String?
  /// When the menu first appeared; `BackCoalescer` drops the Back press that opened it.
  @State private var openedAt = Date()
  /// "None" first, then recent presets; backs the Shaders tile's cycle.
  @State private var shaderOptions: [(String, AnyHashable)] = []
  /// WS-4: "continue this game on another device".
  @State private var showContinuitySheet: Bool = false
  /// Mirrors of the live Dolphin values behind the Upscaling and Audio tiles; the bridge is read on appear and
  /// written through the bindings, so the cycle tiles redraw without polling.
  @State private var internalResolution: Int = 1
  @State private var metalFXUpscale: Bool = false
  @State private var audioVolume: Int = 100
  /// Snapshot behind the Audio pane's backend, surround and effect tiles; read with the other live settings
  /// and written through `ConfigAudioSync.apply`, the Audio leaf's one writer.
  @State private var audioState = ConfigAudioState()
  /// The Wii's SYSCONF sound mode and Remote speaker volume, shown on the Audio pane for a Wii title.
  @State private var wiiSoundMode: Int = 1
  @State private var wiiSpeakerVolume: Int = ConfigWiiLimits.speakerVolumeDefault
  /// tvOS: the Audio pane's own last-focused tile, so Back from an effect page lands on that effect.
  @State private var tvAudioFocusID: String?
  /// The cover-column chip: the engine actually running.
  @State private var engineShortName: String = ""
  @State private var jitAcquired: Bool = false
  /// The CPU Engine tile's value: the engine the next launch uses (`CpuEngine` raw value).
  @State private var nextEngine: Int = CpuEngine.cachedInterpreter.rawValue
  /// iOS, a Wii title: what the on-screen controls are, and what they can be. The Controllers tile
  /// shows the first as its badge and offers the second on a long press.
  @State private var onScreenController = OnScreenController.auto
  @State private var onScreenControllerOptions: [OnScreenController] = []
  /// Mirror of `PerfHUDToggle.isOn` behind the Performance HUD tile.
  @StateObject private var performanceControls = PerformanceControlsController.live()
  @Environment(\.verticalSizeClass) private var verticalSizeClass

  /// True while any sheet, full-screen cover, or non-main pane owned by this menu is
  /// up. Gates the resume-on-disappear below (B1): every one of these presentations
  /// can report an onDisappear on the outer ZStack while it is on screen, and none of
  /// them should resume the game underneath.
  private var isPauseMenuChildPresented: Bool {
    if quitSaveFailure != nil { return true }
    if pane != .main { return true }
    if showSkinPicker || showShaders || showContinuitySheet || showFilmstripSheet || showSettings { return true }
    #if os(iOS)
    if showControllersSheet || showControlsLayout { return true }
    #else
    // tvOS asks with the system confirmation dialog, which can disappear the menu under it like a sheet.
    if showExitDialog || showResetDialog { return true }
    #endif
    return false
  }

  // Quick actions: the two things people actually reach for mid-game without
  // wanting to leave the pause menu (mute to take a call, fast-forward past a
  // cutscene). Mute is a toggle tile and fast-forward a cycle tile on the main
  // pane rather than a settings trip. Mute is shared with the in-game top bar
  // via `QuickMute`.
  @State private var isMuted: Bool = false
  /// Observed so the Record tile's toggle and REC badge follow the recorder.
  @ObservedObject private var recorder = RecordingManager.shared
  @State private var fastForward = PauseFastForwardState(isEnabled: false, percent: ConfigGeneralState.storedFastForward(nil))
  /// This menu's hold on the pause (spec §4.3). Adopted from the gesture tracker's pending claim when
  /// there is one, otherwise claimed here. Released only on a real teardown, see `onDisappear`.
  @State private var quickStateActionInFlight = false
  @State private var pauseToken: PauseArbiter.Token?
  /// D15: "N active" badge on the Cheats item. Refreshed on appear and whenever the
  /// pane returns to `.main` (including from the Cheats pane itself), so toggling a
  /// cheat and backing out updates the count without needing a manual refresh.
  @State private var activeCheatCount: Int = 0
  private func refreshEngineState() {
    jitAcquired = JitManager.shared().jitReady
    engineShortName = CpuEngine.resolved(stored: CpuEngine.from(raw: DOLConfigBridge.mainCpuCore()), acquiredJit: jitAcquired).shortName
    nextEngine = CpuEngine.resolved(stored: CpuEngine.from(raw: DOLConfigBridge.mainCpuCoreBase()), acquiredJit: jitAcquired).rawValue
  }

  private func refreshLiveSettings() {
    performanceControls.refresh()
    if pane != .perfHUD { performanceControls.stopRefreshing() }
    internalResolution = performanceControls.state.resolutionScale
    metalFXUpscale = DOLConfigBridge.gfxMetalFXSpatialUpscale()
    audioVolume = TVEmulationBridge.audioVolumePercent()
    audioState = ConfigAudioSync.read()
    if Self.isWiiTitleRunning {
      wiiSoundMode = DOLConfigBridge.sysconfSoundMode()
      wiiSpeakerVolume = DOLConfigBridge.sysconfSpeakerVolume()
    }
    refreshEngineState()
  }

  /// A Wii title is running (the Audio pane adds the Wii's own sound rows).
  private static var isWiiTitleRunning: Bool { TVEmulationBridge.isRunning() && TVEmulationBridge.isCurrentSystemWii() }

  private func refreshActiveCheatCount() {
    activeCheatCount = CheatsMenuView.activeCheatCount(forGameId: game.gameID, revision: game.revision)
  }

  private var perfHUDMenuModel: MenuModel {
    PerformanceControlsModelBuilder.build(state: performanceControls.state, apply: performanceControls.apply)
  }

  private func closePerfHUDSubmenu() {
    performanceControls.stopRefreshing()
    tvLastFocusID = "perf-hud"
    pane = .main
    refreshLiveSettings()
  }

  /// Mutes / unmutes through the helper the top bar shares, so both always agree. Mute zeroes the volume, so
  /// the Audio pane's Volume tile re-reads it.
  private func toggleMute() {
    isMuted = QuickMute.toggle()
    audioVolume = TVEmulationBridge.audioVolumePercent()
  }

  // MARK: - Audio pane

  private func openAudioPane() {
    refreshLiveSettings()
    tvLastFocusID = "audio"
    pane = .audio
  }

  private func closeAudioPane() {
    tvLastFocusID = "audio"
    pane = .main
    refreshLiveSettings()
  }

  private func openEffectPage(_ page: AudioEffectPage) {
    tvAudioFocusID = page == .all ? PauseAudioModelBuilder.effectSettingsID : PauseAudioModelBuilder.effectID(page)
    pane = .audioEffect(page)
  }

  private func applyAudio(_ change: ConfigAudioChange) {
    ConfigAudioSync.apply(change, to: &audioState)
  }

  private var pauseAudioModel: MenuModel {
    let state = PauseAudioState(
      isWii: Self.isWiiTitleRunning, volume: audioVolume, isMuted: isMuted,
      backend: audioState.backend, backendOptions: audioState.shortBackendOptions, surround: audioState.surround,
      effects: audioState.effects, wiiSoundMode: wiiSoundMode, wiiSpeakerVolume: wiiSpeakerVolume)
    let bindings = PauseAudioBindings(
      volume: pauseMenuBindings.audioVolume,
      mute: pauseMenuBindings.mute,
      backend: Binding(get: { AnyHashable(audioState.backend) }, set: { if let raw = $0 as? String { applyAudio(.backend(raw)) } }),
      surround: Binding(get: { audioState.surround }, set: { applyAudio(.surround($0)) }),
      effectEnabled: { page in
        Binding(get: { page.isEnabled(in: audioState.effects) },
                set: { on in if let change = page.enabledChange(on) { applyAudio(.effect(change)) } })
      },
      wiiSoundMode: Binding(get: { AnyHashable(wiiSoundMode) }, set: { value in
        guard let mode = value as? Int else { return }
        DOLConfigBridge.setSysconfSoundMode(mode)
        wiiSoundMode = mode
      }),
      wiiSpeakerVolume: Binding(get: { AnyHashable(wiiSpeakerVolume) }, set: { value in
        guard let volume = value as? Int else { return }
        DOLConfigBridge.setSysconfSpeakerVolume(volume)
        wiiSpeakerVolume = volume
      }))
    let actions = PauseAudioActions(
      openEffect: { openEffectPage($0) },
      openAudioSettings: {
        settingsLink = SettingsDeepLink(leafID: "audio", rowID: nil)
        showSettings = true
      },
      openWiiSettings: {
        settingsLink = SettingsDeepLink(leafID: "console-wii", rowID: "sound-mode")
        showSettings = true
      })
    return PauseAudioModelBuilder.make(state: state, bindings: bindings, actions: actions)
  }

  private func effectPageModel(_ page: AudioEffectPage) -> MenuModel {
    ConfigAudioModelBuilder.effectPageModel(page, state: audioState, apply: applyAudio)
  }

  /// The Audio tile's grid: the same tile renderers as the main grid, with the hero beside it on tvOS.
  private var audioPane: some View {
    #if os(tvOS)
    TVPauseGridView(model: pauseAudioModel, lastFocusID: $tvAudioFocusID, onBack: closeAudioPane) {
      coverColumn
    }
    .environment(\.colorScheme, .dark)
    #else
    GeometryReader { proxy in
      VStack(spacing: 0) {
        paneBackHeader(title: L("Audio"), back: closeAudioPane)
        MenuScreen(model: pauseAudioModel,
                   style: .cards(columns: PauseTileLayout.cardColumns(forGridWidth: proxy.size.width - 2 * Touch.margin), compact: isCompactHeight),
                   onBack: closeAudioPane)
      }
      .padding(.horizontal, Touch.margin)
      .padding(.top, Touch.topMargin)
    }
    #endif
  }

  /// One effect's parameters (or every effect's), as the Audio leaf lists them.
  private func effectPane(_ page: AudioEffectPage) -> some View {
    VStack(spacing: 0) {
      #if os(iOS)
      paneBackHeader(title: page.title, back: { pane = .audio })
      #endif
      MenuScreen(model: effectPageModel(page), style: .list,
                 onBack: { pane = .audio },
                 tvHeader: ICubeLeafHeader(title: page.title, subtitle: L("Audio")),
                 tvClaimsFocus: true)
    }
    .frame(maxWidth: 1000)
  }

  #if os(iOS)
  /// The iOS sub-pane header (Performance, Audio, an effect page): Back on the left, the pane's title centred.
  private func paneBackHeader(title: String, back: @escaping () -> Void) -> some View {
    HStack {
      Button(action: back) {
        Label(L("Back"), systemImage: "chevron.left")
          .frame(minWidth: 44, minHeight: 44)
      }
      .buttonStyle(.plain)
      Spacer()
      Text(title).icubeText(.nav)
      Spacer()
    }
    .foregroundStyle(.white)
    .padding(.horizontal)
  }
  #endif

  var body: some View {
    ZStack {
      #if os(tvOS)
      // iFly's full-bleed room behind every pane, edge to edge: no black pillars at the sides.
      ICubeTVRoomBackground(art: game.bannerImage ?? (game.hasCoverArt ? game.coverImage : nil))
        .environment(\.colorScheme, pane == .main ? gridScheme : .dark)
      #else
      // Full screen black background
      Color.black
        .ignoresSafeArea()
      #endif

      switch pane {
      case .main:
        mainMenu
          .onAppear { fileLog.debug("[PAUSE] Main menu appeared") }
      case .perfHUD:
        VStack(spacing: 0) {
          #if os(iOS)
          paneBackHeader(title: L("Performance"), back: closePerfHUDSubmenu)
          #endif
          MenuScreen(model: perfHUDMenuModel, style: .list,
                     onBack: { closePerfHUDSubmenu() },
                     tvHeader: ICubeLeafHeader(title: L("Performance"), subtitle: L("Menu")),
                     tvClaimsFocus: true)
        }
        .frame(maxWidth: 1000)
        .onAppear { performanceControls.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("DOLExternalDisplayDidChangeNotification"))) { _ in
          performanceControls.refreshDisplay()
        }
        .onDisappear { performanceControls.stopRefreshing() }
      case .saves:
        savesMenu
          .onAppear { fileLog.debug("[PAUSE] Saves menu appeared") }
      case .cheats:
        CheatsMenuView(game: game, onBack: { pane = .main })
          .onAppear { fileLog.debug("[PAUSE] Cheats menu appeared") }
      case .audio:
        audioPane
          .onAppear { fileLog.debug("[PAUSE] Audio pane appeared") }
      case .audioEffect(let page):
        effectPane(page)
      case .discs:
        DiscChangePicker(games: TVLibraryBridge.currentGames(), isWii: TVEmulationBridge.isCurrentSystemWii(), onBack: { pane = .main })
      #if os(tvOS)
      case .controllers:
        // Menu at the hub's root returns to the pause menu (`onBack`, through MenuScreen's own
        // `.onExitCommand`); Menu on a pushed player screen pops just that screen.
        NavigationStack {
          ControllerHubView(system: .forRunningGame, onBack: { pane = .main })
        }
        .onAppear { fileLog.debug("[PAUSE] Controllers hub appeared") }
      #else
      case .controllers:
        mainMenu
      #endif
      }
    }
    .overlay {
      if quitRequestInFlight {
        ProgressView(quitProgress.stopQueued ? L("Quitting…") : L("Saving…"))
          .padding(ICubeDesign.Spacing.l.rawValue)
          .icubePanel()
      }
    }
    .icubeInterfaceStyle()
    .onAppear {
      fileLog.debug("[PAUSE] PauseMenuView appeared")
      #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
      GameActivityManager.update(isPaused: true, elapsedSeconds: 0)
      #endif
      // Grab the last live frame for a save thumbnail BEFORE pausing, so a save made
      // from this menu still gets a screenshot even though presenting is about to stop.
      if pauseToken == nil {
        windowFrame = nil
        windowRequest = earlyWindowRequest ?? PauseWindowRequest(session: TVEmulationBridge.currentSessionIdentifier(), started: Date())
      }
      SaveStateService.capturePausePreview()
      // onAppear runs again each time a child sheet closes: keep the token we already hold.
      if pauseToken == nil {
        pauseToken = PauseArbiter.shared.adoptPending() ?? PauseArbiter.shared.claim(PauseArbiter.Reason.pauseMenu)
        openedAt = Date()
      }
      if openingSaveSession == nil { openingSaveSession = TVEmulationBridge.currentSessionIdentifier() }
      if startsInSettings && !initialQuickHandoffConsumed {
        initialQuickHandoffConsumed = true
        showSettings = true
      }
      if startsInSaveBrowser && !initialSaveBrowserConsumed {
        initialSaveBrowserConsumed = true
        openSharedSaveBrowser()
      }
      isMuted = QuickMute.isMuted
      fastForward = PauseFastForwardState(
        isEnabled: TVEmulationBridge.isFastForwardEnabled(),
        percent: ConfigGeneralState.storedFastForward(UserDefaults.standard.object(forKey: ConfigGeneralDefaultsKey.fastForwardSpeedPercent) as? Int))
      refreshActiveCheatCount()
      refreshShaderState()
      refreshOnScreenController()
      refreshLiveSettings()
      if startsInPerformance && !initialPerformancePaneConsumed {
        initialPerformancePaneConsumed = true
        pane = .perfHUD
      }
      if startsInShaders && !initialQuickHandoffConsumed {
        initialQuickHandoffConsumed = true
        showShaders = true
      }
      if startsInExitConfirm && !initialQuickHandoffConsumed {
        initialQuickHandoffConsumed = true
        requestExit()
      }
      if startsInResetConfirm && !initialQuickHandoffConsumed {
        initialQuickHandoffConsumed = true
        showResetDialog = true
      }
      if startsInControllers && !initialControllersPaneConsumed {
        initialControllersPaneConsumed = true
        #if os(tvOS)
        pane = .controllers
        #else
        showControllersSheet = true
        #endif
      }
      #if DEBUG
      if !debugInitialPaneConsumed {
        debugInitialPaneConsumed = true
        switch debugInitialPane {
        case "saves": pane = .saves
        case "cheats": pane = .cheats
        case "controllers": pane = .controllers
        case "reset": showResetDialog = true
        case "exit": showExitDialog = true
        case "shaders": showShaders = true
        case "discs": pane = .discs
        case "audio": pane = .audio
        case "continuity": showContinuitySheet = true
        default: break
        }
        if let id = debugLongPressTileID, case .action(let run)? = pauseMenuModel.item(id: id)?.effectiveLongPress {
          DispatchQueue.main.asyncAfter(deadline: .now() + 1) { run() }
        }
      }
      #endif
    }
    .onDisappear {
      // `.sheet`/`.fullScreenCover` presentation (Shaders, Settings, Controllers,
      // Continuity, the save-state Filmstrip) and the tvOS Controllers/Saves/Cheats
      // panes all report an onDisappear on this outer ZStack while they are the ones
      // actually on screen — SwiftUI treats the covered presenter as "disappeared"
      // even though it is still mounted underneath. Resuming unconditionally here
      // meant opening any of those from the pause menu resumed emulation while the
      // menu (or its sheet) was still visible. Only resume when nothing else from
      // this menu is currently presented — i.e. this is a real teardown (Resume,
      // Exit, or the parent dismissing the whole menu), not a covering child.
      performanceControls.stopRefreshing()
      guard !isPauseMenuChildPresented else { return }
      openingSaveSession = nil
      if let token = pauseToken {
        PauseArbiter.shared.release(token)
        pauseToken = nil
      }
    }
    #if os(tvOS)
    .focusSection()
    .interactiveDismissDisabled(quitRequestInFlight)
    .environment(\.icubePlatformAccent, platformAccent)
    #endif
    .onChange(of: pane) { _, newPane in
      DispatchQueue.main.async {
        switch newPane {
        case .main:
          // D15: covers backing out of Cheats (toggled codes should update the
          // badge) as well as the other panes, which is a harmless extra read.
          refreshActiveCheatCount()
          refreshEngineState()
        case .saves:
          // `TVSaveSlotsPane` puts focus on the quick slot itself.
          break
        case .cheats:
          focused = .back
        case .controllers:
          focused = .back
        case .discs, .perfHUD, .audio, .audioEffect:
          break
        }
      }
    }
    #if targetEnvironment(macCatalyst)
    .onChange(of: isPauseMenuChildPresented, initial: true) { _, blocked in
      MacGameMenu.settingsBlockedByPause = blocked
    }
    .onReceive(NotificationCenter.default.publisher(for: MacGameMenu.commandNotification)) { note in
      if MacGameMenu.command(in: note) == .settings, !isPauseMenuChildPresented {
        showSettings = true
      }
    }
    #elseif os(tvOS)
    .onReceive(NotificationCenter.default.publisher(for: .DOLConfigChanged)) { _ in
      refreshLiveSettings()
    }
    #endif
    .onChange(of: showShaders) { _, shown in
      if !shown { refreshShaderState() }
    }
    #if os(tvOS)
    .onExitCommand {
      guard !quitRequestInFlight else { return }
      // At .main the tile grid's own onBack closes (coalesced), and the confirm overlays handle theirs.
      if pane == .perfHUD { closePerfHUDSubmenu() }
      else if case .audioEffect = pane { pane = .audio }
      else if pane == .audio { closeAudioPane() }
      else if pane != .main { pane = .main }
    }
    // Spec §5.3: Play/Pause on the remote resumes, from any pane.
    .onPlayPauseCommand {
      guard !quitRequestInFlight else { return }
      resumeGame()
    }
    #endif
    // D16: the pause menu gets the quick-preview picker (tap a card to apply,
    // long-press or its gear button for parameters) rather than the full
    // Settings-style `ShaderSettingsView` list — that view (and its debug tools)
    // is still reachable from Settings > Shaders and the in-game FX sheet.
    #if os(tvOS)
    .fullScreenCover(isPresented: $showShaders) { shaderPicker }
    #else
    .workspaceSheet(isPresented: $showSkinPicker) { skinPicker?() }
    .workspaceSheet(isPresented: $showShaders) { shaderPicker }
    #endif
    #if os(iOS)
    .settingsPresentation(isPresented: $showSettings, onDismiss: settingsClosed) {
      // Not wrapped in a NavigationStack: Settings owns its stack, and a second one around it left a leaf
      // opened directly (a tile's long-press) on screen with neither Back nor B able to pop it.
      SettingsRootView(initialLeafID: settingsLink?.leafID, initialRowID: settingsLink?.rowID, onClose: { showSettings = false })
        .pauseClaim("settings")
        .claimsController()
    }
    .onAppear { controlsLayout = SkinFamilyOverrideStore.override(for: game) }
    .workspaceSheet(isPresented: $showControllersSheet, onDismiss: refreshOnScreenController) {
      NavigationStack {
        ControllerHubView(system: .forRunningGame, onBack: { showControllersSheet = false })
          .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(L("Close")) { showControllersSheet = false } } }
      }
      .pauseClaim("controllers")
      .claimsController()
    }
    #else
    // Menu at the sidebar closes it (`SettingsSidebarShell`); the pause menu is underneath again.
    .fullScreenCover(isPresented: $showSettings, onDismiss: settingsClosed) {
      SettingsRootView(initialLeafID: settingsLink?.leafID, initialRowID: settingsLink?.rowID)
        .pauseClaim("settings")
        .interactiveDismissDisabled(true)
    }
    #endif
    // WS-4 sender surface. Unconditional (not #if os(iOS)): tvOS has no system
    // Handoff, so the in-app offer is the ONLY way an Apple TV can hand a game
    // to another device.
    .sheet(isPresented: $showContinuitySheet) {
      ContinuityHandoffSheet(game: game)
        .pauseClaim("continuity")
        .claimsController()
    }
  }

  #if DEBUG
  func debugPane(_ pane: String?) -> PauseMenuView { var copy = self
    copy.debugInitialPane = pane
    return copy
  }

  func debugFocus(_ focus: String?) -> PauseMenuView { var copy = self
    copy.debugInitialFocus = focus
    return copy
  }

  func debugLongPress(_ tileID: String?) -> PauseMenuView { var copy = self
    copy.debugLongPressTileID = tileID
    return copy
  }

  #endif

  // Add pull-down to dismiss for iOS
  #if os(iOS)
  init(selectedSlot: Binding<Int>, onClose: @escaping () -> Void, onShowPerfOverlay: @escaping () -> Void = {}, platform: PlatformKind, game: TVGameItem) {
    self._selectedSlot = selectedSlot
    self.onClose = onClose
    self.onShowPerfOverlay = onShowPerfOverlay
    self.platform = platform
    self.game = game
  }
  #endif

  /// tvOS: iFly's pause grid (`TVPauseGridView`). iOS: a compact header above the tile grid.
  @ViewBuilder
  private var mainMenu: some View {
    #if os(tvOS)
    tvMainMenu
    #else
    touchMainMenu
    #endif
  }

  #if os(tvOS)
  private var tvMainMenu: some View {
    ZStack {
      // Remove all remote focus targets, including hero controls, until
      // the coordinator dismisses us, or a failed save returns control.
      if !quitRequestInFlight {
        TVPauseGridView(model: PauseMenuModelBuilder.tvMenu(pauseMenuModel, style: $pauseStyle, scope: $widgetScope), lastFocusID: $tvLastFocusID, onBack: {
          guard !quitRequestInFlight else { return }
          guard BackCoalescer.shouldHonor(openedAt: openedAt, now: Date()) else { return }
          onClose()
        }) {
          VStack {
            if let deck { ConsoleBelt(deck, name: "iCube") }
            coverColumn
          }
        }
      }
      EmulationToastOverlay(barHeight: 0, barVisible: false)
    }
    .environment(\.colorScheme, gridScheme)
    // The system dialog, as iFly's Quit and Hard Restart: the focus engine owns it, and Menu cancels it. Each action
    // clears its flag first: a flag still up when the action closes the menu holds the pause (`isPauseMenuChildPresented`).
    .confirmationDialog(L("Exit Game"), isPresented: $showExitDialog, titleVisibility: .visible) {
      Button(L("Save & Quit")) { showExitDialog = false
        saveAndQuit()
      }
      Button(L("Quit"), role: .destructive) { showExitDialog = false
        quitGame()
      }
      Button(L("Cancel"), role: .cancel) {}
    } message: {
      Text(L("Do you want to quit the game? Unsaved progress will be lost."))
    }
    .confirmationDialog(L("Reset System"), isPresented: $showResetDialog, titleVisibility: .visible) {
      Button(L("Reset"), role: .destructive) { showResetDialog = false
        resetGame()
      }
      Button(L("Cancel"), role: .cancel) {}
    } message: {
      Text(L("Restart the game as if the console's reset button was pressed? Unsaved progress will be lost."))
    }
    .confirmationDialog(L("Couldn't save before quitting"), isPresented: Binding(
      get: { quitSaveFailure != nil }, set: { if !$0 { quitSaveFailure = nil } }), titleVisibility: .visible) {
        if let failure = quitSaveFailure {
          Button(L("Retry")) { quitSaveFailure = nil
            retryQuit(failure)
          }
          Button(L("Quit Without Saving"), role: .destructive) { quitSaveFailure = nil
            quitWithoutSaving()
          }
          Button(L("Cancel"), role: .cancel) { quitSaveFailure = nil }
        }
    } message: {
      Text(L("Retry the save or choose Quit Without Saving. Unsaved progress will be lost."))
    }
  }
  #endif

  @State private var windowFrame: UIImage?

  /// The existing pre-pause capture is asynchronous. Never show a previous game's file.
  private func loadWindowFrame() async {
    guard windowFrame == nil, let request = windowRequest else { return }
    // A delayed PNG write can outlive the transition. Back off while the window is visible.
    var delay = 80
    while !Task.isCancelled, request == windowRequest, request.session == TVEmulationBridge.currentSessionIdentifier() {
      if let preview = SaveStateService.currentPausePreview(),
         request.accepts(modified: preview.modified, runningSession: TVEmulationBridge.currentSessionIdentifier()) {
        let url = preview.url
        let data = await Task.detached(priority: .utility) { try? Data(contentsOf: url) }.value
        if !Task.isCancelled, let data, let image = UIImage(data: data),
           request == windowRequest, request.session == TVEmulationBridge.currentSessionIdentifier(),
           SaveStateService.currentPausePreview()?.modified == preview.modified {
          windowFrame = image
          return
        }
      }
      try? await Task.sleep(for: .milliseconds(delay))
      delay = min(delay * 2, 2000)
    }
  }

  private var touchMainMenu: some View {
    GeometryReader { proxy in
      let compactHeight = isCompactHeight
      let hero = PauseTileLayout.touchHero(width: proxy.size.width, isCompactHeight: compactHeight)
      let columns = PauseTileLayout.cardColumns(forGridWidth: proxy.size.width - hero.columnWidth - hero.gap - 2 * Touch.margin)
      ZStack {
        Group {
          if let deck {
            let sideBySide = proxy.size.width >= 660 && proxy.size.width > proxy.size.height
            let showFrame = sideBySide || proxy.size.height >= 650
            let rail = min(320, max(200, proxy.size.width * 0.32))
            let flow = sideBySide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 8))
            flow {
              VStack(spacing: 8) {
                if sideBySide {
                  headerButtons(closeFirst: true)
                }
                ConsoleBelt(deck, name: "iCube")
                if showFrame, let windowFrame {
                  ConsoleWindow(deck, image: Image(uiImage: windowFrame))
                    .frame(height: sideBySide ? min(rail * 0.72, proxy.size.height * 0.41) : min(200, proxy.size.height * 0.22))
                    .padding(.horizontal, 8)
                }
                HStack {
                  PauseHeroView(game: game, layout: compactHeight || (windowFrame != nil && showFrame) ? .textOnly : .banner,
                                engineChip: engineChipText, jitAcquired: jitAcquired)
                  if !sideBySide {
                    Spacer()
                    headerButtons(closeFirst: false)
                  }
                }
                .foregroundStyle(deck.ink)
                .padding(.horizontal, ICubeDesign.Spacing.s.rawValue)
              }
              .frame(width: sideBySide ? rail : nil)
              .task(id: showFrame ? windowRequest : nil) {
                if showFrame { await loadWindowFrame() }
              }
              let gridWidth = proxy.size.width - (sideBySide ? rail + 16 : 0) - 2 * Touch.margin
              tiles(columns: deck.list ? 1 : min(3, PauseTileLayout.cardColumns(forGridWidth: gridWidth)), compact: compactHeight)
                .padding(.horizontal, ICubeDesign.Spacing.s.rawValue)
            }
            .consolePanel(deck)
          } else if hero.columnWidth > 0 {
            HStack(alignment: .top, spacing: hero.gap) {
              VStack(alignment: .leading, spacing: ICubeDesign.Spacing.m.rawValue) {
                headerButtons(closeFirst: true)
                // On an iPad the hero sits level with the centred cells.
                if !compactHeight { Spacer(minLength: 0) }
                PauseHeroView(game: game, layout: compactHeight ? .textOnly : .column(artWidth: Touch.heroArtWidth),
                              engineChip: engineChipText, jitAcquired: jitAcquired)
                Spacer(minLength: 0)
              }
              .frame(width: hero.columnWidth, alignment: .leading)
              tiles(columns: columns, compact: compactHeight)
            }
          } else {
            VStack(alignment: .leading, spacing: ICubeDesign.Spacing.s.rawValue) {
              HStack(alignment: .top, spacing: ICubeDesign.Spacing.s.rawValue) {
                PauseHeroView(game: game, layout: .banner, engineChip: engineChipText, jitAcquired: jitAcquired)
                Spacer(minLength: 0)
                headerButtons(closeFirst: false)
              }
              tiles(columns: columns, compact: compactHeight)
            }
          }
        }
        .padding(.horizontal, Touch.margin)
        .padding(.top, Touch.topMargin)
        // Reset/Exit are in-place `MenuScreen` overlays: each self-claims its own coordinator scope on appear,
        // so the tiles underneath stop reacting for as long as one is up, and unlike a `.sheet` this never
        // touches `isPauseMenuChildPresented`.
        #if os(iOS)
        if showControlsLayout {
          confirmOverlay(title: L("Controls layout"), message: game.title, model: controlsLayoutModel,
                         onBack: { showControlsLayout = false })
        }
        #endif
        if showResetDialog {
          confirmOverlay(title: L("Reset System"),
                         message: L("Restart the game as if the console's reset button was pressed? Unsaved progress will be lost."),
                         model: resetConfirmModel, onBack: { showResetDialog = false })
        }
        if showExitDialog {
          confirmOverlay(title: L("Exit Game"), message: L("Do you want to quit the game? Unsaved progress will be lost."),
                         model: exitConfirmModel, onBack: { showExitDialog = false })
        }
        if let failure = quitSaveFailure {
          confirmOverlay(title: L("Couldn't save before quitting"),
                         message: L("Retry the save or choose Quit Without Saving. Unsaved progress will be lost."),
                         model: UserQuitFailureModelBuilder.make(cancel: { quitSaveFailure = nil },
                                                                 retry: { quitSaveFailure = nil
                                                                   retryQuit(failure)
                                                                 },
                                                                 quitWithoutSaving: { quitSaveFailure = nil
                                                                   self.quitWithoutSaving()
                                                                 }),
                         onBack: { quitSaveFailure = nil })
        }
        EmulationToastOverlay(barHeight: 0, barVisible: false)
      }
      .frame(width: proxy.size.width, height: proxy.size.height)
      // A background, not a ZStack sibling: the fill-scaled art would otherwise widen the ZStack past the window.
      .background { ICubeTVRoomBackground(art: game.hasCoverArt ? game.coverImage : game.bannerImage, artForward: true) }
    }
    // Scope the override to the grid so presented sheets keep their appearance.
    .environment(\.colorScheme, gridScheme)
    .environment(\.icubePlatformAccent, platformAccent)
  }

  /// iPhone/iPad pause screen geometry.
  private enum Touch {
    static let margin: CGFloat = 16
    static let topMargin: CGFloat = 8
    static let heroArtWidth: CGFloat = 180
  }

  /// Close, plus the AirPlay route picker on iPhone and iPad. `closeFirst` puts Close on the outer edge of
  /// whichever corner the header is in (leading in the hero column, trailing in the banner).
  @ViewBuilder
  private func headerButtons(closeFirst: Bool) -> some View {
    #if os(iOS)
    HStack(spacing: ICubeDesign.Spacing.s.rawValue) {
      if closeFirst {
        closeButton
        AirPlayRouteButton()
      } else {
        AirPlayRouteButton()
        closeButton
      }
    }
    #else
    closeButton
    #endif
  }

  private var closeButton: some View {
    Button(action: { if !quitRequestInFlight { onClose() } }) {
      Label(L("Close"), systemImage: "xmark")
        .labelStyle(.iconOnly)
        .font(.system(size: 15, weight: .bold))
        .foregroundStyle(deck?.ink ?? ICubeDesign.color(.textPrimary))
        .frame(width: 36, height: 36)
        .background(Circle().fill(ICubeDesign.Card.surface.opacity(ICubeDesign.Card.restFillOpacity)))
        .overlay(Circle().strokeBorder(ICubeDesign.color(.accent).opacity(ICubeDesign.Card.restBorderOpacity),
                                       lineWidth: ICubeDesign.Line.hairline.rawValue))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(L("Close"))
  }

  /// True for iPhone landscape; never on tvOS.
  private var isCompactHeight: Bool {
    #if os(iOS)
    return verticalSizeClass == .compact
    #else
    return false
    #endif
  }

  private func tiles(columns: Int, compact: Bool) -> some View {
    // Modal while a confirm overlay is up: on tvOS the focus engine can otherwise land back on a tile.
    let confirmUp = showResetDialog || showExitDialog || quitSaveFailure != nil || quitRequestInFlight
    #if os(iOS)
    let modal = confirmUp || showControlsLayout
    #else
    let modal = confirmUp
    #endif
    let model = PauseMenuModelBuilder.touchMenu(pauseMenuModel, style: $pauseStyle, widgets: widgetScope.usesPauseWidgets)
    return MenuScreen(model: model, style: .cards(columns: columns, compact: compact), onBack: {
      guard !quitRequestInFlight else { return }
      guard BackCoalescer.shouldHonor(openedAt: openedAt, now: Date()) else { return }
      onClose()
    })
    .disabled(modal)
    .allowsHitTesting(!modal)
  }

  /// The running game's platform (the user's library override wins): tile badges, chips and the hero use its colour.
  private var gamePlatform: LibraryPlatformCategory {
    LibraryPlatformMapper.category(for: game, override: LibraryPlatformOverrideStore.load()[game.filePath])
  }

  private var platformAccent: Color { ICubeDesign.platformAccent(gamePlatform) }

  /// "JIT ON" while the JIT is acquired, otherwise the engine that is running (INT, CIR, CIR-IR).
  private var engineChipText: String { jitAcquired ? L("JIT ON") : engineShortName }

  /// tvOS hero (iFly layout, iCube tokens): cover, PAUSED in accent, the game title in the display face, its ID.
  private var coverColumn: some View {
    PauseHeroView(game: game, layout: .column(artWidth: ICubeDesign.TVPause.heroArtWidth),
                  engineChip: engineChipText, jitAcquired: jitAcquired)
  }

  private var isTV: Bool { platform == .tvos }

  /// Settings may have changed what the tiles show (volume, scale, the engine).
  private func settingsClosed() {
    settingsLink = nil
    refreshLiveSettings()
  }

  private func confirmOverlay(title: String, message: String, model: MenuModel, onBack: @escaping () -> Void) -> some View {
    ICubeConfirmPanel(title: title, message: message, model: model, isTV: isTV, onBack: onBack)
  }

  private func openSharedSaveBrowser() {
    showSharedSaveBrowser = true
    pane = .saves
  }

  private var quickSaveActions: QuickSaveMenuActions {
    QuickSaveMenuActions(mode: { quickSaveMode }, slot: { selectedSlot },
                         session: .init(gameID: game.gameID, identifier: openingSaveSession ?? TVEmulationBridge.currentSessionIdentifier()),
                         isActive: { pauseToken != nil && openingSaveSession != nil && !quickStateActionInFlight },
                         dismiss: { onClose() }, handoff: .shared, openBrowser: {
                           if quickStateActionInFlight { openSharedSaveBrowser()
                             onReopenSaveBrowser?()
                           } else { openSharedSaveBrowser() }
                         },
                         onBusyChanged: { quickStateActionInFlight = $0 },
                         report: { EmulationToast.post($0.message) })
  }

  private var savesMenu: some View {
    Group {
      if platform == .ios || showSharedSaveBrowser {
        QuickSavePickerView(gameID: game.gameID, mode: $quickSaveMode, selectedSlot: $selectedSlot,
                            onDismiss: { pane = .main
                              showSharedSaveBrowser = false
                            },
                            onCommit: { pane = .main
                              showSharedSaveBrowser = false
                              onClose()
                            })
                            .claimsController()
      } else {
        tvHeroLayout {
          TVSaveSlotsPane(game: game, mode: $quickSaveMode, selectedSlot: $selectedSlot, initialFocus: debugSavesFocus,
                          onViewAll: { showFilmstripSheet = true })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.icubePlatformAccent, platformAccent)
        .sheet(isPresented: $showFilmstripSheet) {
          QuickSavePickerView(gameID: game.gameID, mode: $quickSaveMode, selectedSlot: $selectedSlot,
                              onDismiss: { showFilmstripSheet = false },
                              onCommit: { showFilmstripSheet = false
                                pane = .main
                                onClose()
                              })
                              .pauseClaim("save-browser")
                              .claimsController()
        }
      }
    }
  }

  private var debugSavesFocus: TVSaveSlotsPane.Focus? {
    #if DEBUG
    TVSaveSlotsPane.debugFocus(debugInitialFocus)
    #else
    nil
    #endif
  }

  /// tvOS Save States: the hero column (cover, PAUSED, title) beside `content`, at the pause grid's hero width and
  /// margins (`TVPauseGridView`), so opening the pane keeps the hero where it was.
  private func tvHeroLayout<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    HStack(alignment: .center, spacing: ICubeDesign.TVPause.heroGap) {
      coverColumn
        .frame(width: ICubeDesign.TVPause.heroWidth, alignment: .leading)
        // The grid's hero is centred above its footer; this pane's shelf sits in `content`, so lift the hero by
        // the footer band to keep it still when the pane opens.
        .padding(.bottom, ICubeDesign.TVPause.footerHeight + ICubeDesign.TVPause.footerGap)
      content()
    }
    .padding(.horizontal, ICubeDesign.TVPause.horizontalMargin)
    .padding(.top, ICubeDesign.TVPause.topMargin)
    .padding(.bottom, ICubeDesign.TVPause.bottomMargin)
    .ignoresSafeArea()
  }

  // MARK: - Pause menu model

  /// Carries out what a fast-forward tile selection decided; the game picks it up when the player resumes.
  private func applyFastForward(_ effect: PauseFastForwardState.Effect) {
    switch effect {
    case .setSpeed(let percent):
      TVEmulationBridge.setFastForwardSpeedPercent(percent)
      if !TVEmulationBridge.isFastForwardEnabled() { _ = TVEmulationBridge.toggleFastForward() }
    case .turnOff:
      if TVEmulationBridge.isFastForwardEnabled() { _ = TVEmulationBridge.toggleFastForward() }
    }
  }

  private var pauseMenuBindings: PauseMenuBindings {
    PauseMenuBindings(
      mute: Binding(get: { isMuted }, set: { _ in toggleMute() }),
      fastForward: Binding(get: { fastForward.selection }, set: { applyFastForward(fastForward.select($0)) }),
      quickSlot: Binding(get: { AnyHashable(selectedSlot) }, set: { if let slot = $0 as? Int { selectedSlot = slot } }),
      shader: Binding(
        get: { AnyHashable(ShaderQuickApply.activePath ?? "") },
        set: { value in
          let path = value as? String
          ShaderQuickApply.apply(path: (path?.isEmpty ?? true) ? nil : path)
          refreshShaderState()
        }),
      internalResolution: Binding(
        get: { AnyHashable(internalResolution) },
        set: { value in
          guard let scale = value as? Int else { return }
          performanceControls.apply(.resolutionScale(scale))
          internalResolution = performanceControls.state.resolutionScale
        }),
      metalFX: Binding(
        get: { metalFXUpscale },
        set: { DOLConfigBridge.setGfxMetalFXSpatialUpscale($0)
          metalFXUpscale = $0
        }),
      audioVolume: Binding(
        get: { AnyHashable(audioVolume) },
        set: { value in
          guard let percent = value as? Int else { return }
          // The player's setting, not this run's: the Audio settings and Mute write the same one.
          DOLConfigBridge.setAudioVolume(percent)
          audioVolume = percent
        }),
      recording: Binding(get: { recorder.isRecording }, set: { RecordingToggle.set($0) }),
      perfHUD: Binding(get: { performanceControls.state.hud.isEnabled }, set: { performanceControls.apply(.hudEnabled($0)) }),
      cpuEngine: Binding(
        get: { AnyHashable(nextEngine) },
        set: { value in
          guard let raw = value as? Int else { return }
          DOLConfigBridge.setMainCpuCore(raw)
          nextEngine = raw
          EmulationToast.post(String(format: L("%@ from the next launch"), CpuEngine.from(raw: raw).shortName))
        }), quickSaveMode: $quickSaveMode,
      onScreenController: Binding(
        get: { AnyHashable(onScreenController) },
        set: { value in
          guard let choice = value.base as? OnScreenController else { return }
          OnScreenControllerLive.apply(choice)
          refreshOnScreenController()
          EmulationToast.post(String(format: L("On-screen controller: %@"), choice.title))
        }))
  }

  /// Re-read after anything that can change it: the menu opening, the hub's sheet closing, a pick.
  private func refreshOnScreenController() {
    #if os(iOS)
    onScreenControllerOptions = OnScreenControllerLive.options()
    onScreenController = OnScreenControllerLive.current()
    #endif
  }

  private var shaderPicker: some View {
    NavigationStack {
      ShaderQuickPickerView()
        #if os(tvOS)
        .onExitCommand { showShaders = false }
        #endif
    }
    .pauseClaim("shaders")
    #if os(tvOS)
    .focusSection()
    #endif
    .claimsController()
  }

  private func refreshShaderState() {
    shaderOptions = ShaderQuickApply.options(
      mru: UserDefaults.standard.stringArray(forKey: ShaderQuickApply.mruKey) ?? [], current: ShaderQuickApply.currentPath)
  }

  private var pauseMenuModel: MenuModel {
    let state = PauseMenuState(
      quickSlot: selectedSlot,
      isMuted: isMuted,
      activeCheatCount: activeCheatCount,
      shaderOptions: shaderOptions,
      showsRecenterPointer: Self.showsRecenterPointer,
      internalResolution: internalResolution,
      metalFXSupported: DOLConfigBridge.gfxMetalFXSpatialUpscaleSupported(),
      audioVolume: audioVolume,
      engineShortName: engineShortName,
      jitAcquired: jitAcquired,
      nextEngine: nextEngine, quickSaveMode: quickSaveMode, isModded: ModdedBoot.isCurrentBootModded,
      onScreenController: onScreenController, onScreenControllerOptions: onScreenControllerOptions,
      showsBezels: onOpenBezels != nil)
    let quick = quickSaveActions
    var actions = PauseMenuActions(
      resume: resumeGame,
      quickSave: quick.save,
      quickLoad: quick.load,
      screenshot: {
        switch QuickScreenshot.saveFromPausePreview() {
        case .saved: EmulationToast.post(L("Screenshot saved to ScreenShots"))
        case .pausedNoFrame: EmulationToast.post(L("No frame to save yet"))
        case .failed: EmulationToast.post(L("Screenshot failed"))
        }
      },
      openSaveStates: { pane = .saves },
      openCheats: { pane = .cheats },
      openControllers: {
        #if os(iOS)
        showControllersSheet = true
        #else
        pane = .controllers
        #endif
      },
      openShaders: { showShaders = true },
      openBezels: { onOpenBezels?(windowRequest) },
      openSkins: skinPicker == nil ? nil : { showSkinPicker = true },
      openContinuity: { showContinuitySheet = true },
      openSettings: {
        settingsLink = nil
        showSettings = true
      },
      openSettingsLeaf: { link in
        settingsLink = link
        showSettings = true
      },
      openPerfOverlay: {
        performanceControls.refresh()
        tvLastFocusID = "perf-hud"
        pane = .perfHUD
      },
      openAudio: { openAudioPane() },
      requestReset: { showResetDialog = true },
      requestExit: requestExit,
      recenterPointer: {
        #if os(iOS)
        TCDeviceMotion.requestPointerRecenter()
        #else
        RemotePointerBinding.shared.recenter()
        #endif
        resumeGame()
      },
      openDiscPicker: { pane = .discs })
    #if os(iOS)
    if virtualConsoleSkins {
      actions.controlsLayoutItem = MenuItem(
        id: "controls-layout", title: L("Controls layout"), icon: "rectangle.and.hand.point.up.left",
        tint: .green, role: .action { showControlsLayout = true }, badge: controlsLayout.title)
    }
    #endif
    var model = PauseMenuModelBuilder.make(state: state, bindings: pauseMenuBindings, actions: actions)
    if performanceControls.state.scalingOverride != .none {
      for section in model.sections.indices {
        for item in model.sections[section].items.indices where model.sections[section].items[item].id == "upscaling" {
          model.sections[section].items[item].isEnabled = false
          model.sections[section].items[item].badge = performanceControls.state.scalingOverride.badge
          model.sections[section].items[item].disabledReason = performanceControls.state.scalingDisabledReason.map { L($0) }
        }
      }
    }
    if quitRequestInFlight {
      for section in model.sections.indices {
        for item in model.sections[section].items.indices { model.sections[section].items[item].isEnabled = false }
      }
    }
    return model
  }

  #if os(iOS)
  private var controlsLayoutModel: MenuModel {
    let items = SkinFamilyOverrideStore.Choice.allCases.map { choice in
      MenuItem(id: choice.rawValue, title: choice.title, icon: choice == controlsLayout ? "checkmark.circle.fill" : "circle", role: .action {
        SkinFamilyOverrideStore.set(choice, for: game)
        controlsLayout = choice
        showControlsLayout = false
      })
    }
    return MenuModel(sections: [MenuSection(id: "controls-layout", items: items)])
  }
  #endif

  /// Confirm overlay shown for `showResetDialog` -- Cancel first (the safe,
  /// non-destructive default focus/first-A target, matching the original
  /// `.alert`'s button order), Reset second and `.destructive`.
  private var resetConfirmModel: MenuModel {
    MenuModel(sections: [MenuSection(id: "reset-confirm", items: [
      MenuItem(id: "reset-cancel", title: L("Cancel"), icon: "xmark", role: .action { showResetDialog = false }),
      MenuItem(id: "reset-do", title: L("Reset"), icon: "arrow.counterclockwise.circle", tint: .orange, role: .destructive {
        showResetDialog = false
        resetGame()
      }),
    ])])
  }

  private func resumeGame() {
    onResume()
    PauseArbiter.shared.userResume()
    onClose()
  }

  /// Same as the console's reset button. It does not reload the auto-resume state, so it is also the way out of a
  /// game that resumed into a bad save.
  private func resetGame() {
    TVEmulationBridge.resetSystem()
    onClose()
  }

  private func requestExit() {
    guard !quitRequestInFlight else { return }
    UserStopRequest.handle(confirmOnStop: DOLConfigBridge.mainConfirmOnStop(),
                           confirm: { showExitDialog = true }, stop: quitGame)
  }

  private func quitGame() {
    runQuit(.finalizing(savedStatePath: nil), expectedGameID: TVEmulationBridge.currentGameID())
  }

  /// Saves where a quick save would (a history state, or the selected slot in slots mode), then quits.
  private func saveAndQuit() {
    runQuit(.savingState, expectedGameID: TVEmulationBridge.currentGameID())
  }

  private func retryQuit(_ operation: UserQuitSaveFailure) {
    runQuit(operation, expectedGameID: quitExpectedGameID, expectedSessionIdentifier: quitExpectedSessionIdentifier)
  }

  private func runQuit(_ operation: UserQuitSaveFailure, expectedGameID: String, expectedSessionIdentifier: UInt64? = nil) {
    guard quitProgress.begin() else { return }
    ExitWatchdog.shared.arm()
    quitExpectedGameID = expectedGameID
    let session = expectedSessionIdentifier ?? TVEmulationBridge.currentSessionIdentifier()
    quitExpectedSessionIdentifier = session
    quitSaveFailure = nil
    let slot = selectedSlot
    Task { @MainActor in
      let outcome: UserQuitAttemptResult
      switch operation {
      case .savingState:
        outcome = await SaveStateService.saveAndStopForUserAsync(slot, mode: quickSaveMode, expectedGameID: expectedGameID, expectedSessionIdentifier: session)
      case .finalizing(let savedPath):
        outcome = await SaveStateService.stopForUserAsync(savedStatePath: savedPath, expectedGameID: expectedGameID, expectedSessionIdentifier: session)
          ? .stopped : .failed(operation)
      }
      quitProgress.complete(outcome)
      if case .failed(let failure) = outcome {
        // The prompt hands the decision back to the user; each of its ways out arms again.
        ExitWatchdog.shared.disarm()
        if session == TVEmulationBridge.currentSessionIdentifier() { quitSaveFailure = failure }
      }
    }
  }

  private func quitWithoutSaving() {
    guard quitProgress.begin() else { return }
    ExitWatchdog.shared.arm()
    let queued = TVEmulationBridge.stopWithoutSavingForUser(expectedSessionIdentifier: quitExpectedSessionIdentifier)
    quitProgress.complete(queued ? .stopped : .failed(.finalizing(savedStatePath: nil)))
    // A wedged current game can refuse the stop. Keep its escape prompt armed.
    if !queued, quitExpectedSessionIdentifier != TVEmulationBridge.currentSessionIdentifier() {
      ExitWatchdog.shared.disarm()
    }
    NSLog("[UserStop] pause menu quit without saving: queued=%d", queued ? 1 : 0)
  }

  /// Confirm overlay shown for `showExitDialog` -- Cancel first, matching the
  /// original `.alert`'s order (Cancel, Quit, Save & Quit).
  private var exitConfirmModel: MenuModel {
    MenuModel(sections: [MenuSection(id: "exit-confirm", items: [
      MenuItem(id: "exit-cancel", title: L("Cancel"), icon: "xmark", role: .action { showExitDialog = false }),
      MenuItem(id: "exit-quit", title: L("Quit"), icon: "xmark.circle", tint: .red, role: .destructive {
        showExitDialog = false
        quitGame()
      }),
      MenuItem(id: "exit-save-quit", title: L("Save & Quit"), icon: "square.and.arrow.down", tint: .blue, role: .action {
        showExitDialog = false
        saveAndQuit()
      }),
    ])])
  }
}

/// Plain snapshot — no bridge reads inside the builder.
struct PauseMenuState {
  var quickSlot: Int
  var isMuted: Bool
  var activeCheatCount: Int
  /// "None" first, then recent presets; the Shaders tile cycles these.
  var shaderOptions: [(String, AnyHashable)]
  /// Wii title on iOS, where the pointer is driven by touch or the gyro.
  var showsRecenterPointer: Bool
  /// Dolphin's EFB scale (1 = native, 2 = 2x, ...; 0 = auto) and master volume percent, read by the host.
  var internalResolution: Int = 1
  /// The device can run MetalFX, so the MetalFX tile follows Upscaling.
  var metalFXSupported: Bool = false
  var audioVolume: Int = 100
  /// The engine actually running ("INT", "CIR", "CIR-IR", "JIT"), and whether the JIT was acquired.
  var engineShortName: String = ""
  var jitAcquired: Bool = false
  /// The engine the next launch uses (`CpuEngine` raw value): the CPU Engine tile's value.
  var nextEngine: Int = CpuEngine.cachedInterpreter.rawValue
  var quickSaveMode: QuickSaveMode = .history
  var isModded = false
  /// What the on-screen controls are, and every controller they can be (empty: nothing to choose,
  /// as on tvOS and in a GameCube title). The Controllers tile's badge and long-press list.
  var onScreenController = OnScreenController.auto
  var onScreenControllerOptions: [OnScreenController] = []
  /// A TV the player chose could be drawn around the picture right now (iOS: landscape, no skin, this screen),
  /// so the menu offers the TV switcher.
  var showsBezels = false
}

/// Live bindings for the in-place tiles. Writing one applies immediately; the host rebuilds the model.
struct PauseMenuBindings {
  var mute: Binding<Bool>
  var fastForward: Binding<AnyHashable>
  var quickSlot: Binding<AnyHashable>
  var shader: Binding<AnyHashable>
  var internalResolution: Binding<AnyHashable> = .constant(AnyHashable(1))
  /// MetalFX upscaling of whatever internal resolution is picked (`gfxMetalFXSpatialUpscale`).
  var metalFX: Binding<Bool> = .constant(false)
  var audioVolume: Binding<AnyHashable> = .constant(AnyHashable(100))
  /// Screen recording on/off (`RecordingManager`); the Record tile toggles it.
  var recording: Binding<Bool> = .constant(false)
  /// Legacy quick-menu HUD binding; the Performance tile now opens the full controls pane.
  var perfHUD: Binding<Bool> = .constant(false)
  /// The CPU engine for the next launch (`CpuEngine` raw value); the CPU Engine tile cycles it.
  var cpuEngine: Binding<AnyHashable> = .constant(AnyHashable(CpuEngine.cachedInterpreter.rawValue))
  var quickSaveMode: Binding<QuickSaveMode> = .constant(.history)
  /// The on-screen controller (`OnScreenController`); the Controllers tile's long-press picks it.
  var onScreenController: Binding<AnyHashable> = .constant(AnyHashable(OnScreenController.auto))
}

struct PauseMenuActions {
  var resume: () -> Void
  var quickSave: () -> Void
  var quickLoad: () -> Void
  var screenshot: () -> Void
  var openSaveStates: () -> Void
  var openCheats: () -> Void
  var openControllers: () -> Void
  var controlsLayoutItem: MenuItem? = nil
  var openShaders: () -> Void
  /// Closes the menu and shows the TV switcher strip over the paused game.
  var openBezels: () -> Void = {}
  var openSkins: (() -> Void)?
  var openContinuity: () -> Void
  var openSettings: () -> Void
  /// Opens Settings on a leaf, scrolled to a row (`PauseMenuModelBuilder.settingsLinks`).
  var openSettingsLeaf: (SettingsDeepLink) -> Void = { _ in }
  var openPerfOverlay: () -> Void
  /// Opens the Audio pane (`PauseAudioModelBuilder`): volume, mute, output and effects as tiles.
  var openAudio: () -> Void = {}
  var requestReset: () -> Void
  var requestExit: () -> Void
  var recenterPointer: () -> Void
  var openDiscPicker: () -> Void = {}
}

/// Unified menu UX spec §5: Quick / Game / System. Shared by iOS and tvOS.
enum PauseMenuModelBuilder {
  static func perfHUDModel(read: @escaping () -> PerfHUDToggle.Flags = PerfHUDToggle.read,
                           write: @escaping (PerfHUDToggle.Stat, Bool) -> Void = { $0.set($1) }) -> MenuModel {
    let items = PerfHUDToggle.Stat.allCases.map { stat in
      MenuItem(id: "hud-\(stat.rawValue)", title: stat.title, role: .toggle(Binding(
        get: { read()[keyPath: stat.keyPath] }, set: { write(stat, $0) })))
    }
    return MenuModel(sections: [MenuSection(id: "hud", items: items)], focusRequest: "hud-fps")
  }

  /// The session row, in order (iFly layout): big tiles above the Options grid.
  static let primaryIDs = ["resume", "perf-hud", "reset", "exit"]
  /// Tiles `make` still emits (the quick menu shows them) that the pause grid itself no longer draws: Mute lives on
  /// the Audio pane with Volume, so the main grid has one Audio tile instead of two audio tiles.
  static let audioPaneIDs = ["mute"]

  /// The pause screen's regroup of `make`'s tiles, on every platform: one headerless primary row, then every other
  /// tile, in order, under Options. A headerless section is what `TVPauseGridView` and `MenuStyle.cards` draw as the
  /// tall primary row.
  static func primaryLayout(_ model: MenuModel) -> MenuModel {
    let all = model.sections.flatMap(\.items)
    let primary = primaryIDs.compactMap { id in all.first { $0.id == id } }
    let options = all.filter { !primaryIDs.contains($0.id) && !audioPaneIDs.contains($0.id) }
    return MenuModel(sections: [
      MenuSection(id: "primary", items: primary),
      MenuSection(id: "options", header: L("Options"), items: options),
    ])
  }

  enum ConsoleSection: String {
    case saves = "console-saves"
    case actions = "console-actions"
    case tabs = "console-tabs"
    case footer = "console-footer"

    static let resumeID = "resume"
    static let saveIDs = ["quick-save", "quick-load", "save-states"]
    static let tabIDs = ["shaders", "controllers", "settings"]
    static let footerIDs = ["exit", resumeID]

    static func key(for item: MenuItem) -> ConsoleKey {
      if item.role.isDestructive { return .quit }
      if item.id == resumeID { return .resume }
      if saveIDs.contains(item.id) { return .save }
      if tabIDs.contains(item.id) { return .tab }
      return .action
    }
  }

  /// Reorder existing items without replacing activation, long presses or disabled states.
  static func consoleLayout(_ model: MenuModel) -> MenuModel {
    let items = model.sections.flatMap(\.items)
    func row(_ section: ConsoleSection, _ ids: [String]) -> MenuSection {
      MenuSection(id: section.rawValue, items: ids.compactMap { key in items.first { $0.id == key } })
    }
    let reserved = Set(ConsoleSection.saveIDs + ConsoleSection.tabIDs + ConsoleSection.footerIDs + audioPaneIDs)
    return MenuModel(sections: [
      row(.saves, ConsoleSection.saveIDs),
      MenuSection(id: ConsoleSection.actions.rawValue, header: L("Game"), items: items.filter { !reserved.contains($0.id) }),
      row(.tabs, ConsoleSection.tabIDs),
      row(.footer, ConsoleSection.footerIDs),
    ].filter { !$0.items.isEmpty })
  }

  /// Keep the style control in the controller model. Tap to cycle or hold for the full list.
  private static func styleItem(_ style: Binding<PauseTileStyle>) -> MenuItem {
    let selection = Binding<AnyHashable>(get: { AnyHashable(style.wrappedValue) }, set: { value in
      if let choice = value.base as? PauseTileStyle { style.wrappedValue = choice }
    })
    let options = PauseTileStyle.allCases.map { ($0.title, AnyHashable($0)) }
    return MenuItem(id: "pause-style", title: L("Interface Style"), icon: "paintpalette",
                    role: .cycle(options: options, selection: selection),
                    description: L("Styles the library, settings and pause menu. Classic restores the original iCube controls."))
  }

  /// Keep both IDs stable when the current palette or widget scope changes.
  static func tvMenu(_ model: MenuModel, style: Binding<PauseTileStyle>, scope: Binding<ConsoleWidgetScope>) -> MenuModel {
    let selection = Binding<AnyHashable>(get: { AnyHashable(scope.wrappedValue) }, set: { value in
      if let choice = value.base as? ConsoleWidgetScope { scope.wrappedValue = choice }
    })
    let options = ConsoleWidgetScope.allCases.map { ($0.title, AnyHashable($0)) }
    let scopeItem = MenuItem(id: "widget-scope", title: L("Custom Controls"), icon: "switch.2",
                             role: .cycle(options: options, selection: selection),
                             isEnabled: style.wrappedValue != .classic,
                             description: L("General styling keeps standard controls. Choose custom controls for pause or throughout the app."),
                             disabledReason: style.wrappedValue == .classic ? L("Choose an interface style other than Classic to customize controls.") : nil)
    var menu = model
    menu.sections.insert(MenuSection(id: "appearance", items: [styleItem(style), scopeItem]), at: 0)
    return primaryLayout(menu)
  }

  static func touchMenu(_ model: MenuModel, style: Binding<PauseTileStyle>, widgets: Bool = true) -> MenuModel {
    var menu = model
    menu.sections.append(MenuSection(id: "appearance", items: [styleItem(style)]))
    return !widgets || style.wrappedValue == .classic ? touchLayout(menu) : consoleLayout(menu)
  }

  /// The iPhone and iPad session row: Resume spans half of it, Reset and Exit share the rest.
  static let touchPrimaryIDs = ["resume", "reset", "exit"]

  /// The iPhone and iPad regroup of `make`'s tiles: the session row, then the rest under `make`'s own Quick and Game
  /// headers, with what is left of System (Settings) closing Game.
  static func touchLayout(_ model: MenuModel) -> MenuModel {
    let all = model.sections.flatMap(\.items)
    let primary = touchPrimaryIDs.compactMap { id in all.first { $0.id == id } }
    let rest = all.filter { !touchPrimaryIDs.contains($0.id) && !audioPaneIDs.contains($0.id) }
    let quickIDs = Set(model.sections.first { $0.id == "quick" }?.items.map(\.id) ?? [])
    return MenuModel(sections: [
      MenuSection(id: "primary", items: primary),
      MenuSection(id: "quick", header: L("Quick"), items: rest.filter { quickIDs.contains($0.id) }),
      MenuSection(id: "game", header: L("Game"), items: rest.filter { !quickIDs.contains($0.id) }),
    ])
  }

  /// Tile → the Settings leaf and row its long-press opens. Every other tile acts in place or opens its own page
  /// (Save States, Cheats, Controllers, Continue Elsewhere, the shader picker); Settings opens the root.
  static let settingsLinks: [String: SettingsDeepLink] = [
    "upscaling": SettingsDeepLink(leafID: "graphics-enhancements", rowID: "efb-scale"),
    "audio": SettingsDeepLink(leafID: "audio", rowID: "volume"),
    "performance": SettingsDeepLink(leafID: "performance-tuning", rowID: "cpu-engine"),
  ]

  /// The long-press that opens `tile`'s Settings link.
  private static func settingsLongPress(_ tile: String, _ actions: PauseMenuActions) -> MenuLongPress? {
    guard let link = settingsLinks[tile] else { return nil }
    return .action { actions.openSettingsLeaf(link) }
  }

  /// The CPU Engine tile's engines: the recommended ones for this run (the JIT only when it was acquired). The
  /// plain Interpreter stays in Settings, one step away from a slow next launch; when it is the stored engine it is
  /// listed so the badge stays honest.
  static func engineOptions(jitAcquired: Bool, including current: Int) -> [(String, AnyHashable)] {
    var ladder: [CpuEngine] = [.cachedInterpreter, .cachedInterpreterIR]
    if jitAcquired, let native = CpuEngine.nativeJit { ladder.insert(native, at: 0) }
    let engine = CpuEngine.resolved(stored: CpuEngine.from(raw: current), acquiredJit: jitAcquired)
    return options(ladder.map { ($0.shortName, AnyHashable($0.rawValue)) }, including: engine.rawValue) { CpuEngine.from(raw: $0).shortName }
  }

  static let fastForwardOff: AnyHashable = AnyHashable(-1)
  static let fastForwardOptions: [(String, AnyHashable)] = [
    (L("Off"), fastForwardOff), ("2x", AnyHashable(200)), ("3x", AnyHashable(300)), ("4x", AnyHashable(400)), ("8x", AnyHashable(800)), (L("Unlimited"), AnyHashable(0)),
  ]
  static let slotCount = 10
  static let upscalingOptions: [(String, AnyHashable)] = [
    (L("Native"), AnyHashable(1)), ("2x", AnyHashable(2)), ("3x", AnyHashable(3)), ("4x", AnyHashable(4)), ("6x", AnyHashable(6)),
  ]
  static let audioVolumeOptions: [(String, AnyHashable)] = [0, 25, 50, 75, 100].map { ("\($0) %", AnyHashable($0)) }

  /// The ladder plus the current value when a settings leaf put it off the ladder, in sorted position: the
  /// badge stays honest and a press moves one step, instead of `cycled` jumping to the first option (0 %).
  static func options(_ ladder: [(String, AnyHashable)], including current: Int, label: (Int) -> String) -> [(String, AnyHashable)] {
    guard !ladder.contains(where: { $0.1 == AnyHashable(current) }) else { return ladder }
    var result = ladder
    let index = result.firstIndex { ($0.1 as? Int ?? Int.max) > current } ?? result.count
    result.insert((label(current), AnyHashable(current)), at: index)
    return result
  }

  /// Dolphin's EFB scale 0 lets Fit Window follow the visible game picture.
  static func upscalingOptions(including current: Int) -> [(String, AnyHashable)] {
    options(upscalingOptions, including: current) { $0 == 0 ? L("Fit Window") : "\($0)x" }
  }

  static func audioVolumeOptions(including current: Int) -> [(String, AnyHashable)] {
    options(audioVolumeOptions, including: current) { "\($0) %" }
  }

  /// The Mute tile, as the quick menu, the top bar's helper and the Audio pane all show it.
  static func muteItem(isMuted: Bool, binding: Binding<Bool>) -> MenuItem {
    MenuItem(id: "mute", title: L("Mute"), icon: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", tint: .cyan,
             role: .toggle(binding), description: L("Silence the game's audio."))
  }

  /// The Audio tile's badge: the level, or that it is muted.
  static func audioBadge(volume: Int, isMuted: Bool) -> String { isMuted ? L("Muted") : "\(volume) %" }

  /// With nothing to cycle (only "None"), the tile just opens the full picker.
  /// Controllers opens the hub. Where the on-screen controls can be more than one controller (iOS, a
  /// Wii title) the badge names the one they are and a long press picks another, so a Wii game that
  /// wants a GameCube pad or a Classic Controller is one gesture from the pause menu.
  private static func controllersItem(state: PauseMenuState, bindings: PauseMenuBindings, actions: PauseMenuActions) -> MenuItem {
    let options = state.onScreenControllerOptions
    guard options.count > 1 else {
      return MenuItem(id: "controllers", title: L("Controllers"), icon: "gamecontroller", tint: .green, role: .action(actions.openControllers),
                      description: L("Players, devices and what each one plays as."))
    }
    return MenuItem(
      id: "controllers", title: L("Controllers"), icon: "gamecontroller", tint: .green, role: .action(actions.openControllers),
      badge: state.onScreenController.shortTitle,
      description: L("Players, devices and what each one plays as. Long-press to switch the on-screen controller."),
      longPress: .options(
        title: L("On-Screen Controller"), options: options.map { ($0.title, AnyHashable($0)) },
        selection: bindings.onScreenController))
  }

  private static func shadersItem(state: PauseMenuState, bindings: PauseMenuBindings, actions: PauseMenuActions) -> MenuItem {
    let selected = bindings.shader.wrappedValue as? String ?? ""
    let badge = UserDefaults.standard.bool(forKey: ShaderQuickApply.enabledKey) && !selected.isEmpty ? ShaderQuickApply.displayName(forPath: selected) : L("Off")
    if state.shaderOptions.count <= 1 {
      return MenuItem(id: "shaders", title: L("Shaders"), icon: "wand.and.stars", tint: .orange, role: .action(actions.openShaders),
                      badge: badge, description: L("Choose a post-processing shader."))
    }
    return MenuItem(id: "shaders", title: L("Shaders"), icon: "wand.and.stars", tint: .orange,
                    role: .cycle(options: state.shaderOptions, selection: bindings.shader),
                    badge: badge, description: L("Tap to cycle recent shaders. Long-press for the full picker."),
                    longPress: .action(actions.openShaders))
  }

  static func make(state: PauseMenuState, bindings: PauseMenuBindings, actions: PauseMenuActions) -> MenuModel {
    let slotOptions: [(String, AnyHashable)] = (1 ... slotCount).map { (String(format: L("Slot %d"), $0), AnyHashable($0)) }
    let classic = state.isModded || state.quickSaveMode == .slots
    let slotBadge = String(format: L("Slot %d"), state.quickSlot)
    let slotPicker: MenuLongPress? = classic ? .options(title: L("Quick Slot"), options: slotOptions, selection: bindings.quickSlot) : nil

    let quick = MenuSection(id: "quick", header: L("Quick"), items: [
      MenuItem(id: "resume", title: L("Resume"), icon: "play.fill", tint: .blue, role: .action(actions.resume),
               description: L("Return to the game.")),
      MenuItem(id: "quick-save", title: L("Quick Save"), icon: "square.and.arrow.down", tint: .green, role: .action(actions.quickSave),
               badge: classic ? slotBadge : L("Quick-save history"),
               description: classic ? L("Browse classic slots before saving; occupied slots require confirmation.") : L("Save new state"), longPress: slotPicker),
      MenuItem(id: "quick-load", title: L("Quick Load"), icon: "square.and.arrow.up", tint: .green, role: .action(actions.quickLoad),
               badge: classic ? slotBadge : L("Latest manual"),
               description: classic ? L("Load the quick slot. Long-press to choose the slot.") : L("Load the latest manual state, or automatic resume when no manual state exists."), longPress: slotPicker),
      MenuItem(id: "save-states", title: L("Save States"), icon: "square.stack.3d.up", tint: .purple, role: .action(actions.openSaveStates),
               description: L("Save, load and browse save states.")),
      MenuItem(id: "fast-forward", title: L("Fast Forward"), icon: "forward.fill", tint: .cyan,
               role: .cycle(options: fastForwardOptions, selection: bindings.fastForward),
               description: L("Tap to cycle the speed. Long-press to pick one. Takes effect on resume.")),
      muteItem(isMuted: state.isMuted, binding: bindings.mute),
      MenuItem(id: "screenshot", title: L("Screenshot"), icon: "camera", tint: .pink, role: .action(actions.screenshot),
               description: L("Save the last frame to ScreenShots.")),
      MenuItem(id: "record", title: L("Record"), icon: "record.circle", tint: ICubeDesign.color(.destructive),
               role: .toggle(bindings.recording), badge: bindings.recording.wrappedValue ? L("REC") : nil,
               description: L("Record the screen to a video in Recordings.")),
    ])

    var game: [MenuItem] = [
      MenuItem(id: "change-disc", title: L("Change Disc"), icon: "opticaldisc", role: .action(actions.openDiscPicker),
               description: L("Insert another local disc without restarting the game.")),
      MenuItem(id: "perf-hud", title: L("Performance"), icon: "speedometer", tint: .cyan, role: .action(actions.openPerfOverlay),
               description: L("Tune clocks, resolution and performance statistics for the running game."),
               longPress: .action(actions.openPerfOverlay)),
      MenuItem(id: "upscaling", title: L("Upscaling"), icon: "arrow.up.left.and.arrow.down.right", tint: .indigo,
               role: .cycle(options: upscalingOptions(including: state.internalResolution), selection: bindings.internalResolution),
               description: L("Internal resolution. Takes effect immediately. Long-press for the graphics settings."),
               longPress: settingsLongPress("upscaling", actions)),
      MenuItem(id: "audio", title: L("Audio"), icon: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2", tint: .cyan,
               role: .action(actions.openAudio),
               badge: audioBadge(volume: state.audioVolume, isMuted: state.isMuted),
               description: L("Volume, mute, output and effects. Long-press for the audio settings."),
               longPress: settingsLongPress("audio", actions)),
      MenuItem(id: "performance", title: L("CPU Engine"), icon: "gauge.with.dots.needle.67percent", tint: .orange,
               role: .cycle(options: engineOptions(jitAcquired: state.jitAcquired, including: state.nextEngine), selection: bindings.cpuEngine),
               description: L("The CPU engine from the next launch. Long-press for Performance Tuning."),
               longPress: settingsLongPress("performance", actions)),
      MenuItem(id: "cheats", title: L("Cheats"), icon: "star.circle", tint: .yellow, role: .action(actions.openCheats),
               badge: state.activeCheatCount > 0 ? "\(state.activeCheatCount)" : nil,
               description: L("Enable Gecko and Action Replay codes for this game.")),
      shadersItem(state: state, bindings: bindings, actions: actions),
      controllersItem(state: state, bindings: bindings, actions: actions),
      MenuItem(id: "continuity", title: L("Continue Elsewhere"), icon: "arrow.triangle.branch", tint: .teal, role: .action(actions.openContinuity),
               description: L("Hand this game to a nearby device.")),
    ]
    if let layout = actions.controlsLayoutItem, let controllers = game.firstIndex(where: { $0.id == "controllers" }) {
      game.insert(layout, at: controllers + 1)
    }
    if state.metalFXSupported, let upscaling = game.firstIndex(where: { $0.id == "upscaling" }) {
      game.insert(
        MenuItem(id: "metalfx", title: L("MetalFX"), icon: "sparkles", tint: .indigo, role: .toggle(bindings.metalFX),
                 description: L("Sharpens the picture where it is stretched to fill the screen. Costs GPU time; raising Upscaling is often cheaper.")),
        at: upscaling + 1)
    }
    if state.showsBezels, let shaders = game.firstIndex(where: { $0.id == "shaders" }) {
      game.insert(
        MenuItem(id: "bezels", title: L("Bezels & Room Light"), icon: "tv", tint: .orange, role: .action(actions.openBezels),
                 description: L("Preview TV bezels, reflections and room lighting over the paused game.")),
        at: shaders + 1)
    }
    if let open = actions.openSkins, let index = game.firstIndex(where: { $0.id == "shaders" }) {
      game.insert(MenuItem(id: "skins", title: L("Skins"), icon: "gamecontroller", tint: .green, role: .action(open),
                           description: L("Bezels use default or clear-background controls. Choosing a framed skin hides the bezel for this game.")), at: index + 1)
    }
    if state.showsRecenterPointer {
      game.append(MenuItem(id: "recenter-pointer", title: L("Recenter Pointer"), icon: "scope", tint: .green, role: .action(actions.recenterPointer),
                           description: L("Center the Wii pointer on how you hold the device.")))
    }

    let system = MenuSection(id: "system", header: L("System"), items: [
      MenuItem(id: "settings", title: L("Settings"), icon: "gearshape", tint: .gray, role: .action(actions.openSettings),
               description: L("Game and system options.")),
      MenuItem(id: "reset", title: L("Reset"), icon: "arrow.counterclockwise.circle", tint: .orange, role: .destructive(actions.requestReset),
               description: L("Restart the game from power-on. Unsaved progress is lost.")),
      MenuItem(id: "exit", title: L("Exit"), icon: "xmark.circle", tint: .red, role: .destructive(actions.requestExit),
               description: L("Return to the library. Unsaved progress is lost.")),
    ])
    return MenuModel(sections: [quick, MenuSection(id: "game", header: L("Game"), items: game), system])
  }
}

/// Starts or stops `RecordingManager` from a synchronous toggle binding; failures surface as a toast.
@MainActor
enum RecordingToggle {
  static func set(_ on: Bool) {
    let manager = RecordingManager.shared
    guard on != manager.isRecording, !manager.isTransitioning else { return }
    Task { @MainActor in
      do {
        if on { try await manager.start() } else { _ = try await manager.stop() }
      } catch {
        EmulationToast.post(L("Recording failed"))
      }
    }
  }
}

/// Bindings and actions for the in-game quick menu, built from the same sources the pause menu uses
/// (`QuickMute`, mode-aware quick actions, `QuickScreenshot`, the fast-forward bridge) so both menus always agree.
@MainActor
enum QuickMenuHost {
  static func bindings(selectedSlot: Binding<Int>, mode: Binding<QuickSaveMode>) -> PauseMenuBindings {
    PauseMenuBindings(
      mute: Binding(get: { QuickMute.isMuted }, set: { _ in _ = QuickMute.toggle() }),
      fastForward: Binding(get: { fastForwardState().selection }, set: { value in
        var state = fastForwardState()
        applyFastForward(state.select(value))
      }),
      quickSlot: Binding(get: { AnyHashable(selectedSlot.wrappedValue) }, set: { if let slot = $0 as? Int { selectedSlot.wrappedValue = slot } }),
      shader: Binding(
        get: { AnyHashable(ShaderQuickApply.activePath ?? "") },
        set: { value in
          let path = value as? String
          ShaderQuickApply.apply(path: (path?.isEmpty ?? true) ? nil : path)
        }),
      recording: Binding(get: { RecordingManager.shared.isRecording }, set: { RecordingToggle.set($0) }),
      perfHUD: Binding(get: { PerfHUDToggle.isOn }, set: { PerfHUDToggle.set($0) }), quickSaveMode: mode)
  }

  static func actions(quickActions: QuickSaveMenuActions, openPerfOverlay: @escaping () -> Void) -> PauseMenuActions {
    PauseMenuActions(
      resume: {},
      quickSave: quickActions.save,
      quickLoad: quickActions.load,
      screenshot: {
        switch QuickScreenshot.saveFromPausePreview() {
        case .saved: EmulationToast.post(L("Screenshot saved to ScreenShots"))
        case .pausedNoFrame: EmulationToast.post(L("No frame to save yet"))
        case .failed: EmulationToast.post(L("Screenshot failed"))
        }
      },
      openSaveStates: {}, openCheats: {}, openControllers: {}, openShaders: {}, openContinuity: {}, openSettings: {},
      openPerfOverlay: openPerfOverlay,
      requestReset: {}, requestExit: {}, recenterPointer: {})
  }

  /// "None", the current preset and the recent ones: what the Shaders tile cycles.
  static func shaderOptions() -> [(String, AnyHashable)] {
    ShaderQuickApply.options(mru: UserDefaults.standard.stringArray(forKey: ShaderQuickApply.mruKey) ?? [], current: ShaderQuickApply.currentPath)
  }

  /// Dolphin's aspect setting, live: the quick menu's Scaling tile.
  static func aspectBinding() -> Binding<AnyHashable> {
    Binding(get: { AnyHashable(DOLConfigBridge.gfxAspectRatio()) },
            set: { if let raw = $0 as? Int { DOLConfigBridge.setGfxAspectRatio(raw) } })
  }

  /// Fast-forward speed in percent while it is on (0 = unlimited); nil when off. For the play toolbar.
  static func fastForwardPercent() -> Int? {
    let state = fastForwardState()
    return state.isEnabled ? state.percent : nil
  }

  /// nil turns fast forward off; a percent turns it on at that speed.
  static func setFastForward(percent: Int?) {
    var state = fastForwardState()
    applyFastForward(state.select(percent.map { AnyHashable($0) } ?? PauseMenuModelBuilder.fastForwardOff))
  }

  private static func fastForwardState() -> PauseFastForwardState {
    PauseFastForwardState(
      isEnabled: TVEmulationBridge.isFastForwardEnabled(),
      percent: ConfigGeneralState.storedFastForward(UserDefaults.standard.object(forKey: ConfigGeneralDefaultsKey.fastForwardSpeedPercent) as? Int))
  }

  private static func applyFastForward(_ effect: PauseFastForwardState.Effect) {
    switch effect {
    case .setSpeed(let percent):
      TVEmulationBridge.setFastForwardSpeedPercent(percent)
      if !TVEmulationBridge.isFastForwardEnabled() { _ = TVEmulationBridge.toggleFastForward() }
    case .turnOff:
      if TVEmulationBridge.isFastForwardEnabled() { _ = TVEmulationBridge.toggleFastForward() }
    }
  }
}

private let fileLog = ICubeLog.logger("PauseMenuView")

#if DEBUG
import UIKit

extension PauseMenuView {
  /// Fictional stand-in ID for the placeholder game (no real title's ID).
  private static let placeholderGameID = "PRVW01"

  /// A stand-in `TVGameItem` for previews and snapshot tests. In `-SCREENSHOT_MODE` it is the first demo-catalogue
  /// title, so store screenshots show the same fictional title, ID and procedural cover as the library.
  static func previewGame() -> TVGameItem {
    if TVLibraryBridge.isScreenshotDemoMode(), let demo = TVLibraryBridge.currentGames().first {
      return demo
    }
    guard let cls = NSClassFromString("TVGameItem") as? NSObject.Type else {
      fatalError("TVGameItem class not found for preview")
    }
    let obj = cls.init()
    let img = UIImage(systemName: "gamecontroller")?.withTintColor(.white, renderingMode: .alwaysOriginal) ?? UIImage()
    obj.setValue("Preview Game", forKey: "title")
    obj.setValue(placeholderGameID, forKey: "gameID")
    obj.setValue(img, forKey: "coverImage")
    return unsafeBitCast(obj, to: TVGameItem.self)
  }
}

#Preview("iPhone Portrait") {
  PauseMenuView(
    selectedSlot: .constant(1),
    onClose: {},
    platform: .ios,
    game: PauseMenuView.previewGame()
  )
}

#Preview("iPhone Landscape") {
  PauseMenuView(
    selectedSlot: .constant(1),
    onClose: {},
    platform: .ios,
    game: PauseMenuView.previewGame()
  )
  .previewInterfaceOrientation(.landscapeLeft)
}
#endif
