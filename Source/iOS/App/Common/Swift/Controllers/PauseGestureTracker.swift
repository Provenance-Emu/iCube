import Foundation
import GameController

private let fileLog = ICubeLog.logger("PauseGestureTracker")

/// A physical Menu press can have two routes. Its owner is captured at down,
/// and any overlay-owned route owns the whole press through the last release.
struct MenuPressOwnership {
  private var routes: Set<String> = []
  private var overlayOwned = false
  var isIdle: Bool { routes.isEmpty }
  mutating func began(route: String, overlayOwned: Bool) {
    if routes.isEmpty { self.overlayOwned = false }
    routes.insert(route)
    self.overlayOwned = self.overlayOwned || overlayOwned
  }

  mutating func ended(route: String) -> Bool {
    guard routes.remove(route) != nil, routes.isEmpty else { return false }
    return !overlayOwned
  }

  mutating func cancel() { overlayOwned = true }
}

/// Tracks shoulder + menu/start gestures
///
/// Rules:
/// - While holding all four shoulder buttons (L1, L2, R1, R2): fast-forward is ACTIVE
/// - While holding all four shoulder buttons AND pressing Menu/Start: show the pause menu
/// - No long-hold gesture on shoulders alone
final class PauseGestureTracker {
  @MainActor
  static let shared = PauseGestureTracker()

  /// Notification posted when fast forward active state changes.
  /// userInfo: ["active": Bool]
  static let fastForwardDidChangeNotification = Notification.Name("DOLFastForwardDidChange")

  /// Swift mirror of `DOLRequestPauseMenuNotification` (declared in EmuEventVC.h,
  /// defined in EmuEventVC.m — the single string literal lives there).
  static let requestPauseMenuNotification: Notification.Name = .DOLRequestPauseMenu

  /// True when all four shoulder buttons are currently held down.
  private(set) var isAllShouldersHeld: Bool = false {
    didSet {
      if oldValue != isAllShouldersHeld {
        // Activate/deactivate fast forward in the core
        syncFastForward(with: isAllShouldersHeld)
        // Legacy/local notification for other listeners
        NotificationCenter.default.post(
          name: Self.fastForwardDidChangeNotification,
          object: nil,
          userInfo: ["active": isAllShouldersHeld]
        )
        // UI/state notification used by ControllerManager/EmulationScreen
        NotificationCenter.default.post(
          name: Notification.Name("DOLFastForwardToggled"),
          object: nil,
          userInfo: ["enabled": NSNumber(value: isAllShouldersHeld)]
        )
      }
    }
  }

  /// Two Menu routes can fire for one physical press (UIPress + GCController).
  /// Requests closer together than this are treated as the same press.
  private static let pauseRequestCoalesceWindow: TimeInterval = 0.35
  private var lastPauseRequest: TimeInterval = 0
  /// Pairing a DualShock/DualSense/Xbox pad means holding its Home/PS button, and the
  /// framework can deliver that press through the freshly installed `buttonHome` handler
  /// right after `GCControllerDidConnect`. Mid-game that paused the core and popped the
  /// pause menu the instant the pad connected (the TestFlight "menu won't go away /
  /// touch stops working when I connect a controller" reports). Ignore pause requests
  /// for a short window after any connect.
  private static let connectGraceWindow: TimeInterval = 0.75
  private var lastControllerConnect: TimeInterval = 0

  #if os(tvOS)
  @MainActor
  func handleRemoteCommand(_ command: TVRemotePauseInput.Command) {
    guard TVRemotePauseInput.shouldRequest(command, overlay: EmuEventVC.isPauseOverlayVisible(),
                                           menuInFlight: EmuEventVC.menuPressIsActive() || !remoteOwnership.isIdle,
                                           padStartDown: extendedGamepadMenuIsDown || GCController.controllers().contains {
                                             $0.extendedGamepad?.buttonMenu.isPressed == true
                                           }) else { return }
    // Back honors the Live Performance preference. Play/Pause is always a way to pause.
    requestPauseMenu(reason: command == .back ? Self.uipressMenuReason : "remote.playPause")
  }

  func finishOptionsPress(_ press: TVPauseChord.OptionsPress) {
    let now = Date.timeIntervalSinceReferenceDate
    let held = now - press.start
    if press.gameOwned { noteGameOwnedOptionsRelease(held: held) }
    guard held < DOLMenuLongPressDuration else { return }
    if Self.optionsHoldFired(start: press.start, now: now) {
      requestQuickMenu(reason: Self.optionsHoldReason, teachesOptionsHold: press.gameOwned)
    } else if !press.gameOwned {
      requestPauseMenu(reason: Self.optionsReason)
    }
  }

