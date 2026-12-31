// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import GameController
import UIKit

extension GameCubeTriggers {
  @MainActor static func read(port: Int) -> GameCubeTriggers {
    var result = GameCubeTriggers()
    for setting in LivePlayerScreenIO().numericSettings(owner: .gcPad, group: 4, port: port) {
      switch setting.coreName {
      case "Threshold": result.threshold = setting.value
      case "Dead Zone": result.deadZone = setting.value
      default: break
      }
    }
    return result
  }
}

/// Only own effects during GameCube gameplay. Do not install input handlers
/// here — the MFi backend continues to read the full analog travel.
@MainActor
final class DualSenseTriggers {
  static let shared = DualSenseTriggers()
  static let changed = Notification.Name("GameCubeTriggerSettingsChanged")
  private var active: [GCDualSenseGamepad] = []
  private var observers: [NSObjectProtocol] = []
  private var paused = false

  func start() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    let show = Notification.Name("DOLPauseOverlayShown")
    let hide = Notification.Name("DOLPauseOverlayHidden")
    for name in [Notification.Name.DOLEmulationDidStart, .DOLEmulationDidEnd,
                 ControllerManager.assignmentsChanged, Self.changed, show, hide,
                 UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
                 .GCControllerDidDisconnect] {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if name == show || name == hide || name == .DOLEmulationDidStart { self.paused = name == show }
          if name == .DOLEmulationDidEnd || name == UIApplication.willResignActiveNotification {
            self.reset()
          } else {
            self.refresh()
          }
        }
      })
    }
    refresh()
  }

  func stop() {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    reset()
  }

  private func reset() {
    for pad in active {
      pad.leftTrigger.setModeOff()
      pad.rightTrigger.setModeOff()
    }
    active.removeAll()
  }

  private func refresh() {
    reset()
    let strength = UserDefaults.standard.integer(forKey: GameCubeTriggers.resistanceKey)
    guard strength > 0, !paused, UIApplication.shared.applicationState == .active,
          TVEmulationBridge.isRunning(), !TVEmulationBridge.isCurrentSystemWii() else { return }
    for controller in GCController.controllers() {
      guard let pad = controller.extendedGamepad as? GCDualSenseGamepad else { continue }
      let qualifier = TVControllerMappingBridge.qualifiedName(for: controller)
      guard !qualifier.isEmpty, let port = (1 ... 4).first(where: {
        DOLConfigBridge.gcPortDevice(forPort: $0) != 0 &&
          TVControllerMappingBridge.defaultDevice(forGCPort: $0) as String == qualifier
      }) else { continue }
      guard let effect = GameCubeTriggers.read(port: port).detent(resistance: strength) else { continue }
      for trigger in [pad.leftTrigger, pad.rightTrigger] {
        trigger.setModeWeaponWithStartPosition(effect.start, endPosition: effect.end, resistiveStrength: effect.strength)
      }
      active.append(pad)
    }
  }
}
