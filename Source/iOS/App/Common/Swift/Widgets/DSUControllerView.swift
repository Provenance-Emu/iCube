// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import GameController
import SwiftUI
import UIKit

#if os(iOS)
/// Orientation utilities to lock/unlock the current interface orientation while this view is visible
private enum OrientationHelper {
  /// Returns the current interface orientation mask based on the active window scene
  static func currentMask() -> UIInterfaceOrientationMask {
    guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else {
      return .allButUpsideDown
    }
    switch scene.interfaceOrientation {
    case .landscapeLeft, .landscapeRight:
      return .landscape
    case .portrait, .portraitUpsideDown:
      return .portrait
    default:
      return .allButUpsideDown
    }
  }

  /// Locks the app to the current interface orientation to prevent unexpected flips
  static func lockToCurrentOrientation() {
    guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
    let mask = currentMask()
    let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
    scene.requestGeometryUpdate(prefs)
  }

  /// Restores default orientation allowances after the view is dismissed
  static func unlock() {
    guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
    let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .allButUpsideDown)
    scene.requestGeometryUpdate(prefs)
  }
}

struct DSUControllerView: View {
  let onClose: () -> Void
  /// True while the controller screen is on screen (appear to disappear).
  @State private var sessionOpen = false
  @State private var virtualController: GCVirtualController?
  @State private var showStickFeel = false
  @State private var pointerModeLabel: String = ""
  @State private var showLayoutSheet = false
  @AppStorage(DSUControllerLayout.storageKey) private var layoutRaw: String = DSUControllerLayout.appleVirtual.rawValue
  @AppStorage("dsu_apple_left_is_dpad") private var appleLeftIsDPad: Bool = false
  @AppStorage("dsu_restrict_client") private var restrictClient: String = ""
  @State private var hasClient: Bool = false
  @State private var clientAddr: String = ""
  @State private var txCount: UInt = 0
  @State private var rxCount: UInt = 0
  @State private var clients: [String] = []
  @AppStorage("dsu_show_touch_area") private var showTouchArea: Bool = false
  @AppStorage("dsu_show_tooltips") private var showTooltips: Bool = false
  @State private var activeTooltip: String? = nil
  @State private var tooltipTimer: Timer?
  // App-level layout lock independent of system rotation lock
  @AppStorage("dsu_lock_layout") private var lockLayout: Bool = false
  @State private var lockedLandscape: Bool? = nil
  /// The phone and TV link: what the TV says this phone is, and the TV settings it may change.
  @ObservedObject private var link = PhoneLinkServer.shared
  @State private var showRemoteOptions = false
  /// The touch area shows its resize strips and sends no touches. Off, the strips are not there.
  @State private var resizingTouchArea = false
  @AppStorage(PhoneRemoteSettings.mirrorButtonsKey) private var mirrorButtons: Bool = true
  @AppStorage(PhoneRemoteSettings.motionTargetKey) private var motionTargetRaw: String = PhoneRemoteSettings.MotionTarget.remote.rawValue

  private var layout: DSUControllerLayout { DSUControllerLayout(rawValue: layoutRaw) ?? .appleVirtual }

  /// Whether to show the touch area overlay for the current layout
  private var shouldShowTouchArea: Bool {
    guard showTouchArea else { return false }
    // Show touch area for layouts that could benefit from touch input
    return layout == .appleVirtual || layout == .wiiRemote
  }

  var body: some View {
    Group {
      NavigationStack { linkObserving(controllerContent) }
        .onAppear(perform: controllerScreenOpened)
        .onDisappear(perform: controllerScreenClosed)
    }
    .ignoresSafeArea(.keyboard, edges: .bottom)
  }

  /// The controller screen opened. Runs for the whole cover, not the main view: pushing the Sticks
  /// settings inside it must not withdraw the controller (the TV drops a departed phone after its
  /// grace period) or stop motion and keep-awake while the player tunes.
  private func controllerScreenOpened() {
    refreshPointerModeLabel()
    // App-level orientation lock: capture current orientation as desired
    if lockLayout {
      lockedLandscape = UIScreen.main.bounds.width > UIScreen.main.bounds.height
    } else {
      lockedLandscape = nil
    }
    // Lock geometry to current orientation only if not using app-level lock
    if !lockLayout {
      OrientationHelper.lockToCurrentOrientation()
    }
    sessionOpen = true
    // The phone is the controller: keep the screen on while it is open.
    KeepAwake.acquire(.dsuController)
    PhoneControllerSession.controllerScreenAppeared()
    startServerIfNeeded()
    enableMotionStreaming()
  }

