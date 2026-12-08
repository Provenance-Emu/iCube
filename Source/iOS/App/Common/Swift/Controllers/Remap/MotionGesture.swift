// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The Shake, Tilt and Swing rows of a Wii Remote or Nunchuk. They are not captured like a button:
/// a hand moving the pad is not an input the capture machine can tell from tremor
/// (`RemapExpression.isCapturable`). The player picks instead what drives the row, and the app
/// writes the expression: the controller's own motion, a button (ordinary capture), or nothing.
///
/// Pure: the expressions are built from the device's accelerometer input names and tested in
/// `MotionGestureTests`.
enum MotionGesture: Equatable {
  /// Any hard shake of the controller, on every Shake row alike.
  case shake
  /// Leaning the controller that way.
  case tilt(Direction)
  /// A thrust of the controller that way.
  case swing(Direction)

  enum Direction: Equatable {
    case up, down, left, right, forward, backward
  }

  /// m/s² on one accelerometer half that counts as a shake. A pad at rest reads 9.8 on one half
  /// (gravity) and 0 on the others; carrying it around stays under about 1.3 g.
  static let shakeThreshold = 17
  /// m/s² on the swing direction's half that counts as a thrust that way.
  static let swingThreshold = 15
  /// Standard gravity as the expression parser reads a literal (digits, one decimal point): a pad
  /// leaning 90° reads this on one half, which is a full tilt.
  static let gravityLiteral = "9.8"

  // MARK: Which rows

  /// The row's gesture, nil for every other row: the pointer (which a stick, a touch or a gyro
  /// drives), buttons, sticks, and the Tilt group's Modifier, which is a button.
  static func gesture(for row: RemapControlRow) -> MotionGesture? {
    switch (row.owner, row.groupId) {
    // WiimoteGroup: Shake=2, Tilt=4, Swing=5. NunchukGroup: Tilt=2, Swing=3, Shake=4.
    case (.wiimote, 2), (.nunchuk, 4):
      return .shake
    case (.wiimote, 4), (.nunchuk, 2):
      // Tilt.cpp: Forward, Backward, Left, Right, then Modifier.
      let order: [Direction] = [.forward, .backward, .left, .right]
      return row.index < order.count ? .tilt(order[row.index]) : nil
    case (.wiimote, 5), (.nunchuk, 3):
      // Force.cpp: Up, Down, Left, Right, Forward, Backward.
      let order: [Direction] = [.up, .down, .left, .right, .forward, .backward]
      return row.index < order.count ? .swing(order[row.index]) : nil
    default:
      return nil
    }
  }

  /// The picker's name for the gesture.
  var title: String {
    switch self {
    case .shake: return L("Shake the controller")
    case .tilt: return L("Tilt the controller")
    case .swing: return L("Swing the controller")
    }
  }

  // MARK: Expressions

  /// The accelerometer inputs of a device, by direction. The MFi backend names the sixth half
  /// "Accel Back" (`MFiController.mm`), the DSU client "Accel Backward".
  struct Accelerometer: Equatable {
    let names: [Direction: String]

    /// nil unless the device lists all six halves.
    init?(inputs: [String]) {
      let candidates: [(Direction, [String])] = [
        (.up, ["Accel Up"]), (.down, ["Accel Down"]), (.left, ["Accel Left"]), (.right, ["Accel Right"]),
        (.forward, ["Accel Forward"]), (.backward, ["Accel Back", "Accel Backward"]),
      ]
      var names: [Direction: String] = [:]
      for (direction, spellings) in candidates {
        guard let name = spellings.first(where: inputs.contains) else { return nil }
        names[direction] = name
      }
      self.names = names
    }

    func input(_ direction: Direction) -> String {
      RemapExpression.expression(forInputName: names[direction] ?? "")
    }
  }

  /// The expression that makes the row follow the gesture on a device with `accelerometer`.
  func expression(_ accelerometer: Accelerometer) -> String {
    switch self {
    case .shake:
      let halves: [Direction] = [.left, .right, .forward, .backward, .up, .down]
      return halves.map { "(\(accelerometer.input($0)) > \(Self.shakeThreshold))" }.joined(separator: " | ")
    case .tilt(let direction):
      // The halves read the force holding the pad up, as a Wii Remote does: nose down (a forward
      // tilt) puts it on the backward half, left edge down on the right half. `max` drops the
      // negative reading of the opposite lean, which would otherwise add to the opposite row.
      return "max(0, \(accelerometer.input(Self.tiltHalf(direction))) / \(Self.gravityLiteral))"
    case .swing(let direction):
      return "\(accelerometer.input(direction)) > \(Self.swingThreshold)"
    }
  }

  private static func tiltHalf(_ direction: Direction) -> Direction {
    switch direction {
    case .forward: return .backward
    case .backward: return .forward
    case .left: return .right
    case .right: return .left
    case .up: return .down
    case .down: return .up
    }
  }

  /// Why the gesture is not offered on a device without `Accelerometer`.
  static let unavailableReason = L("This controller has no motion sensors. Bind a button instead.")
}

/// What a motion row's picker offers, and which of them the row's expression is.
enum MotionRowChoice: Hashable {
  /// The row follows the controller's own motion (`MotionGesture.expression`).
  case gesture
  /// Capture the next button or stick direction.
  case button
  /// Whatever else the row holds: a captured button, or an expression written by hand.
  case current
  case unbound

  /// The choices in picker order. The gesture needs the accelerometer; "current" is listed only
  /// while the row holds something that is neither the gesture nor nothing. `held` is what the row
  /// holds under an armed capture (`selected` is then the button choice), so the binding the
  /// capture would replace stays listed and picking it cancels the capture.
  static func options(selected: MotionRowChoice, hasAccelerometer: Bool, held: MotionRowChoice? = nil) -> [MotionRowChoice] {
    var options: [MotionRowChoice] = hasAccelerometer ? [.gesture, .button] : [.button]
    if selected == .current || held == .current { options.append(.current) }
    return options + [.unbound]
  }

  /// Which choice `row` shows. An armed capture shows the button choice until it binds.
  static func selected(
    row: RemapControlRow, gesture: MotionGesture, accelerometer: MotionGesture.Accelerometer?, isArmed: Bool
  ) -> MotionRowChoice {
    if isArmed { return .button }
    let expression = row.editableExpression.trimmingCharacters(in: .whitespaces)
    if expression.isEmpty { return .unbound }
    if let accelerometer, expression == gesture.expression(accelerometer) { return .gesture }
    return .current
  }
}
