// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import XCTest

@testable import iCube

final class ConfigWiiModelBuilderTests: XCTestCase {
  private var changes: [ConfigWiiChange] = []
  private func model(_ state: ConfigWiiState = ConfigWiiState()) -> MenuModel {
    ConfigWiiModelBuilder.make(state: state) { self.changes.append($0) }
  }

  private func state(_ edit: (inout ConfigWiiState) -> Void) -> ConfigWiiState {
    var s = ConfigWiiState()
    edit(&s)
    return s
  }

  /// The Wii Speak rows exist on iOS only: tvOS exposes no microphone to apps.
  private var wiiSpeakRows: [String] {
    #if os(iOS)
    return ["wii-speak", "wii-speak-muted", "wii-speak-volume"]
    #else
    return []
    #endif
  }

  private var wiiSpeakSections: [String] {
    #if os(iOS)
    return ["wii-speak"]
    #else
    return []
    #endif
  }

  func test_rowOrder_sectionsAndFooters() {
    XCTAssertEqual(model().allItems.map(\.id), [
      "pal60", "aspect-ratio",
      "screensaver", "language", "sound-mode",
      "sensor-bar-position", "sensor-bar-sensitivity", "speaker-volume", "rumble", "touchpad-ir-follow",
      "skylander-portal", "usb-keyboard", "wiilink", "sd-card", "sd-writes", "sd-folder-sync",
    ] + wiiSpeakRows)
    XCTAssertEqual(model().sections.map(\.id), ["video", "general", "wii-remotes", "usb-sd"] + wiiSpeakSections)
    XCTAssertEqual(Array(model().sections.map(\.header).prefix(4)), ["Video", "General", "Wii Remotes", "USB / SD"])
    XCTAssertEqual(Array(model().sections.map(\.footer).prefix(4)), [
      "These write to the emulated Wii's SYSCONF, so they affect Wii titles only and persist like a real Wii would.",
      nil, nil,
      "Emulated Wii peripherals. None of these affect emulation speed.",
    ])
  }

  func test_wiiSpeakRows_iOSOnly() {
    #if os(iOS)
    let off = model()
    XCTAssertEqual(off.item(id: "wii-speak-muted")?.isEnabled, false)
    XCTAssertEqual(off.item(id: "wii-speak-volume")?.isEnabled, false)
    let on = state { $0.wiiSpeak = true
      $0.wiiSpeakMuted = false
      $0.wiiSpeakVolumeDb = -12
    }
    let m = model(on)
    XCTAssertEqual(m.item(id: "wii-speak-muted")?.isEnabled, true)
    XCTAssertEqual(m.item(id: "wii-speak-volume")?.isEnabled, true)
    XCTAssertEqual(m.item(id: "wii-speak-volume")?.currentValueTitle, "-12 dB")
    guard case .stepper(let stepper)? = m.item(id: "wii-speak-volume")?.role else { return XCTFail("not a stepper") }
    XCTAssertEqual(stepper.range, -50 ... 50)
    changes = []
    stepper.value.wrappedValue = 10
    XCTAssertEqual(changes, [.wiiSpeakVolumeDb(10)])
    for (id, change) in [("wii-speak", { ConfigWiiChange.wiiSpeak($0) }), ("wii-speak-muted", { ConfigWiiChange.wiiSpeakMuted($0) })] as [(String, (Bool) -> ConfigWiiChange)] {
      guard case .toggle(let binding)? = m.item(id: id)?.role else { XCTFail(id)
        continue
      }
      changes = []
      binding.wrappedValue = false
      XCTAssertEqual(changes, [change(false)], id)
    }
    // The muted toggle's value follows the state.
    guard case .toggle(let muted)? = m.item(id: "wii-speak-muted")?.role else { return XCTFail("not a toggle") }
    XCTAssertEqual(muted.wrappedValue, false)
    #else
    XCTAssertNil(model().item(id: "wii-speak"))
    #endif
  }

