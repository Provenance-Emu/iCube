import XCTest
@testable import iCube

final class SharedAppAvailabilityTests: XCTestCase {
  private var defaults: UserDefaults!
  private var suiteName = ""

  override func setUp() {
    super.setUp()
    suiteName = "SharedAppAvailabilityTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
    defaults = nil
    super.tearDown()
  }

  /// The shape of Provenance's features.json: extra fields on every feature, which are ignored.
  private func file(iFly: String?, extra: String = "") -> Data {
    var features = [#""inAppFreeROMs": {"enabled": true, "minVersion": "1.0.0", "minBuildNumber": "100", "allowedAppTypes": ["standard", "lite"], "description": "x"}"#]
    if let iFly { features.append(#""iFlyAvailable": {"enabled": \#(iFly), "description": "Turn on when iFly is live."}"#) }
    if !extra.isEmpty { features.append(extra) }
    return Data(#"{"features": {\#(features.joined(separator: ", "))}}"#.utf8)
  }

  func testReadsEnabledAndIgnoresOtherFields() {
    XCTAssertTrue(SharedAppAvailability.isEnabled("iFlyAvailable", in: file(iFly: "true")))
    XCTAssertFalse(SharedAppAvailability.isEnabled("iFlyAvailable", in: file(iFly: "false")))
    XCTAssertTrue(SharedAppAvailability.isEnabled("inAppFreeROMs", in: file(iFly: "false")))
  }

  func testMissingKeyFileOrFlagReadsAsUnavailable() {
    XCTAssertFalse(SharedAppAvailability.isEnabled("iFlyAvailable", in: file(iFly: nil)))
    XCTAssertFalse(SharedAppAvailability.isEnabled("iFlyAvailable", in: nil))
    XCTAssertFalse(SharedAppAvailability.isEnabled("iFlyAvailable", in: Data(#"{"features": {"iFlyAvailable": {}}}"#.utf8)))
    XCTAssertFalse(SharedAppAvailability.isEnabled("iFlyAvailable", in: Data(#"{"features": {"iFlyAvailable": true}}"#.utf8)))
  }

  func testOnlyAJSONBooleanTurnsAFlagOn() {
    for value in [#""true""#, "1", "null"] {
      XCTAssertFalse(SharedAppAvailability.isEnabled("iFlyAvailable", in: file(iFly: value)), value)
    }
  }

  func testOneOddFeatureDoesNotSpoilTheRest() {
    let data = file(iFly: "true", extra: #""broken": "not an object", "alsoBroken": [1, 2]"#)
    XCTAssertEqual(SharedAppAvailability.decode(data)?["iFlyAvailable"], true)
    XCTAssertEqual(SharedAppAvailability.decode(data)?["broken"], false)
  }

  func testDataThatIsNotAFeatureFileDoesNotDecode() {
    for text in ["", "<html>Not Found</html>", "{}", #"{"features": []}"#] {
      XCTAssertNil(SharedAppAvailability.decode(Data(text.utf8)), text)
    }
  }

  func testGoodFileReplacesCacheAndReportsTheChange() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    XCTAssertFalse(SharedAppAvailability.apply(file(iFly: "false"), to: defaults, now: now))
    XCTAssertTrue(SharedAppAvailability.apply(file(iFly: "true"), to: defaults, now: now))
    XCTAssertTrue(SharedAppAvailability.isEnabled("iFlyAvailable", in: defaults.data(forKey: SharedAppAvailability.cacheKey)))
    XCTAssertEqual(defaults.object(forKey: SharedAppAvailability.checkedAtKey) as? Date, now)
  }

  func testFailedOrBadFetchKeepsTheGoodCache() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    SharedAppAvailability.apply(file(iFly: "true"), to: defaults, now: now)
    for bad in [nil, Data("<html>502</html>".utf8), Data("{}".utf8)] as [Data?] {
      XCTAssertFalse(SharedAppAvailability.apply(bad, to: defaults, now: now.addingTimeInterval(60)))
      XCTAssertTrue(SharedAppAvailability.isEnabled("iFlyAvailable", in: defaults.data(forKey: SharedAppAvailability.cacheKey)))
    }
  }

  func testFailedFetchRetriesAfterFifteenMinutes() {
    let failedAt = Date(timeIntervalSince1970: 1_800_000_000)
    SharedAppAvailability.apply(nil, to: defaults, now: failedAt)
    let checkedAt = defaults.object(forKey: SharedAppAvailability.checkedAtKey) as? Date
    XCTAssertFalse(SharedAppAvailability.isStale(checkedAt: checkedAt, now: failedAt.addingTimeInterval(15 * 60 - 1)))
    XCTAssertTrue(SharedAppAvailability.isStale(checkedAt: checkedAt, now: failedAt.addingTimeInterval(15 * 60)))
  }

  func testRefreshesAtMostEverySixHours() {
    let checked = Date(timeIntervalSince1970: 1_800_000_000)
    XCTAssertTrue(SharedAppAvailability.isStale(checkedAt: nil, now: checked))
    XCTAssertFalse(SharedAppAvailability.isStale(checkedAt: checked, now: checked.addingTimeInterval(6 * 60 * 60 - 1)))
    XCTAssertTrue(SharedAppAvailability.isStale(checkedAt: checked, now: checked.addingTimeInterval(6 * 60 * 60)))
    XCTAssertTrue(SharedAppAvailability.isStale(checkedAt: checked, now: checked.addingTimeInterval(-60)))
  }

  func testWordingNamesIFlyOnlyOnceItIsLive() {
    let live = [PlusWording.unlocks(iFlyAvailable: true), PlusWording.automaticCopying(iFlyAvailable: true),
                PlusWording.restoreGuidance(iFlyAvailable: true), PlusWording.alreadyHave(iFlyAvailable: true)]
    let notYet = [PlusWording.unlocks(iFlyAvailable: false), PlusWording.automaticCopying(iFlyAvailable: false),
                  PlusWording.restoreGuidance(iFlyAvailable: false), PlusWording.alreadyHave(iFlyAvailable: false)]
    for text in live { XCTAssertTrue(text.contains("iFly"), text) }
    for text in notYet { XCTAssertFalse(text.contains("iFly"), text) }
    for flag in [true, false] {
      for text in [PlusWording.unlocks(iFlyAvailable: flag), PlusWording.automaticCopying(iFlyAvailable: flag),
                   PlusWording.restoreGuidance(iFlyAvailable: flag)] {
        XCTAssertTrue(text.contains("Provenance"), text)
        XCTAssertTrue(text.contains("iCube"), text)
      }
    }
    XCTAssertEqual(PlusWording.unlocks(iFlyAvailable: true), L("One purchase unlocks Provenance, iFly and iCube."))
    XCTAssertEqual(PlusWording.unlocks(iFlyAvailable: false), L("One purchase unlocks Provenance and iCube."))
  }
}