  /// Consume both releases after the chord. Other pads keep their Options holds.
  func handlePauseChord(_ action: TVPauseChord.Action) -> Bool {
    guard action != .forward else { return false }
    if action == .pause { requestPauseMenu(reason: "extendedGamepad.selectStart") }
    return true
  }
  #endif

  func noteControllerConnected() {
    lastControllerConnect = Date().timeIntervalSinceReferenceDate
  }

  /// Press-down timestamps for the dual-purpose pause-menu buttons
  /// (`microGamepad.buttonMenu` on the Siri Remote, `buttonOptions` on
  /// extended gamepads), keyed by route. See `menuButtonChanged`.
  private var remoteOwnership = MenuPressOwnership()
  private var otherOwnership: [String: MenuPressOwnership] = [:]
  private var menuTransitionObserver: NSObjectProtocol?
  private var menuPressStart: [String: TimeInterval] = [:]
  var hasMenuPressInProgress: Bool {
    #if os(tvOS)
    if GCController.controllers().contains(where: { $0.extendedGamepad?.buttonOptions?.isPressed == true }) { return true }
    #endif
    return !menuPressStart.isEmpty
  }

  /// Reason string of the Siri Remote's micro-gamepad Menu route (`installPauseMenuHandlers`).
  static let siriRemoteMenuReason = "microGamepad.buttonMenu"
  /// Reason string of an extended gamepad's Options route.
  static let optionsReason = "extendedGamepad.buttonOptions"
  /// `requestQuickMenu` reason for a tvOS Options hold.
  static let optionsHoldReason = "options-hold"

  /// Seconds Options must be held before release opens the quick menu (spec §7.2).
  static let quickMenuHoldDuration: TimeInterval = 0.5

  /// Posted to ask `EmulationScreen` to present the quick menu.
  static let showQuickMenuNotification = Notification.Name("DOLShowQuickMenu")

  /// Press-down time of the current Options press, nil while it is up.
  private var optionsPressStart: TimeInterval?

  /// Whether the current Options press is on a pad whose port binds Options to the game (Wii "-"
  /// in the per-family profiles). Set at press-down by `optionsButtonChanged`.
  private var optionsPressIsGameOwned = false

  private var optionsHoldHint = OptionsHoldHint()

  /// A game-owned Options press was released: the first tap of the launch explains the hold.
  private func noteGameOwnedOptionsRelease(held: TimeInterval, defaults: UserDefaults = .standard) {
    if optionsHoldHint.release(held: held, learned: defaults.bool(forKey: OptionsHoldHint.learnedKey)) == .show {
      EmulationToast.post(OptionsHoldHint.text)
    }
  }

  /// Whether a menu request that passed every guard came from holding a game-owned Options button.
  private func requestTeachesOptionsHold(reason: String) -> Bool {
    optionsPressIsGameOwned && (reason == Self.optionsReason || reason == Self.optionsHoldReason)
  }

  /// A game-owned Options hold opened a menu: the player has learned the hold, so the hint stops.
  static func noteOptionsHoldOpenedMenu(defaults: UserDefaults = .standard) {
    if OptionsHoldHint().menuOpened(learned: defaults.bool(forKey: OptionsHoldHint.learnedKey)) == .learned {
      defaults.set(true, forKey: OptionsHoldHint.learnedKey)
    }
  }

  /// `showQuickMenuNotification` userInfo key: true when the request came from a game-owned Options hold.
  static let teachesOptionsHoldKey = "teachesOptionsHold"

  /// The screen showed the quick menu for `note`. The screen can still refuse the request (a pause
  /// menu or the bezel picker is up), so only a shown menu teaches the hold.
  static func quickMenuShown(for note: Notification) {
    if note.userInfo?[teachesOptionsHoldKey] as? Bool == true { noteOptionsHoldOpenedMenu() }
  }

  /// A press of Options that the game also reads is the game's while it is a tap. A hold of
  /// `quickMenuHoldDuration` or more still opens the menu (the quick menu on tvOS, the pause menu on
  /// iOS), so the pad never loses its way to pause.
  static func optionsTapBelongsToGame(start: TimeInterval, now: TimeInterval, gameOwned: Bool) -> Bool {
    gameOwned && now - start < quickMenuHoldDuration
  }

  /// `EmuEventVC`'s UIPress route for the same Siri Remote Menu press.
  static let uipressMenuReason = "uipress-menu"

