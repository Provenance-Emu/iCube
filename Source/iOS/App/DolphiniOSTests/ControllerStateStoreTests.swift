// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

final class ControllerStateStoreTests: XCTestCase {
  /// The store reads the phone service's rows off the main actor, under its own copy of the key.
  @MainActor
  func testThePhoneRowsAreReadUnderThePhoneServicesKey() throws {
    XCTAssertEqual(ControllerStateStore.ownedPhoneEntriesKey, PhoneControllerService.ownedEntriesKey)

    let suite = "ControllerStateStoreTests.phones"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    PhoneControllerService.setOwnedEntries(
      ["pid-joe": DSUEntry(description: "Joe's iPhone", address: "10.0.0.2", port: 26760)], in: defaults)

    XCTAssertEqual(ControllerStateStore.ownedPhoneDescriptions(in: defaults), ["pid-joe": "Joe's iPhone"])
    XCTAssertEqual(
      ControllerStateStore.phoneDevices(connected: ["DSUClient/0/Joe's iPhone"], defaults: defaults),
      [PhoneDevice(pid: "pid-joe", qualifier: "DSUClient/0/Joe's iPhone", name: "Joe's iPhone")])
  }
}
