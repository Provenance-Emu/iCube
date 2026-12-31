// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import CoreGraphics
import Foundation

/// The pure half of the skin overlay: given a laid-out skin, turns touch points into the items they
/// press and the presses into writes for the touchscreen pad, using the same helpers the Swift-drawn
/// overlay uses (`TouchOverlayHitTester`, `TouchOverlayInput`). `SkinOverlayView` only forwards touches
/// here and the results to `TCManagerInterface`.
struct SkinOverlayInput {
  typealias LayoutItem = (item: SkinItem, drawFrame: CGRect, hitFrame: CGRect)
  typealias Direction = TouchOverlayHitTester.DPadDirection

  /// One thing a finger is on: a button item, or one direction of a d-pad item. A d-pad contributes
  /// one hit per engaged direction (two for a diagonal).
  enum Hit: Hashable {
    case item(Int)
    case direction(item: Int, Direction)

    /// The skin item the hit belongs to.
    var itemIndex: Int {
      switch self {
      case .item(let index), .direction(let index, _): return index
      }
    }
  }

  /// Whether going from `previous` to `now` presses an item that was not held: a button, or a d-pad
  /// with no direction held. Rolling a held d-pad to another direction, or a release, does not, so the
  /// press haptic plays once per item like the Swift-drawn overlay's (`TouchHapticRules`).
  static func pressesNewItem(from previous: Set<Hit>, to now: Set<Hit>) -> Bool {
    TouchHapticRules.pressesSomethingNew(previous: Set(previous.map(\.itemIndex)), now: Set(now.map(\.itemIndex)))
  }

  enum Channel: Int, Hashable {
    /// `TCManagerInterface.setButtonStateFor`.
    case button
    /// `TCManagerInterface.setAxisValueFor`, 1.0 down / 0.0 up (an analog trigger).
    case axis
  }

  struct Write: Equatable {
    let channel: Channel
    let id: Int
    let pressed: Bool

    /// The value an axis write carries.
    var axisValue: Float { pressed ? Self.axisDown : Self.axisUp }

    private static let axisDown: Float = 1
    private static let axisUp: Float = 0
  }

  /// What an item does on the current pad. Items whose inputs the pad does not know resolve to nothing.
  private enum Control {
    case buttons(kinds: [TouchOverlayControlKind], actions: [SkinAction])
    case dpad(baseId: Int)
    case stick(baseId: Int)
  }

  /// A thumbstick item, in the coordinates of its own `hitFrame` (where the stick's touch surface sits).
  struct Stick: Equatable {
    let itemIndex: Int
    let baseId: Int
    let drawFrame: CGRect
    let hitFrame: CGRect
    /// The knob image's file name and its size on screen, if the skin gives them.
    let knobName: String?
    let thumbSize: CGSize?

    /// Centre of the art, in `hitFrame`-local coordinates.
    var center: CGPoint { CGPoint(x: drawFrame.midX - hitFrame.minX, y: drawFrame.midY - hitFrame.minY) }

    /// How far the knob's centre may move: until it touches the art's edge, or a third of the width
    /// (the xib stick's travel) when the skin has no knob image.
    var travel: CGFloat {
      let shortSide = min(drawFrame.width, drawFrame.height)
      if let thumbSize {
        let room = (shortSide - max(thumbSize.width, thumbSize.height)) / 2
        if room > 0 { return room }
      }
      return shortSide * TouchOverlayInput.stickTravelFraction
    }

    /// `touch` is in `hitFrame`-local coordinates; nil is a release (centred).
    func axes(touch: CGPoint?) -> (x: CGFloat, y: CGFloat) {
      guard let touch else { return (0, 0) }
      return TouchOverlayInput.stickAxes(touch: touch, center: center, maxDistance: travel)
    }

    func writes(touch: CGPoint?) -> [(id: Int, value: Float)] {
      let axes = axes(touch: touch)
      return TouchOverlayInput.stickWrites(x: axes.x, y: axes.y, baseId: baseId)
    }

    func knobOffset(touch: CGPoint?) -> CGSize {
      let axes = axes(touch: touch)
      return CGSize(width: axes.x * travel, height: axes.y * travel)
    }
  }

  private let items: [LayoutItem]
  private let controls: [Control?]
  private let padKind: TouchOverlayPadKind
  private let pointerArea: CGRect
  let sticks: [Stick]

