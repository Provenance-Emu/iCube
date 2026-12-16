// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Sentry

/// Lightweight emulation FPS aggregator that uploads one sampled Sentry transaction per session.
///
/// The summary is tagged so sessions can be compared like with like: the console family, the
/// settings that change speed (`cfg.*`, read from `DOLPerfBridge.settingsSnapshot()`), one
/// fingerprint of those settings (`settings_fp`), and whether the device was hot or in Low Power
/// Mode. Device model, OS and release come from the SDK. The same numbers also go out as
/// Application Metrics (`emulation.*`), which is what dashboards and regression monitors read.
final class EmulationPerfSessionRecorder {
  /// A sample below this share of full speed counts as slow.
  private static let slowSpeedThreshold = 0.95
  private static let percentScale = 100.0

  static let shared = EmulationPerfSessionRecorder()

  private let queue = DispatchQueue(label: "org.icube.sentry.perf-session", qos: .utility)
  private let lock = NSLock()

  private var sessionID = UUID()
  private var shouldReport = false
  private var startedAt: Date?
  private var timer: DispatchSourceTimer?

  private var frameTimesMs: [Double] = []
  private var fpsSamples: [Double] = []
  private var speedSamples: [Double] = []
  private var gpuFrameMsSamples: [Double] = []
  private var gpuUpscaleMsSamples: [Double] = []
  private var lastRawFrameTimeMs: Double = -1
  private var settingsAtStart: [String: String] = [:]
  private var settingsObserved: [String: String]?
  private var thermalPeak = 0
  private var sawLowPower = false

  private init() {}

  func begin() {
    lock.lock()
    defer { lock.unlock() }

    stopTimerLocked()

    sessionID = UUID()
    // Nothing is sampled while the SDK is off (crash reports opted out), so no timer runs for a session that cannot be sent.
    #if DEBUG
    shouldReport = SentrySDK.isEnabled
    #else
    shouldReport = SentrySDK.isEnabled && Double.random(in: 0 ..< 1) < SentryTelemetryService.releaseSessionSampleRate
    #endif

    startedAt = Date()
    frameTimesMs.removeAll(keepingCapacity: true)
    fpsSamples.removeAll(keepingCapacity: true)
    speedSamples.removeAll(keepingCapacity: true)
    gpuFrameMsSamples.removeAll(keepingCapacity: true)
    gpuUpscaleMsSamples.removeAll(keepingCapacity: true)
    lastRawFrameTimeMs = -1
    settingsAtStart = [:]
    settingsObserved = nil
    thermalPeak = 0
    sawLowPower = false

    guard shouldReport else { return }

    // DidStart fires after boot, so per-game config overrides are already applied.
    settingsAtStart = DOLPerfBridge.settingsSnapshot()

    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
    // The handler carries its session, so a tick still running when the next game starts is dropped.
    let session = sessionID
    timer.setEventHandler { [weak self] in
      self?.sampleOnce(session: session)
    }
    timer.resume()
    self.timer = timer
  }

  /// Drops the session being measured without sending it. Called when crash reports are turned off:
  /// nothing measured before that, or while they stay off, is sent if they are turned on again before
  /// the game ends. The next game starts a new session.
  func discard() {
    lock.lock()
    defer { lock.unlock() }

    stopTimerLocked()
    shouldReport = false
    startedAt = nil
    frameTimesMs.removeAll(keepingCapacity: false)
    fpsSamples.removeAll(keepingCapacity: false)
    speedSamples.removeAll(keepingCapacity: false)
    gpuFrameMsSamples.removeAll(keepingCapacity: false)
    gpuUpscaleMsSamples.removeAll(keepingCapacity: false)
    lastRawFrameTimeMs = -1
    settingsAtStart = [:]
    settingsObserved = nil
  }

