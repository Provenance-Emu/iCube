// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube
import MacDesktopRules

final class DesktopPresenceTests: XCTestCase {
  private let answeredKeep = CloseBehaviorSettings(keepRunningInMenuBar: true, hideDockIcon: true, hasAnsweredPrompt: true)
  private let answeredQuit = CloseBehaviorSettings(keepRunningInMenuBar: false, hideDockIcon: true, hasAnsweredPrompt: true)

  func testStaysInMenuBarOnlyWhenAskedAndNoGameIsRunning() {
    XCTAssertEqual(DesktopPresence.afterLastWindowCloses(settings: answeredKeep, gameRunning: false, hasMenuBarItem: true),
                   .stayInMenuBar(hideDockIcon: true))
    XCTAssertEqual(DesktopPresence.afterLastWindowCloses(settings: answeredQuit, gameRunning: false, hasMenuBarItem: true), .quit)
  }

  func testFirstCloseAsks() {
    XCTAssertEqual(DesktopPresence.afterLastWindowCloses(settings: .initial, gameRunning: false, hasMenuBarItem: true), .ask)
  }

  func testRunningGameEndsWithItsWindowWithoutAsking() {
    XCTAssertEqual(DesktopPresence.afterLastWindowCloses(settings: answeredKeep, gameRunning: true, hasMenuBarItem: true), .quit)
    XCTAssertEqual(DesktopPresence.afterLastWindowCloses(settings: .initial, gameRunning: true, hasMenuBarItem: true), .quit)
  }

  func testQuitsWhenThereIsNoMenuBarItemToComeBackThrough() {
    XCTAssertEqual(DesktopPresence.afterLastWindowCloses(settings: answeredKeep, gameRunning: false, hasMenuBarItem: false), .quit)
    XCTAssertEqual(DesktopPresence.afterLastWindowCloses(settings: .initial, gameRunning: false, hasMenuBarItem: false), .quit)
  }

  func testShippedKeepRunningSwitchIsReusedAndCountsAsAnswered() {
    let suite = "DesktopPresenceTests"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }

    XCTAssertEqual(DesktopPresence.closeBehaviorStore(defaults: defaults).load(), .initial)
    defaults.set(false, forKey: DesktopPresence.keepRunningDefaultsKey)
    let settings = DesktopPresence.closeBehaviorStore(defaults: defaults).load()
    XCTAssertFalse(settings.keepRunningInMenuBar)
    XCTAssertTrue(settings.hasAnsweredPrompt)
  }

  func testBackgroundActivityFollowsLibrarySharing() {
    XCTAssertTrue(DesktopPresence.needsBackgroundActivity(sharingLibrary: true))
    XCTAssertFalse(DesktopPresence.needsBackgroundActivity(sharingLibrary: false))
  }

  func testMenuChecksReflectTheSwitches() {
    for sharing in [true, false] {
      for keepRunning in [true, false] {
        for hideDock in [true, false] {
          let settings = CloseBehaviorSettings(keepRunningInMenuBar: keepRunning, hideDockIcon: hideDock, hasAnsweredPrompt: true)
          let rows = DesktopPresence.menu(sharingLibrary: sharing, settings: settings)
          XCTAssertEqual(checked(.toggleSharing, in: rows), sharing)
          XCTAssertEqual(checked(.toggleKeepRunning, in: rows), keepRunning)
          XCTAssertEqual(checked(.toggleHideDockIcon, in: rows), keepRunning && hideDock)
          XCTAssertEqual(checked(.openWindow, in: rows), false)
          XCTAssertEqual(checked(.quit, in: rows), false)
        }
      }
    }
  }

  func testHideDockIconIsOnlyChoosableWhileKeepingRunning() {
    XCTAssertEqual(enabled(.toggleHideDockIcon, in: DesktopPresence.menu(sharingLibrary: false, settings: answeredKeep)), true)
    XCTAssertEqual(enabled(.toggleHideDockIcon, in: DesktopPresence.menu(sharingLibrary: false, settings: answeredQuit)), false)
    XCTAssertEqual(enabled(.toggleKeepRunning, in: DesktopPresence.menu(sharingLibrary: false, settings: answeredQuit)), true)
  }

  func testMenuOpensFirstQuitsLastAndStatesSharingInWords() {
    let on = DesktopPresence.menu(sharingLibrary: true, settings: answeredKeep)
    let off = DesktopPresence.menu(sharingLibrary: false, settings: answeredKeep)
    XCTAssertEqual(actions(in: on), [.openWindow, .toggleSharing, .toggleKeepRunning, .toggleHideDockIcon, .quit])
    XCTAssertEqual(statusLines(in: on).count, 1)
    XCTAssertEqual(statusLines(in: off).count, 1)
    XCTAssertNotEqual(statusLines(in: on), statusLines(in: off))
  }

  // MARK: - Open Recent

  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  func testRecentGamesAreNewestFirstAndOnlyThoseStillInTheLibrary() {
    let library = [(gameID: "GALE01", title: "Melee"), (gameID: "RMGE01", title: "Galaxy")]
    let lastPlayed = [
      "GALE01": now.addingTimeInterval(-60),
      "RMGE01": now,
      "GONE01": now.addingTimeInterval(10),
    ]
    let recent = DesktopPresence.recentGames(library: library, lastPlayed: lastPlayed, clearedAt: nil)
    XCTAssertEqual(recent.map(\.gameID), ["RMGE01", "GALE01"])
    XCTAssertEqual(recent.map(\.title), ["Galaxy", "Melee"])
  }

  func testRecentGamesLeaveOutWhatWasPlayedBeforeClearing() {
    let library = [(gameID: "GALE01", title: "Melee"), (gameID: "RMGE01", title: "Galaxy")]
    let lastPlayed = ["GALE01": now.addingTimeInterval(-60), "RMGE01": now.addingTimeInterval(60)]
    let recent = DesktopPresence.recentGames(library: library, lastPlayed: lastPlayed, clearedAt: now)
    XCTAssertEqual(recent.map(\.gameID), ["RMGE01"])
  }

  func testRecentGamesAreCappedAndListEachGameIDOnce() {
    var library: [(gameID: String, title: String)] = [(gameID: "G0", title: "Disc 1"), (gameID: "G0", title: "Disc 2")]
    var lastPlayed: [String: Date] = ["G0": now]
    for index in 1 ... 20 {
      library.append((gameID: "G\(index)", title: "Game \(index)"))
      lastPlayed["G\(index)"] = now.addingTimeInterval(TimeInterval(-index))
    }
    let recent = DesktopPresence.recentGames(library: library, lastPlayed: lastPlayed, clearedAt: nil)
    XCTAssertEqual(recent.count, DesktopPresence.openRecentLimit)
    XCTAssertEqual(recent.first, DesktopPresence.RecentGame(gameID: "G0", title: "Disc 1", lastPlayed: now))
    XCTAssertEqual(Set(recent.map(\.gameID)).count, recent.count)
  }

  func testRecentGamesUseTheBaseGameTitleOverAPatchedVariant() {
    struct Entry: ModdedLibraryEntry {
      let filePath: String
      let gameID: String
      let title: String
    }
    let entries = [
      Entry(filePath: "/patched/Melee 20XX.iso", gameID: "GALE01", title: "Melee 20XX"),
      Entry(filePath: "/games/Melee.iso", gameID: "GALE01", title: "Melee"),
    ]
    let library = DesktopPresence.launchableGames(in: entries) { $0.hasPrefix("/patched/") }
    let recent = DesktopPresence.recentGames(library: library, lastPlayed: ["GALE01": now], clearedAt: nil)
    XCTAssertEqual(recent.map(\.title), ["Melee"])
  }

  func testNoRecentGamesWithoutHistory() {
    XCTAssertTrue(DesktopPresence.recentGames(library: [(gameID: "GALE01", title: "Melee")], lastPlayed: [:], clearedAt: nil).isEmpty)
  }

  // MARK: - Helpers

  private func actions(in rows: [DesktopPresence.MenuRow]) -> [DesktopPresence.MenuAction] {
    rows.compactMap { if case .action(let action, _, _, _) = $0 { return action } else { return nil } }
  }

  private func statusLines(in rows: [DesktopPresence.MenuRow]) -> [String] {
    rows.compactMap { if case .status(let text) = $0 { return text } else { return nil } }
  }

  private func checked(_ wanted: DesktopPresence.MenuAction, in rows: [DesktopPresence.MenuRow]) -> Bool? {
    for case .action(let action, _, let checked, _) in rows where action == wanted { return checked }
    return nil
  }

  private func enabled(_ wanted: DesktopPresence.MenuAction, in rows: [DesktopPresence.MenuRow]) -> Bool? {
    for case .action(let action, _, _, let enabled) in rows where action == wanted { return enabled }
    return nil
  }

  @MainActor
  func testLibraryQueueDeliversOnceWhenTheLibraryIsListening() {
    let center = NotificationCenter()
    let name = Notification.Name("test.queue.launch")
    let delivered = expectation(forNotification: name, object: nil, notificationCenter: center) { note in
      note.userInfo?["gameID"] as? String == "GALE01"
    }
    let start = Date()
    LibraryObserverQueue.enqueue(name, userInfo: ["gameID": "GALE01"], now: start)
    XCTAssertEqual(LibraryObserverQueue.flush(now: start.addingTimeInterval(3), center: center), [name])
    wait(for: [delivered], timeout: 1)
    XCTAssertEqual(LibraryObserverQueue.flush(now: start.addingTimeInterval(4), center: center), [])
  }

  @MainActor
  func testLibraryQueueDropsStaleRequests() {
    let start = Date()
    LibraryObserverQueue.enqueue(Notification.Name("test.queue.stale"), now: start)
    let late = start.addingTimeInterval(LibraryObserverQueue.expiry + 1)
    XCTAssertEqual(LibraryObserverQueue.flush(now: late, center: NotificationCenter()), [])
  }
}
