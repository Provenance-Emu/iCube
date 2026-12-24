// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Where the launch marker is kept between runs.
protocol LaunchSurvivalStore: AnyObject {
  func loadLaunchState() -> Data?
  func saveLaunchState(_ data: Data)
}

/// Only fixed labels reach diagnostics. An older marker has no host or phase.
enum LaunchPhase: String, Codable, Sendable {
  case startup, services, jit, afterJit, servicesComplete, active
}

/// The previous launch ended before it was marked as survived.
struct LaunchFailureReport: Equatable, Sendable {
  /// The build that failed, which may be older than the one running now.
  let build: String
  /// Whether that launch was the first one of its build: the "first open after an update" case.
  let wasFirstLaunchOfBuild: Bool
  /// From the failed launch's start to this launch. It bounds how long the failed run lasted.
  let secondsUntilNextLaunch: Int
  /// Launches in a row that did not survive, this one's predecessor included.
  let consecutiveFailures: Int

  var liveContainer: Bool?
  var phase: LaunchPhase? = .startup

  var title: String { "Previous launch ended in its first seconds" }

  var fingerprint: [String] {
    ["launch-not-survived", wasFirstLaunchOfBuild ? "first-of-build" : "repeat-launch"]
  }

  var sentryTags: [String: String] {
    var tags = [
      "launch.build": build,
      "launch.first_of_build": wasFirstLaunchOfBuild ? "yes" : "no",
      "launch.consecutive_failures": String(consecutiveFailures),
    ]
    if let liveContainer { tags["launch.livecontainer"] = liveContainer ? "yes" : "no" }
    if let phase { tags["launch.phase"] = phase.rawValue }
    return tags
  }
}

/// Notices a launch that never got past its first seconds, and says so on the next launch.
///
/// A launch-watchdog or memory kill raises no signal, so no crash handler reports it, and MetricKit
/// reports it a day later without saying how far the launch got. `beginLaunch` leaves a marker;
/// `markSurvived` clears it once the app has run for a while or the user has left it. A marker
/// still there at the next launch means the run in between died early in the foreground: a crash,
/// a kill, or the user closing the app within those seconds.
struct LaunchSurvivalTracker {
  /// How long a launch has to stay up to count as survived.
  static let survivalInterval: TimeInterval = 10

  private struct State: Codable {
    var build: String
    var startedAt: Date
    var survived: Bool
    var firstLaunchOfBuild: Bool
    var consecutiveFailures: Int
    var liveContainer: Bool?
    var phase: LaunchPhase?
  }

  let store: LaunchSurvivalStore
  let now: () -> Date

  /// Records this launch, and returns a report if the one before it did not survive.
  func beginLaunch(build: String, liveContainer: Bool? = nil) -> LaunchFailureReport? {
    let previous = load()
    var report: LaunchFailureReport?
    if let previous, !previous.survived {
      report = LaunchFailureReport(
        build: previous.build,
        wasFirstLaunchOfBuild: previous.firstLaunchOfBuild,
        secondsUntilNextLaunch: max(0, Int(now().timeIntervalSince(previous.startedAt))),
        consecutiveFailures: previous.consecutiveFailures + 1,
        liveContainer: previous.liveContainer, phase: previous.phase)
    }
    save(State(
      build: build, startedAt: now(), survived: false,
      firstLaunchOfBuild: previous?.build != build,
      consecutiveFailures: report?.consecutiveFailures ?? 0,
      liveContainer: liveContainer, phase: .startup))
    return report
  }

  func markPhase(_ phase: LaunchPhase) {
    guard var state = load(), !state.survived, state.phase != phase else { return }
    state.phase = phase
    save(state)
  }

  /// Only the first completion owns the milestone. Backgrounding or termination
  /// can clear the marker before the delayed main-queue callback runs.
  @discardableResult
  func markSurvived() -> Bool {
    guard var state = load(), !state.survived else { return false }
    state.survived = true
    state.consecutiveFailures = 0
    save(state)
    return true
  }

  private func load() -> State? {
    store.loadLaunchState().flatMap { try? JSONDecoder().decode(State.self, from: $0) }
  }

  private func save(_ state: State) {
    if let data = try? JSONEncoder().encode(state) { store.saveLaunchState(data) }
  }
}
