// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import XCTest

@testable import iCube

final class ThermalPressureMonitorTests: XCTestCase {
  @MainActor
  func testHotLaunchRelapseAndRecovery() async throws {
    let center = NotificationCenter()
    var current: ProcessInfo.ThermalState = .serious
    let monitor = ThermalPressureMonitor(center: center, cooldown: .milliseconds(25)) { current }
    var reductions: [Bool] = []
    let observer = monitor.$reduceEffects.sink { reductions.append($0) }
    defer { observer.cancel() }

    func report(_ newState: ProcessInfo.ThermalState) async {
      current = newState
      center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
      XCTAssertEqual(monitor.state, newState)
    }

    XCTAssertTrue(monitor.reduceEffects)
    await report(.fair)
    XCTAssertTrue(monitor.reduceEffects)
    await report(.critical)
    try await Task.sleep(for: .milliseconds(75))
    XCTAssertEqual(reductions, [true])

    await report(.nominal)
    let restored = expectation(description: "Effects restored after cooldown")
    let subscription = monitor.$reduceEffects.filter { !$0 }.prefix(1).sink { _ in restored.fulfill() }
    defer { subscription.cancel() }
    await fulfillment(of: [restored], timeout: 2)
    XCTAssertEqual(reductions, [true, false])
  }
}
