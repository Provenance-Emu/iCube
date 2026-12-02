// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

#if os(iOS)

private let log = ICubeLog.logger("Touch")

extension EmulationScreen {
  func toggleTopBar() {
    withAnimation(TopBarStyle.transition) {
      if topBar.isVisible {
        topBar.hideNow()
      } else {
        topBar.show(now: Date())
      }
    }
  }

  /// Follows the picture's shape while the game runs: `scheduleARPoll` reads it once, often before a Wii game
  /// has turned widescreen (`ICubeBezels.pictureAspect`).
  func refreshPictureAspect() {
    guard TVEmulationBridge.isRunning(),
          let aspect = ICubeBezels.pictureAspect(current: stableAR, reported: CGFloat(TVEmulationBridge.currentDrawAspectRatio()))
    else { return }
    stableAR = aspect
    TVEmulationBridge.resizeSurfaceNow()
  }

  func scheduleARPoll() {
    arPollTask?.cancel()
    arPollTask = Task { @MainActor in
      for _ in 0 ..< 20 {
        let ar = CGFloat(TVEmulationBridge.currentDrawAspectRatio())
        if ar.isFinite && ICubeBezels.pictureAspectRange.contains(ar) {
          stableAR = ar
          TVEmulationBridge.resizeSurfaceNow()
          break
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
      }
    }
  }

  /// Setup enhanced motion controls optimized for touchscreen usage
  func setupEnhancedMotionControls() {
    log.debug("[MOTION] Enhanced motion controls enabled for Wii game - roll/pitch → IR cursor, improved shake detection")

    // CRITICAL: Restart motion system to pick up the newly enabled settings
    // Small delay to ensure UserDefaults are synchronized
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
      NotificationCenter.default.post(
        name: Notification.Name("DOLMotionSettingsChanged"),
        object: nil
      )
      log.debug("[MOTION] Triggered motion system restart after enabling enhanced controls")
    }
  }

  /// Restart motion system when settings change during gameplay
  /// Points the device-motion feed (gyro/accel/shake, gyro-mode IR) at the Wii Remote slot the
  /// touch overlay is bound to. Replaces three hardcoded `setPort(4)` calls.
  func syncMotionPortToTouchscreen() {
    TCDeviceMotion.shared.setPort(ControllerManager.shared.touchscreenControllerId(isWii: true))
  }

  func restartMotionSystemForSettingsChange() {
    log.debug("[MOTION] Motion settings changed during gameplay - restarting motion system")

    // If we're using TCDeviceMotion, restart it to pick up new settings
    if isTouchControlsActive {
      let currentMotionEnabled = TCDeviceMotion.shared.motionEnabled
      TCDeviceMotion.shared.setMotionEnabled(false)

      // Small delay to ensure clean restart
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
        TCDeviceMotion.shared.setMotionEnabled(currentMotionEnabled)
        log.debug("[MOTION] TCDeviceMotion restarted with new settings - cursor reset to center")
      }
    }