  func test_everyRow_hasADescription() {
    for item in model().allItems { XCTAssertFalse((item.description ?? "").isEmpty, item.id) }
  }

  func test_everyToggleRow_emitsItsOwnChange() {
    let expected: [(String, (Bool) -> ConfigWiiChange)] = [
      ("pal60", { .pal60($0) }), ("screensaver", { .screensaver($0) }), ("rumble", { .wiimoteRumble($0) }),
      ("touchpad-ir-follow", { .touchpadIRFollowWithoutClick($0) }), ("skylander-portal", { .skylanderPortal($0) }),
      ("usb-keyboard", { .keyboard($0) }), ("wiilink", { .wiilink($0) }),
      ("sd-card", { .sdCard($0) }), ("sd-writes", { .sdWrites($0) }), ("sd-folder-sync", { .sdFolderSync($0) }),
    ]
    let m = model()
    for (id, change) in expected {
      guard case .toggle(let binding)? = m.item(id: id)?.role else { XCTFail("\(id) is not a toggle")
        continue
      }
      for value in [true, false] {
        changes = []
        binding.wrappedValue = value
        XCTAssertEqual(changes, [change(value)], id)
      }
    }
  }

  func test_toggleRows_reflectTheState() {
    let on = state { $0.pal60 = true
      $0.screensaver = true
      $0.wiimoteRumble = false
      $0.touchpadIRFollowWithoutClick = true
      $0.skylanderPortal = true
      $0.keyboard = true
      $0.wiilink = true
      $0.sdCard = true
      $0.sdWrites = true
      $0.sdFolderSync = true
    }
    let expected: [(String, Bool)] = [
      ("pal60", true), ("screensaver", true), ("rumble", false), ("touchpad-ir-follow", true),
      ("skylander-portal", true), ("usb-keyboard", true), ("wiilink", true), ("sd-card", true), ("sd-writes", true), ("sd-folder-sync", true),
    ]
    for (id, value) in expected {
      guard case .toggle(let binding)? = model(on).item(id: id)?.role else { XCTFail(id)
        continue
      }
      XCTAssertEqual(binding.wrappedValue, value, id)
    }
  }

  func test_everyCycleRow_emitsItsOwnChange() {
    let expected: [(String, AnyHashable, ConfigWiiChange)] = [
      ("aspect-ratio", AnyHashable(true), .widescreen(true)),
      ("aspect-ratio", AnyHashable(false), .widescreen(false)),
      ("language", AnyHashable(6), .language(6)),
      ("sound-mode", AnyHashable(2), .soundMode(2)),
      ("sensor-bar-position", AnyHashable(1), .sensorBarPosition(1)),
    ]
    let m = model()
    for (id, value, change) in expected {
      guard case .cycle(_, let selection)? = m.item(id: id)?.role else { XCTFail("\(id) is not a cycle")
        continue
      }
      changes = []
      selection.wrappedValue = value
      XCTAssertEqual(changes, [change], id)
    }
  }

  func test_steppers_haveTheirRanges_andEmitTheirOwnChange() {
    let expected: [(String, ClosedRange<Double>, Double, ConfigWiiChange)] = [
      ("sensor-bar-sensitivity", 1 ... 5, 4, .sensorBarSensitivity(4)),
      ("speaker-volume", 0 ... 127, 96, .speakerVolume(96)),
    ]
    let m = model()
    for (id, range, value, change) in expected {
      guard case .stepper(let stepper)? = m.item(id: id)?.role else { XCTFail("\(id) is not a stepper")
        continue
      }
      XCTAssertEqual(stepper.range, range, id)
      XCTAssertEqual(stepper.step, id == "speaker-volume" ? ConfigWiiLimits.speakerVolumeStep : 1, id)
      changes = []
      stepper.value.wrappedValue = value
      XCTAssertEqual(changes, [change], id)
    }
  }

