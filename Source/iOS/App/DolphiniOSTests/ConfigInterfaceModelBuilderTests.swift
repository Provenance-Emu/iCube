// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SkinKitWidgets
import SwiftUI
import XCTest

@testable import iCube

final class ConfigInterfaceModelBuilderTests: XCTestCase {
  private var changes: [ConfigInterfaceChange] = []
  private func model(_ state: ConfigInterfaceState = ConfigInterfaceState()) -> MenuModel {
    ConfigInterfaceModelBuilder.make(state: state) { self.changes.append($0) }
  }

  func test_rowOrder_andSections() {
    let recordingIDs = ["recording-watermark"]
    #if os(iOS)
    let skinStoreIDs = ["show-mature-skins"]
    let backgroundIDs = ["background-style"]
    let headers = ["Game List", "Library UI", "General", "Recording", "Skin Store"]
    let counts = [2, 3, 5, recordingIDs.count, skinStoreIDs.count]
    #else
    let skinStoreIDs: [String] = []
    let backgroundIDs: [String] = []
    let headers = ["Game List", "Library UI", "General", "Recording"]
    let counts = [2, 2, 5, recordingIDs.count]
    #endif
    let ids = ["names-db", "covers"] + backgroundIDs + ["show-subtitles", "show-patched-separately", "pause-style", "widget-scope", "confirm-on-stop", "panic-handlers", "osd-messages"]
    XCTAssertEqual(model().allItems.map(\.id), ids + recordingIDs + skinStoreIDs)
    XCTAssertEqual(model().sections.map(\.header), headers)
    XCTAssertEqual(model().sections.map(\.items.count), counts)
  }

  func testWidgetScopeKeepsClassicNativeAndOffersAllModes() {
    XCTAssertEqual(model().item(id: "widget-scope")?.isEnabled, false)
    var state = ConfigInterfaceState()
    state.pauseStyle = .studioRGB
    guard case .cycle(let options, let selection)? = model(state).item(id: "widget-scope")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(selection.wrappedValue, AnyHashable(ConsoleWidgetScope.pause))
    XCTAssertEqual(options.map { $0.1 }, ConsoleWidgetScope.allCases.map { AnyHashable($0) })
    selection.wrappedValue = AnyHashable(ConsoleWidgetScope.app)
    XCTAssertEqual(changes, [.widgetScope(.app)])
  }

  func test_pauseStyleDefaultsToNativeAndOffersEveryTheme() {
    guard case .cycle(let options, let selection)? = model().item(id: "pause-style")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(selection.wrappedValue, AnyHashable(PauseTileStyle.classic))
    XCTAssertNil(PauseTileStyle.classic.theme)
    XCTAssertEqual(options.map { $0.1 }, PauseTileStyle.allCases.map { AnyHashable($0) })
    for style in PauseTileStyle.allCases.dropFirst() {
      XCTAssertNotNil(style.theme)
      changes = []
      selection.wrappedValue = AnyHashable(style)
      XCTAssertEqual(changes, [.pauseStyle(style)])
    }
  }

  func test_everyRow_hasADescription() {
    for item in model().allItems { XCTAssertFalse((item.description ?? "").isEmpty, item.id) }
  }

