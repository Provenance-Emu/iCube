import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import iCube

final class LibraryDragTests: XCTestCase {
  func testLibraryFileProviderDeliversTheOriginalBytes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let game = directory.appendingPathComponent("Acorn Fixture.dol")
    let bytes = Data((0 ... 255).map { UInt8($0) })
    try bytes.write(to: game)
    let provider = LibraryDragPolicy.provider(for: game)
    XCTAssertEqual(provider.suggestedName, "Acorn Fixture.dol")
    let loaded = await droppedURL(from: provider)
    let url = try XCTUnwrap(loaded)
    XCTAssertEqual(url.lastPathComponent, game.lastPathComponent)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    XCTAssertEqual(try Data(contentsOf: game), bytes)
  }

  func testDropAcceptsPlainFileURLDataAndRejectsWebURLs() async throws {
    let game = URL(fileURLWithPath: "/games/Acorn Fixture.dol")
    let plain = NSItemProvider(item: game.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
    let file = await droppedURL(from: plain)
    XCTAssertEqual(file, game)
    let web = try XCTUnwrap(URL(string: "https://example.org/game.iso"))
    let disguised = NSItemProvider(item: web.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
    let rejected = await droppedURL(from: disguised)
    XCTAssertNil(rejected)
  }

  private func droppedURL(from provider: NSItemProvider) async -> URL? {
    await withCheckedContinuation { continuation in
      LibraryFileDrop.loadURL(from: provider) { continuation.resume(returning: $0) }
    }
  }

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

  @MainActor
  func testActiveCardFollowsMissingAndReplacedDirectory() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("Game", isDirectory: true)
    let disc = folder.appendingPathComponent("title.part0.iso")
    let segment = folder.appendingPathComponent("title.part1.iso")
    let bytes = Data([1])
    let watcher = LibraryDragFiles()
    let steps = ["missing", "created", "moved", "replaced", "split"].map { expectation(description: $0) }
    let observation = Task {
      var next = 0
      await watcher.observe(disc) { available in
        guard next < steps.count, available == (next % 2 == 1) else { return }
        steps[next].fulfill()
        next += 1
      }
    }
    defer { observation.cancel() }
    await fulfillment(of: [steps[0]], timeout: 5)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    try bytes.write(to: disc)
    await fulfillment(of: [steps[1]], timeout: 5)
    try manager.moveItem(at: folder, to: root.appendingPathComponent("Previous", isDirectory: true))
    await fulfillment(of: [steps[2]], timeout: 5)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    try bytes.write(to: disc)
    await fulfillment(of: [steps[3]], timeout: 5)
    try bytes.write(to: segment)
    await fulfillment(of: [steps[4]], timeout: 5)
    observation.cancel()
    await observation.value
  }
}