  func finishAndReportIfSampled() {
    lock.lock()
    let report = shouldReport
    let started = startedAt
    let frames = frameTimesMs
    let fps = fpsSamples
    let speed = speedSamples
    let gpuFrameMs = gpuFrameMsSamples
    let gpuUpscaleMs = gpuUpscaleMsSamples
    let settings = settingsAtStart
    let settingsEnd = settingsObserved
    let thermal = thermalPeak
    let lowPower = sawLowPower
    let id = sessionID
    stopTimerLocked()
    shouldReport = false
    startedAt = nil
    frameTimesMs.removeAll(keepingCapacity: false)
    fpsSamples.removeAll(keepingCapacity: false)
    speedSamples.removeAll(keepingCapacity: false)
    gpuFrameMsSamples.removeAll(keepingCapacity: false)
    gpuUpscaleMsSamples.removeAll(keepingCapacity: false)
    lastRawFrameTimeMs = -1
    settingsAtStart = [:]
    settingsObserved = nil
    lock.unlock()

    guard report, let started else { return }

    let stats = FrameTimeStats.from(frames, fps: fps, speed: speed)
    guard stats.totalSamples > 0 else { return }

    let gameID = TVEmulationBridge.currentGameID()
    let duration = Date().timeIntervalSince(started)
    var tags = EmulationPerfSessionTags.build(
      platform: consoleTag(for: gameID),
      settingsAtStart: settings,
      settingsAtEnd: settingsEnd,
      thermalPeak: thermal,
      lowPower: lowPower)
    #if !APPSTORE
    tags["game_id"] = gameID.isEmpty ? "unknown" : gameID
    #endif
    let speedP5 = EmulationPerfSessionTags.percentile(speed, 0.05)
    let slowPercent = EmulationPerfSessionTags.slowPercent(speed, threshold: Self.slowSpeedThreshold)
    let gpuFrameMean = mean(gpuFrameMs)
    let gpuUpscaleMean = mean(gpuUpscaleMs)

    let transaction = SentrySDK.startTransaction(
      name: "emulation.session",
      operation: "emulation.session",
      bindToScope: false)
    for (key, value) in tags {
      transaction.setTag(value: value, key: key)
    }
    transaction.setTag(value: id.uuidString, key: "session_id")

    transaction.setMeasurement(name: "fps.mean", value: NSNumber(value: stats.meanFps))
    transaction.setMeasurement(name: "fps.p50", value: NSNumber(value: fpsFromMs(stats.p50Ms)))
    transaction.setMeasurement(name: "fps.p90", value: NSNumber(value: fpsFromMs(stats.p90Ms)))
    transaction.setMeasurement(name: "fps.p95", value: NSNumber(value: fpsFromMs(stats.p95Ms)))
    transaction.setMeasurement(name: "frametime.p50_ms", value: NSNumber(value: stats.p50Ms))
    transaction.setMeasurement(name: "frametime.p90_ms", value: NSNumber(value: stats.p90Ms))
    transaction.setMeasurement(name: "frametime.p95_ms", value: NSNumber(value: stats.p95Ms))
    transaction.setMeasurement(name: "frametime.one_percent_low_ms", value: NSNumber(value: stats.onePercentLowMs))
    transaction.setMeasurement(name: "frametime.stdev_ms", value: NSNumber(value: stats.stdevMs))
    transaction.setMeasurement(name: "speed.mean", value: NSNumber(value: stats.meanSpeed))
    transaction.setMeasurement(name: "speed.p5", value: NSNumber(value: speedP5))
    transaction.setMeasurement(name: "speed.slow_pct", value: NSNumber(value: slowPercent))
    // No GPU timing (any backend but Metal, or MetalFX off) is no measurement, not a zero.
    if let gpuFrameMean {
      transaction.setMeasurement(name: "gpu.frame_ms.mean", value: NSNumber(value: gpuFrameMean))
    }
    if let gpuUpscaleMean {
      transaction.setMeasurement(name: "gpu.upscale_ms.mean", value: NSNumber(value: gpuUpscaleMean))
    }
    transaction.setMeasurement(name: "session.duration_s", value: NSNumber(value: duration))
    transaction.setMeasurement(name: "session.samples", value: NSNumber(value: stats.totalSamples))

    transaction.finish(status: .ok)

    // One point per session and metric. Application Metrics keep every attribute queryable, so a
    // monitor can watch e.g. p50(emulation.speed) per release for one device model and fingerprint.
    let attributes: [String: SentryAttributeValue] = tags.mapValues { $0 as SentryAttributeValue }
    let percent = SentryMetricOptions(unit: .percent, attributes: attributes)
    let milliseconds = SentryMetricOptions(unit: .millisecond, attributes: attributes)
    let metrics = SentrySDK.metrics
    metrics.distribution("emulation.speed", value: stats.meanSpeed * Self.percentScale, options: percent)
    metrics.distribution("emulation.speed.p5", value: speedP5 * Self.percentScale, options: percent)
    metrics.distribution("emulation.slow_time", value: slowPercent, options: percent)
    metrics.distribution(
      "emulation.fps", value: stats.meanFps, options: SentryMetricOptions(unit: .generic("fps"), attributes: attributes))
    metrics.distribution("emulation.frametime.p95", value: stats.p95Ms, options: milliseconds)
    metrics.distribution("emulation.frametime.one_percent_low", value: stats.onePercentLowMs, options: milliseconds)
    if let gpuFrameMean {
      metrics.distribution("emulation.gpu.frame", value: gpuFrameMean, options: milliseconds)
    }
    if let gpuUpscaleMean {
      metrics.distribution("emulation.gpu.upscale", value: gpuUpscaleMean, options: milliseconds)
    }
    metrics.count("emulation.sessions", value: 1, options: SentryMetricOptions(attributes: attributes))
  }