  /// Both deliveries of a remote press share the same explicit installation preference.
  static func routesToLivePerformance(reason: String, preference: SiriRemoteMenuAction,
                                      hasGameplayController: Bool, isPaused: Bool) -> Bool {
    (reason == siriRemoteMenuReason || reason == uipressMenuReason)
      && preference.opensLive(hasGameplayController: hasGameplayController, isPaused: isPaused)
  }

  /// An Options hold opens the quick menu from `quickMenuHoldDuration` up to the exit-to-library hold,
  /// which keeps its own meaning.
  static func optionsHoldFired(start: TimeInterval, now: TimeInterval) -> Bool {
    let held = now - start
    return held >= quickMenuHoldDuration && held < DOLMenuLongPressDuration
  }

  /// State of the most recent `extendedGamepad.buttonMenu` transition, noted
  /// by `ControllerExtensions.installPauseMenuHandlers` on every press AND
  /// release. An extended gamepad's Menu button (Xbox "≡", the PlayStation
  /// button labelled OPTIONS — which GameController exposes as `buttonMenu`,
  /// not `buttonOptions` — Switch Pro "+") is bound to the emulated Start/+
  /// by the default Dolphin profile, not the pause menu — `buttonOptions` is
  /// that pad's dedicated pause button instead. `EmuEventVC`
  /// (`GCEventViewController`) can still surface the SAME physical Menu press
  /// as a `"uipress-menu"` request (the route that exists so the Siri Remote,
  /// which has no other button, can pause) — `requestPauseMenu` uses this
  /// state to drop that specific duplicate without touching a genuine Siri
  /// Remote press, which has no accompanying extended-gamepad transition to
  /// correlate against.
  ///
  /// Both `isDown` and the timestamp are tracked, not just the timestamp,
  /// because the two routes race for a hold longer than
  /// `pauseRequestCoalesceWindow`: by the time `pressesEnded` posts
  /// `"uipress-menu"` the press-down note may already have fallen outside the
  /// window. `isDown` still being true (the release-side note on the
  /// GCController path hasn't landed yet) or the timestamp still being fresh
  /// (it has) — either one — is enough to suppress, so the outcome does not
  /// depend on which of the two `@MainActor` hops wins the race.
  private var extendedGamepadMenuIsDown = false
  private var lastExtendedGamepadMenuTransition: TimeInterval = 0

  private init() {
    menuTransitionObserver = NotificationCenter.default.addObserver(forName: .DOLMenuPressChanged, object: nil, queue: .main) { [weak self] note in
      guard let pressed = note.userInfo?["pressed"] as? Bool else { return }
      self?.menuButtonChanged(pressed: pressed, reason: Self.uipressMenuReason,
                              overlayOwned: note.userInfo?["overlayOwned"] as? Bool ?? false,
                              cancelled: note.userInfo?["cancelled"] as? Bool ?? false)
    }
  }

  /// Call on every `extendedGamepad.buttonMenu` press/release transition.
  /// See `extendedGamepadMenuIsDown` / `lastExtendedGamepadMenuTransition`.
  func noteExtendedGamepadMenuPress(pressed: Bool) {
    extendedGamepadMenuIsDown = pressed
    lastExtendedGamepadMenuTransition = Date().timeIntervalSinceReferenceDate
  }

  /// Call whenever the current state of the four shoulder buttons changes.
  /// - Parameter allPressed: true if L1, R1, L2, R2 are all currently pressed.
  func updateShoulderState(allPressed: Bool) {
    if TCManagerInterface.inputDebugEnabled { fileLog.debug("updateShoulderState: \(String(describing: allPressed ? "Yes" : "No"))") }
    isAllShouldersHeld = allPressed
  }

  /// Call when Menu or Start is pressed **as part of the shoulder chord**.
  ///
  /// This is the *only* route a plain Menu press has into the pause menu:
  /// L1+R1+L2+R2 held while Menu/Start is pressed. Outside the chord, Menu is
  /// the emulated Start/+ button (bound by the default Dolphin profile) and
  /// must NOT open the pause menu — see the doc comment on
  /// `installPauseMenuHandlers` (ControllerExtensions.swift). The ungated
  /// pause-menu route for extended gamepads is `buttonOptions` instead, which
  /// calls `requestPauseMenu()` directly via `menuButtonChanged`. The chord is
  /// kept because it doubles as the fast-forward gesture and users rely on it.
  func menuOrStartPressed() {
    guard isAllShouldersHeld else { return }
    requestPauseMenu(reason: "shoulder-chord")
  }

