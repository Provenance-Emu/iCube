// DolphiniOSTests/CpuEngineResolvedTests.swift
// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class CpuEngineResolvedTests: XCTestCase {
  func test_jitEngines_fallBackWithoutJit() {
    XCTAssertEqual(CpuEngine.resolved(stored: .jit64, acquiredJit: false), .cachedInterpreter)
    XCTAssertEqual(CpuEngine.resolved(stored: .jitARM64, acquiredJit: false), .cachedInterpreter)
  }

  func test_passesThroughOtherwise() {
    for engine in [CpuEngine.interpreter, .cachedInterpreter, .cachedInterpreterIR] {
      XCTAssertEqual(CpuEngine.resolved(stored: engine, acquiredJit: true), engine)
    }
    XCTAssertEqual(CpuEngine.resolved(stored: .interpreter, acquiredJit: false), .interpreter)
    XCTAssertEqual(CpuEngine.resolved(stored: .cachedInterpreter, acquiredJit: false), .cachedInterpreter)
    XCTAssertEqual(CpuEngine.resolved(stored: .cachedInterpreterIR, acquiredJit: false), .cachedInterpreterIR)
  }

  func testNativeChoicesAndForeignPreferences() {
    let interpreters: [CpuEngine] = [.interpreter, .cachedInterpreter, .cachedInterpreterIR]
    for native in [CpuEngine.jitARM64, .jit64] {
      XCTAssertEqual(CpuEngine.choices(acquiredJit: true, native: native), interpreters + [native])
      XCTAssertEqual(CpuEngine.choices(acquiredJit: false, native: native), interpreters)
      for stored in [CpuEngine.jit64, .jitARM64] {
        XCTAssertEqual(CpuEngine.resolved(stored: stored, acquiredJit: true, native: native), native)
        XCTAssertEqual(CpuEngine.resolved(stored: stored, acquiredJit: false, native: native), .cachedInterpreter)
      }
    }
    XCTAssertEqual(CpuEngine.choices(acquiredJit: true, native: nil), interpreters)
    XCTAssertEqual(CpuEngine.resolved(stored: .jitARM64, acquiredJit: true, native: nil), .cachedInterpreter)
    XCTAssertEqual(CpuEngine.from(raw: 3), CpuEngine.nativeJit ?? .cachedInterpreter)
  }

  func test_shortNames() {
    XCTAssertEqual(CpuEngine.interpreter.shortName, "INT")
    XCTAssertEqual(CpuEngine.cachedInterpreter.shortName, "CIR")
    XCTAssertEqual(CpuEngine.cachedInterpreterIR.shortName, "CIR-IR")
    XCTAssertEqual(CpuEngine.jit64.shortName, "JIT")
    XCTAssertEqual(CpuEngine.jitARM64.shortName, "JIT")
  }
}