  /// `gameType` is the skin's: a NES or SNES skin maps its buttons through that system's table for `padKind`.
  /// `remap` is the player's NES/SNES button remap, read once per layout rather than once per button.
  init(layout: SkinLayout, padKind: TouchOverlayPadKind, gameType: SkinGameType? = nil, remap: SkinVirtualConsoleRemap = .current) {
    self.padKind = padKind
    pointerArea = layout.gameRect.flatMap { $0.isEmpty ? nil : $0 } ?? layout.skinRect
    items = layout.items
    controls = layout.items.map { Self.resolve($0.item, padKind: padKind, gameType: gameType, remap: remap) }
    sticks = zip(layout.items, controls).enumerated().compactMap { index, pair in
      guard case .stick(let baseId)? = pair.1 else { return nil }
      let entry = pair.0
      let scale = entry.item.frame.width > 0 ? entry.drawFrame.width / entry.item.frame.width : 1
      let thumbSize = entry.item.thumbstick.map { CGSize(width: $0.width * scale, height: $0.height * scale) }
      return Stick(itemIndex: index, baseId: baseId, drawFrame: entry.drawFrame, hitFrame: entry.hitFrame,
                   knobName: entry.item.thumbstick?.name, thumbSize: thumbSize)
    }
  }

  // Only single-purpose L/R controls. Preserve macros and menu actions.
  private func triggerAxis(at index: Int) -> Int? {
    guard padKind == .gameCube,
          case .buttons(let kinds, let actions)? = controls[index], actions.isEmpty,
          kinds.count == 1, case .axisButton(let axis) = kinds[0],
          GameCubeTriggerTarget.isTrigger(axis) else { return nil }
    return axis
  }

  var triggerTargets: [GameCubeTriggerTarget] {
    controls.indices.compactMap { index in
      guard let axis = triggerAxis(at: index) else { return nil }
      let hit = items[index].hitFrame
      let art = items[index].drawFrame.offsetBy(dx: -hit.minX, dy: -hit.minY)
      return GameCubeTriggerTarget(id: String(index), axis: axis, frame: hit, artwork: art) { local in
        let point = CGPoint(x: local.x + hit.minX, y: local.y + hit.minY)
        return topItem(at: point) == index
      }
    }
  }

  // MARK: Pointer

  /// The Wii IR pointer's touch surface: where it sits on the skin, and the regions inside it that belong to skin items.
  struct PointerSurface: Equatable {
    /// In the skin's canvas coordinates.
    let frame: CGRect
    /// Item hit frames, in `frame`-local coordinates (the surface reports touches in its own space).
    let excludedFrames: [CGRect]
  }

  /// A Wii Remote skin keeps the touch pointer: a surface over the skin's game screen (the whole skin when it declares
  /// none), which hands touches that start on one of its items to the item. `nil` for pads that have no pointer, and
  /// when there is no area to put it on.
  func pointerSurface() -> PointerSurface? {
    guard padKind == .wiiRemote || padKind == .wiiRemoteSideways, !pointerArea.isEmpty else { return nil }
    let excluded = zip(items, controls).compactMap { entry, control -> CGRect? in
      guard control != nil, entry.hitFrame.intersects(pointerArea) else { return nil }
      return entry.hitFrame.offsetBy(dx: -pointerArea.minX, dy: -pointerArea.minY)
    }
    return PointerSurface(frame: pointerArea, excludedFrames: excluded)
  }

  // MARK: Representation

  /// An iPad uses the skin's iPad layout when it has one and its iPhone layout otherwise; an iPhone
  /// only ever uses the iPhone layout.
  static func representation(info: SkinInfo, isPad: Bool, orientation: TouchOverlayOrientation) -> SkinRepresentation? {
    let devices: [SkinDevice] = isPad ? [.ipad, .iphone] : [.iphone]
    for device in devices {
      if let representation = info.representation(device: device, orientation: orientation) { return representation }
    }
    return nil
  }

  // MARK: Resolving items

  private static func resolve(_ item: SkinItem, padKind: TouchOverlayPadKind, gameType: SkinGameType?,
                              remap: SkinVirtualConsoleRemap) -> Control? {
    switch item.inputs {
    case .buttons(let names):
      var kinds: [TouchOverlayControlKind] = []
      var actions: [SkinAction] = []
      for name in names {
        guard let action = SkinInputMap.action(for: [name], padKind: padKind, gameType: gameType, remap: remap) else { continue }
        if case .control(let kind) = action {
          if !kinds.contains(kind) { kinds.append(kind) }
        } else if !actions.contains(action) {
          actions.append(action)
        }
      }
      return kinds.isEmpty && actions.isEmpty ? nil : .buttons(kinds: kinds, actions: actions)
    case .directional(let up, _, _, _):
      if let prefix = SkinInputMap.stickPrefix(ofUp: up) {
        guard case .stick(let baseId)? = SkinInputMap.stick(prefix: prefix, padKind: padKind) else { return nil }
        return .stick(baseId: baseId)
      }
      guard case .dpad(let baseId) = SkinInputMap.dpad(padKind: padKind) else { return nil }
      return .dpad(baseId: baseId)
    }
  }

  // MARK: Hit testing