  /// The dedicated pause-menu button (Siri Remote Menu, or `buttonOptions` on
  /// an extended gamepad) is dual-purpose during emulation: a short press
  /// opens the pause menu, a hold of `DOLMenuLongPressDuration` opens the
  /// quit options. So the decision can only be made at RELEASE — requesting the
  /// pause menu on press-down would flash the menu at t=0 on every hold and
  /// then show quit options at t=2. `EmuEventVC` takes the same shape on the UIPress path,
  /// using the same constant.
  func menuButtonChanged(pressed: Bool, reason: String, overlayOwned: Bool = false, cancelled: Bool = false) {
    let remote = reason == Self.siriRemoteMenuReason || reason == Self.uipressMenuReason
    if pressed {
      if remote { remoteOwnership.began(route: reason, overlayOwned: overlayOwned) }
      else {
        var ownership = otherOwnership[reason] ?? MenuPressOwnership()
        ownership.began(route: reason, overlayOwned: overlayOwned)
        otherOwnership[reason] = ownership
      }
    } else {
      let eligible: Bool
      if remote {
        if cancelled { remoteOwnership.cancel() }
        eligible = remoteOwnership.ended(route: reason)
      } else {
        var ownership = otherOwnership.removeValue(forKey: reason) ?? MenuPressOwnership()
        if cancelled { ownership.cancel() }
        eligible = ownership.ended(route: reason)
      }
      if !eligible { menuPressStart.removeValue(forKey: reason)
        return
      }
    }
    let now = Date().timeIntervalSinceReferenceDate
    guard !pressed else {
      menuPressStart[reason] = now
      return
    }
    guard let start = menuPressStart.removeValue(forKey: reason) else { return }
    guard now - start < DOLMenuLongPressDuration else { return }
    #if os(tvOS)
    // An Options hold belongs to the quick menu (`optionsButtonChanged`), not the pause menu.
    if reason == Self.optionsReason, Self.optionsHoldFired(start: start, now: now) { return }
    #endif
    if reason == Self.optionsReason,
       Self.optionsTapBelongsToGame(start: start, now: now, gameOwned: optionsPressIsGameOwned) { return }
    requestPauseMenu(reason: reason)
  }

  /// Call on every `buttonOptions` press/release. Releasing after a hold of at least
  /// `quickMenuHoldDuration` (and before the exit hold) opens the quick menu; a shorter press is left to
  /// `menuButtonChanged`.
  ///
  /// `gameOwned` (read at press-down only): the pad's port binds Options to a game control, so a tap
  /// is left to the game (`optionsTapBelongsToGame`).
  func optionsButtonChanged(pressed: Bool, overlayOwned: Bool = false, gameOwned: Bool = false) {
    let now = Date().timeIntervalSinceReferenceDate
    guard !pressed else {
      optionsPressIsGameOwned = gameOwned
      optionsPressStart = overlayOwned ? nil : now
      return
    }
    guard let start = optionsPressStart else { return }
    optionsPressStart = nil
    if optionsPressIsGameOwned { noteGameOwnedOptionsRelease(held: now - start) }
    guard Self.optionsHoldFired(start: start, now: now) else { return }
    // tvOS only (spec §7.2): on iOS the hold keeps opening the pause menu on release.
    #if os(tvOS)
    requestQuickMenu(reason: Self.optionsHoldReason)
    #endif
  }

  @MainActor
  private func canPresentMenu(request: TimeInterval, previous: TimeInterval) -> Bool {
    guard EmulationState.shared.topBarQuitBusy || ExitWatchdog.blocksMenuRequest else { return true }
    // A blocked press must not suppress a retry after save failure or undo a newer press.
    if lastPauseRequest == request { lastPauseRequest = previous }
    return false
  }

  /// The single sink for "the user asked for the quick menu". Same guards as `requestPauseMenu`: emulation
  /// running, outside the controller-connect grace window, coalesced. The panel claims the pause itself.
  func requestQuickMenu(reason: String = "", teachesOptionsHold: Bool? = nil) {
    guard !ExitWatchdog.blocksMenuRequest else { return }
    guard TVEmulationBridge.isRunning() else { return }
    let now = Date().timeIntervalSinceReferenceDate
    guard now - lastControllerConnect >= Self.connectGraceWindow else { return }
    guard now - lastPauseRequest > Self.pauseRequestCoalesceWindow else { return }
    let previous = lastPauseRequest
    lastPauseRequest = now
    let teaches = teachesOptionsHold ?? requestTeachesOptionsHold(reason: reason)
    DispatchQueue.main.async {
      guard self.canPresentMenu(request: now, previous: previous) else { return }
      if UserDefaults.standard.bool(forKey: "input_debug") {
        fileLog.debug("[INPUT] presenting quick menu (\(String(describing: reason)))")
      }
      NotificationCenter.default.post(name: Self.showQuickMenuNotification, object: nil,
                                      userInfo: [Self.teachesOptionsHoldKey: teaches])
    }
  }

