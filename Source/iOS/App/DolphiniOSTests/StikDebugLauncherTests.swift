// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class StikDebugLauncherTests: XCTestCase {
  func testRequestTargetsCurrentProcessUsingStikDebugScript() throws {
    let bundleID = "org.example.iCube+guest&pid=42"
    let url = try XCTUnwrap(StikDebugLauncher.makeEnableJITURL(bundleID: bundleID))
    let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(components.scheme, "stikdebug")
    XCTAssertEqual(components.host, "enable-jit")
    XCTAssertEqual(components.queryItems, [
      URLQueryItem(name: "bundle-id", value: bundleID),
      URLQueryItem(name: "pid", value: String(getpid())),
      URLQueryItem(name: "script-name", value: "universal.js"),
    ])
  }

  func testVerificationWaitsForTheForegroundAndALateAttachment() {
    var check = StikDebugVerification()
    for _ in 0 ..< 200 {
      XCTAssertEqual(check.sample(nil), .waiting)
    }
    XCTAssertEqual(check.sample(.notAcquired), .waiting)
    XCTAssertEqual(check.sample(.needsDebugger), .waiting)
    XCTAssertEqual(check.sample(.pendingBoot), .pendingBoot)
  }

  func testVerificationBoundsActiveWaitAndHonorsInterruptedAuthorization() {
    var check = StikDebugVerification()
    for _ in 0 ..< 10 {
      XCTAssertEqual(check.sample(.needsDebugger), .waiting)
    }
    XCTAssertEqual(check.sample(.needsDebugger), .unconfirmed)
    var interrupted = StikDebugVerification()
    XCTAssertEqual(interrupted.sample(.blocked), .blocked)
    var ready = StikDebugVerification()
    XCTAssertEqual(ready.sample(.ready), .ready)
  }

  func testReadinessUsesProcessStateAndTXMAuthorization() {
    func status(supported: Bool = true, acquired: Bool = true, txm: Bool = true,
                authorized: Bool = false, attached: Bool = false, blocked: Bool = false) -> JITReadiness {
      JITReadiness(supported: supported, acquired: acquired, txm: txm,
                   authorized: authorized, attached: attached, blocked: blocked)
    }
    XCTAssertEqual(status(supported: false, attached: true), .unavailable)
    XCTAssertEqual(status(acquired: false, attached: true), .notAcquired)
    XCTAssertEqual(status(txm: false), .ready)
    XCTAssertEqual(status(), .needsDebugger)
    XCTAssertEqual(status(attached: true), .pendingBoot)
    XCTAssertEqual(status(attached: true, blocked: true), .blocked)
    XCTAssertEqual(status(acquired: false, blocked: true), .blocked)
    XCTAssertEqual(status(authorized: true), .ready)
  }
}
