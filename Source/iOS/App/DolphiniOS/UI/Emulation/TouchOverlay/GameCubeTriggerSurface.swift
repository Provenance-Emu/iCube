// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SkinKit2Core
import SwiftUI

struct GameCubeTriggerTarget: Identifiable {
  let id: String
  let axis: Int
  let frame: CGRect

  static func isTrigger(_ axis: Int) -> Bool {
    axis == TouchOverlayButtonID.gcTriggerL || axis == TouchOverlayButtonID.gcTriggerR
  }

  static func targets(in resolution: Skin2Resolution) -> [Self] {
    resolution.controls.compactMap { control in
      guard control.node.kind == .trigger, let rect = control.hitFrame,
            case .control(.axisButton(let axis))? = SkinInputMap.action(
              for: control.node.inputNames, padKind: .gameCube), isTrigger(axis) else { return nil }
      return Self(id: control.pointer, axis: axis,
                  frame: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height))
    }
  }
}

/// The same zones sit over resolved controls in edited default layouts and imported skins.
/// Leave the native multi-touch path (including pressure-sensitive hardware) alone in Normal.
struct GameCubeTriggerLayer: View {
  let deviceId: Int
  let targets: () -> [GameCubeTriggerTarget]
  @AppStorage(GameCubeTriggers.modeKey) private var mode = TriggerTouchMode.normal
  @State private var calibration = GameCubeTriggers()

  var body: some View {
    if mode != .normal {
      ForEach(targets()) { target in
        GameCubeTriggerSurface(label: target.axis == TouchOverlayButtonID.gcTriggerL ? "L" : "R",
                               mode: mode, calibration: calibration) { value in
          // Already calibrated for MixedTriggers. Bypass the stick gain and EMA,
          // which could turn a soft press into a click or leave a release nonzero.
          TCManagerInterface.setAxisValueFor(target.axis, controller: deviceId, value: Float(value), digital: true)
        }
        .frame(width: target.frame.width, height: target.frame.height)
        .position(x: target.frame.midX, y: target.frame.midY)
        .id([target.frame.minX, target.frame.minY, target.frame.width, target.frame.height])
      }
      .onAppear(perform: reload)
      .onReceive(NotificationCenter.default.publisher(for: DualSenseTriggers.changed)) { _ in reload() }
      .onReceive(NotificationCenter.default.publisher(for: ControllerManager.assignmentsChanged)) { _ in reload() }
    }
  }

  private func reload() {
    if let slot = ControllerManager.shared.touchscreenSlot(system: .gamecube) {
      calibration = .read(port: slot + 1)
    }
  }
}

struct GameCubeTriggerSurface: View {
  let label: String
  let mode: TriggerTouchMode
  let calibration: GameCubeTriggers
  var isGameplay = true
  let write: (Double) -> Void
  @AppStorage(GameCubeTriggers.softKey) private var soft = 55.0
  @AppStorage(GameCubeTriggers.zoneKey) private var zone = 50.0
  @State private var contacts = TriggerContacts()
  @State private var pressure = 0.0

  var body: some View {
    GeometryReader { geo in
      let width = max(1, geo.size.width)
      ZStack(alignment: .leading) {
        Capsule().fill(.black.opacity(0.62))
        Capsule().fill(pressure >= calibration.click ? Color.orange : Color.cyan)
          .frame(width: width * pressure).opacity(0.65)
        if mode == .split {
          HStack(spacing: 0) {
            Text("½").frame(width: width * zone / 100)
            Divider().overlay(.white)
            Text(label).frame(maxWidth: .infinity)
          }
        } else {
          Text(mode == .slide ? label + " ↓" : label).frame(maxWidth: .infinity)
        }
      }
      .frame(width: geo.size.width, height: geo.size.height)
      .font(.headline.bold()).foregroundStyle(.white)
      .clipShape(Capsule())
      .contentShape(Rectangle())
      .overlay {
        TouchOverlaySurface(onTouches: { phase, touches in
          update(contacts.apply(phase, touches: touches, size: geo.size, mode: mode,
                                calibration: calibration, soft: soft, zone: zone))
        }, gameplayHitTest: { _ in isGameplay })
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in release() }
    .onChange(of: mode) { _, _ in release() }
    .onDisappear(perform: release)
  }

  private func release() {
    contacts = TriggerContacts()
    update(0)
  }

  private func update(_ value: Double) {
    guard value != pressure else { return }
    if value > 0, pressure == 0 || (pressure < calibration.click && value >= calibration.click) {
      TouchOverlayHaptics.play(.press)
    }
    pressure = value
    write(value)
  }
}

/// A second finger can click while the first holds half travel. Lifting it
/// restores the partial press without pulsing the axis through zero.
struct TriggerContacts {
  private var held: [ObjectIdentifier: (startY: CGFloat, travel: Double)] = [:]

  mutating func apply(_ phase: TouchOverlaySurface.Phase, touches: [TouchOverlaySurface.Touch],
                      size: CGSize, mode: TriggerTouchMode, calibration: GameCubeTriggers,
                      soft: Double, zone: Double) -> Double {
    for touch in touches {
      switch phase {
      case .ended, .cancelled:
        held[touch.id] = nil
      case .began, .moved:
        guard phase == .began || held[touch.id] != nil else { continue }
        let start = held[touch.id]?.startY ?? touch.location.y
        let travel = calibration.travel(mode: mode, softPercent: soft, zone: zone,
                                        position: touch.location.x / max(1, size.width),
                                        inwardDrag: (touch.location.y - start) / max(1, size.height))
        held[touch.id] = (start, travel)
      }
    }
    return held.values.map(\.travel).max() ?? 0
  }
}
#endif
