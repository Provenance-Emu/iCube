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

  func testPlainBodyIsReturnedAsIs() {
    let plain = Data(#"{"items":[]}"#.utf8)
    XCTAssertEqual(Gzip.inflatedIfCompressed(plain), plain)
  }

  func testTruncatedGzipIsRejected() {
    XCTAssertNil(Gzip.inflatedIfCompressed(compressed.prefix(compressed.count - 3)))
  }
}