  // MARK: - Private

  private func sampleOnce(session: UUID) {
    let snap = DOLPerfBridge.snapshot()
    let fps = snap["fps"]?.doubleValue ?? 0
    let raw = snap["rawFrameTimeMs"]?.doubleValue ?? 0
    let speed = snap["speed"]?.doubleValue ?? 0
    let gpuFrameMs = snap["gpuFrameMs"]?.doubleValue ?? 0
    let gpuUpscaleMs = snap["gpuUpscaleMs"]?.doubleValue ?? 0
    let processInfo = ProcessInfo.processInfo
    let thermal = processInfo.thermalState.rawValue
    let lowPower = processInfo.isLowPowerModeEnabled
    // Read while the game still runs: at session end its per-game config layer is already gone.
    let settings = DOLPerfBridge.settingsSnapshot()
    // Asked after the read: the core stops being "running" before it drops those layers at shutdown,
    // so a read followed by "still running" saw the game's settings and not the base ones.
    let settingsAreLive = DOLPerfBridge.isCoreRunning()

    lock.lock()
    defer { lock.unlock() }
    guard shouldReport, session == sessionID else { return }

    // Device state and settings are observed on every tick, also while the frame time stands still.
    thermalPeak = max(thermalPeak, thermal)
    sawLowPower = sawLowPower || lowPower
    if settingsAreLive {
      settingsObserved = EmulationPerfSessionTags.settingsObservation(
        kept: settingsObserved, latest: settings, atStart: settingsAtStart)
    }

    if raw > 0, raw != lastRawFrameTimeMs {
      lastRawFrameTimeMs = raw
      frameTimesMs.append(raw)
      fpsSamples.append(fps)
      speedSamples.append(speed)
      // 0 means the backend does not report GPU time (anything but Metal).
      if gpuFrameMs > 0 { gpuFrameMsSamples.append(gpuFrameMs) }
      if gpuUpscaleMs > 0 { gpuUpscaleMsSamples.append(gpuUpscaleMs) }
    }
  }

  private func mean(_ samples: [Double]) -> Double? {
    samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count)
  }

  private func stopTimerLocked() {
    timer?.setEventHandler {}
    timer?.cancel()
    timer = nil
  }

  private func fpsFromMs(_ ms: Double) -> Double {
    guard ms > 0 else { return 0 }
    return 1000.0 / ms
  }

  private func consoleTag(for gameID: String) -> String {
    guard gameID.count >= 4 else { return "unknown" }
    if gameID.hasPrefix("R") || gameID.hasPrefix("S") || gameID.hasPrefix("W") {
      return "wii"
    }
    if gameID.hasPrefix("G") {
      return "gamecube"
    }
    return "unknown"
  }
}