    // The PVDolphinCore instance will handle its own motion system restart
    // and cursor reset via the notification observer
  }

  /// Heuristic: infer Wii vs GC from game metadata (gameID prefix, file extension)
  func inferIsWii(from item: TVGameItem) -> Bool {
    let id = item.gameID.uppercased()
    if let first = id.first {
      if first == "R" || first == "S" { return true }
      if first == "G" { return false }
    }
    if let url = URL(string: item.filePath) {
      let ext = url.pathExtension.lowercased()
      if ext == "wbfs" || ext == "wad" { return true }
      if ext == "gcm" { return false }
    }
    return isWiiSystem
  }

  struct TouchPadsContainer: UIViewRepresentable {
    let forceVisible: Bool
    let isWii: Bool
    /// Current touch-IR mode (TCWiiTouchIRMode raw value). Passed as state so a change updates
    /// the live pad in place instead of tearing the overlay down (which dropped held buttons and
    /// re-ran every pad's lifecycle hooks).
    var irMode: Int = Int(DOLConfigBridge.mainTouchPadIRMode())
    var fittingBezel = false
    var activeSkinFamily: SkinFamily? = nil

    /// Phase 2 of the programmatic touch overlay (docs/superpowers/specs/
    /// 2026-09-24-programmatic-touch-overlay-design.md), on by default since 2026-10-01. When on, this
    /// container mounts a `UIHostingController`-hosted `TouchOverlayView` instead of the xib pad;
    /// every other path in this file (opacity, IR-mode passthrough, port resolution) is untouched.
    /// A chosen skin also mounts the hosted overlay, whatever the flag says.
    private static var useProgrammaticOverlay: Bool {
      TouchOverlayFlag.isProgrammatic
    }

    /// Holds the hosting controller across `updateUIView` calls so a live setting change (pad
    /// kind, opacity, IR mode) updates its `rootView` in place instead of tearing down and
    /// rebuilding the whole SwiftUI tree.
    final class Coordinator {
      var hosting: UIHostingController<HostedOverlayRoot>?
      /// The hosting view's teardown-safe wrapper (task item 2, DSU pass) — see
      /// `TouchOverlayHostContainer`'s doc comment for why the hosting view can't guarantee its
      /// own release-on-teardown via SwiftUI alone.
      var hostContainer: TouchOverlayHostContainer?
      /// The skin the hosted overlay currently shows (`nil` for the Swift-drawn overlay), so a
      /// rotation only reconciles when the skin to show actually changes.
      var mountedSkinID: String?
    }

    /// The container's view. Skins are chosen per orientation, but SwiftUI does not call
    /// `updateUIView` on rotation, so this reports when its own bounds change orientation.
    final class HostView: UIView {
      let gameplayContactObserver = GameplayTouchContactObserver(target: nil, action: nil)

      override init(frame: CGRect) {
        super.init(frame: frame)
        addGestureRecognizer(gameplayContactObserver)
      }

      required init?(coder: NSCoder) {
        super.init(coder: coder)
        addGestureRecognizer(gameplayContactObserver)
      }

      override func willRemoveSubview(_ subview: UIView) {
        GameplayTouchContactObserver.cancelContacts(in: subview)
        super.willRemoveSubview(subview)
      }

      override func willMove(toSuperview newSuperview: UIView?) {
        if newSuperview == nil { gameplayContactObserver.cancelAllContacts() }
        super.willMove(toSuperview: newSuperview)
      }

      /// Fired (after layout) when the bounds flip between portrait and landscape.
      var onOrientationChange: (() -> Void)?
      private var laidOutOrientation: TouchOverlayOrientation?

      /// The orientation of the bounds, once they have a size.
      var boundsOrientation: TouchOverlayOrientation? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        return TouchOverlayOrientation(isPortrait: bounds.height >= bounds.width)
      }

      override func layoutSubviews() {
        super.layoutSubviews()
        guard let orientation = boundsOrientation, orientation != laidOutOrientation else { return }
        laidOutOrientation = orientation
        DispatchQueue.main.async { [weak self] in self?.onOrientationChange?() }
      }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// The overlay to show in `view` right now.
    private struct OverlayPlan {
      let padKind: TouchOverlayPadKind?
      let choice: OverlayChoice
      /// Whether the SwiftUI host (rather than the xib pads) draws it.
      let hosted: Bool
    }

    private func overlayPlan(in view: UIView) -> OverlayPlan {
      let kind = programmaticPadKind()
      let choice: OverlayChoice
      if kind != nil {
        // A fresh view has no size yet; the first layout reconciles again if this guess was wrong.
        let orientation = (view as? HostView)?.boundsOrientation ?? TouchOverlayOrientation(isPortrait: !UIDevice.current.orientation.isLandscape)
        choice = activeSkin(orientation: orientation).map(OverlayChoice.skin) ?? .programmatic
      } else {
        choice = .programmatic
      }
      return OverlayPlan(padKind: kind, choice: choice, hosted: SkinMount.usesHostedOverlay(flag: Self.useProgrammaticOverlay, choice: choice))
    }

    /// The pad the player's controller setup calls for, skin or not. `nil` when no pad shows.
    /// Used by the screen to place the game picture.
    func activeSkin(orientation: TouchOverlayOrientation) -> InstalledSkin? {
      guard let kind = programmaticPadKind(),
            case .skin(let skin) = SkinMount.overlayChoice(padKind: kind, orientation: orientation, family: activeSkinFamily, library: .shared) else { return nil }
      return fittingBezel && !SkinMount.allowsBezel(skin, orientation: orientation) ? nil : skin
    }

    /// Mirrors `makeWiiPadView()`'s selection exactly (slot -> classic/sideways), so the
    /// programmatic overlay picks the same variant the xib path would have shown. `nil` when
    /// neither a Wii nor a GameCube pad should be visible right now (e.g. an external controller
    /// is connected and `forceVisible` is false). Also the pad the layout editor edits in a game.
    func programmaticPadKind() -> TouchOverlayPadKind? {
      if shouldShowWiiPad() {
        let slot = ControllerManager.shared.touchscreenSlot(system: .wii) ?? 0
        return .wii(classicActive: DOLWiimoteBridge.isClassicActive(forWiimote: slot),
                    sideways: DOLWiimoteBridge.isSideways(forWiimote: slot))
      } else if shouldShowGameCubePad() {
        return .gameCube
      }
      return nil
    }

    /// Mount or update the programmatic overlay in `container`. Returns without doing anything
    /// when neither pad should currently show, leaving `container` empty exactly like the legacy
    /// path does.
    private func syncProgrammaticOverlay(in container: UIView, plan: OverlayPlan, coordinator: Coordinator) {
      guard let kind = plan.padKind else {
        teardownProgrammaticOverlay(coordinator: coordinator)
        return
      }
      let isWiiKind = kind != .gameCube
      let deviceId = ControllerManager.shared.touchscreenControllerId(isWii: isWiiKind)
      if isWiiKind {
        // The IMU pointer's port must follow the touchscreen device id (§6.3) even though phase 2
        // doesn't drive IR itself yet — gyro-mode IR keeps working unchanged (design §2 non-goal).
        TCDeviceMotion.shared.setPort(deviceId)
      }
      // Kept current on every sync (task item 2's DSU pass), not just at creation: the overlay can
      // switch device ids in place (e.g. a controller connects mid-session) without ever
      // disappearing, so a LATER teardown must clear whichever id was actually live.
      coordinator.hostContainer?.deviceId = deviceId
      coordinator.mountedSkinID = plan.choice.skinID
      let root = HostedOverlayRoot(padKind: kind, deviceId: deviceId, irMode: irMode, choice: plan.choice)
      if let hosting = coordinator.hosting, let hostContainer = coordinator.hostContainer {
        hosting.rootView = root
        if hostContainer.superview !== container {
          hostContainer.frame = container.bounds
          container.addSubview(hostContainer)
        }
      } else {
        let hosting = UIHostingController(rootView: root)
        hosting.view.backgroundColor = .clear
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let hostContainer = TouchOverlayHostContainer(frame: container.bounds)
        hostContainer.deviceId = deviceId
        hostContainer.backgroundColor = .clear
        hostContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hosting.view.frame = hostContainer.bounds
        hostContainer.addSubview(hosting.view)
        container.addSubview(hostContainer)
        coordinator.hosting = hosting
        coordinator.hostContainer = hostContainer
      }
      // TouchOverlayView applies the opacity setting per group itself; the container stays opaque.
      container.alpha = 1.0
    }

    /// Removes the hosting view via its teardown-safe wrapper (task item 2's DSU pass) and drops
    /// both coordinator references, so the NEXT sync (if any) creates a fresh hosting controller
    /// rather than reusing a torn-down one.
    private func teardownProgrammaticOverlay(coordinator: Coordinator) {
      coordinator.hostContainer?.removeFromSuperview()
      coordinator.hostContainer = nil
      coordinator.hosting = nil
      coordinator.mountedSkinID = nil
    }

    func makeUIView(context: Context) -> UIView {
      let host = HostView()
      host.backgroundColor = .clear
      host.isUserInteractionEnabled = true
      watchOrientation(of: host, coordinator: context.coordinator)

      let plan = overlayPlan(in: host)
      if plan.hosted {
        syncProgrammaticOverlay(in: host, plan: plan, coordinator: context.coordinator)
        return host
      }

      // Decide which pad to show based on current system/controller config
      if shouldShowWiiPad() {
        let wiiView = makeWiiPadView()
        wiiView.frame = host.bounds
        wiiView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(wiiView)
        configureWiiView(wiiView, in: host)
      } else if shouldShowGameCubePad() {
        if let v = loadPad(named: "TCGameCubePad") {
          v.frame = host.bounds
          v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
          v.alpha = max(0.2, CGFloat(DOLConfigBridge.mainTouchPadOpacity()))
          host.addSubview(v)
          applyPort(ControllerManager.shared.touchscreenControllerId(isWii: false), to: v)
          log.debug("[TOUCH] Added GC pad with alpha=\(v.alpha)")
        } else {
          log.error("[TOUCH] Failed to load TCGameCubePad nib")
        }
      }
      return host
    }

    /// Re-runs the mount decision when a rotation changes which skin (if any) the player picked.
    /// Does nothing for the xib pads and the Swift-drawn overlay, which do not depend on orientation here.
    private func watchOrientation(of host: HostView, coordinator: Coordinator) {
      host.onOrientationChange = { [weak host] in
        // After layout, so the scene already reports the new interface orientation: the gyro
        // pointer reads its axes from it and re-centres when it changes.
        TCDeviceMotion.shared.statusBarOrientationChanged()
        guard let host, overlayPlan(in: host).choice.skinID != coordinator.mountedSkinID else { return }
        reconcile(host, coordinator: coordinator)
      }
    }

    func updateUIView(_ uiView: UIView, context: Context) {
      if let host = uiView as? HostView { watchOrientation(of: host, coordinator: context.coordinator) }
      reconcile(uiView, coordinator: context.coordinator)
    }

    private func reconcile(_ uiView: UIView, coordinator: Coordinator) {
      let plan = overlayPlan(in: uiView)
      // If the flag flipped, a skin was picked or dropped (or the hosting view was torn down) since
      // this container was last mounted, do a full rebuild instead of letting the legacy branch below
      // mistake the programmatic overlay's UIHostingController view for a plain GC pad subview (or
      // vice versa) — they're both just "a subview" to the legacy logic's `uiView.subviews.first`.
      let mountedIsHosting = coordinator.hostContainer?.superview === uiView
      if plan.hosted != mountedIsHosting {
        // Going FROM the programmatic overlay TO the legacy path: tear down through the
        // wrapper (task item 2's DSU pass) so whatever the overlay was mid-holding gets released,
        // exactly like `TCView`'s own teardown does for the path this is switching TO.
        if mountedIsHosting { teardownProgrammaticOverlay(coordinator: coordinator) }
        uiView.subviews.forEach { $0.removeFromSuperview() }
      }

      if plan.hosted {
        syncProgrammaticOverlay(in: uiView, plan: plan, coordinator: coordinator)
        return
      }

      // In-place update when the right kind of pad is already mounted: mode, opacity and the
      // pointer rect. A full rebuild only happens when the pad kind changes (or on a new
      // `touchPadsRefreshToken`, which SwiftUI turns into a fresh makeUIView).
      let wantWii = shouldShowWiiPad()
      let wantGC = !wantWii && shouldShowGameCubePad()
      let mountedWii = uiView.subviews.first { findTCWiiPad(in: $0) != nil }
      if wantWii, let host = mountedWii, let wiiPad = findTCWiiPad(in: host) {
        if let mode = TCWiiTouchIRMode(rawValue: irMode), wiiPad.mode != mode {
          wiiPad.setTouchIRMode(mode)
        }
        let wantPort = ControllerManager.shared.touchscreenControllerId(isWii: true)
        if wiiPad.port != wantPort {
          wiiPad.port = wantPort
          TCDeviceMotion.shared.setPort(wantPort)
        }
        let ar = CGFloat(TVEmulationBridge.currentDrawAspectRatio())
        let vr = TVEmulationBridge.currentVideoContentRect()
        let inPad: CGRect = {
          if vr == .zero { return wiiPad.bounds }
          if let main = EmulationCoordinator.shared().mainDisplayView() {
            return wiiPad.convert(vr, from: main)
          }
          return wiiPad.bounds
        }()
        wiiPad.recalculatePointerValues(new_rect: inPad, game_aspect: ar)
        host.alpha = max(0.2, CGFloat(DOLConfigBridge.mainTouchPadOpacity()))
        return
      }
      if wantGC, mountedWii == nil, let gc = uiView.subviews.first {
        gc.alpha = max(0.2, CGFloat(DOLConfigBridge.mainTouchPadOpacity()))
        let wantPort = ControllerManager.shared.touchscreenControllerId(isWii: false)
        if let tc = gc as? TCView, tc.port != wantPort { tc.port = wantPort }
        return
      }
      uiView.subviews.forEach { $0.removeFromSuperview() }
      if shouldShowWiiPad() {
        let v = makeWiiPadView()
        v.frame = uiView.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        uiView.addSubview(v)
        configureWiiView(v, in: uiView)
      } else if shouldShowGameCubePad() {
        if let v = loadPad(named: "TCGameCubePad") {
          v.frame = uiView.bounds
          v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
          v.alpha = max(0.2, CGFloat(DOLConfigBridge.mainTouchPadOpacity()))
          uiView.addSubview(v)
          applyPort(ControllerManager.shared.touchscreenControllerId(isWii: false), to: v)
        } else {
          log.error("[TOUCH] Failed to load TCGameCubePad nib (update)")
        }
      } else {
        for sub in uiView.subviews {
          if let wiiPad = findTCWiiPad(in: sub) {
            let ar = CGFloat(TVEmulationBridge.currentDrawAspectRatio())
            let vr = TVEmulationBridge.currentVideoContentRect()
            let inPad: CGRect = {
              if vr == .zero { return wiiPad.bounds }
              if let main = EmulationCoordinator.shared().mainDisplayView() {
                return wiiPad.convert(vr, from: main)
              }
              return wiiPad.bounds
            }()
            wiiPad.recalculatePointerValues(new_rect: inPad, game_aspect: ar)
            wiiPad.alpha = max(0.2, CGFloat(DOLConfigBridge.mainTouchPadOpacity()))
          } else {
            sub.alpha = max(0.2, CGFloat(DOLConfigBridge.mainTouchPadOpacity()))
          }
        }
      }
    }

    // MARK: - Decision Logic via ControllerManager

    private func shouldShowGameCubePad() -> Bool {
      let hasExternal = !GCController.controllers().isEmpty
      if hasExternal && !forceVisible { return false }
      let show = ControllerManager.shared.shouldShowGCPad(wiiSystem: isWii, wiiPadAttached: true, gcPadAttached: true)
      if TCManagerInterface.inputDebugEnabled { log.debug("[TOUCH] GameCube pad decision: isWiiState=\(isWii) shouldShow=\(show)") }
      return show
    }

    private func shouldShowWiiPad() -> Bool {
      let hasExternal = !GCController.controllers().isEmpty
      if hasExternal && !forceVisible { return false }
      let show = ControllerManager.shared.shouldShowWiiOverlay(wiiSystem: isWii, wiiPadAttached: true, gcPadAttached: true)
      if TCManagerInterface.inputDebugEnabled { log.debug("[TOUCH] Wii pad decision: isWiiState=\(isWii) shouldShow=\(show)") }
      return show
    }

    // MARK: - Wii Subclass selection & configuration

    private func makeWiiPadView() -> UIView {
      // Layout (classic / sideways) and the input port both follow the Wii Remote slot the
      // touchscreen is actually bound to, not slot 1.
      let slot = ControllerManager.shared.touchscreenSlot(system: .wii) ?? 0
      let classic = DOLWiimoteBridge.isClassicActive(forWiimote: slot)
      let sideways = DOLWiimoteBridge.isSideways(forWiimote: slot)
      let view: TCWiiPad
      if classic {
        view = TCClassicWiiPad()
        if TCManagerInterface.inputDebugEnabled { log.debug("[TOUCH] Using TCClassicWiiPad") }
      } else if sideways {
        view = TCSidewaysWiiPad()
        if TCManagerInterface.inputDebugEnabled { log.debug("[TOUCH] Using TCSidewaysWiiPad") }
      } else {
        view = TCWiiPad()
        if TCManagerInterface.inputDebugEnabled { log.debug("[TOUCH] Using TCWiiPad") }
      }
      view.port = ControllerManager.shared.touchscreenControllerId(isWii: true)
      let modeRaw = DOLConfigBridge.mainTouchPadIRMode()
      if let mode = TCWiiTouchIRMode(rawValue: Int(modeRaw)) { view.setTouchIRMode(mode) }
      return view
    }

    private func configureWiiView(_ view: UIView, in container: UIView) {
      if let wiiPad = findTCWiiPad(in: view) {
        let motion = TCDeviceMotion.shared
        motion.setMotionEnabled(true)
        motion.setPort(wiiPad.port)
        motion.statusBarOrientationChanged()
        wiiPad.resetPointer()
        let ar = CGFloat(TVEmulationBridge.currentDrawAspectRatio())
        let vr = TVEmulationBridge.currentVideoContentRect()
        let inPad: CGRect = {
          if vr == .zero { return wiiPad.bounds }
          if let main = EmulationCoordinator.shared().mainDisplayView() {
            return wiiPad.convert(vr, from: main)
          }
          return wiiPad.bounds
        }()
        wiiPad.recalculatePointerValues(new_rect: inPad, game_aspect: ar)
      } else {
        applyPort(ControllerManager.shared.touchscreenControllerId(isWii: true), to: view)
      }
    }

    /// A `TCView` propagates `port` to its nib subtree itself; anything else gets the walk.
    private func applyPort(_ port: Int, to view: UIView) {
      if let tc = view as? TCView { tc.port = port } else { applyPortRecursively(port, to: view) }
    }

    private func loadPad(named name: String) -> UIView? {
      let candidateBundles: [Bundle] = [Bundle(for: TCWiiPad.self), Bundle.main]
      var candidateNames: [String] = [name]
      if name == "TCWiiPad" {
        candidateNames.append(contentsOf: ["TCWiiPad_iOS", "TCWiiPad~iphone", "TCWiiPad~ipad", "WiiPad", "WiiPadView"])
      }
      if name == "TCGameCubePad" {
        candidateNames.append(contentsOf: ["TCGameCubePadView", "TCGamePad", "GameCubePad"])
      }
      for b in candidateBundles {
        for n in candidateNames {
          if let _ = b.path(forResource: n, ofType: "nib") {
            let nib = UINib(nibName: n, bundle: b)
            let objects = nib.instantiate(withOwner: nil, options: nil)
            if let v = objects.first as? UIView { log.debug("[TOUCH] Loaded nib \(n) from \(b.bundlePath, privacy: .private)")
              return v
            }
          }
        }
      }
      log.error("[TOUCH] Could not find nib for \(name) in candidate bundles")
      return nil
    }

    private func viewContainsTCWiiPad(_ v: UIView) -> Bool { return findTCWiiPad(in: v) != nil }
    private func findTCWiiPad(in v: UIView) -> TCWiiPad? {
      if let w = v as? TCWiiPad { return w }
      for sub in v.subviews { if let found = findTCWiiPad(in: sub) { return found } }
      return nil
    }

    private func applyPortRecursively(_ port: Int, to view: UIView) {
      if let b = view as? TCButton { b.port = port }
      else if let j = view as? TCJoystick { j.port = port }
      else if let d = view as? TCDirectionalPad { d.port = port }
      for sub in view.subviews { applyPortRecursively(port, to: sub) }
      if TCManagerInterface.inputDebugEnabled {
        log.debug("[TOUCH] Applied port=\(port) recursively to subtree: \(String(describing: type(of: view)))")
      }
    }
  }
}

#endif // iOS
