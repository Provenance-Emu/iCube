// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import QuartzCore

/// The input writes `RemotePointerBinding` makes, behind a seam for tests.
protocol RemotePointerWriting {
  /// The IR axes 112-115 of the Wii Remote 1 touchscreen device (`iOS/4`).
  func writeIR(_ writes: [TCButtonType: Float])
}

struct LiveRemotePointerWriter: RemotePointerWriting {
  func writeIR(_ writes: [TCButtonType: Float]) {
    for (button, value) in writes {
      TCManagerInterface.setAxisValueFor(button.rawValue, controller: RemotePointerBinding.touchscreenControllerId, value: value)
    }
  }
}

/// The Siri Remote's gyro as a Wii pointer (tvOS). The player's `IR/*` rows read the idle
/// touchscreen device's IR axes (a persisted, fully qualified binding that
/// `SourceBindingReconciler` writes and removes); while some player aims that way
/// (`PlayerSourcesLive.refresh()` says so), the remote's rotation rate is integrated into those axes.
///
/// Main thread only: `GCMotion.valueChangedHandler` runs there (`installMotionHandler`).
@MainActor
final class RemotePointerBinding {
  static let shared = RemotePointerBinding(writer: LiveRemotePointerWriter())

  /// `iOS/4/Touchscreen`, Wii Remote 1's touchscreen device (`ControllerManager.touchscreenWiimoteIdBase`).
  nonisolated static let touchscreenControllerId = ControllerManager.touchscreenWiimoteIdBase

  /// The remote's motion drives the pointer. Read on every motion sample.
  private(set) var isActive = false
  private(set) var integrator = GyroPointerIntegrator()
  /// The previous sample's time, for the integration step; nil after a recenter or a switch.
  private var lastSampleTime: TimeInterval?
  private let writer: any RemotePointerWriting

  init(writer: any RemotePointerWriting) {
    self.writer = writer
  }

  /// Starts or stops integrating. A switch either way puts the cursor back in the centre; the same
  /// state again changes nothing.
  func setActive(_ active: Bool) {
    guard active != isActive else { return }
    isActive = active
    recenter()
  }

  /// One `GCMotion` sample of the remote (rad/s). Ignored unless the remote is the pointer source.
  func handleRotation(x: Double, y: Double, z: Double, at time: TimeInterval, settings: MotionSettings.Snapshot) {
    guard isActive else { return }
    let dt = lastSampleTime.map { time - $0 } ?? 0
    lastSampleTime = time
    let rates = GyroPointerIntegrator.remoteRates(x: x, y: y, z: z)
    integrator.integrate(
      horizontalRate: rates.horizontal, verticalRate: rates.vertical, dt: dt,
      sensitivity: settings.gyroPointerSensitivity, invertX: settings.invertRoll, invertY: settings.invertPitch)
    writer.writeIR(integrator.irWrites)
  }

  /// The pause menu's Recenter Pointer, and every switch on or off: the cursor back to the centre.
  func recenter() {
    integrator.recenter()
    lastSampleTime = nil
    writer.writeIR(integrator.irWrites)
  }

  /// The live sample entry point, from `installMotionHandler`.
  func handleRotation(x: Double, y: Double, z: Double) {
    guard isActive else { return }
    handleRotation(x: x, y: y, z: z, at: CACurrentMediaTime(), settings: MotionSettingsCache.shared.snapshot)
  }
}
