import XCTest
@testable import iCube

final class ICubeSaveStateMinterTests: XCTestCase {
  private actor Probe {
    var requests: [(Int, String?, UInt64)] = []
    func record(_ slot: Int, _ gameID: String?, _ session: UInt64) { requests.append((slot, gameID, session)) }
  }

  func test_failedFreshSaveCannotExportAnExistingStaleSlot99() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).s99")
    try Data("old state".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let probe = Probe()
    let minter = ICubeSaveStateMinter(saveSnapshot: { slot, gameID, session in
      await probe.record(slot, gameID, session)
      return nil
    })
    let minted = await minter.snapshot(gameID: "GALE01", boot: 7)
    XCTAssertNil(minted)
    let requests = await probe.requests
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.0, 99)
    XCTAssertEqual(requests.first?.1, "GALE01")
    XCTAssertEqual(requests.first?.2, 7)
    XCTAssertEqual(try Data(contentsOf: file), Data("old state".utf8))
  }
}