  /// The item (or d-pad directions) under a finger at `point`. `previous` carries the d-pad's
  /// direction hysteresis from the last pass. Where hit frames overlap, the item whose art is under
  /// the finger wins, then the one with the nearest centre. Sticks have their own surface.
  /// Items that only trigger app actions (menu, quick save/load) never appear here: a finger sliding
  /// onto them presses nothing. They are found by `actionItem(at:)`, for touch-down only.
  func hits(at point: CGPoint, previous: Set<Hit>, excludingTriggers: Bool = false) -> Set<Hit> {
    guard let index = topItem(at: point) else { return [] }
    // A touch beginning outside a shoulder stays with the cluster for its
    // lifetime. Sliding across a custom trigger must not create a digital click.
    if excludingTriggers, triggerAxis(at: index) != nil { return [] }
    switch controls[index] {
    case .buttons(let kinds, _)?:
      return kinds.isEmpty ? [] : [.item(index)]
    case .dpad?:
      let frame = items[index].drawFrame
      let previousDirections = Set(previous.compactMap { hit -> Direction? in
        if case .direction(let item, let direction) = hit, item == index { return direction }
        return nil
      })
      let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
      let directions = TouchOverlayHitTester.dpadDirections(at: local, in: frame.size, previous: previousDirections)
      return Set(directions.map { .direction(item: index, $0) })
    case .stick?, nil:
      return []
    }
  }

  /// The item, among everything the button surface covers, that a finger at `point` is on.
  private func topItem(at point: CGPoint) -> Int? {
    let candidates = items.indices.filter { index in
      switch controls[index] {
      case .buttons?, .dpad?: return items[index].hitFrame.contains(point)
      case .stick?, nil: return false
      }
    }
    let ordered = candidates.sorted { lhs, rhs in
      let left = (items[lhs].drawFrame.contains(point) ? 0 : 1, distance(from: point, toCentreOf: items[lhs].drawFrame))
      let right = (items[rhs].drawFrame.contains(point) ? 0 : 1, distance(from: point, toCentreOf: items[rhs].drawFrame))
      return left < right
    }
    let regions = ordered.map { TouchOverlayHitTester.Region(id: String($0), frame: items[$0].hitFrame) }
    return TouchOverlayHitTester.union(touches: [point], regions: regions).first.flatMap { Int($0) }
  }

  /// The item with app-level actions (menu, quick save/load) that a NEW touch at `point` lands on, or nil.
  /// Call it for touch-down only: a finger that slides onto such an item must not fire it.
  func actionItem(at point: CGPoint) -> Int? {
    guard let index = topItem(at: point), case .buttons(_, let actions)? = controls[index], !actions.isEmpty else { return nil }
    return index
  }

  func actions(ofItem index: Int) -> [SkinAction] {
    guard case .buttons(_, let actions)? = control(at: index) else { return [] }
    return actions
  }

  private func distance(from point: CGPoint, toCentreOf frame: CGRect) -> CGFloat {
    hypot(point.x - frame.midX, point.y - frame.midY)
  }

  // MARK: Writes and actions

  /// One pad id a hit drives. The view remembers the keys it has written rather than the hits, so a
  /// layout change (rotation) between press and release still releases exactly what was pressed.
  struct Key: Hashable {
    let channel: Channel
    let id: Int
  }

  func keys(of hits: Set<Hit>) -> Set<Key> {
    var result: Set<Key> = []
    for hit in hits {
      switch hit {
      case .item(let index):
        guard case .buttons(let kinds, _)? = control(at: index) else { continue }
        for kind in kinds {
          switch kind {
          case .button(let id): result.insert(Key(channel: .button, id: id))
          case .axisButton(let id): result.insert(Key(channel: .axis, id: id))
          case .stick, .dpad, .irSurface: break
          }
        }
      case .direction(let index, let direction):
        guard case .dpad(let baseId)? = control(at: index) else { continue }
        let writes = TouchOverlayInput.dpadWrites(up: direction == .up, down: direction == .down,
                                                  left: direction == .left, right: direction == .right, baseId: baseId)
        if let id = writes.first(where: { $0.pressed })?.id { result.insert(Key(channel: .button, id: id)) }
      }
    }
    return result
  }

  private func control(at index: Int) -> Control? {
    controls.indices.contains(index) ? controls[index] : nil
  }

  /// What to send when the ids held go from `before` to `after`: releases first, then presses.
  /// Computed per pad id, so an id two items share stays down until both let go.
  static func writes(from before: Set<Key>, to after: Set<Key>) -> [Write] {
    func ordered(_ keys: Set<Key>, pressed: Bool) -> [Write] {
      keys.sorted { ($0.channel.rawValue, $0.id) < ($1.channel.rawValue, $1.id) }
        .map { Write(channel: $0.channel, id: $0.id, pressed: pressed) }
    }
    return ordered(before.subtracting(after), pressed: false) + ordered(after.subtracting(before), pressed: true)
  }

  func writes(now: Set<Hit>, previous: Set<Hit>) -> [Write] {
    Self.writes(from: keys(of: previous), to: keys(of: now))
  }
}
#endif