  /// The controller screen closed.
  private func controllerScreenClosed() {
    sessionOpen = false
    PhoneControllerSession.controllerScreenDisappeared()
    // Buttons are only ever muted for the TV this screen is linked to.
    DSUServerBridge.setButtonsMuted(forClient: nil)
    KeepAwake.release(.dsuController)
    // Restore default orientation allowances when not using app-level lock
    if !lockLayout {
      OrientationHelper.unlock()
    }
    #if canImport(CoreMotion)
    TCDeviceMotion.shared.setMotionEnabled(false)
    TCDeviceMotion.shared.setDSUStreaming(false)
    #endif
  }

  private var controllerContent: some View {
    GeometryReader { geo in
      ZStack {
        Color.black.ignoresSafeArea()

        Group {
          switch DSUControllerLayout(rawValue: layoutRaw) ?? .appleVirtual {
          case .appleVirtual:
            AppleVirtualControllerPlaceholder()
              .onAppear { startVirtualController() }
              .onDisappear { stopVirtualController() }
          case .gamecube:
            TouchControllerNibHost(layout: .gamecube)
              .onAppear { stopVirtualController() }
          case .wiiRemote:
            TouchControllerNibHost(layout: .wiiRemote)
              .onAppear { stopVirtualController() }
          case .wiiClassic:
            TouchControllerNibHost(layout: .wiiClassic)
              .onAppear { stopVirtualController() }
          case .wiiSideways:
            TouchControllerNibHost(layout: .wiiSideways)
              .onAppear { stopVirtualController() }
          case .pointerOnly:
            DSUPointerOnlyPad()
              .ignoresSafeArea()
              .onAppear { stopVirtualController() }
          }
        }

        // Touch area overlay (for layouts that support touch)
        if shouldShowTouchArea {
          TouchAreaOverlay(layout: layoutRaw, isResizing: $resizingTouchArea)
        }

        // Tooltip overlay
        if let tooltip = activeTooltip, showTooltips {
          TooltipOverlay(text: tooltip)
        }

        // Status HUD
        VStack {
          HStack(spacing: 12) {
            // Connection indicator
            Circle().fill(hasClient ? Color.green : Color.red).frame(width: 10, height: 10)
            Text(statusText)
              .foregroundColor(.white)
              .font(.footnote)
              .lineLimit(1)
            Spacer()
            // Counters
            Text("TX: \(txCount)  RX: \(rxCount)")
              .foregroundColor(.white.opacity(0.8))
              .font(.caption2)
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(Color.black.opacity(0.35))
          .clipShape(Capsule())
          .padding(.top, 12)
          .padding(.horizontal, 12)
          Spacer()
        }
        .allowsHitTesting(false)
      }
      .toolbar {
        ToolbarItem(placement: .navigationBarLeading) {
          Menu {
            let current = PointerModeController.shared.mode
            ForEach(PointerMode.localModes) { mode in
              Button {
                PointerModeController.shared.set(mode)
                refreshPointerModeLabel()
              } label: {
                Label(mode.title, systemImage: current == mode ? "checkmark" : mode.systemImage)
              }
            }
          } label: {
            Label(pointerModeLabel, systemImage: "cursor.rays")
          }
          .modifier(TooltipModifier(text: L("Pointer: how the Wii pointer is aimed"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
        ToolbarItem(placement: .navigationBarLeading) {
          Button(action: { showLayoutSheet = true }) {
            Label(L("Layout"), systemImage: "rectangle.3.offgrid")
          }
          .modifier(TooltipModifier(text: L("Choose controller layout (Apple, GameCube, Wii)"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
        ToolbarItem(placement: .navigationBarLeading) {
          Button(action: {
            lockLayout.toggle()
            if !lockLayout { lockedLandscape = nil
              OrientationHelper.unlock()
            }
          }) {
            Label(lockLayout ? L("Unlock Layout") : L("Lock Layout"), systemImage: lockLayout ? "lock.open" : "lock")
          }
          .modifier(TooltipModifier(text: L("Lock the DSU controller layout orientation"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
        // Target receiver selection
        ToolbarItem(placement: .navigationBarLeading) {
          Menu {
            Button(action: {
              restrictClient = ""
              DSUServerBridge.setRestrictToClient(nil)
              NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": L("Target: All receivers")])
            }) { Label(L("All Receivers"), systemImage: restrictClient.isEmpty ? "checkmark" : "person.3") }
            if clients.isEmpty { Text(L("No receivers seen yet")).foregroundColor(.secondary) }
            ForEach(clients, id: \.self) { addr in
              Button(action: {
                restrictClient = addr
                DSUServerBridge.setRestrictToClient(addr)
                NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": String(format: L("Target: %@"), addr)])
              }) { Label(addr, systemImage: restrictClient == addr ? "checkmark" : "antenna.radiowaves.left.and.right") }
            }
          } label: {
            Label(L("Target"), systemImage: "antenna.radiowaves.left.and.right")
          }
          .modifier(TooltipModifier(text: L("Select which receiver to send input to"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
        // Apple controller: toggle between Left Stick and D-Pad (mutually exclusive)
        ToolbarItem(placement: .navigationBarLeading) {
          if (DSUControllerLayout(rawValue: layoutRaw) ?? .appleVirtual) == .appleVirtual {
            Button(action: {
              appleLeftIsDPad.toggle()
              reconfigureVirtualControllerIfNeeded()
            }) {
              Label(appleLeftIsDPad ? L("Left=D‑Pad") : L("Left=Stick"), systemImage: appleLeftIsDPad ? "circle.grid.cross" : "circle")
            }
            .modifier(TooltipModifier(text: L("Toggle left control between analog stick and D-pad"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
          }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
          Button(action: { showStickFeel = true }) {
            Label(L("Sticks"), systemImage: "l.joystick")
          }
          .modifier(TooltipModifier(text: L("Adjust analog stick gain, deadzone and smoothing"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
        ToolbarItem(placement: .navigationBarTrailing) {
          Button {
            showRemoteOptions = true
          } label: {
            Label(L("Options"), systemImage: "slider.horizontal.3")
          }
          .modifier(TooltipModifier(text: L("Remote options: buttons, motion and the Apple TV's pointer settings"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
        ToolbarItem(placement: .navigationBarTrailing) {
          Button(action: { showTouchArea.toggle() }) {
            Label(L("Touch"), systemImage: showTouchArea ? "hand.tap.fill" : "hand.tap")
          }
          .modifier(TooltipModifier(text: L("Toggle touchpad area for DS4-style touch input"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
        //      ToolbarItem(placement: .navigationBarTrailing) {
        //        Button(action: { showTooltips.toggle() }) {
        //          Label(L("Tooltips"), systemImage: showTooltips ? "questionmark.circle.fill" : "questionmark.circle")
        //        }
        //        .modifier(TooltipModifier(text: L("Toggle help tooltips for toolbar buttons"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        //      }
        //      ToolbarItem(placement: .navigationBarTrailing) {
        //        Button(action: { DSUServerBridge.sendNow() }) {
        //          Label(L("Send Test Frame"), systemImage: "paperplane")
        //        }
        //        .modifier(TooltipModifier(text: L("Send a test frame to verify connection"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        //      }
        ToolbarItem(placement: .navigationBarTrailing) {
          Button(action: onClose) {
            Label(L("Exit"), systemImage: "xmark")
          }
          .modifier(TooltipModifier(text: L("Close DSU controller and return to game"), showTooltips: showTooltips, activeTooltip: $activeTooltip, tooltipTimer: $tooltipTimer))
        }
      }
      .navigationBarTitleDisplayMode(.inline)
      .navigationDestination(isPresented: $showStickFeel) { AnalogStickSettingsView().clearingSettingsPaneBack() }
      .sheet(isPresented: $showLayoutSheet) { LayoutPickerSheet(selectedRaw: $layoutRaw) }
      .sheet(isPresented: $showRemoteOptions) {
        DSUPhoneRemoteSheet(layout: layout, canResizeTouchArea: layout == .appleVirtual || layout == .wiiRemote) {
          showTouchArea = true
          resizingTouchArea = true
        }
      }
      .onChange(of: layoutRaw) { reconfigureVirtualControllerIfNeeded() }
      .onChange(of: restrictClient) { _, newVal in DSUServerBridge.setRestrictToClient(newVal.isEmpty ? nil : newVal) }
      .onAppear {
        // A one-tap session sends to the TV approved on the phone alone: its restriction stays.
        if !PhoneControllerSession.isActive {
          DSUServerBridge.setRestrictToClient(restrictClient.isEmpty ? nil : restrictClient)
        }
        // Publish layout metadata for auto-profile selection on receivers
        publishLayoutTXT(raw: layoutRaw)
      }
      .onChange(of: layoutRaw) { _, newVal in publishLayoutTXT(raw: newVal) }
      .onAppLifecycle { phase in applySceneLifecycle(phase) }
      .onReceive(Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()) { _ in
        hasClient = DSUServerBridge.hasClient()
        clientAddr = DSUServerBridge.lastClientAddress()
        txCount = UInt(DSUServerBridge.txCount())
        rxCount = UInt(DSUServerBridge.rxCount())
        clients = DSUServerBridge.clients()
        if !hasClient { DSUServerBridge.sendNow() }
      }
    }
  }

  /// Starts the DSU server on the configured port unless it is already running.
  private func startServerIfNeeded() {
    startDSUServerIfNeeded()
  }

  /// Ensure device motion feeds DSU (gyro/accel + optional IR cursor mapping).
  private func enableMotionStreaming() {
    #if canImport(CoreMotion)
    TCDeviceMotion.shared.setPort(0)
    // The client gets the phone's own motion, whatever the pointer mode.
    TCDeviceMotion.shared.setDSUStreaming(true)
    TCDeviceMotion.shared.setMotionEnabled(true)
    #endif
  }

  /// Stops the server in the background and brings it (and motion streaming) back on return.
  private func applySceneLifecycle(_ phase: ScenePhase) {
    let action = DSUSessionLifecycle.action(for: phase, serverRunning: DSUServerBridge.isRunning(), sessionOpen: sessionOpen)
    DSUSessionLifecycle.log.notice("Controller screen: scene \(String(describing: phase), privacy: .public) -> \(String(describing: action), privacy: .public)")
    switch action {
    case .stop:
      DSUServerBridge.stop()
      PhoneLinkServer.shared.stop()
    case .start:
      startServerIfNeeded()
      enableMotionStreaming()
      // Only the one-tap session links with a TV; its listener went down with the server.
      if PhoneControllerSession.isActive { PhoneLinkServer.shared.start() }
    case .none:
      break
    }
  }

  // MARK: Phone and TV link

  private var motionTarget: PhoneRemoteSettings.MotionTarget {
    PhoneRemoteSettings.MotionTarget(rawValue: motionTargetRaw) ?? .remote
  }

  /// Mirror Buttons for now: the linked TV's value while it has set one, else the stored choice.
  private var effectiveMirrorButtons: Bool {
    PhoneRemoteSettings.mirrorButtons(stored: mirrorButtons, setByTV: link.tvMirrorButtons)
  }

  /// The status line: what the TV says this phone is while one is linked, else the receiver.
  private var statusText: String {
    if link.isLinked { return PhoneRemoteSettings.statusLine(role: link.role, tvName: link.peerName) }
    guard hasClient else { return L("Waiting for receiver…") }
    return clientAddr.isEmpty ? L("Receiver connected") : clientAddr
  }

  /// Everything that keeps the link in step with this screen. Apart from `controllerContent`, whose
  /// own modifier chain is as long as the type checker takes.
  private func linkObserving(_ content: some View) -> some View {
    content
      .onAppear { syncLink() }
      .onChange(of: layoutRaw) { syncLink() }
      .onChange(of: mirrorButtons) { syncLink() }
      .onChange(of: link.tvMirrorButtons) { syncLink() }
      .onChange(of: link.isLinked) { _, linked in
        syncLink()
        // Remote is what the TV assumes; only another choice needs saying.
        if linked, motionTarget != .remote { requestMotionTarget() }
      }
      .onChange(of: link.role) { syncLink() }
      .onChange(of: motionTargetRaw) { requestMotionTarget() }
      .onReceive(NotificationCenter.default.publisher(for: .DOLPointerModeDidChange)) { _ in
        refreshPointerModeLabel()
        syncLink()
      }
      .onReceive(link.phoneRequests) { applyPhoneRequest($0) }
  }

  /// Tells the TV how this screen is set up, and mutes or unmutes the buttons to match.
  private func syncLink() {
    link.update(state: PhoneRemoteSettings.phoneState(layout: layout, pointer: PointerModeController.shared.mode,
                                                      mirrorButtons: effectiveMirrorButtons))
    let muted = PhoneRemoteSettings.buttonsMuted(linked: link.isLinked, mirrorButtons: effectiveMirrorButtons,
                                                 role: link.role)
    // For the linked TV alone: another receiver the user sends to keeps its buttons.
    DSUServerBridge.setButtonsMuted(forClient: muted ? link.peerIP : nil)
  }

  private func requestMotionTarget() {
    link.requestRole(PhoneRemoteSettings.roleRequest(motionTarget: motionTarget, current: link.role))
  }

  /// The TV changed this screen (`setPhone`). Each change reaches `syncLink` through its own observer.
  /// Mirror Buttons is not written here: the link keeps the TV's value for as long as it lasts
  /// (`PhoneLinkServer.tvMirrorButtons`), and the phone's stored choice is left as it was.
  private func applyPhoneRequest(_ patch: PhoneLinkMessage.PhoneState) {
    if let requested = PhoneRemoteSettings.layout(requestedBy: patch, current: layout) { layoutRaw = requested.rawValue }
    if let pointer = patch.pointer { PointerModeController.shared.set(PhoneRemoteSettings.pointerMode(pointer)) }
  }

  private func startVirtualController() {
    guard virtualController == nil else { return }
    let cfg = GCVirtualController.Configuration()
    // Use only elements supported by the Apple touch controller.
    // Do NOT include the Menu button; it is system-reserved and not supported here.
    var elems: [String] = [
      GCInputRightThumbstick,
      GCInputLeftShoulder,
      GCInputRightShoulder,
      GCInputLeftTrigger,
      GCInputRightTrigger,
      GCInputButtonA, GCInputButtonB, GCInputButtonX, GCInputButtonY
    ]
    if appleLeftIsDPad {
      elems.append(GCInputDirectionPad)
    } else {
      elems.append(GCInputLeftThumbstick)
    }
    cfg.elements = Set<String>(elems)
    let vc = GCVirtualController(configuration: cfg)
    vc.connect()
    virtualController = vc
    // Attempt to bind handlers shortly after connect
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { bindVirtualControllerHandlers() }
  }

  private func stopVirtualController() {
    virtualController?.disconnect()
    virtualController = nil
  }

  private func refreshPointerModeLabel() {
    pointerModeLabel = String(format: L("Pointer: %@"), PointerModeController.shared.mode.title)
  }

  private func reconfigureVirtualControllerIfNeeded() {
    // Only applies to Apple virtual layout
    guard (DSUControllerLayout(rawValue: layoutRaw) ?? .appleVirtual) == .appleVirtual else { return }
    // Recreate with new configuration
    stopVirtualController()
    startVirtualController()
  }

  private func bindVirtualControllerHandlers() {
    guard (DSUControllerLayout(rawValue: layoutRaw) ?? .appleVirtual) == .appleVirtual else { return }
    guard let gp = virtualController?.controller?.extendedGamepad else { return }
    // Ensure reports absolute for predictable values
    gp.dpad.valueChangedHandler = nil
    gp.leftThumbstick.valueChangedHandler = nil
    gp.rightThumbstick.valueChangedHandler = nil
    gp.valueChangedHandler = { gamepad, element in
      // Left control: either D-Pad or Left Stick
      if appleLeftIsDPad {
        let dx = gamepad.dpad.xAxis.value
        let dy = gamepad.dpad.yAxis.value
        if element == gamepad.dpad || element == gamepad.dpad.xAxis || element == gamepad.dpad.yAxis {
          DSUServerBridge.setAxis(0, controller: 0, value: dx)
          DSUServerBridge.setAxis(1, controller: 0, value: dy)
        }
      } else {
        if element == gamepad.leftThumbstick || element == gamepad.leftThumbstick.xAxis || element == gamepad.leftThumbstick.yAxis {
          DSUServerBridge.setAxis(0, controller: 0, value: gamepad.leftThumbstick.xAxis.value)
          DSUServerBridge.setAxis(1, controller: 0, value: gamepad.leftThumbstick.yAxis.value)
        }
      }

      // Right stick
      if element == gamepad.rightThumbstick || element == gamepad.rightThumbstick.xAxis || element == gamepad.rightThumbstick.yAxis {
        DSUServerBridge.setAxis(2, controller: 0, value: gamepad.rightThumbstick.xAxis.value)
        DSUServerBridge.setAxis(3, controller: 0, value: gamepad.rightThumbstick.yAxis.value)
      }

      // Triggers (0..1) -> (-1..1)
      if element == gamepad.leftTrigger { DSUServerBridge.setAxis(4, controller: 0, value: (gamepad.leftTrigger.value * 2.0) - 1.0) }
      if element == gamepad.rightTrigger { DSUServerBridge.setAxis(5, controller: 0, value: (gamepad.rightTrigger.value * 2.0) - 1.0) }

      // Face buttons: map A,B,X,Y -> Cross,Circle,Square,Triangle indices 1,2,0,3
      if element == gamepad.buttonA { DSUServerBridge.setButton(1, controller: 0, state: gamepad.buttonA.isPressed) }
      if element == gamepad.buttonB { DSUServerBridge.setButton(2, controller: 0, state: gamepad.buttonB.isPressed) }
      if element == gamepad.buttonX { DSUServerBridge.setButton(0, controller: 0, state: gamepad.buttonX.isPressed) }
      if element == gamepad.buttonY { DSUServerBridge.setButton(3, controller: 0, state: gamepad.buttonY.isPressed) }

      // Push a frame immediately so TX updates promptly
      DSUServerBridge.sendNow()
    }
  }
}

/// Starts the DSU server on the configured port unless it is already running, and says so on the
/// snackbar when it cannot. Shared by the controller screen and the one-tap phone session.
func startDSUServerIfNeeded() {
  guard !DSUServerBridge.isRunning() else { return }
  let p = UserDefaults.standard.integer(forKey: "dsu_server_port")
  let port = (p > 0 && p < 65536) ? p : 26760
  let ok = DSUServerBridge.start(onPort: NSNumber(value: port).intValue)
  if !ok {
    let err = DSUServerBridge.lastError()
    NotificationCenter.default.post(name: NSNotification.Name("DOLShowSnackbar"), object: nil, userInfo: ["text": err.isEmpty ? L("Failed to start DSU server") : err])
  }
}

private func publishLayoutTXT(raw: String) {
  let layout = (DSUControllerLayout(rawValue: raw) ?? .appleVirtual)
  switch layout {
  case .gamecube:
    DSUServerBridge.setLayout("gc", extension: nil, sideways: false)
  case .wiiRemote:
    DSUServerBridge.setLayout("wii", extension: nil, sideways: false)
  case .wiiClassic:
    DSUServerBridge.setLayout("wii", extension: "classic", sideways: false)
  case .wiiSideways:
    DSUServerBridge.setLayout("wii", extension: nil, sideways: true)
  case .appleVirtual:
    DSUServerBridge.setLayout("appleVirtual", extension: nil, sideways: false)
  case .pointerOnly:
    DSUServerBridge.setLayout("pointer", extension: nil, sideways: false)
  }
}

// MARK: - Subviews

private struct AppleVirtualControllerPlaceholder: View {
  var body: some View {
    VStack(spacing: 24) {
      Image(systemName: "gamecontroller.fill").font(.system(size: 48)).foregroundColor(.white.opacity(0.8))
      Text(L("Apple Touch Controller Active"))
        .font(.title2).foregroundColor(.white)
      Text(L("Inputs are being sent over DSU to the connected client."))
        .font(.footnote).foregroundColor(.white.opacity(0.7))
    }
  }
}

// MARK: - Layout Picker

enum DSUControllerLayout: String, CaseIterable {
  /// The `UserDefaults` key the controller screen keeps the chosen layout under.
  static let storageKey = "dsu_controller_layout"

  case appleVirtual
  case gamecube
  case wiiRemote
  case wiiClassic
  case wiiSideways
  /// The whole screen aims the pointer; A and B sit along one edge (`DSUPointerOnlyPad`).
  case pointerOnly

  var displayName: String {
    switch self {
    case .appleVirtual: return L("Apple Touch Controller")
    case .gamecube: return L("GameCube (NIB)")
    case .wiiRemote: return L("Wii Remote (NIB)")
    case .wiiClassic: return L("Wii Classic (NIB)")
    case .wiiSideways: return L("Wii Sideways (NIB)")
    case .pointerOnly: return L("Pointer Only")
    }
  }
}

private struct LayoutPickerSheet: View {
  @Binding var selectedRaw: String
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      List {
        ForEach(DSUControllerLayout.allCases, id: \.rawValue) { opt in
          HStack {
            Text(opt.displayName)
            Spacer()
            if opt.rawValue == selectedRaw { Image(systemName: "checkmark").foregroundColor(.accentColor) }
          }
          .contentShape(Rectangle())
          .onTapGesture { selectedRaw = opt.rawValue
            dismiss()
          }
        }
      }
      .navigationTitle(L("Controller Layout"))
      .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(L("Done")) { dismiss() } } }
    }
  }
}

// MARK: - NIB Host

private struct TouchControllerNibHost: UIViewControllerRepresentable {
  let layout: DSUControllerLayout

  func makeUIViewController(context: Context) -> TouchControllerHostViewController {
    let vc = TouchControllerHostViewController(layout: layout)
    return vc
  }

  func updateUIViewController(_ uiViewController: TouchControllerHostViewController, context: Context) {
    // no-op
  }
}

private final class TouchControllerHostViewController: UIViewController {
  let layout: DSUControllerLayout
  init(layout: DSUControllerLayout) {
    self.layout = layout
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear

    // Map to nib name and root class
    let nibName: String
    switch layout {
    case .gamecube: nibName = "TCGameCubePad"
    case .wiiRemote: nibName = "TCWiiPad"
    case .wiiClassic: nibName = "TCClassicWiiPad"
    case .wiiSideways: nibName = "TCSidewaysWiiPad"
    case .appleVirtual, .pointerOnly:
      assertionFailure("\(layout.rawValue) has no nib")
      return
    }

    let nib = UINib(nibName: nibName, bundle: .main)
    guard let loaded = nib.instantiate(withOwner: nil, options: nil).first as? UIView else { return }
    loaded.frame = view.bounds
    loaded.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(loaded)

    // If Wii pad, set initial IR mode to match settings
    if let wii = loaded as? TCWiiPad {
      let mode = PointerModeController.shared.mode.rawValue
      wii.mode = TCWiiTouchIRMode(rawValue: mode) ?? .gyro
      // The toolbar's Pointer menu changes the mode while this pad is up. Without this the pad
      // stayed in the mode it loaded with, and a switch to a touch mode sent no pointer at all.
      pointerModeObserver = NotificationCenter.default.addObserver(forName: .DOLPointerModeDidChange, object: nil, queue: .main) { [weak wii] _ in
        MainActor.assumeIsolated {
          guard let mode = TCWiiTouchIRMode(rawValue: PointerModeController.shared.mode.rawValue) else { return }
          wii?.setTouchIRMode(mode)
        }
      }
    }
  }

  private var pointerModeObserver: NSObjectProtocol?

  deinit {
    if let pointerModeObserver { NotificationCenter.default.removeObserver(pointerModeObserver) }
  }
}

// MARK: - Touch Area Overlay

private struct TouchAreaOverlay: View {
  /// The layout the size is kept for (`DSUControllerLayout` raw value).
  let layout: String
  /// Resizing is a mode of its own (Remote Options, Resize Touch Area). Only then are the strips
  /// on the area's edges there to take a touch; in play every touch on the area is the game's.
  @Binding var isResizing: Bool

  private static let handleThickness: CGFloat = 28
  private static let gripLength: CGFloat = 44

  @AppStorage(DSUTouchAreaSizes.storageKey) private var storage = ""
  /// The edge being dragged and how far. Gesture state, so a drag the system cancels (a call, an
  /// alert, the app going away) leaves nothing behind: the area is back at its stored size.
  @GestureState private var activeDrag: ActiveDrag?

  private struct ActiveDrag: Equatable {
    let edge: DSUTouchAreaGeometry.Edge
    let travel: CGFloat
  }

  var body: some View {
    GeometryReader { geometry in
      let container = geometry.size
      let isLandscape = DSUTouchAreaGeometry.isLandscape(container)
      let stored = DSUTouchAreaSizes(storage: storage).size(layout: layout, landscape: isLandscape)
      let storedSize = DSUTouchAreaGeometry.size(stored: stored, in: container)
      let size = activeDrag.map {
        DSUTouchAreaGeometry.resized(storedSize, dragging: $0.edge, by: $0.travel, in: container)
      } ?? storedSize
      let alignment: Alignment = isLandscape ? .center : .top
      let topPadding: CGFloat = isLandscape ? 0 : DSUTouchAreaGeometry.portraitTopInset
      let areaWidth = size.width
      let touchAreaHeight = size.height

      ZStack {
        // Obvious, high-contrast touch area box
        RoundedRectangle(cornerRadius: ICubeDesign.Radius.small.rawValue)
          .fill(Color.black.opacity(0.25))
          .overlay(
            RoundedRectangle(cornerRadius: ICubeDesign.Radius.small.rawValue)
              .stroke(Color(.dolphinTint), lineWidth: 3)
              .overlay(
                ZStack {
                  // Crosshair guides
                  Path { p in
                    p.move(to: CGPoint(x: areaWidth / 2, y: 0))
                    p.addLine(to: CGPoint(x: areaWidth / 2, y: touchAreaHeight))
                    p.move(to: CGPoint(x: 0, y: touchAreaHeight / 2))
                    p.addLine(to: CGPoint(x: areaWidth, y: touchAreaHeight / 2))
                  }
                  .stroke(Color(.dolphinTint).opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))

                  // Title badge
                  Text(L("Touch Area"))
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.6))
                    .foregroundColor(.white)
                    .clipShape(Capsule())
                    .position(x: areaWidth / 2, y: 16)
                }
              )
          )
          .shadow(color: .black.opacity(0.6), radius: 8, x: 0, y: 2)

        // Multi-touch capture layer (supports 2 touches). Nothing is sent while resizing.
        TouchPadCapture()
          .allowsHitTesting(!isResizing)

        if isResizing {
          resizeHandle(.trailing, size: size, base: storedSize, container: container)
          resizeHandle(.bottom, size: size, base: storedSize, container: container)
          Button(L("Done")) { isResizing = false }
            .buttonStyle(.borderedProminent)
        }
      }
      .onDisappear { isResizing = false }
      .frame(width: areaWidth, height: touchAreaHeight)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
      .padding(.top, topPadding)
    }
  }

  /// `size` is the area as drawn now, `base` the stored size a drag is measured from.
  private func resizeHandle(_ edge: DSUTouchAreaGeometry.Edge, size: CGSize, base: CGSize,
                            container: CGSize) -> some View {
    let isTrailing = edge == .trailing
    let thickness = Self.handleThickness
    return Color.clear
      .contentShape(Rectangle())
      .overlay(
        Capsule()
          .fill(Color(.dolphinTint))
          .frame(width: isTrailing ? 5 : Self.gripLength, height: isTrailing ? Self.gripLength : 5)
      )
      .frame(width: isTrailing ? thickness : size.width - thickness, height: isTrailing ? size.height - thickness : thickness)
      .position(x: isTrailing ? size.width - thickness / 2 : size.width / 2,
                y: isTrailing ? size.height / 2 : size.height - thickness / 2)
      .gesture(
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
          .updating($activeDrag) { drag, state, _ in
            state = ActiveDrag(edge: edge, travel: isTrailing ? drag.translation.width : drag.translation.height)
          }
          .onEnded { drag in
            let travel = isTrailing ? drag.translation.width : drag.translation.height
            let final = DSUTouchAreaGeometry.resized(base, dragging: edge, by: travel, in: container)
            var sizes = DSUTouchAreaSizes(storage: storage)
            sizes.set(DSUTouchAreaGeometry.fraction(of: final, in: container), layout: layout,
                      landscape: DSUTouchAreaGeometry.isLandscape(container))
            storage = sizes.storage
          }
      )
      .accessibilityLabel(isTrailing ? L("Touch area right edge") : L("Touch area bottom edge"))
      .accessibilityHint(L("Drag to resize the touch area"))
  }
}

// UIViewRepresentable that captures up to two simultaneous touches and forwards to DSU
private struct TouchPadCapture: UIViewRepresentable {
  func makeUIView(context: Context) -> TouchPadCaptureView {
    let v = TouchPadCaptureView()
    v.isMultipleTouchEnabled = true
    v.backgroundColor = .clear
    return v
  }

  func updateUIView(_ uiView: TouchPadCaptureView, context: Context) {}
}

private final class TouchPadCaptureView: UIView {
  private var touchToId: [UITouch: Int] = [:]

  override init(frame: CGRect) {
    super.init(frame: frame)
    isMultipleTouchEnabled = true
  }

  required init?(coder: NSCoder) { super.init(coder: coder)
    isMultipleTouchEnabled = true
  }

  private func assignId(for touch: UITouch) -> Int? {
    if let id = touchToId[touch] { return id }
    // Assign lowest free id 0 or 1
    let used = Set(touchToId.values)
    if !used.contains(0) { touchToId[touch] = 0
      return 0
    }
    if !used.contains(1) { touchToId[touch] = 1
      return 1
    }
    return nil
  }

  private func dsuXY(for point: CGPoint) -> (Int, Int) {
    let w = max(bounds.width, 1)
    let h = max(bounds.height, 1)
    let x = Int((point.x / w) * 1920.0)
    let y = Int((point.y / h) * 1080.0)
    return (x, y)
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    for t in touches {
      guard let id = assignId(for: t) else { continue }
      let p = t.location(in: self)
      let (x, y) = dsuXY(for: p)
      DSUServerBridge.setTouchPoint(id, controller: 0, active: true, x: x, y: y)
    }
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    for t in touches {
      guard let id = touchToId[t] else { continue }
      let p = t.location(in: self)
      let (x, y) = dsuXY(for: p)
      DSUServerBridge.setTouchPoint(id, controller: 0, active: true, x: x, y: y)
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    endTouches(touches)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    endTouches(touches)
  }

  private func endTouches(_ touches: Set<UITouch>) {
    for t in touches {
      if let id = touchToId.removeValue(forKey: t) {
        DSUServerBridge.setTouchPoint(id, controller: 0, active: false, x: 0, y: 0)
      }
    }
  }
}

// MARK: - Tooltip Support

/// Overlay that displays the active tooltip
private struct TooltipOverlay: View {
  let text: String

  var body: some View {
    VStack {
      Spacer()
      HStack {
        Spacer()
        Text(text)
          .font(.caption)
          .foregroundColor(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .background(Color.black.opacity(0.8))
          .clipShape(RoundedRectangle(cornerRadius: 8))
          .shadow(radius: 4)
        Spacer()
      }
      .padding(.bottom, 100) // Above the controls
    }
    .allowsHitTesting(false)
    .transition(.opacity.combined(with: .scale(scale: 0.9)))
    .animation(.easeInOut(duration: 0.2), value: text)
  }
}

/// ViewModifier that shows tooltips on tap when enabled
private struct TooltipModifier: ViewModifier {
  let text: String
  let showTooltips: Bool
  @Binding var activeTooltip: String?
  @Binding var tooltipTimer: Timer?

  func body(content: Content) -> some View {
    content
      .onTapGesture {
        guard showTooltips else { return }

        // Cancel existing timer
        tooltipTimer?.invalidate()

        // Show tooltip
        activeTooltip = text

        // Auto-hide after 3 seconds
        tooltipTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { _ in
          activeTooltip = nil
        }
      }
      .onLongPressGesture(minimumDuration: 0.5) {
        // Always show tooltip on long press, regardless of toggle
        tooltipTimer?.invalidate()
        activeTooltip = text

        tooltipTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { _ in
          activeTooltip = nil
        }
      }
  }
}

#endif
