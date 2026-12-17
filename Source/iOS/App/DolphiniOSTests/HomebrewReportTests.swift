// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

/// The "Report This Title" mail draft (App Review guideline 4.7.1).
final class HomebrewReportTests: XCTestCase {
  private func fields(_ url: URL) throws -> [String: String] {
    let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
    return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
  }

  func testDraftGoesToSupportAndNamesTheTitle() throws {
    let title = HomebrewTestData.title("block-quest", name: "Block Quest", author: "Example Author")
    let url = try XCTUnwrap(HomebrewBrowser.reportURL(for: title))
    XCTAssertEqual(url.scheme, "mailto")
    XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, HomebrewBrowser.reportAddress)
    let fields = try fields(url)
    XCTAssertEqual(fields["subject"], "Report homebrew title: Block Quest (block-quest)")
    XCTAssertTrue(try XCTUnwrap(fields["body"]).contains("Catalogue ID: block-quest"))
    XCTAssertTrue(try XCTUnwrap(fields["body"]).contains("Author: Example Author"))
  }

  func testNameCannotAddFields() throws {
    let title = HomebrewTestData.title("odd", name: "A&cc=x@example.org+B=C")
    let fields = try fields(try XCTUnwrap(HomebrewBrowser.reportURL(for: title)))
    XCTAssertEqual(Set(fields.keys), ["subject", "body"])
    XCTAssertEqual(fields["subject"], "Report homebrew title: A&cc=x@example.org+B=C (odd)")
  }

  func testNonASCIINameStillMakesADraft() throws {
    let title = HomebrewTestData.title("ja", name: "ブロッククエスト")
    let fields = try fields(try XCTUnwrap(HomebrewBrowser.reportURL(for: title)))
    XCTAssertEqual(fields["subject"], "Report homebrew title: ブロッククエスト (ja)")
  }
}

/// The "Report This Mod" link goes to GameBanana's own report form for that mod.
final class ModReportTests: XCTestCase {
  func testReportLinkIsGameBananasFormForTheMod() {
    XCTAssertEqual(ModBrowser.reportURL(forModID: 6650)?.absoluteString, "https://gamebanana.com/support/add?s=Mod.6650")
  }
}