  func test_everyToggleRow_emitsItsOwnChange() {
    let expected: [(String, (Bool) -> ConfigInterfaceChange)] = [
      ("names-db", { .useNamesDB($0) }), ("covers", { .useCovers($0) }), ("show-subtitles", { .showSubtitles($0) }),
      ("show-patched-separately", { .showPatchedSeparately($0) }),
      ("confirm-on-stop", { .confirmOnStop($0) }), ("panic-handlers", { .usePanicHandlers($0) }), ("osd-messages", { .osdMessages($0) }),
      ("recording-watermark", { .recordingWatermark($0) }),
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

  #if os(iOS)
  func test_showMatureSkins_readsAndEmits() {
    for value in [true, false] {
      var s = ConfigInterfaceState()
      s.showMatureSkins = value
      guard case .toggle(let binding)? = model(s).item(id: "show-mature-skins")?.role else { return XCTFail("toggle") }
      XCTAssertEqual(binding.wrappedValue, value)
      changes = []
      binding.wrappedValue = !value
      XCTAssertEqual(changes, [.showMatureSkins(!value)])
    }
  }
  #endif

  /// The library ignores the choice where the room is always animated (tvOS), so the row is not offered there.
  func test_backgroundStyleRow_isHiddenWhereTheLibraryIgnoresIt() {
    let hidden = ConfigInterfaceModelBuilder.make(state: ConfigInterfaceState(), showsBackgroundStyle: false) { _ in }
    XCTAssertNil(hidden.item(id: "background-style"))
    #if os(tvOS)
    XCTAssertFalse(ConfigInterfaceModelBuilder.platformHasBackgroundChoice)
    #else
    XCTAssertTrue(ConfigInterfaceModelBuilder.platformHasBackgroundChoice)
    #endif
  }

  func test_backgroundStyleIsDisabledWhileThemedAndRetainsSelection() {
    var state = ConfigInterfaceState()
    state.backgroundStyle = .animated
    for style in PauseTileStyle.allCases {
      state.pauseStyle = style
      let item = ConfigInterfaceModelBuilder.make(state: state, showsBackgroundStyle: true) { _ in }
        .item(id: "background-style")
      XCTAssertEqual(item?.isEnabled, style == .classic)
      XCTAssertEqual(item?.currentValueTitle, LibraryBackgroundStyle.animated.label)
      XCTAssertEqual(item?.disabledReason == nil, style == .classic)
    }
  }

  func test_backgroundStyleCycle_offersEveryStyle_andEmits() {
    let model = { (s: ConfigInterfaceState) in
      ConfigInterfaceModelBuilder.make(state: s, showsBackgroundStyle: true) { self.changes.append($0) }
    }
    guard case .cycle(let options, let selection)? = model(ConfigInterfaceState()).item(id: "background-style")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map { $0.0 }, LibraryBackgroundStyle.allCases.map(\.label))
    XCTAssertEqual(options.map { $0.1 }, LibraryBackgroundStyle.allCases.map { AnyHashable($0) })
    selection.wrappedValue = AnyHashable(LibraryBackgroundStyle.animated)
    XCTAssertEqual(changes, [.backgroundStyle(.animated)])
    for style in LibraryBackgroundStyle.allCases {
      var s = ConfigInterfaceState()
      s.backgroundStyle = style
      XCTAssertEqual(model(s).item(id: "background-style")?.currentValueTitle, style.label)
    }
  }

  func test_toggleRows_showTheStateValue() {
    var s = ConfigInterfaceState()
    s.useNamesDB = true
    s.useCovers = true
    s.showSubtitles = false
    s.showPatchedSeparately = false
    s.confirmOnStop = false
    s.usePanicHandlers = false
    s.osdMessages = false
    let m = model(s)
    let expected: [(String, Bool)] = [
      ("names-db", true), ("covers", true), ("show-subtitles", false), ("show-patched-separately", false),
      ("confirm-on-stop", false), ("panic-handlers", false), ("osd-messages", false),
    ]
    for (id, value) in expected {
      guard case .toggle(let binding)? = m.item(id: id)?.role else { XCTFail("\(id) is not a toggle")
        continue
      }
      XCTAssertEqual(binding.wrappedValue, value, id)
    }
  }

  func test_unsetSubtitlesKey_meansOn_storedWins() {
    XCTAssertTrue(ConfigInterfaceState.storedShowSubtitles(nil))
    XCTAssertTrue(ConfigInterfaceState.storedShowSubtitles(true))
    XCTAssertFalse(ConfigInterfaceState.storedShowSubtitles(false))
  }

  func test_unsetPatchedSeparatelyKey_meansOn_storedWins() {
    XCTAssertTrue(ConfigInterfaceState().showPatchedSeparately)
    XCTAssertTrue(ConfigInterfaceState.storedShowPatchedSeparately(nil))
    XCTAssertTrue(ConfigInterfaceState.storedShowPatchedSeparately(true))
    XCTAssertFalse(ConfigInterfaceState.storedShowPatchedSeparately(false))
    XCTAssertEqual(ConfigInterfaceDefaultsKey.showPatchedSeparately, "library_show_patched_separately")
  }

  func test_recordingDefaults_watermarkOn() {
    let s = ConfigInterfaceState()
    XCTAssertTrue(s.recordingWatermark)
    XCTAssertTrue(ConfigInterfaceState.storedRecordingWatermark(nil))
    XCTAssertFalse(ConfigInterfaceState.storedRecordingWatermark(false))
    XCTAssertEqual(ConfigInterfaceDefaultsKey.recordingWatermark, "recording_watermark")
  }

  func test_defaults_matchTheOldView() {
    let s = ConfigInterfaceState()
    XCTAssertTrue(s.confirmOnStop)
    XCTAssertTrue(s.usePanicHandlers)
    XCTAssertTrue(s.osdMessages)
    XCTAssertTrue(s.showSubtitles)
    XCTAssertFalse(s.useNamesDB)
    XCTAssertFalse(s.useCovers)
    XCTAssertEqual(s.backgroundStyle, .gradient)
  }

  func test_defaultsKeys_areTheOnesTVLibraryViewReads() {
    XCTAssertEqual(ConfigInterfaceDefaultsKey.backgroundStyle, "library_background_style")
    XCTAssertEqual(ConfigInterfaceDefaultsKey.showSubtitles, "library_show_subtitles")
  }
}
