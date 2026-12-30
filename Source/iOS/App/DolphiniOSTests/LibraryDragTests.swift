import Foundation
import XCTest
@testable import iCube

final class LibraryDragTests: XCTestCase {
  func testSplitWBFSOnCaseSensitiveStorage() {
    // Match by exact path even when the simulator's filesystem ignores case.
    let extensions = [
      "wbfs", "wbfS", "wbFs", "wbFS", "wBfs", "wBfS", "wBFs", "wBFS",
      "Wbfs", "WbfS", "WbFs", "WbFS", "WBfs", "WBfS", "WBFs", "WBFS",
    ]
    for ext in extensions {
      let image = URL(fileURLWithPath: "/games/title.\(ext)", isDirectory: false)
      let segment = String(image.path.dropLast()) + "1"
      XCTAssertFalse(LibraryDragPolicy.canExport(image, fileExists: { $0 == segment }), segment)
      XCTAssertTrue(LibraryDragPolicy.canExport(image, fileExists: { _ in false }), ext)
    }
  }

  func testOnlyTheReadersCompanionBlocksDragOnCaseSensitiveStorage() {
    let image = URL(fileURLWithPath: "/games/title.Wbfs", isDirectory: false)
    var files: Set<String> = ["/games/title.wbf1", "/games/title.WBF1"]
    XCTAssertTrue(LibraryDragPolicy.canExport(image, fileExists: files.contains))
    files.insert("/games/title.Wbf1")
    XCTAssertFalse(LibraryDragPolicy.canExport(image, fileExists: files.contains))
    files.remove("/games/title.Wbf1")
    XCTAssertTrue(LibraryDragPolicy.canExport(image, fileExists: files.contains))
  }

  func testStandaloneImagesAndSplitISOs() {
    func canExport(_ name: String) -> Bool {
      LibraryDragPolicy.canExport(URL(fileURLWithPath: "/games/\(name)", isDirectory: false))
    }

    XCTAssertTrue(canExport("title.iso"))
    XCTAssertTrue(canExport("title.rvz"))
    XCTAssertFalse(canExport("title.part0.iso"))
    XCTAssertFalse(canExport("title.PART1.ISO"))
    XCTAssertFalse(canExport("title.mod.json"))
    XCTAssertFalse(canExport("title.m3u"))
  }
}
