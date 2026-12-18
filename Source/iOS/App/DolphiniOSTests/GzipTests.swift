// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTest

@testable import iCube

final class GzipTests: XCTestCase {
  /// `{"items":[]}`, gzip-compressed by Python's gzip module.
  private let compressed = Data(base64Encoded: "H4sIAAAAAAAC/6tWyixJzS1WsoqOrQUAHR9D6gwAAAA=")!

  func testGzipBodyInflates() throws {
    let inflated = try XCTUnwrap(Gzip.inflatedIfCompressed(compressed))
    XCTAssertEqual(String(decoding: inflated, as: UTF8.self), #"{"items":[]}"#)
  }

  /// The same body with a header CRC (FHCRC) added.
  private let withHeaderCRC = Data(base64Encoded: "H4sIAgAAAAAC/xKrq1bKLEnNLVayio6tBQAdH0PqDAAAAA==")!

  func testHeaderCRCIsChecked() throws {
    let inflated = try XCTUnwrap(Gzip.inflatedIfCompressed(withHeaderCRC))
    XCTAssertEqual(String(decoding: inflated, as: UTF8.self), #"{"items":[]}"#)
    var damaged = withHeaderCRC
    damaged[10] ^= 0xFF
    XCTAssertNil(Gzip.inflatedIfCompressed(damaged))
  }

  func testDamagedTrailerCRCIsRejected() {
    var damaged = compressed
    damaged[damaged.count - 8] ^= 0xFF
    XCTAssertNil(Gzip.inflatedIfCompressed(damaged))
  }

  func testPlainBodyIsReturnedAsIs() {
    let plain = Data(#"{"items":[]}"#.utf8)
    XCTAssertEqual(Gzip.inflatedIfCompressed(plain), plain)
  }

  func testTruncatedGzipIsRejected() {
    XCTAssertNil(Gzip.inflatedIfCompressed(compressed.prefix(compressed.count - 3)))
  }
}
