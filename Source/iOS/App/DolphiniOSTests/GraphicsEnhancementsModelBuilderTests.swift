// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import XCTest

@testable import iCube

final class GraphicsEnhancementsModelBuilderTests: XCTestCase {
  private var changes: [GraphicsEnhancementsChange] = []
  private func model(_ state: GraphicsEnhancementsState = GraphicsEnhancementsState()) -> MenuModel {
    GraphicsEnhancementsModelBuilder.make(state: state) { self.changes.append($0) }
  }

  private func state(_ edit: (inout GraphicsEnhancementsState) -> Void) -> GraphicsEnhancementsState {
    var s = GraphicsEnhancementsState()
    edit(&s)
    return s
  }

  func test_resolutionMetadata_usesNativeDefault_andExplainsGameOverride() {
    var value = GraphicsEnhancementsState()
    value.efbScale = 1
    value.efbOverride = .none
    XCTAssertFalse(model(value).item(id: "efb-scale")!.isModified)
    XCTAssertNil(model(value).item(id: "efb-scale")!.disabledReason)
    value.efbScale = 3
    value.efbOverride = .game
    XCTAssertTrue(model(value).item(id: "efb-scale")!.isModified)
    XCTAssertFalse(model(value).item(id: "efb-scale")!.isEnabled)
    XCTAssertTrue(model(value).item(id: "efb-scale")!.disabledReason!.contains("game"))
  }

  private let baseRows = [
    "efb-scale", "anisotropy", "msaa", "ssaa", "output-resampling", "true-color", "disable-copy-filter",
    "widescreen-hack", "hdr-output", "gpu-texture-decoding", "disable-fog", "arbitrary-mipmap",
  ]

  func test_rowOrder_matchesTheOldScreen() {
    XCTAssertEqual(model().allItems.map(\.id), baseRows)
    XCTAssertEqual(model().sections.map(\.header), ["Internal Resolution", "Texture Filtering", "Enhancements", "Compatibility"])
  }

  func test_metalFXRow_onlyWhereSupported_rightAfterTheScale() {
    XCTAssertNil(model().item(id: "metalfx-upscale"))
    let m = model(state { $0.metalFXSupported = true })
    XCTAssertEqual(m.sections[0].items.map(\.id), ["efb-scale", "metalfx-upscale"])
  }

  /// Apple TV runs MetalFX from tvOS 27.2, and the row went missing there more than once. The builder has no platform
  /// switch: on tvOS the row is built exactly as here whenever the bridge reports support.
  func test_metalFXRow_isBuiltForAppleTV_whenSupported() {
    let m = model(state { $0.metalFXSupported = true
      $0.efbScale = EfbScaleChoice.native.rawValue
    })
    let row = m.item(id: "metalfx-upscale")
    XCTAssertNotNil(row, "the tvOS Enhancements leaf builds the same model")
    XCTAssertEqual(row?.isEnabled, true)
    XCTAssertEqual(m.section(containing: "metalfx-upscale")?.id, "internal-resolution")
  }

