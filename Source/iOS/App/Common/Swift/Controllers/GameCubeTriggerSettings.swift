// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import GameController
import SwiftUI

struct GameCubeTriggerSettings: View {
  let player: PlayerState
  let settings: [NumericSettingState]
  let setValue: (NumericSettingState, Double) -> Void
  @State private var calibration = GameCubeTriggers()
  @State private var left = 0.0
  @State private var right = 0.0
  @AppStorage(GameCubeTriggers.resistanceKey) private var resistance = 0
  #if os(iOS)
  @AppStorage(GameCubeTriggers.modeKey) private var mode = TriggerTouchMode.normal
  @AppStorage(GameCubeTriggers.softKey) private var soft = 55.0
  @AppStorage(GameCubeTriggers.zoneKey) private var zone = 50.0
  #endif

  var body: some View {
    Form {
      Section(String(format: L("Player %d"), player.port)) {
        if let threshold = settings.first(where: { $0.coreName == "Threshold" }) {
          Picker(L("Click threshold"), selection: Binding(get: { calibration.threshold }, set: {
            calibration.threshold = $0
            setValue(threshold, $0)
          })) {
            ForEach(Array(Set(stride(from: 5.0, through: 100, by: 5)).union([calibration.threshold])).sorted(), id: \.self) {
              Text("\(Int($0))%").tag($0)
            }
          }.disabled(threshold.isExpression)
        }
        Text(String(format: L("Click at %d%% travel including the dead zone."), Int((calibration.click * 100).rounded())))
          .icubeText(.detail).foregroundStyle(.secondary)
      }
      #if os(iOS)
      Section(L("On-screen triggers · All layouts")) {
        Picker(L("Touch mode"), selection: $mode) {
          Text(L("Normal")).tag(TriggerTouchMode.normal)
          Text(L("Slide")).tag(TriggerTouchMode.slide)
          Text(L("Split buttons")).tag(TriggerTouchMode.split)
        }
        if mode != .normal {
          Text(mode == .slide
            ? L("Hold for a soft press. Slide down to click and back up to soften.")
            : L("Hold ½ for a soft press or the letter for a click. Slide between them."))
          percentPicker(L("Soft pressure"), value: $soft, range: 10 ... 95)
          percentPicker(mode == .slide ? L("Slide distance") : L("Soft zone width"), value: $zone, range: 30 ... 75)
          Text(L("Soft pressure stays below the click threshold. These modes bypass stick gain and smoothing."))
            .icubeText(.detail).foregroundStyle(.secondary)
        }
      }
      #endif
      Section(L("DualSense · All GameCube players")) {
        Picker(L("Trigger resistance"), selection: $resistance) {
          Text(L("Off")).tag(0)
          ForEach(1 ... 10, id: \.self) { step in Text("\(step * 10)%").tag(step * 10) }
        }
        Text(L("During play, L2 and R2 resist just before the click and release as you press through."))
          .icubeText(.detail).foregroundStyle(.secondary)
      }
      Section(L("Test triggers")) {
        #if os(iOS)
        if ControllerManager.touchscreenDeviceId(fromQualifier: player.deviceQualifier) != nil {
          HStack(spacing: 30) {
            GameCubeTriggerSurface(label: "L", mode: mode, calibration: calibration, isGameplay: false) { left = $0 }
            GameCubeTriggerSurface(label: "R", mode: mode, calibration: calibration, isGameplay: false) { right = $0 }
          }.frame(height: 56)
        }
        #endif
        meter("L", left)
        meter("R", right)
      }
    }
    .navigationTitle(L("GameCube Triggers"))
    .onAppear { calibration = .read(port: player.port) }
    .onChange(of: resistance) { _, _ in NotificationCenter.default.post(name: DualSenseTriggers.changed, object: nil) }
    .task(id: player.deviceQualifier) {
      guard !player.deviceQualifier.isEmpty,
            let pad = GCController.controllers().first(where: {
              TVControllerMappingBridge.qualifiedName(for: $0) == player.deviceQualifier
            })?.extendedGamepad else { return }
      while !Task.isCancelled {
        left = Double(pad.leftTrigger.value)
        right = Double(pad.rightTrigger.value)
        try? await Task.sleep(for: .milliseconds(50))
      }
    }
  }

  private func meter(_ label: String, _ value: Double) -> some View {
    VStack {
      HStack {
        Text(label)
        Spacer()
        Text("\(Int((value * 100).rounded()))%").monospacedDigit()
        if value >= calibration.click { Text(L("Click")).foregroundStyle(.orange) }
      }
      ProgressView(value: value).tint(value >= calibration.click ? .orange : .cyan)
    }
  }

  #if os(iOS)
  private func percentPicker(_ title: String, value: Binding<Double>, range: ClosedRange<Int>) -> some View {
    Picker(title, selection: value) {
      ForEach(Array(stride(from: range.lowerBound, through: range.upperBound, by: 5)), id: \.self) {
        Text("\($0)%").tag(Double($0))
      }
    }
  }
  #endif
}
