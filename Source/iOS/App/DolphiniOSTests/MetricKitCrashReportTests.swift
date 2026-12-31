// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest
@testable import iCube

final class MetricKitCrashReportTests: XCTestCase {
  /// Shaped like `MXCallStackTree.jsonRepresentation()`: a root frame is the innermost call and
  /// `subFrames` are its callers.
  private let segfaultJSON = Data("""
  {
    "callStackPerThread": true,
    "callStacks": [
      {
        "threadAttributed": false,
        "callStackRootFrames": [
          {"binaryName": "libsystem_kernel.dylib", "binaryUUID": "K", "offsetIntoBinaryTextSegment": 3476, "address": 1}
        ]
      },
      {
        "threadAttributed": true,
        "callStackRootFrames": [
          {
            "binaryName": "libsystem_platform.dylib", "binaryUUID": "P", "offsetIntoBinaryTextSegment": 2808, "address": 2,
            "subFrames": [
              {
                "binaryName": "PVlibDolphin-ios", "binaryUUID": "D", "offsetIntoBinaryTextSegment": 347584, "address": 3,
                "subFrames": [
                  {"binaryName": "iCube", "binaryUUID": "A", "offsetIntoBinaryTextSegment": 317520, "address": 4}
                ]
              }
            ]
          }
        ]
      }
    ]
  }
  """.utf8)

  private func report(
    json: Data? = nil, exceptionType: Int? = 1, signal: Int? = 11,
    terminationReason: String? = "Namespace SIGNAL, Code 11", build: String? = "1794551144"
  ) -> MetricKitCrashReport {
    MetricKitCrashReport(
      callStackTreeJSON: json ?? segfaultJSON, exceptionType: exceptionType, exceptionCode: nil,
      signal: signal, terminationReason: terminationReason, build: build)
  }

  func testUsesTheAttributedThreadInnermostFrameFirst() {
    XCTAssertEqual(report().frames.map(\.binaryName), ["libsystem_platform.dylib", "PVlibDolphin-ios", "iCube"])
  }

  func testReadsTheDocumentedShapeWithACallStackTreeWrapper() throws {
    let tree = try JSONSerialization.jsonObject(with: segfaultJSON)
    let wrapped = try JSONSerialization.data(withJSONObject: ["callStackTree": tree])
    XCTAssertEqual(report(json: wrapped).frames, report().frames)
  }

  func testCulpritIsTheInnermostFrameInTheAppsOwnCode() {
    XCTAssertEqual(report().culprit?.binaryName, "PVlibDolphin-ios")
    XCTAssertEqual(report().culprit?.line, "PVlibDolphin-ios +0x54dc0")
  }

  // Reduced ICUBE-19N stack. The same binary faults and enters UIKit from LiveContainer.
  private func hostedReport(
    guest: String = "OtherGuest", host: String = "LiveContainerShared",
    backgroundRoot: [String: Any] = ["binaryName": "libsystem_pthread.dylib"],
    attributed: Bool = true, otherAttributed: Bool = false,
    entryUUID: String = "0D388A00-F125-3217-9604-6AA682B79B1A", fault: String? = nil,
    emptyThread: Bool = false
  ) throws -> MetricKitCrashReport {
    let uuid = "0D388A00-F125-3217-9604-6AA682B79B1A"
    var callers: [[String: Any]] = []
    let names = ["dyld", host, host, guest, "UIKitCore", "CoreFoundation", "UIKitCore", fault ?? guest]
    let uiKitUUID = UUID().uuidString
    for (index, name) in names.enumerated() {
      let image = index == 3 ? entryUUID : (name == guest ? uuid : UUID().uuidString)
      callers = [["binaryName": name, "binaryUUID": name == "UIKitCore" ? uiKitUUID : image, "subFrames": callers]]
    }
    var stacks: [[String: Any]] = [
      ["threadAttributed": attributed, "callStackRootFrames": callers],
      ["threadAttributed": otherAttributed, "callStackRootFrames": [backgroundRoot]],
    ]
    if emptyThread {
      stacks.insert(["threadAttributed": false, "callStackRootFrames": []], at: 1)
    }
    return report(json: try JSONSerialization.data(withJSONObject: ["callStacks": stacks]), build: "3.8.0")
  }

  // ICUBE-15M: UIKitCore faults above the guest that entered UIKit from LiveContainer.
  func testUIKitFaultRequiresVerifiedForeignGuestImage() throws {
    for (guest, uuid) in [
      ("ActionKart", "4C4C4416-5555-3144-A1A2-E1A4BA31C5EF"),
      ("YouTube", "01297087-97C4-33A2-B32B-C885E422F430"),
    ] {
      let verified = try hostedReport(guest: guest, entryUUID: uuid, fault: "UIKitCore", emptyThread: true)
      XCTAssertTrue(verified.isUnrelatedLiveContainerCrash, guest)
      XCTAssertFalse(try hostedReport(guest: guest, fault: "UIKitCore").isUnrelatedLiveContainerCrash)
      XCTAssertFalse(try hostedReport(entryUUID: uuid, fault: "UIKitCore").isUnrelatedLiveContainerCrash)
      XCTAssertFalse(try hostedReport(guest: guest, entryUUID: uuid, fault: "iCube").isUnrelatedLiveContainerCrash)
      for name in ["iCube", "PVlibDolphin-ios", "SkinKit", "??"] {
        let crash = try hostedReport(
          guest: guest, backgroundRoot: ["binaryName": name], entryUUID: uuid, fault: "UIKitCore", emptyThread: true)
        XCTAssertFalse(crash.isUnrelatedLiveContainerCrash, name)
      }
    }
  }