  /// The single sink for "the user asked for the pause menu".
  ///
  /// Every route — Siri Remote Menu (UIPress), microGamepad Menu, extended
  /// gamepad Menu/Options, DS4/DS5/Xbox Home, the touchpad button, the
  /// on-screen long press and the shoulder chord — funnels through here so that:
  ///
  /// 1. It is **gated** on emulation actually running. The same handlers stay
  ///    installed while the library is on screen (a nil handler lets tvOS/iOS
  ///    fall back to its own Menu behaviour — Game Center / app switcher), so
  ///    the gate is what makes an always-installed handler safe.
  /// 2. It is **coalesced**. On tvOS a Siri Remote Menu press can arrive on both
  ///    the UIPress path and the GCController path; without a window the menu
  ///    would be requested twice for one press.
  func requestPauseMenu(reason: String = "") {
    guard !ExitWatchdog.blocksMenuRequest else { return }
    guard TVEmulationBridge.isRunning() else {
      if UserDefaults.standard.bool(forKey: "input_debug") {
        fileLog.debug("[INPUT] pause request ignored (\(String(describing: reason))): emulation not running")
      }
      return
    }
    let now = Date().timeIntervalSinceReferenceDate
    if now - lastControllerConnect < Self.connectGraceWindow {
      if UserDefaults.standard.bool(forKey: "input_debug") {
        fileLog.debug("[INPUT] pause request ignored (\(String(describing: reason))): controller connected \(Double(now - self.lastControllerConnect), format: .fixed(precision: 2))s ago")
      }
      return
    }
    // See `extendedGamepadMenuIsDown`: a "uipress-menu" request that
    // correlates with an extended gamepad's Menu press is that pad's Start
    // button, not a pause request — drop it. A genuine Siri Remote press has
    // no accompanying extended-gamepad transition and is unaffected.
    if reason == Self.uipressMenuReason,
       extendedGamepadMenuIsDown || now - lastExtendedGamepadMenuTransition < Self.pauseRequestCoalesceWindow {
      if UserDefaults.standard.bool(forKey: "input_debug") {
        fileLog.debug("[INPUT] pause request ignored (\(String(describing: reason))): correlates with an extended-gamepad Menu press (Start)")
      }
      return
    }
    guard now - lastPauseRequest > Self.pauseRequestCoalesceWindow else { return }
    #if os(tvOS)
    if reason == Self.siriRemoteMenuReason || reason == Self.uipressMenuReason {
      // GC callbacks and the UIKit observer deliver remote transitions on MainActor.
      let handled = MainActor.assumeIsolated {
        let live = LivePerformanceSession.shared
        if live.isPresented {
          lastPauseRequest = now
          _ = live.handleBack()
          return true
        }
        if Self.routesToLivePerformance(reason: reason, preference: .stored(),
                                        hasGameplayController: LivePerformanceSession.hasGameplayController(), isPaused: TVEmulationBridge.isPaused()),
          live.toggleFromRemote() {
          lastPauseRequest = now
          return true
        }
        return false
      }
      if handled { return }
    }
    #endif
    let previous = lastPauseRequest
    lastPauseRequest = now
    let teaches = requestTeachesOptionsHold(reason: reason)
    DispatchQueue.main.async {
      guard self.canPresentMenu(request: now, previous: previous) else { return }
      if teaches { Self.noteOptionsHoldOpenedMenu() }
      if UserDefaults.standard.bool(forKey: "input_debug") {
        fileLog.debug("[INPUT] presenting pause menu (\(String(describing: reason)))")
      }
      #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
      GameActivityManager.update(isPaused: true, elapsedSeconds: 0)
      #endif
      // Queue the screenshot while the core is still presenting frames.
      let request = PauseWindowRequest.captureBeforePause(session: TVEmulationBridge.currentSessionIdentifier(),
                                                          capture: { SaveStateService.capturePausePreview() },
                                                          claim: { PauseArbiter.shared.claimPending(PauseArbiter.Reason.pauseMenuRequest) })
      NotificationCenter.default.post(name: Notification.Name("DOLShowPauseMenu"), object: request)
    }
  }

  @MainActor
  @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
    if gesture.state == .began {
      requestPauseMenu(reason: "long-press")
    }
  }

  /// Ensure the bridge fast-forward state matches our desired active state
  private func syncFastForward(with active: Bool) {
    let currentlyEnabled = TVEmulationBridge.isFastForwardEnabled()
    if currentlyEnabled != active {
      _ = TVEmulationBridge.toggleFastForward()
    }
  }
}
