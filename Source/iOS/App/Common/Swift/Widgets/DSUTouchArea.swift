// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// The size of the phone remote screen's touch area: what it is by default, and how dragging one
/// of its edges changes it. The area is centred left to right; it sits at the top in portrait and
/// in the middle in landscape.
enum DSUTouchAreaGeometry {
  enum Edge {
    case trailing, bottom
  }

  /// The space above the area in portrait, clear of the status line.
  static let portraitTopInset: CGFloat = 60
  static let minimumSize = CGSize(width: 140, height: 90)
  private static let portraitHeight: CGFloat = 180
  private static let landscapeHeight: CGFloat = 150
  private static let landscapeAspect: CGFloat = 16.0 / 9.0

  static func isLandscape(_ container: CGSize) -> Bool {
    container.width > container.height
  }

  /// The size before the user has resized it: full width in portrait, a 16:9 box in landscape.
  static func defaultSize(in container: CGSize) -> CGSize {
    let size = isLandscape(container)
      ? CGSize(width: landscapeHeight * landscapeAspect, height: landscapeHeight)
      : CGSize(width: container.width, height: portraitHeight)
    return clamped(size, in: container)
  }

  /// The largest area that fits: the whole width, and the height below the portrait inset.
  static func maximumSize(in container: CGSize) -> CGSize {
    let inset = isLandscape(container) ? 0 : portraitTopInset
    return CGSize(width: max(container.width, 1), height: max(container.height - inset, 1))
  }

  static func clamped(_ size: CGSize, in container: CGSize) -> CGSize {
    let most = maximumSize(in: container)
    return CGSize(width: min(max(size.width, min(minimumSize.width, most.width)), most.width),
                  height: min(max(size.height, min(minimumSize.height, most.height)), most.height))
  }

  /// The stored size in points, or the default when nothing is stored.
  static func size(stored: DSUTouchAreaFraction?, in container: CGSize) -> CGSize {
    guard let stored else { return defaultSize(in: container) }
    return clamped(CGSize(width: stored.width * container.width, height: stored.height * container.height),
                   in: container)
  }

  /// `size` after its `edge` was dragged by `translation` points (positive is right or down).
  /// The area stays centred, so a side it is centred on grows at both ends.
  static func resized(_ size: CGSize, dragging edge: Edge, by translation: CGFloat, in container: CGSize) -> CGSize {
    var result = size
    switch edge {
    case .trailing:
      result.width += translation * 2
    case .bottom:
      result.height += isLandscape(container) ? translation * 2 : translation
    }
    return clamped(result, in: container)
  }

  static func fraction(of size: CGSize, in container: CGSize) -> DSUTouchAreaFraction {
    DSUTouchAreaFraction(width: size.width / max(container.width, 1), height: size.height / max(container.height, 1))
  }
}

/// A touch area size as fractions of the screen, so it holds on another device size.
struct DSUTouchAreaFraction: Equatable {
  var width: Double
  var height: Double
}

/// The touch area sizes the user set, per layout and orientation. Stored as one JSON string, so a
/// view can watch it with `@AppStorage`.
struct DSUTouchAreaSizes: Equatable {
  static let storageKey = "dsu_touch_area_sizes"

  private var sizes: [String: [Double]] = [:]

  init() {}

  init(storage: String) {
    let decoded = try? JSONDecoder().decode([String: [Double]].self, from: Data(storage.utf8))
    sizes = decoded ?? [:]
  }

  var storage: String {
    guard !sizes.isEmpty, let data = try? JSONEncoder().encode(sizes) else { return "" }
    return String(bytes: data, encoding: .utf8) ?? ""
  }

  private static func key(layout: String, landscape: Bool) -> String {
    "\(layout).\(landscape ? "landscape" : "portrait")"
  }

  func size(layout: String, landscape: Bool) -> DSUTouchAreaFraction? {
    guard let pair = sizes[Self.key(layout: layout, landscape: landscape)], pair.count == 2,
          pair.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
    return DSUTouchAreaFraction(width: pair[0], height: pair[1])
  }

  mutating func set(_ size: DSUTouchAreaFraction, layout: String, landscape: Bool) {
    sizes[Self.key(layout: layout, landscape: landscape)] = [size.width, size.height]
  }

  /// Whether the user resized `layout`'s area in either orientation.
  func hasSize(layout: String) -> Bool {
    size(layout: layout, landscape: false) != nil || size(layout: layout, landscape: true) != nil
  }

  /// Back to the default size in both orientations.
  mutating func reset(layout: String) {
    sizes[Self.key(layout: layout, landscape: false)] = nil
    sizes[Self.key(layout: layout, landscape: true)] = nil
  }
}

/// Turns touches on the Pointer only layout's surface into the Wii pointer position, -1...1 on
/// each axis with (0, 0) the middle of the screen. Follow puts the pointer under the finger; Drag
/// moves it by the finger's travel and leaves it there on release; in Gyro the surface does nothing.
struct PointerSurfaceTracker {
  enum Style {
    case gyro, follow, drag
  }

  struct Position: Equatable {
    var x: Double
    var y: Double

    static let center = Position(x: 0, y: 0)
  }

  var style: Style = .follow
  /// Where the pointer rests between drags.
  private(set) var resting = Position.center
  private var dragStart: CGPoint?

  /// A finger went down at `point` on a surface of `size`. The position to send, if any.
  mutating func began(at point: CGPoint, in size: CGSize) -> Position? {
    switch style {
    case .gyro:
      return nil
    case .follow:
      return Self.position(of: point, in: size)
    case .drag:
      dragStart = point
      return nil
    }
  }

  mutating func moved(to point: CGPoint, in size: CGSize) -> Position? {
    switch style {
    case .gyro:
      return nil
    case .follow:
      return Self.position(of: point, in: size)
    case .drag:
      return dragged(to: point, in: size)
    }
  }

  /// The finger lifted at `point`: a drag keeps the pointer where it ended. The position to send,
  /// if any, so what the receiver last saw is where the next drag starts.
  @discardableResult
  mutating func ended(at point: CGPoint, in size: CGSize) -> Position? {
    defer { dragStart = nil }
    switch style {
    case .gyro:
      return nil
    case .follow:
      return Self.position(of: point, in: size)
    case .drag:
      guard let position = dragged(to: point, in: size) else { return nil }
      resting = position
      return position
    }
  }

  /// Back to the middle, for a recenter or a change of style.
  mutating func recenter() {
    resting = .center
    dragStart = nil
  }

  private func dragged(to point: CGPoint, in size: CGSize) -> Position? {
    guard let dragStart else { return nil }
    let halfWidth = max(Double(size.width) / 2, 1)
    let halfHeight = max(Double(size.height) / 2, 1)
    return Position(x: Self.unit(resting.x + Double(point.x - dragStart.x) / halfWidth),
                    y: Self.unit(resting.y + Double(point.y - dragStart.y) / halfHeight))
  }

  private static func position(of point: CGPoint, in size: CGSize) -> Position {
    let halfWidth = max(Double(size.width) / 2, 1)
    let halfHeight = max(Double(size.height) / 2, 1)
    return Position(x: unit((Double(point.x) - halfWidth) / halfWidth), y: unit((Double(point.y) - halfHeight) / halfHeight))
  }

  private static func unit(_ value: Double) -> Double {
    min(max(value, -1), 1)
  }
}