  func testKeepsActionKartUIKitFaultWithUnnamedZeroUUIDFrame() throws {
    // ICUBE-15M: this background root has no binaryName key, even though its caller is known.
    let unnamed: [String: Any] = [
      "binaryUUID": "00000000-0000-0000-0000-000000000000",
      "address": 6_758_696_656,
      "offsetIntoBinaryTextSegment": 6_758_696_656,
      "sampleCount": 1,
      "subFrames": [[
        "binaryName": "AXCoreUtilities",
        "binaryUUID": "B9F0A80C-4867-3175-BD7B-C7C0302D49D4",
        "offsetIntoBinaryTextSegment": 187_132,
      ]],
    ]
    let crash = try hostedReport(
      guest: "ActionKart", backgroundRoot: unnamed, entryUUID: "4C4C4416-5555-3144-A1A2-E1A4BA31C5EF",
      fault: "UIKitCore", emptyThread: true)
    XCTAssertNil(crash.parseError)
    XCTAssertFalse(crash.isUnrelatedLiveContainerCrash)
  }

  func testOnlyDropsAnIdentifiedForeignGuest() throws {
    XCTAssertTrue(try hostedReport(guest: "KisakBlack").isUnrelatedLiveContainerCrash)
    XCTAssertTrue(try hostedReport().isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(guest: "UIKitCore").isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(emptyThread: true).isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(otherAttributed: true).isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(host: "OtherFramework").isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(entryUUID: UUID().uuidString).isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(entryUUID: "").isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(attributed: false).isUnrelatedLiveContainerCrash)
    XCTAssertFalse(try hostedReport(backgroundRoot: ["binaryName": "??"]).isUnrelatedLiveContainerCrash)
    XCTAssertFalse(report(json: Data()).isUnrelatedLiveContainerCrash)
    XCTAssertFalse(report(build: "3.8.0").isUnrelatedLiveContainerCrash)
  }

  func testKeepsAppAndCoreEvidenceOnAnyThreadUnderLiveContainer() throws {
    for name in ["iCube", "custom-iCube", "PVlibDolphin-ios", "Dolphin", "libDolphin", "SkinKit"] {
      XCTAssertFalse(try hostedReport(guest: name).isUnrelatedLiveContainerCrash, name)
      XCTAssertFalse(try hostedReport(backgroundRoot: ["binaryName": name]).isUnrelatedLiveContainerCrash, name)
    }
  }

  func testNamesTheSignalAndMachException() {
    XCTAssertEqual(report().exceptionLabel, "SIGSEGV / EXC_BAD_ACCESS")
    XCTAssertEqual(report().title, "MetricKit crash: SIGSEGV / EXC_BAD_ACCESS in PVlibDolphin-ios")
  }

  func testFingerprintAndTagsIdentifyTheCrashSiteAndBuild() {
    let report = report()
    XCTAssertEqual(report.fingerprint, ["metrickit-crash", "SIGSEGV / EXC_BAD_ACCESS", "PVlibDolphin-ios +0x54dc0"])
    XCTAssertEqual(report.sentryTags["crash.binary"], "PVlibDolphin-ios")
    XCTAssertEqual(report.sentryTags["crash.build"], "1794551144")
    XCTAssertEqual(report.sentryTags["crash.source"], "metrickit")
  }

  /// Sentry's own handler catches these in the process, so the same crash usually has a Sentry
  /// event too. The tag and the lower level keep the two from being counted as two crashes.
  func testASignalTheInProcessHandlerCatchesIsMarkedAsAnOverlap() {
    let report = report()
    XCTAssertTrue(report.isCatchableInProcess)
    XCTAssertEqual(report.sentryTags["crash.in_process_handler"], "catchable")
    XCTAssertEqual(report.severity, .error)
  }

  func testStructuredWatchdogEventOverridesExplanation() {
    let prefix = "<RBSTerminateContext| domain:10 code: 0x8BADF00D explanation:scene-update watchdog\nWatchdogEvent: "
    let exit = report(terminationReason: prefix + "process-exit\nWatchdogVisibility: Background")
    XCTAssertEqual(exit.sentryTags["crash.watchdog_phase"], "termination")
    XCTAssertEqual(exit.fingerprint, ["metrickit-crash", "watchdog", "termination"])
    let scene = report(terminationReason: "code:2343432205\nWatchdogEvent: scene-update")
    XCTAssertEqual(scene.fingerprint, ["metrickit-crash", "watchdog", "scene-update"])
    XCTAssertNil(report(terminationReason: prefix + "unknown").sentryTags["crash.watchdog_phase"])
    XCTAssertNil(report(terminationReason: "code:11\nWatchdogEvent: process-exit").sentryTags["crash.watchdog_phase"])
  }

