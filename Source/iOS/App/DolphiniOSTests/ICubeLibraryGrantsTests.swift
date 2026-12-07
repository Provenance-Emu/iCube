// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

/// Library grants are read live by the Continuity v2 listener: these decide what a paired device's token may do.
final class ICubeLibraryGrantsTests: XCTestCase {
  private let pid = "test-peer-" + UUID().uuidString
  private var sharedBefore = false

  override func setUp() {
    sharedBefore = UserDefaults.standard.bool(forKey: ContinuityDefaultsKeys.sharesLibrary)
  }

  override func tearDown() {
    ICubeLibraryGrants.remove(forPeerID: pid)
    UserDefaults.standard.set(sharedBefore, forKey: ContinuityDefaultsKeys.sharesLibrary)
  }

  func testANewlyPairedDeviceIsAskedPerGame() {
    XCTAssertNil(ICubeLibraryGrants.explicitGrant(forPeerID: pid))
    XCTAssertEqual(ICubeLibraryGrants.grant(forPeerID: pid), .askPerGame)
  }

  func testAGrantIsRememberedListedAndForgotten() {
    ICubeLibraryGrants.set(.everything, forPeerID: pid)
    XCTAssertEqual(ICubeLibraryGrants.grant(forPeerID: pid), .everything)
    XCTAssertEqual(ICubeLibraryGrants.all()[pid], .everything)
    ICubeLibraryGrants.remove(forPeerID: pid)
    XCTAssertNil(ICubeLibraryGrants.all()[pid])
  }

  func testLibraryScopesFollowTheSharingSwitchAndTheGrant() {
    UserDefaults.standard.set(false, forKey: ContinuityDefaultsKeys.sharesLibrary)
    XCTAssertEqual(ICubeHandoffHost.grantedScopes(for: pid), ["continue", "saves"])

    UserDefaults.standard.set(true, forKey: ContinuityDefaultsKeys.sharesLibrary)
    XCTAssertEqual(ICubeHandoffHost.grantedScopes(for: pid), ["continue", "saves", "browse", "copy"])

    ICubeLibraryGrants.set(.denied, forPeerID: pid)
    XCTAssertEqual(ICubeHandoffHost.grantedScopes(for: pid), ["continue", "saves"])
  }
}
