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
    for seconds in 0 ..< 60 {
      XCTAssertEqual(check.sample(nil, elapsed: Double(seconds)), .waiting)
    }
    XCTAssertEqual(check.sample(.notAcquired, elapsed: 60), .waiting)
    XCTAssertEqual(check.sample(.needsDebugger, elapsed: 61), .waiting)
    XCTAssertEqual(check.sample(.pendingBoot, elapsed: 62), .pendingBoot)
  }

  func testVerificationBoundsBothWaitsAndHonorsInterruptedAuthorization() {
    var check = StikDebugVerification()
    for sample in 0 ..< 10 {
      XCTAssertEqual(check.sample(.needsDebugger, elapsed: Double(sample) / 2), .waiting)
    }
    XCTAssertEqual(check.sample(.needsDebugger, elapsed: 5), .unconfirmed)
    var inactive = StikDebugVerification()
    XCTAssertEqual(inactive.sample(nil, elapsed: 90), .unconfirmed)
    var interrupted = StikDebugVerification()
    XCTAssertEqual(interrupted.sample(.blocked, elapsed: 0), .blocked)
    var ready = StikDebugVerification()
    XCTAssertEqual(ready.sample(.ready, elapsed: 0), .ready)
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
    XCTAssertEqual(status(authorized: true), .ready)
  }
}
