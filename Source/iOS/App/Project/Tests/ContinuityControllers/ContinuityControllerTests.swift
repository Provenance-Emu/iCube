import struct ContinuityKit.ContinuityV2Session
import Foundation
import PVContinuity
import XCTest
@testable import Host

@MainActor final class ContinuityControllerTests: XCTestCase {
  override func setUp() async throws {
    UserFolderUtil.root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: UserFolderUtil.root.appendingPathComponent("Software"), withIntermediateDirectories: true)
    TVLibraryBridge.registered = []
    TVEmulationBridge.launched = []
  }

  override func tearDown() async throws { try? FileManager.default.removeItem(at: UserFolderUtil.root) }

  func testLiveOfferExpiresWhenDolphinBootChanges() async throws {
    let host = ICubeLiveHandoff()
    let session = ContinuityV2Session(key: "GALE01", identity: .init(system: "com.provenance.gamecube", title: "Test", sizeBytes: 3))
    let game = UserFolderUtil.root.appendingPathComponent("Software/example.iso")
    try Data([1, 2, 3]).write(to: game)
    let digest = try ContinuityFileDigestCache.shared.digest(at: game)
    let boot = TVEmulationBridge.currentSessionIdentifier()
    await host.begin(session, boot: boot, medium: TVEmulationBridge.currentMediumGeneration(), disc: game, digest: digest)
    let original = await host.currentSession()
    XCTAssertEqual(original?.description, session)
    await host.begin(session, boot: boot, medium: TVEmulationBridge.currentMediumGeneration(), disc: game, digest: digest)
    let replacement = await host.currentSession()
    XCTAssertNotEqual(original?.id, replacement?.id)
    await host.begin(session, boot: boot + 1, medium: TVEmulationBridge.currentMediumGeneration(), disc: game, digest: digest)
    let stale = await host.currentSession()
    XCTAssertNil(stale)
    await host.end()
    let ended = await host.currentSession()
    XCTAssertNil(ended)
  }

  func testCancelledPairingApprovalFinishesWithoutUserResponse() async {
    let manager = HostApprovalManager()
    var finished = false
    let approval = Task {
      let allowed = await manager.awaitPairingApproval(peerName: "peer", code: "123456")
      XCTAssertFalse(allowed)
      finished = true
    }
    for _ in 0 ..< 1000 {
      if manager.pendingPairing != nil { break }
      await Task.yield()
    }
    let stalePrompt = manager.pendingPairing
    XCTAssertNotNil(stalePrompt)
    approval.cancel()
    for _ in 0 ..< 1000 {
      if finished { break }
      await Task.yield()
    }
    XCTAssertTrue(finished, "Cancellation must finish without an owner response")
    XCTAssertNil(manager.pendingPairing)
    // Cleanup makes the original failing implementation terminate, and
    // proves that a late answer is harmless after the repaired cancellation.
    stalePrompt?.respond(false)
    await approval.value
  }

  func testCancelledLibraryApprovalFinishesWithoutUserResponse() async {
    let manager = HostApprovalManager()
    var finished = false
    let approval = Task {
      let decision = await manager.awaitLibraryPullApproval(peerName: "peer", gameName: "game")
      XCTAssertEqual(decision, .denyOnce)
      finished = true
    }
    for _ in 0 ..< 1000 {
      if manager.pendingLibraryPull != nil { break }
      await Task.yield()
    }
    let stalePrompt = manager.pendingLibraryPull
    XCTAssertNotNil(stalePrompt)
    approval.cancel()
    for _ in 0 ..< 1000 {
      if finished { break }
      await Task.yield()
    }
    XCTAssertTrue(finished, "Cancellation must finish without an owner response")
    XCTAssertNil(manager.pendingLibraryPull)
    stalePrompt?.respond(.denyOnce)
    await approval.value
  }

  func testLatePairingResponderCannotClearReplacementPrompt() async {
    let manager = HostApprovalManager()
    let first = Task { await manager.awaitPairingApproval(peerName: "first", code: "111111") }
    for _ in 0 ..< 1000 {
      if manager.pendingPairing != nil { break }
      await Task.yield()
    }
    let old = manager.pendingPairing
    first.cancel()
    _ = await first.value
    let second = Task { await manager.awaitPairingApproval(peerName: "second", code: "222222") }
    for _ in 0 ..< 1000 {
      if manager.pendingPairing != nil { break }
      await Task.yield()
    }
    let current = manager.pendingPairing
    XCTAssertNotNil(current)
    old?.respond(true)
    old?.respond(false)
    XCTAssertEqual(manager.pendingPairing?.id, current?.id)
    current?.respond(true)
    let result = await second.value
    XCTAssertTrue(result)
    XCTAssertNil(manager.pendingPairing)
  }

  func testLibraryApprovalHonorsFirstResponseAndIgnoresLateReplacementAnswer() async {
    let manager = HostApprovalManager()
    let first = Task { await manager.awaitLibraryPullApproval(peerName: "first", gameName: "game") }
    for _ in 0 ..< 1000 {
      if manager.pendingLibraryPull != nil { break }
      await Task.yield()
    }
    let old = manager.pendingLibraryPull
    old?.respond(.allowOnce)
    old?.respond(.denyAlways)
    let result = await first.value
    XCTAssertEqual(result, .allowOnce)
    let second = Task { await manager.awaitLibraryPullApproval(peerName: "second", gameName: "game") }
    for _ in 0 ..< 1000 {
      if manager.pendingLibraryPull != nil { break }
      await Task.yield()
    }
    let current = manager.pendingLibraryPull
    old?.respond(.allowAlways)
    XCTAssertEqual(manager.pendingLibraryPull?.id, current?.id)
    current?.respond(.denyOnce)
    _ = await second.value
  }

  func testProviderRejectsTraversalAbsoluteAndSymlinkEscapes() async throws {
    let outside = UserFolderUtil.root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: outside) }
    try FileManager.default.createSymbolicLink(at: UserFolderUtil.root.appendingPathComponent("escape"), withDestinationURL: outside)
    let provider = ICubeContinuityFileProvider(currentGameFilePath: { nil })
    for path in ["../outside.iso", "/tmp/outside.iso", "escape/outside.iso", "Software/../outside.iso", ""] {
      let descriptor = FileDescriptor(kind: .gameFile, relativePath: path, sha256: "x", size: 1)
      do {
        _ = try await provider.destinationURL(for: descriptor)
        XCTFail("Accepted unsafe path: \(path)")
      } catch {}
    }
  }

  func testProviderAllowsOrdinarySoftwareAndStatePaths() async throws {
    let provider = ICubeContinuityFileProvider(currentGameFilePath: { nil })
    for path in ["Software/Game (USA).rvz", "StateSaves/GALE01.s01", "GC/USA/MemoryCardA.raw"] {
      let descriptor = FileDescriptor(kind: .gameFile, relativePath: path, sha256: "x", size: 1)
      let url = try await provider.destinationURL(for: descriptor)
      XCTAssertEqual(url.standardizedFileURL, UserFolderUtil.root.appendingPathComponent(path).standardizedFileURL)
    }
  }

  func testDigestCacheAvoidsRehashingUnchangedFile() throws {
    final class Counter: @unchecked Sendable {
      let lock = NSLock()
      var value = 0
      func increment() { lock.lock()
        value += 1
        lock.unlock()
      }
    }
    let counter = Counter()
    let file = UserFolderUtil.root.appendingPathComponent("Software/cache.iso")
    try Data("abc".utf8).write(to: file)
    let cache = ContinuityFileDigestCache { url in
      counter.increment()
      return try ContinuityHash.sha256Hex(ofFileAt: url)
    }
    let first = try cache.digest(at: file)
    let second = try cache.digest(at: file)
    XCTAssertEqual(first.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    XCTAssertEqual(second.sha256, first.sha256)
    XCTAssertEqual(counter.value, 1, "A 60-second poll must not hash unchanged multi-GB files again")
  }

  func testDigestCacheDetectsSameSizeWriteEvenWhenMtimeIsPreserved() throws {
    let file = UserFolderUtil.root.appendingPathComponent("Software/cache.iso")
    try Data("abc".utf8).write(to: file)
    let cache = ContinuityFileDigestCache()
    let old = try cache.digest(at: file)
    let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
    let handle = try FileHandle(forWritingTo: file)
    try handle.write(contentsOf: Data("xyz".utf8))
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    let fresh = try cache.digest(at: file)
    XCTAssertEqual(fresh.fingerprint.size, old.fingerprint.size)
    XCTAssertNotEqual(fresh.sha256, old.sha256)
    XCTAssertEqual(fresh.sha256, "3608bca1e44ea6c4d268eb6db02260269892c0b42b86bbf1e77a6fa16c3c9282")
  }

  func testDigestChangedDuringHashIsNotPublishedAndStableRetrySucceeds() throws {
    final class Mutation: @unchecked Sendable {
      var first = true
    }
    let mutation = Mutation()
    let file = UserFolderUtil.root.appendingPathComponent("Software/cache.iso")
    try Data("abc".utf8).write(to: file)
    let cache = ContinuityFileDigestCache { url in
      let digest = try ContinuityHash.sha256Hex(ofFileAt: url)
      if mutation.first {
        mutation.first = false
        try Data("xyz".utf8).write(to: url, options: .atomic)
      }
      return digest
    }
    XCTAssertThrowsError(try cache.digest(at: file))
    XCTAssertEqual(try cache.digest(at: file).sha256,
                   "3608bca1e44ea6c4d268eb6db02260269892c0b42b86bbf1e77a6fa16c3c9282")
  }

  func testDigestCacheSupportsConcurrentReadersOfTheSameFile() throws {
    final class Results: @unchecked Sendable {
      let lock = NSLock()
      var values: [String] = []
      func add(_ value: String) { lock.lock()
        values.append(value)
        lock.unlock()
      }
    }
    let results = Results()
    let file = UserFolderUtil.root.appendingPathComponent("Software/cache.iso")
    try Data("abc".utf8).write(to: file)
    let cache = ContinuityFileDigestCache()
    DispatchQueue.concurrentPerform(iterations: 8) { _ in
      do { results.add(try cache.digest(at: file).sha256) }
      catch { results.add("failed: \(error)") }
    }
    XCTAssertEqual(results.values.count, 8)
    XCTAssertEqual(Set(results.values), ["ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"])
  }
}