  func testRunningBoardWatchdogPhases() {
    let prefix = "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:"
    let exit = report(terminationReason: prefix + "Failed to terminate gracefully after 5.0s")
    let scene = report(terminationReason: prefix + "scene-update watchdog transgression")
    XCTAssertEqual(exit.terminationKind, "watchdog")
    XCTAssertEqual(exit.fingerprint, ["metrickit-crash", "watchdog", "termination"])
    XCTAssertEqual(scene.fingerprint, ["metrickit-crash", "watchdog", "scene-update"])
  }

  /// The launch watchdog ends the app with SIGKILL and code 0x8badf00d. No in-process handler
  /// sees it, so this is the only report of it.
  func testAWatchdogKillIsNamedAndFatal() {
    let report = report(
      exceptionType: 10, signal: 9, terminationReason: "Namespace FRONTBOARD, Code 2343432205")
    XCTAssertFalse(report.isCatchableInProcess)
    XCTAssertEqual(report.terminationKind, "watchdog")
    XCTAssertEqual(report.title, "MetricKit crash: SIGKILL / EXC_CRASH (watchdog) in PVlibDolphin-ios")
    XCTAssertEqual(report.sentryTags["crash.termination"], "watchdog")
    XCTAssertEqual(report.sentryTags["crash.in_process_handler"], "blind")
    XCTAssertEqual(report.severity, .fatal)
    XCTAssertEqual(report.fingerprint.first, "metrickit-crash")
  }

  func testTerminationCodesAreReadInDecimalAndHex() {
    XCTAssertEqual(report(terminationReason: "Namespace FRONTBOARD, Code 0x8badf00d").terminationKind, "watchdog")
    XCTAssertEqual(report(terminationReason: "Namespace RUNNINGBOARD, Code 3735883980").terminationKind, "locked file")
    XCTAssertEqual(report(terminationReason: "Namespace SPRINGBOARD, Code 0xc00010ff").terminationKind, "thermal")
    XCTAssertNil(report(terminationReason: "Namespace SIGNAL, Code 11").terminationKind)
    XCTAssertNil(report(terminationReason: nil).terminationKind)
  }

  func testUnknownNumbersAndUnparseableJSONStillProduceAReport() {
    let report = report(json: Data("not json".utf8), exceptionType: 99, signal: nil, terminationReason: nil, build: nil)
    XCTAssertTrue(report.frames.isEmpty)
    XCTAssertNil(report.culprit)
    XCTAssertEqual(report.exceptionLabel, "no signal / exception 99")
    XCTAssertEqual(report.parseError?.hasPrefix("JSON unreadable"), true)
    XCTAssertEqual(report.fingerprint.last, "unparsed-frames")
    XCTAssertEqual(report.sentryTags["crash.frames"], "unparsed")
    XCTAssertNil(report.sentryTags["crash.build"])
  }

  /// MetricKit's nesting for a `depth`-frame stack, built as text: Swift dictionaries this deep
  /// overflow the stack when serialized or freed.
  private func nestedStackJSON(depth: Int) -> Data {
    var frames = ""
    for level in 0 ..< depth {
      frames += "{\"binaryName\":\"PVFrame\",\"offsetIntoBinaryTextSegment\":\(level)"
      frames += level < depth - 1 ? ",\"subFrames\":[" : "}"
    }
    frames += String(repeating: "]}", count: depth - 1)
    return Data("{\"callStacks\":[{\"threadAttributed\":true,\"callStackRootFrames\":[\(frames)]}]}".utf8)
  }

  func testADeepStackFlattensInCallerOrder() {
    let depth = 200
    let report = report(json: nestedStackJSON(depth: depth))
    XCTAssertNil(report.parseError)
    XCTAssertEqual(report.frames.map(\.offset), (0 ..< UInt64(depth)).map { $0 })
  }

  /// `JSONSerialization` stops at 512 levels, about 250 frames: a stack-overflow crash must come
  /// out tagged, not as a frameless crash.
  func testAStackTooDeepForJSONSerializationIsReportedAsUnparsed() {
    let report = report(json: nestedStackJSON(depth: 2000))
    XCTAssertTrue(report.frames.isEmpty)
    XCTAssertEqual(report.parseError?.hasPrefix("JSON unreadable"), true)
    XCTAssertEqual(report.sentryTags["crash.frames"], "unparsed")
  }

  func testAPayloadWithoutCallStacksSaysSo() {
    let report = report(json: Data("{}".utf8))
    XCTAssertEqual(report.parseError, "no callStacks")
    XCTAssertTrue(report.frames.isEmpty)
  }
}
