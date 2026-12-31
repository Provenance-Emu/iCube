// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SkinKit2Core
import SwiftUI

struct GameCubeTriggerTarget: Identifiable {
  let id: String
  let axis: Int
  let frame: CGRect
  var artwork: CGRect?
  var acceptsPoint: ((CGPoint) -> Bool)?

  static func isTrigger(_ axis: Int) -> Bool {
    axis == TouchOverlayButtonID.gcTriggerL || axis == TouchOverlayButtonID.gcTriggerR
  }

  private static func axis(for node: Skin2Node) -> Int? {
    guard node.type == .control, node.kind == .trigger,
          case .control(.axisButton(let axis))? = SkinInputMap.action(for: node.inputNames, padKind: .gameCube),
          isTrigger(axis) else { return nil }
    return axis
  }

  /// SkinKit's full-canvas UIKit hit tester must not claim a shoulder handled
  /// by our pressure surface. Keep the layout nodes so neighboring controls
  /// and saved edits resolve in the same positions.
  static func canvasWithoutTriggers(_ document: Skin2Document) -> Skin2Document {
    func replace(in node: inout Skin2Node) {
      if axis(for: node) != nil {
        node.type = .group
        node.children = []
        return
      }
      for index in node.children.indices { replace(in: &node.children[index]) }
    }
    var canvas = document
    replace(in: &canvas.root)
    return canvas
  }

  static func targets(in resolution: Skin2Resolution) -> [Self] {
    resolution.controls.compactMap { control in
      guard let rect = control.hitFrame, let axis = axis(for: control.node) else { return nil }
      return Self(id: control.pointer, axis: axis,
                  frame: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height))
    }
  }
}

/// A skin can bind the same trigger to multiple buttons, including combos.
/// The cluster already combines digital holds, so it contributes one source.
final class TriggerPressure {
  enum Source: Hashable {
    case cluster
    case surface(String)
  }

  private var holds: [Int: [Source: Double]] = [:]

  func send(_ value: Double, from source: Source, axis: Int, device: Int) {
    holds[axis, default: [:]][source] = value > 0 ? value : nil
    let travel = holds[axis]?.values.max() ?? 0
    // Bypass stick gain and smoothing to keep partial travel and releases exact.
    TCManagerInterface.setAxisValueFor(axis, controller: device, value: Float(travel), digital: true)
  }
}

/// The same zones sit over resolved controls in edited default layouts and imported skins.
/// Leave the native multi-touch path (including pressure-sensitive hardware) alone in Normal.
struct GameCubeTriggerLayer: View {
  let deviceId: Int
  var sharedPressure: TriggerPressure?
  var artworkOpacity = 1.0
  @State private var localPressure = TriggerPressure()
  let targets: () -> [GameCubeTriggerTarget]
  @AppStorage(GameCubeTriggers.modeKey) private var mode = TriggerTouchMode.normal
  @State private var calibration = GameCubeTriggers()

  var body: some View {
    if mode != .normal {
      ForEach(targets()) { target in
        GameCubeTriggerSurface(label: target.axis == TouchOverlayButtonID.gcTriggerL ? "L" : "R",
                               mode: mode, calibration: calibration, artworkOpacity: artworkOpacity, artwork: target.artwork,
                               acceptsPoint: target.acceptsPoint) { value in
          (sharedPressure ?? localPressure).send(value, from: .surface(target.id), axis: target.axis, device: deviceId)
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
  var artworkOpacity = 1.0
  var artwork: CGRect?
  var acceptsPoint: ((CGPoint) -> Bool)?
  let write: (Double) -> Void
  @AppStorage(GameCubeTriggers.softKey) private var soft = 55.0
  @AppStorage(GameCubeTriggers.zoneKey) private var zone = 50.0
  @State private var contacts = TriggerContacts()
  @State private var pressure = 0.0

  var body: some View {
    GeometryReader { geo in
      let art = artwork ?? CGRect(origin: .zero, size: geo.size)
      let width = max(1, art.width)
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
      .frame(width: art.width, height: art.height)
      .font(.headline.bold()).foregroundStyle(.white)
      .clipShape(Capsule())
      .opacity(artworkOpacity)
      .position(x: art.midX, y: art.midY)
      .allowsHitTesting(false)
      TouchOverlaySurface(onTouches: { phase, touches in
        update(contacts.apply(phase, touches: touches, size: art.size, mode: mode,
                              calibration: calibration, soft: soft, zone: zone, originX: art.minX))
      }, gameplayHitTest: { _ in isGameplay }, acceptsPoint: acceptsPoint)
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
                      soft: Double, zone: Double, originX: CGFloat = 0) -> Double {
    for touch in touches {
      switch phase {
      case .ended, .cancelled:
        held[touch.id] = nil
      case .began, .moved:
        guard phase == .began || held[touch.id] != nil else { continue }
        let start = held[touch.id]?.startY ?? touch.location.y
        let travel = calibration.travel(mode: mode, softPercent: soft, zone: zone,
                                        position: (touch.location.x - originX) / max(1, size.width),
                                        inwardDrag: (touch.location.y - start) / max(1, size.height))
        held[touch.id] = (start, travel)
      }
    }
    return held.values.map(\.travel).max() ?? 0
  }
}
#endif
