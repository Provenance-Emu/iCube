// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SwiftUI
import UIKit

/// The phone remote screen's Pointer only layout: the whole screen aims the Wii pointer, with A
/// and B along one edge (the bottom in portrait, the trailing side in landscape).
struct DSUPointerOnlyPad: UIViewRepresentable {
  func makeUIView(context: Context) -> DSUPointerOnlyPadView {
    DSUPointerOnlyPadView()
  }

  func updateUIView(_ uiView: DSUPointerOnlyPadView, context: Context) {}

  static func dismantleUIView(_ uiView: DSUPointerOnlyPadView, coordinator: ()) {
    uiView.releaseEverything()
  }
}

/// UIKit, not SwiftUI gestures: a finger aiming on the surface and a thumb on A or B are separate
/// touches that must each keep working while the other is down.
final class DSUPointerOnlyPadView: UIView {
  private static let controller = 0
  private static let buttonLength: CGFloat = 88
  private static let buttonSpacing: CGFloat = 16
  private static let edgeMargin: CGFloat = 20

  private var tracker = PointerSurfaceTracker()
  /// The one finger that aims; others on the surface are ignored until it lifts.
  private var aimingTouch: UITouch?
  private let buttonA = PointerOnlyButton(title: "A", button: .wiiButtonA)
  private let buttonB = PointerOnlyButton(title: "B", button: .wiiButtonB)
  private var observers: [NSObjectProtocol] = []

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isMultipleTouchEnabled = true
    addSubview(buttonB)
    addSubview(buttonA)
    tracker.style = Self.currentStyle()

    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: .DOLPointerModeDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.styleChanged() }
    })
    observers.append(center.addObserver(forName: .DOLRecenterPointer, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.recenter() }
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  /// A and B released and the pointer left where it is, for when the layout goes away.
  func releaseEverything() {
    buttonA.letGo()
    buttonB.letGo()
    aimingTouch = nil
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let area = bounds.inset(by: safeAreaInsets).insetBy(dx: Self.edgeMargin, dy: Self.edgeMargin)
    let length = Self.buttonLength
    if bounds.width > bounds.height {
      // Trailing edge, B (the trigger) under A.
      let x = area.maxX - length
      let top = area.midY - length - Self.buttonSpacing / 2
      buttonA.frame = CGRect(x: x, y: top, width: length, height: length)
      buttonB.frame = CGRect(x: x, y: top + length + Self.buttonSpacing, width: length, height: length)
    } else {
      // Bottom edge, B on the left and A on the right.
      let y = area.maxY - length
      let left = area.midX - length - Self.buttonSpacing / 2
      buttonB.frame = CGRect(x: left, y: y, width: length, height: length)
      buttonA.frame = CGRect(x: left + length + Self.buttonSpacing, y: y, width: length, height: length)
    }
  }

  // MARK: Pointer

  private static func currentStyle() -> PointerSurfaceTracker.Style {
    switch PointerModeController.shared.mode {
    case .gyro: return .gyro
    case .touchFollow: return .follow
    case .touchDrag: return .drag
    }
  }

  private func styleChanged() {
    tracker.style = Self.currentStyle()
    recenter()
  }

  private func recenter() {
    tracker.recenter()
    aimingTouch = nil
    send(.center)
  }

  /// Writes the same value to both members of each IR pair, as the Wii pad does
  /// (`TCDeviceMotion.irCursorWrites`); the DSU server sends it on as touch point 0. In Gyro the
  /// device's motion owns the pointer and nothing is written here.
  private func send(_ position: PointerSurfaceTracker.Position) {
    guard tracker.style != .gyro else { return }
    let values = [position.y, position.y, position.x, position.x]
    for (offset, value) in values.enumerated() {
      TCManagerInterface.setAxisValueFor(TCButtonType.wiiInfraredUp.rawValue + offset, controller: Self.controller,
                                         value: Float(value))
    }
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard aimingTouch == nil, let touch = touches.first else { return }
    aimingTouch = touch
    if let position = tracker.began(at: touch.location(in: self), in: bounds.size) { send(position) }
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard let touch = aimingTouch, touches.contains(touch) else { return }
    if let position = tracker.moved(to: touch.location(in: self), in: bounds.size) { send(position) }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    endAiming(touches)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    endAiming(touches)
  }

  private func endAiming(_ touches: Set<UITouch>) {
    guard let touch = aimingTouch, touches.contains(touch) else { return }
    if let position = tracker.ended(at: touch.location(in: self), in: bounds.size) { send(position) }
    aimingTouch = nil
  }
}

/// A round button that holds its Wii button down for as long as a finger is on it.
private final class PointerOnlyButton: UIControl {
  private static let controller = 0
  /// How long a VoiceOver activation holds the button, long enough for a game to read it.
  private static let activationHold: TimeInterval = 0.15
  private let button: TCButtonType
  private let label = UILabel()
  private var isDown = false

  init(title: String, button: TCButtonType) {
    self.button = button
    super.init(frame: .zero)
    label.text = title
    label.font = .systemFont(ofSize: 34, weight: .bold)
    label.textColor = .white
    label.textAlignment = .center
    addSubview(label)
    layer.borderColor = UIColor.white.withAlphaComponent(0.7).cgColor
    layer.borderWidth = 2
    isAccessibilityElement = true
    accessibilityLabel = title
    accessibilityTraits = .button
    setDown(false)
    addTarget(self, action: #selector(press), for: .touchDown)
    addTarget(self, action: #selector(letGo), for: [.touchUpInside, .touchUpOutside, .touchCancel])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = bounds
    layer.cornerRadius = min(bounds.width, bounds.height) / 2
  }

  @objc private func press() { setDown(true) }

  /// Not `release`: that selector is the Objective-C runtime's own.
  @objc func letGo() { setDown(false) }

  /// VoiceOver's double tap: a short press, since it sends no touch down and up.
  override func accessibilityActivate() -> Bool {
    setDown(true)
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.activationHold) { [weak self] in self?.setDown(false) }
    return true
  }

  private func setDown(_ down: Bool) {
    backgroundColor = UIColor.white.withAlphaComponent(down ? 0.45 : 0.15)
    guard down != isDown else { return }
    isDown = down
    TCManagerInterface.setButtonStateFor(button.rawValue, controller: Self.controller, state: down)
  }
}
#endif