  func test_steppers_showTheirValueAsAWholeNumber() {
    let m = model(state { $0.sensorBarSensitivity = 3
      $0.speakerVolume = 100
    })
    XCTAssertEqual(m.item(id: "sensor-bar-sensitivity")?.currentValueTitle, "3")
    XCTAssertEqual(m.item(id: "speaker-volume")?.currentValueTitle, "100")
  }

  func test_language_listsTheTenWiiLanguages_inIndexOrder() {
    guard case .cycle(let options, _)? = model().item(id: "language")?.role else { return XCTFail("not a cycle") }
    XCTAssertEqual(options.map(\.0), ["Japanese", "English", "German", "French", "Spanish", "Italian", "Dutch", "Simplified Chinese", "Traditional Chinese", "Korean"])
    XCTAssertEqual(options.map { $0.1.base as? Int }, Array(0 ... 9))
  }

  func test_cycleRows_showTheirStoredLabel() {
    let cases: [(String, (inout ConfigWiiState) -> Void, String)] = [
      ("aspect-ratio", { $0.widescreen = false }, "4:3"), ("aspect-ratio", { $0.widescreen = true }, "16:9"),
      ("language", { $0.language = 0 }, "Japanese"), ("language", { $0.language = 9 }, "Korean"),
      ("sound-mode", { $0.soundMode = 0 }, "Mono"), ("sound-mode", { $0.soundMode = 1 }, "Stereo"), ("sound-mode", { $0.soundMode = 2 }, "Surround"),
      ("sensor-bar-position", { $0.sensorBarPosition = 0 }, "Bottom"), ("sensor-bar-position", { $0.sensorBarPosition = 1 }, "Top"),
    ]
    for (id, edit, title) in cases {
      XCTAssertEqual(model(state(edit)).item(id: id)?.currentValueTitle, title, "\(id) \(title)")
    }
  }

  func test_aStoredValueMatchingNoOptionIsInsertedRatherThanShownAsADash() {
    let cases: [(String, (inout ConfigWiiState) -> Void, Int, Int)] = [
      ("language", { $0.language = 12 }, 12, 11),
      ("sound-mode", { $0.soundMode = 5 }, 5, 4),
    ]
    for (id, edit, value, count) in cases {
      guard case .cycle(let options, _)? = model(state(edit)).item(id: id)?.role else { XCTFail(id)
        continue
      }
      XCTAssertEqual(options.count, count, id)
      XCTAssertEqual(options.last?.1.base as? Int, value, id)
      XCTAssertEqual(options.last?.0, "Error", id)
    }
  }

  func test_sensorBarPosition_anyNonZeroStoredValueShowsTop_asTheOldLabelDid() {
    for stored in [1, 2, 3, -1] {
      let item = model(state { $0.sensorBarPosition = stored }).item(id: "sensor-bar-position")
      XCTAssertEqual(item?.currentValueTitle, "Top", "\(stored)")
      guard case .cycle(let options, _)? = item?.role else { XCTFail("not a cycle")
        continue
      }
      XCTAssertEqual(options.count, 2, "\(stored)")
    }
    XCTAssertEqual(model(state { $0.sensorBarPosition = 0 }).item(id: "sensor-bar-position")?.currentValueTitle, "Bottom")
  }

  func test_defaults_matchTheOldViewsState() {
    let s = ConfigWiiState()
    XCTAssertEqual(s.language, 1)
    XCTAssertEqual(s.soundMode, 1)
    XCTAssertEqual(s.sensorBarPosition, 0)
    XCTAssertEqual(s.sensorBarSensitivity, 2)
    XCTAssertEqual(s.speakerVolume, 88, "the console's factory level on the SYSCONF's 0...127")
    XCTAssertTrue(s.wiimoteRumble)
    XCTAssertEqual([s.pal60, s.widescreen, s.screensaver, s.touchpadIRFollowWithoutClick, s.skylanderPortal, s.keyboard, s.wiilink, s.sdCard, s.sdWrites, s.sdFolderSync], Array(repeating: false, count: 10))
  }
}