  /// The test target runs on iOS only, so guard tvOS in the sources: nothing that shows the MetalFX option, decides
  /// whether it is supported, or builds the core's MetalFX code may be compiled out of tvOS again.
  func test_metalFX_isNotCompiledOutOfTVOS() throws {
    let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let repo = app.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let sources = [
      "Common/UI/Settings/SwiftUI/Leaves/GraphicsEnhancementsModelBuilder.swift",
      "Common/UI/Settings/SwiftUI/Leaves/GraphicsEnhancementsView.swift",
      "Common/Swift/PauseMenuView.swift",
      "Common/Bridging/DOLConfigBridge.mm",
    ]
    var offenders: [String] = []
    for path in sources {
      let lines = try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
      var mentions = 0
      // Code only: a comment about MetalFX left outside an iOS-only #if must not count as the option being built.
      for (number, line) in lines.enumerated() where line.range(of: "metalfx", options: .caseInsensitive) != nil
        && !Self.isComment(line) {
        mentions += 1
        if Self.tvOSSkipsLine(number, of: lines) { offenders.append("\(path):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))") }
      }
      XCTAssertGreaterThan(mentions, 0, "\(path) has no MetalFX code outside comments: update this test")
    }
    XCTAssertTrue(offenders.isEmpty, "MetalFX code compiled out of tvOS:\n" + offenders.joined(separator: "\n"))

    // The bridge must check the tvOS version itself: older tvOS can carry an unsupported MetalFX (iFly IFLY-8).
    let bridge = try String(contentsOf: app.appendingPathComponent("Common/Bridging/DOLConfigBridge.mm"), encoding: .utf8)
    let supported = try XCTUnwrap(bridge.range(of: "+ (BOOL)gfxMetalFXSpatialUpscaleSupported"))
    let body = bridge[supported.upperBound...].prefix(1500)
    XCTAssertNotNil(body.range(of: #"@available\([^)]*tvOS 27\.2"#, options: .regularExpression),
                    "gfxMetalFXSpatialUpscaleSupported must gate tvOS on @available(tvOS 27.2)")

    // The core builds the upscaler for tvOS devices and weak-links MetalFX there.
    let cmake = try String(contentsOf: repo.appendingPathComponent("Source/Core/VideoBackends/Metal/CMakeLists.txt"), encoding: .utf8)
    let lines = cmake.components(separatedBy: "\n")
    let sourcesLine = try XCTUnwrap(lines.firstIndex { $0.contains("target_sources(videometal PRIVATE MTLSpatialUpscaler.mm") },
                                    "MTLSpatialUpscaler.mm is no longer built")
    let condition = try XCTUnwrap(lines[..<sourcesLine].last { $0.trimmingCharacters(in: .whitespaces).hasPrefix("if(") })
    XCTAssertTrue(condition.contains("tvOS"), "MTLSpatialUpscaler.mm is not built for tvOS: \(condition)")
    XCTAssertTrue(cmake.contains("\"-weak_framework MetalFX\""), "the tvOS core must weak-link MetalFX")
  }

  private static func isComment(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    return trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*")
  }

  private enum TVBranch { case skipsTV, onlyTV, either }

  /// Whether tvOS compiles out line `index`: inside `#if os(iOS)` (or another list of non-tvOS platforms), `#if !os(tvOS)`,
  /// or the `#else` of `#if os(tvOS)`. Any other condition counts as compiled for tvOS.
  private static func tvOSSkipsLine(_ index: Int, of lines: [String]) -> Bool {
    // Per open #if: the branch tvOS is in now, and whether an earlier branch was tvOS's (so tvOS skips the rest).
    var stack: [(branch: TVBranch, tvTaken: Bool)] = []
    for line in lines[..<index] {
      let directive = line.trimmingCharacters(in: .whitespaces)
      let keyword = String(directive.prefix { !$0.isWhitespace && $0 != "(" })
      let condition = String(directive.dropFirst(keyword.count)).replacingOccurrences(of: " ", with: "")
      switch keyword {
      case "#if", "#ifdef":
        let branch = tvBranch(condition)
        stack.append((branch, branch == .onlyTV))
      case "#ifndef":
        let branch = tvBranch("!" + condition)
        stack.append((branch, branch == .onlyTV))
      case "#elseif", "#elif":
        if let last = stack.popLast() {
          let branch = last.tvTaken ? .skipsTV : tvBranch(condition)
          stack.append((branch, last.tvTaken || branch == .onlyTV))
        }
      case "#else":
        if let last = stack.popLast() { stack.append((last.tvTaken ? .skipsTV : .either, true)) }
      case "#endif":
        _ = stack.popLast()
      default:
        break
      }
    }
    return stack.contains { $0.branch == .skipsTV }
  }

  private static func tvBranch(_ condition: String) -> TVBranch {
    if condition == "os(tvOS)" || condition == "TARGET_OS_TV" { return .onlyTV }
    if condition == "!os(tvOS)" || condition == "!TARGET_OS_TV" || condition == "TARGET_OS_IOS" { return .skipsTV }
    // os(iOS), or several non-tvOS platforms joined by ||.
    let nonTV: Set<String> = ["os(iOS)", "os(macOS)", "os(visionOS)", "os(watchOS)", "targetEnvironment(macCatalyst)"]
    return condition.components(separatedBy: "||").allSatisfy { nonTV.contains($0) } ? .skipsTV : .either
  }

  func test_metalFXRow_stacksOnEveryScale() {
    for scale in [EfbScaleChoice.auto.rawValue, EfbScaleChoice.native.rawValue, 2, 3, 6] {
      let item = model(state { $0.metalFXSupported = true
        $0.efbScale = scale
      }).item(id: "metalfx-upscale")
      XCTAssertEqual(item?.isEnabled, true, "scale \(scale)")
    }
  }

  func test_metalFXRow_emitsItsOwnChange() {
    guard case .toggle(let binding)? = model(state { $0.metalFXSupported = true }).item(id: "metalfx-upscale")?.role else {
      return XCTFail("metalfx-upscale is not a toggle")
    }
    binding.wrappedValue = true
    XCTAssertEqual(changes, [.metalFXSpatialUpscale(true)])
    XCTAssertEqual(GraphicsEnhancementsState.sideEffects(of: .metalFXSpatialUpscale(true), in: GraphicsEnhancementsState()), [])
  }

  func test_thresholdRow_appearsAfterDetection() {
    let m = model(state { $0.arbitraryMipmapDetection = true })
    XCTAssertEqual(m.allItems.count, 13)
    XCTAssertEqual(m.allItems.suffix(2).map(\.id), ["arbitrary-mipmap", "arbitrary-mipmap-threshold"])
  }

  func test_everyRow_hasADescription() {
    for item in model(state { $0.arbitraryMipmapDetection = true }).allItems {
      XCTAssertFalse((item.description ?? "").isEmpty, item.id)
    }
  }

  func test_efbScale_disabledAndBadgedGame_whenTheGameOverridesIt() {
    let item = model(state { $0.efbOverride = .game }).item(id: "efb-scale")
    XCTAssertEqual(item?.isEnabled, false)
    XCTAssertEqual(item?.badge, L("Game"))
  }

  func test_efbScale_disabledAndBadgedAuto_whenRuntimeOverridesIt() {
    let item = model(state { $0.efbOverride = .auto }).item(id: "efb-scale")
    XCTAssertEqual(item?.isEnabled, false)
    XCTAssertEqual(item?.badge, L("Auto"))
  }

  func test_efbScale_enabledAndUnbadged_whenNothingOverridesIt() {
    let item = model(state { $0.efbOverride = .none }).item(id: "efb-scale")
    XCTAssertEqual(item?.isEnabled, true)
    XCTAssertNil(item?.badge)
  }

  func test_efbScale_options_followEfbMaxScale() {
    guard case .cycle(let options, _)? = model(state { $0.efbMaxScale = 4 }).item(id: "efb-scale")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map { $0.0 }, ["Auto (fit window)", "1x (Native)", "2x", "3x", "4x"])
    XCTAssertEqual(options.map { $0.1 }, [0, 1, 2, 3, 4].map { AnyHashable($0) })
  }

