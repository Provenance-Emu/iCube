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

  func testSplitISORequiresCompanionsAndExactSpelling() {
    let segments: Set<String> = ["/games/title.part0.iso", "/games/title.part1.iso"]
    func canExport(_ name: String, files: Set<String>) -> Bool {
      LibraryDragPolicy.canExport(URL(fileURLWithPath: "/games/\(name)", isDirectory: false), fileExists: files.contains)
    }

    for index in 0 ... 2 {
      XCTAssertFalse(canExport("title.part\(index).iso", files: segments))
      XCTAssertTrue(canExport("title.part\(index).iso", files: []))
    }
    XCTAssertTrue(canExport("title.PART1.ISO", files: segments))
    XCTAssertTrue(canExport("title.part01.iso", files: segments))
    XCTAssertTrue(canExport("title.iso", files: segments))
    XCTAssertTrue(canExport("title.rvz", files: segments))
    XCTAssertFalse(canExport("title.mod.json", files: []))
    XCTAssertFalse(canExport("title.m3u", files: []))
  }

  func testExtractedDiscAndStandaloneExecutable() {
    let disc = URL(fileURLWithPath: "/games/disc/sys/main.dol", isDirectory: false)
    XCTAssertFalse(LibraryDragPolicy.canExport(disc, fileExists: { $0 == "/games/disc/sys/boot.bin" }))
    XCTAssertTrue(LibraryDragPolicy.canExport(disc, fileExists: { _ in false }))
    let standalone = URL(fileURLWithPath: "/games/main.dol", isDirectory: false)
    XCTAssertTrue(LibraryDragPolicy.canExport(standalone, fileExists: { _ in true }))
  }

  @MainActor
  func testActiveCardTracksCompanionChangesAndRemoval() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let disc = folder.appendingPathComponent("title.Wbfs")
    let segment = folder.appendingPathComponent("title.Wbf1")
    let bytes = Data([1])
    try bytes.write(to: disc)
    try bytes.write(to: segment)

    let watcher = LibraryDragFiles()
    let split = expectation(description: "split image")
    let single = expectation(description: "standalone image")
    let removed = expectation(description: "removed image")
    let observation = Task {
      var last: Bool?
      await watcher.observe(disc) { available in
        if available != last {
          if last == nil {
            XCTAssertFalse(available)
            split.fulfill()
          } else if available {
            single.fulfill()
          } else {
            removed.fulfill()
          }
          last = available
        }
      }
    }
    defer { observation.cancel() }
    await fulfillment(of: [split], timeout: 5)
    try FileManager.default.removeItem(at: segment)
    await fulfillment(of: [single], timeout: 5)
    try FileManager.default.removeItem(at: disc)
    await fulfillment(of: [removed], timeout: 5)
    observation.cancel()
    await observation.value
  }
}