  func test_efbScale_storedAboveMax_keepsItsRealLabel() {
    let m = model(state { $0.efbMaxScale = 4
      $0.efbScale = 6
    })
    guard case .cycle(let options, _)? = m.item(id: "efb-scale")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map { $0.0 }.suffix(3), ["4x", "5x", "6x"])
    XCTAssertEqual(m.item(id: "efb-scale")?.currentValueTitle, "6x")
  }

  func test_efbScale_options_atMaxScaleOne_areAutoAndNativeOnly() {
    guard case .cycle(let options, _)? = model(state { $0.efbMaxScale = 1 }).item(id: "efb-scale")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map { $0.0 }, ["Auto (fit window)", "1x (Native)"])
  }

  func test_cycleOptions_useTheConfigValues() {
    guard case .cycle(let aniso, _)? = model().item(id: "anisotropy")?.role,
          case .cycle(let msaa, _)? = model().item(id: "msaa")?.role,
          case .cycle(let resampling, _)? = model().item(id: "output-resampling")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(aniso.map { $0.0 }, ["1x", "2x", "4x", "8x", "16x"])
    XCTAssertEqual(aniso.map { $0.1 }, [1, 2, 4, 8, 16].map { AnyHashable($0) })
    XCTAssertEqual(msaa.map { $0.0 }, ["None", "2x", "4x", "8x"])
    XCTAssertEqual(msaa.map { $0.1 }, [1, 2, 4, 8].map { AnyHashable($0) })
    XCTAssertEqual(resampling.map { $0.0 }, ["Default", "Bilinear", "B-Spline", "Mitchell-Netravali", "Catmull-Rom", "Sharp Bilinear", "Area Sampling"])
    XCTAssertEqual(resampling.map { $0.1 }, (0 ... 6).map { AnyHashable($0) })
  }

  func test_msaaTitle_containsMSAA() {
    XCTAssertEqual(model().item(id: "msaa")?.title, "Anti-Aliasing (MSAA)")
  }

  func test_ssaa_disabledWhileMsaaIsNone_andItsDescriptionSwitches() {
    let off = model(state { $0.msaa = 1 }).item(id: "ssaa")
    XCTAssertEqual(off?.isEnabled, false)
    XCTAssertEqual(off?.description, "Enable MSAA (above None) first to use supersampling.")
    let on = model(state { $0.msaa = 4 }).item(id: "ssaa")
    XCTAssertEqual(on?.isEnabled, true)
    XCTAssertTrue(on!.description!.hasPrefix("Supersampling renders MSAA samples"))
  }

  func test_thresholdRow_isAStepperWithTheOldRangeAndFormat() {
    let item = model(state { $0.arbitraryMipmapDetection = true }).item(id: "arbitrary-mipmap-threshold")
    guard case .stepper(let stepper)? = item?.role else { return XCTFail("stepper") }
    XCTAssertEqual(stepper.range, 0 ... 30)
    XCTAssertEqual(stepper.step, 0.1)
    XCTAssertEqual(item?.currentValueTitle, "0.50")
    stepper.value.wrappedValue = 3.25
    XCTAssertEqual(changes, [.arbitraryMipmapThreshold(3.25)])
  }

  func test_msaaLadder_normalisesStoredSampleCounts() {
    for (stored, shown) in [(0, 1), (1, 1), (2, 2), (3, 2), (4, 4), (5, 4), (7, 4), (8, 8), (16, 8)] {
      XCTAssertEqual(GraphicsEnhancementsState.normalizedMsaa(stored), shown, "stored \(stored)")
    }
  }

  func test_anisotropyLadder_snapsToTheStepBelow() {
    for (stored, shown) in [(-1, 1), (0, 1), (1, 1), (3, 2), (4, 4), (15, 8), (16, 16), (32, 16)] {
      XCTAssertEqual(GraphicsEnhancementsState.normalizedAnisotropy(stored), shown, "stored \(stored)")
    }
  }

  /// Every toggle row emits its OWN change with the value written; a mapping slip in any closure fails here.
  func test_everyToggleRow_emitsItsOwnChange() {
    let expected: [(String, (Bool) -> GraphicsEnhancementsChange)] = [
      ("ssaa", { .ssaa($0) }), ("true-color", { .trueColor($0) }), ("disable-copy-filter", { .disableCopyFilter($0) }),
      ("widescreen-hack", { .widescreenHack($0) }), ("hdr-output", { .hdrOutput($0) }),
      ("gpu-texture-decoding", { .gpuTextureDecoding($0) }), ("disable-fog", { .disableFog($0) }),
      ("arbitrary-mipmap", { .arbitraryMipmapDetection($0) }),
    ]
    let m = model()
    for (id, change) in expected {
      guard case .toggle(let binding)? = m.item(id: id)?.role else { XCTFail("\(id) is not a toggle")
        continue
      }
      changes = []
      binding.wrappedValue = true
      XCTAssertEqual(changes, [change(true)], id)
      changes = []
      binding.wrappedValue = false
      XCTAssertEqual(changes, [change(false)], id)
    }
  }

  func test_everyCycleRow_emitsItsOwnChange() {
    let expected: [(String, Int, GraphicsEnhancementsChange)] = [
      ("efb-scale", 3, .efbScale(3)), ("anisotropy", 16, .anisotropy(16)), ("msaa", 8, .msaa(8)), ("output-resampling", 6, .outputResampling(6)),
    ]
    let m = model()
    for (id, value, change) in expected {
      guard case .cycle(_, let selection)? = m.item(id: id)?.role else { XCTFail("\(id) is not a cycle")
        continue
      }
      changes = []
      selection.wrappedValue = AnyHashable(value)
      XCTAssertEqual(changes, [change], id)
    }
  }

  // MARK: Side effects

  private func effects(_ change: GraphicsEnhancementsChange, ssaa: Bool = false) -> [GraphicsEnhancementsSideEffect] {
    GraphicsEnhancementsState.sideEffects(of: change, in: state { $0.ssaa = ssaa })
  }

  func test_sideEffects_fitWindowHasNoAdaptiveController() {
    XCTAssertEqual(effects(.efbScale(0)), [])
  }

  func test_sideEffects_fixedScalesHaveNoAdaptiveController() {
    XCTAssertEqual(effects(.efbScale(1)), [])
    XCTAssertEqual(effects(.efbScale(4)), [])
  }

  func test_sideEffects_msaaToNoneClearsSSAAOnlyWhenItIsOn() {
    XCTAssertEqual(effects(.msaa(1), ssaa: true), [.clearSSAA])
    XCTAssertEqual(effects(.msaa(1), ssaa: false), [])
    XCTAssertEqual(effects(.msaa(2), ssaa: true), [])
  }

  func test_sideEffects_otherChangesHaveNone() {
    XCTAssertEqual(effects(.ssaa(true)), [])
    XCTAssertEqual(effects(.anisotropy(1), ssaa: true), [])
    XCTAssertEqual(effects(.arbitraryMipmapThreshold(1)), [])
  }

  func test_sideEffects_scaleChangesDoNotClearSSAA() {
    XCTAssertFalse(effects(.efbScale(2), ssaa: true).contains(.clearSSAA), "a scale pick does not clear SSAA")
  }
}
