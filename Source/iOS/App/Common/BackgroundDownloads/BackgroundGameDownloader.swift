// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import UIKit

extension Notification.Name {
  /// Posted once a launch has matched the journal against the transfers the system still runs.
  static let backgroundGameDownloadsReconciled = Notification.Name("iCube.backgroundGameDownloadsReconciled")
}

/// Game files from remote libraries on one background `URLSession`, so a download keeps going while
/// iCube is suspended and finishes even if iOS ends the app meanwhile.
///
/// Every transfer's `taskDescription` is its journal record's id. A relaunch recreates the session
/// with the same identifier, the system hands back the transfers still running and delivers the
/// ones that ended, and the journal says which game and server each belongs to. A finished file is
/// moved into the journal folder (staged, size-checked, renamed) before the delegate returns,
/// because the system deletes it afterwards; the job that asked for it claims it from there.
///
/// A download started while iCube is in front runs on an ordinary session instead, which is much faster
/// than a background one (the system schedules background transfers on its own terms, even for one the
/// user is watching). When iCube leaves the foreground, each such transfer is stopped with its resume
/// data and carried on by the background session, from where it stopped when the server allows a range
/// request, or from the start otherwise.
///
/// Background transfers carry the headers they were created with. Nothing here refreshes a
/// credential: a transfer whose token stopped working ends as `accessDenied`, and its resume data
/// is dropped because it would replay the same header.
final class BackgroundGameDownloader: NSObject, GameFileFetching, @unchecked Sendable {
  static let identifier = (Bundle.main.bundleIdentifier ?? "org.dolphin-emu.dolphinios") + ".game-downloads"
  static let shared = BackgroundGameDownloader(identifier: identifier, journal: .shared)
  private static let log = ICubeLog.logger("RemoteDownloads")

  private typealias Waiter = CheckedContinuation<URL, any Error>

  private struct Observer {
    let ids: [String]
    let progress: @Sendable (Int64) -> Void
  }

  private let identifier: String
  private let journal: BackgroundDownloadJournal
  private let activationQueue = DispatchQueue(label: "iCube.game-downloads.activation", qos: .utility)
  private let lock = NSLock()
  private var session: URLSession?
  /// The ordinary session for transfers started while iCube is in front; made when first needed.
  private var foregroundSession: URLSession?
  /// iCube is in front, so a new transfer runs on `foregroundSession`.
  private var isInForeground = false
  /// `isInForeground` has been read from the app or a lifecycle notification at least once.
  private var isForegroundKnown = false
  /// Transfers on `foregroundSession`, by record id.
  private var foregroundIDs = Set<String>()
  /// Foreground transfers stopped to move to the background session: their cancellation is not a failure.
  private var handingOff = Set<ObjectIdentifier>()
  /// Records the caller cancelled while their transfer was moving: the move must not start them again.
  private var cancelledInHandoff = Set<String>()
  /// Stopped foreground transfers whose completion came before their resume data: the move answers their
  /// waiters if it cannot carry them on.
  private var completedInHandoff = Set<ObjectIdentifier>()
  /// Stopped foreground transfers already carried on whose completion has not come yet: it is set aside.
  private var handedOff = Set<ObjectIdentifier>()
  /// Keeps iCube running while foreground transfers move to the background session.
  private var handoffAssertion = UIBackgroundTaskIdentifier.invalid
  /// Moves to the background session still under way; the assertion ends when the last one does.
  private var handoffsUnderWay = 0
  /// Background transfers started from a foreground transfer's resume data, with the request to start over from
  /// if the background session will not take that data.
  private var resumedInHandoff: [ObjectIdentifier: URLRequest] = [:]
  private var tasks: [String: URLSessionDownloadTask] = [:]
  private var written: [String: Int64] = [:]
  private var waiters: [String: [Waiter]] = [:]
  private var observers: [UUID: Observer] = [:]
  private var isReconciled = false
  private var reconcileWaiters: [CheckedContinuation<Void, Never>] = []
  private var eventsCompletion: (() -> Void)?
  /// The system finished delivering events before the app delegate asked for them.
  private var eventsDelivered = false
  /// Keeps the app running while a job moves its finished files into the library.
  private var finishing: [String: UIBackgroundTaskIdentifier] = [:]

  init(identifier: String, journal: BackgroundDownloadJournal) {
    self.identifier = identifier
    self.journal = journal
    super.init()
    let center = NotificationCenter.default
    for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.setInForeground(true)
      }
    }
    center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.moveToBackground() }
    }
  }

  // MARK: - Session

  /// Schedules session creation and reconciliation without blocking the caller on CFNetwork.
  func activate() {
    activationQueue.async { [self] in
      activateOnQueue()
    }
  }

  private func activateOnQueue() {
    guard lock.withLock({ session == nil }) else { return }

    let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
    configuration.sessionSendsLaunchEvents = true
    configuration.isDiscretionary = false
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    let queue = OperationQueue()
    queue.name = "iCube.game-downloads"
    queue.maxConcurrentOperationCount = 1
    // CFNetwork can block opening the background session. Delegate callbacks and
    // UIKit's background-events handoff still need the state lock during that wait.
    let created = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    lock.withLock { session = created }
    Task { @MainActor [weak self] in self?.learnForegroundState() }
    created.getAllTasks { [self] all in
      let unknown: [URLSessionTask] = lock.withLock {
        var unknown: [URLSessionTask] = []
        for task in all where task.state == .running || task.state == .suspended {
          if let id = task.taskDescription, let download = task as? URLSessionDownloadTask,
             journal.record(id: id) != nil {
            tasks[id] = download
          } else {
            unknown.append(task)
          }
        }
        journal.reconcile(liveTaskIDs: Set(tasks.keys))
        isReconciled = true
        return unknown
      }
      unknown.forEach { $0.cancel() }
      let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        defer { reconcileWaiters.removeAll() }
        return reconcileWaiters
      }
      ready.forEach { $0.resume() }
      NotificationCenter.default.post(name: .backgroundGameDownloadsReconciled, object: self)
    }
  }

  /// The app delegate's `handleEventsForBackgroundURLSession`. Returns false for another session.
  @discardableResult
  func handleEvents(forSession identifier: String, completion: @escaping () -> Void) -> Bool {
    guard identifier == self.identifier else { return false }
    let delivered = lock.withLock {
      defer { eventsDelivered = false }
      if !eventsDelivered { eventsCompletion = completion }
      return eventsDelivered
    }
    activate()
    if delivered { DispatchQueue.main.async { completion() } }
    return true
  }

  private func reconciled() async {
    activate()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let ready = lock.withLock {
        if !isReconciled { reconcileWaiters.append(continuation) }
        return isReconciled
      }
      if ready { continuation.resume() }
    }
  }

  // MARK: - Foreground transfers

  private func setInForeground(_ value: Bool) {
    lock.withLock {
      isInForeground = value
      isForegroundKnown = true
    }
  }

  /// Reads the app's state once, unless a lifecycle notification already set it. Runs on the main actor, as the
  /// notifications do, so it cannot overwrite a newer one.
  @MainActor
  private func learnForegroundState() {
    let inFront = UIApplication.shared.applicationState != .background
    lock.withLock {
      guard !isForegroundKnown else { return }
      isInForeground = inFront
      isForegroundKnown = true
    }
  }

  /// The ordinary session; call with `lock` held.
  private func foregroundSessionLocked() -> URLSession {
    if let foregroundSession { return foregroundSession }
    let configuration = URLSessionConfiguration.default
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    // Like the background session, wait out a dropped connection instead of failing at once.
    configuration.waitsForConnectivity = true
    let queue = OperationQueue()
    queue.name = "iCube.game-downloads.foreground"
    queue.maxConcurrentOperationCount = 1
    let created = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    foregroundSession = created
    return created
  }

  /// iCube left the foreground: each transfer on the ordinary session moves to the background session.
  @MainActor
  private func moveToBackground() {
    let moving: [(String, URLSessionDownloadTask)] = lock.withLock {
      isInForeground = false
      isForegroundKnown = true
      let moving = foregroundIDs.compactMap { id in tasks[id].map { (id, $0) } }
      moving.forEach { handingOff.insert(ObjectIdentifier($0.1)) }
      return moving
    }
    guard !moving.isEmpty else { return }
    handoffsUnderWay += 1
    if handoffAssertion == .invalid {
      handoffAssertion = UIApplication.shared.beginBackgroundTask(withName: "iCube.game-download-handoff") { [weak self] in
        self?.endHandoff()
      }
    }
    let group = DispatchGroup()
    for (id, task) in moving {
      group.enter()
      let request = task.originalRequest
      task.cancel(byProducingResumeData: { [weak self] data in
        self?.continueInBackground(id: id, from: task, resumeData: data, request: request)
        group.leave()
      })
    }
    group.notify(queue: .main) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.handoffsUnderWay -= 1
        if self.handoffsUnderWay == 0 { self.endHandoff() }
      }
    }
  }

  @MainActor
  private func endHandoff() {
    guard handoffAssertion != .invalid else { return }
    UIApplication.shared.endBackgroundTask(handoffAssertion)
    handoffAssertion = .invalid
  }

  /// Starts the background transfer that carries on a stopped foreground one, unless it finished or was released.
  /// When nothing can carry it on, its waiters are answered here, since the stopped task's completion was set aside.
  private func continueInBackground(id: String, from old: URLSessionDownloadTask, resumeData: Data?, request: URLRequest?) {
    let stranded: [Waiter]? = lock.withLock {
      let oldID = ObjectIdentifier(old)
      let completed = completedInHandoff.remove(oldID) != nil
      if handingOff.remove(oldID) != nil, !completed { handedOff.insert(oldID) }
      foregroundIDs.remove(id)
      if cancelledInHandoff.remove(id) != nil {
        // A caller's cancel is reported by the stopped task's own completion, unless that came first.
        guard completed else { return nil }
        if journal.record(id: id)?.state == .running { journal.update(id: id, state: .failed(.cancelled)) }
        if tasks[id] === old { tasks.removeValue(forKey: id) }
        return waiters.removeValue(forKey: id) ?? []
      }
      // Another transfer, or a release, owns the record now.
      guard journal.record(id: id) != nil, tasks[id] == nil || tasks[id] === old else { return nil }
      if let session, journal.record(id: id)?.state == .running {
        var task: URLSessionDownloadTask?
        if let resumeData {
          task = session.downloadTask(withResumeData: resumeData)
          if let request, let task { resumedInHandoff[ObjectIdentifier(task)] = request }
        } else if let request {
          task = session.downloadTask(with: request)
          written[id] = 0
        }
        if let task {
          task.taskDescription = id
          task.countOfBytesClientExpectsToReceive = old.countOfBytesClientExpectsToReceive
          tasks[id] = task
          task.resume()
          return nil
        }
        journal.update(id: id, state: .failed(.incomplete))
      }
      if tasks[id] === old { tasks.removeValue(forKey: id) }
      return waiters.removeValue(forKey: id) ?? []
    }
    guard let stranded else { return }
    let result: Result<URL, any Error>
    switch journal.record(id: id)?.state {
    case .arrived: result = .success(journal.arrivedFile(id: id))
    case .failed(let failure): result = .failure(BackgroundDownloadError(failure: failure))
    case .running: result = .failure(BackgroundDownloadError(failure: .incomplete))
    case nil: result = .failure(BackgroundDownloadError(failure: .cancelled))
    }
    stranded.forEach { $0.resume(with: result) }
    report([id])
  }

  // MARK: - Jobs

  /// The jobs the journal holds that a launch may carry on with by itself.
  func resumableJobs() async -> [BackgroundDownloadJob] {
    await reconciled()
    return journal.jobs.filter { BackgroundDownloadPolicy.resumesByItself(journal.records(forJob: $0.key)) }
  }

  func savedPlan(for job: BackgroundDownloadJob) async -> Data? {
    await reconciled()
    return journal.plan(forJob: job.key)
  }

  func fetch(_ files: [GameFileRequest], for job: BackgroundDownloadJob, plan: Data?,
             progress: @escaping @Sendable (Int64) -> Void) async throws -> [URL] {
    await reconciled()
    do {
      try journal.prepareFolder()
    } catch {
      // Nothing that arrives could be kept: say so now, not after the whole game has come down.
      Self.log.error("No folder for downloads: \(error.localizedDescription, privacy: .public)")
      throw BackgroundDownloadError(failure: BackgroundDownloadPolicy.judgeStoreError(error))
    }
    if let plan { journal.setPlan(plan, forJob: job.key) }
    // Pick the session from the app's real state, not the default, if no notification has said yet.
    if !lock.withLock({ isForegroundKnown }) { await learnForegroundState() }
    let ids = files.map { start($0, for: job) }
    let token = UUID()
    lock.withLock { observers[token] = Observer(ids: ids, progress: progress) }
    defer { _ = lock.withLock { observers.removeValue(forKey: token) } }
    report(ids)
    return try await withTaskCancellationHandler {
      var urls: [URL] = []
      for id in ids {
        // A cancel keeps its resume data, so it is reported as the downloader's own failure.
        if Task.isCancelled { throw BackgroundDownloadError(failure: .cancelled) }
        urls.append(try await wait(for: id))
      }
      return urls
    } onCancel: {
      self.cancel(ids)
    }
  }

  func storedBytes(for job: BackgroundDownloadJob) async -> Int64 {
    await reconciled()
    let records = journal.records(forJob: job.key)
    // A transfer the system kept running across a relaunch has reported nothing to this process
    // yet, so the task's own count is asked as well.
    let transferred: [String: Int64] = lock.withLock {
      var bytes: [String: Int64] = [:]
      for record in records {
        guard let task = tasks[record.id] else { continue }
        bytes[record.id] = max(written[record.id] ?? 0, task.countOfBytesReceived)
      }
      return bytes
    }
    return BackgroundDownloadPolicy.storedBytes(
      records: records, arrived: journal.arrivedSizes(forJob: job.key), transferred: transferred,
      resumable: journal.resumableBytes(forJob: job.key))
  }

  func release(_ job: BackgroundDownloadJob) async {
    let records = journal.records(forJob: job.key)
    let ids = Set(records.map(\.id))
    let (stopped, abandoned, assertion) = lock.withLock {
      let stopped = ids.compactMap { tasks.removeValue(forKey: $0) }
      let abandoned = ids.flatMap { waiters.removeValue(forKey: $0) ?? [] }
      ids.forEach { written.removeValue(forKey: $0) }
      return (stopped, abandoned, finishing.removeValue(forKey: job.key))
    }
    stopped.forEach { $0.cancel() }
    abandoned.forEach { $0.resume(throwing: BackgroundDownloadError(failure: .cancelled)) }
    journal.remove(ids: ids)
    if let assertion { await MainActor.run { UIApplication.shared.endBackgroundTask(assertion) } }
  }

  /// Starts, continues or joins the transfer for one file and returns its record's id.
  private func start(_ file: GameFileRequest, for job: BackgroundDownloadJob) -> String {
    let manager = FileManager.default
    return lock.withLock {
      var record = journal.record(job: job, url: file.url)
      if let stale = record, stale.expectedSize != file.expectedSize {
        // The server's file changed size since this record was made: what arrived is not it.
        tasks.removeValue(forKey: stale.id)?.cancel()
        journal.remove(ids: [stale.id])
        record = nil
      }
      let id = record?.id ?? UUID().uuidString
      let step = BackgroundDownloadPolicy.step(
        for: record, hasLiveTask: tasks[id] != nil,
        arrivedFileExists: manager.fileExists(atPath: journal.arrivedFile(id: id).path),
        resumeDataExists: manager.fileExists(atPath: journal.resumeDataFile(id: id).path))
      if step == .adopt || step == .attach { return id }
      cancelledInHandoff.remove(id)
      guard let background = self.session else { return id }
      // In front, the ordinary session is used: much faster, and handed to the background session later.
      // The trade-off: its task dies with the process, so a crash or jetsam while in front loses the bytes so
      // far (only cancelling a task yields resume data). Leaving the app, the common case, keeps them.
      let session = isInForeground ? foregroundSessionLocked() : background
      let task: URLSessionDownloadTask
      if step == .resume, let data = journal.resumeData(id: id) {
        // Resume data is good for one attempt; a failure that keeps going writes new data.
        journal.setResumeData(nil, id: id)
        task = session.downloadTask(withResumeData: data)
      } else {
        var request = URLRequest(url: file.url, cachePolicy: .reloadIgnoringLocalCacheData)
        file.headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        task = session.downloadTask(with: request)
        written[id] = 0
      }
      task.taskDescription = id
      if let size = file.expectedSize { task.countOfBytesClientExpectsToReceive = size }
      journal.save(BackgroundDownloadRecord(id: id, job: job, url: BackgroundDownloadRecord.storedURL(file.url),
                                            expectedSize: file.expectedSize, state: .running, updatedAt: Date()))
      tasks[id] = task
      if session === background { foregroundIDs.remove(id) } else { foregroundIDs.insert(id) }
      task.resume()
      return id
    }
  }

  private func wait(for id: String) async throws -> URL {
    try await withCheckedThrowingContinuation { (continuation: Waiter) in
      let outcome: Result<URL, any Error>? = lock.withLock {
        guard let record = journal.record(id: id) else {
          return .failure(BackgroundDownloadError(failure: .cancelled))
        }
        switch record.state {
        case .arrived:
          let file = journal.arrivedFile(id: id)
          if FileManager.default.fileExists(atPath: file.path) { return .success(file) }
          return .failure(BackgroundDownloadError(failure: .incomplete))
        case .failed(let failure) where tasks[id] == nil:
          return .failure(BackgroundDownloadError(failure: failure))
        default:
          waiters[id, default: []].append(continuation)
          return nil
        }
      }
      if let outcome { continuation.resume(with: outcome) }
    }
  }

  private func cancel(_ ids: [String]) {
    let running = lock.withLock {
      ids.compactMap { id -> (String, URLSessionDownloadTask)? in
        guard let task = tasks[id] else { return nil }
        // A transfer that is moving to the background session stops here: its cancellation is reported
        // as one, and the move does not start it again.
        if handingOff.remove(ObjectIdentifier(task)) != nil { cancelledInHandoff.insert(id) }
        return (id, task)
      }
    }
    for (id, task) in running {
      task.cancel(byProducingResumeData: { [journal] data in
        if let data, journal.record(id: id) != nil { journal.setResumeData(data, id: id) }
      })
    }
  }

  private func report(_ changed: [String]) {
    let changed = Set(changed)
    let updates: [(Observer, Int64)] = lock.withLock {
      let interested = observers.values.filter { !changed.isDisjoint(with: $0.ids) }
      guard !interested.isEmpty else { return [] }
      let records = Dictionary(journal.records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      return interested.map {
        ($0, BackgroundDownloadPolicy.receivedBytes(ids: $0.ids, records: records, written: written))
      }
    }
    for (observer, bytes) in updates { observer.progress(bytes) }
  }

  /// Holds the app up after a job's files are all in, until the job releases them.
  private func beginFinishing(_ job: BackgroundDownloadJob) {
    Task { @MainActor in
      let started = lock.withLock { finishing[job.key] == nil }
      guard started else { return }
      var assertion = UIBackgroundTaskIdentifier.invalid
      assertion = UIApplication.shared.beginBackgroundTask(withName: "iCube.game-download") { [weak self] in
        guard let self else { return }
        let ending = self.lock.withLock { self.finishing.removeValue(forKey: job.key) }
        if let ending { UIApplication.shared.endBackgroundTask(ending) }
      }
      guard assertion != .invalid else { return }
      let duplicate = lock.withLock { () -> Bool in
        guard finishing[job.key] == nil else { return true }
        finishing[job.key] = assertion
        return false
      }
      if duplicate { UIApplication.shared.endBackgroundTask(assertion) }
    }
  }
}

// MARK: - URLSessionDownloadDelegate

extension BackgroundGameDownloader: URLSessionDownloadDelegate {
  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                  totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    guard let id = downloadTask.taskDescription else { return }
    guard updateWritten(totalBytesWritten, id: id, by: downloadTask) else { return }
    report([id])
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                  expectedTotalBytes: Int64) {
    guard let id = downloadTask.taskDescription else { return }
    guard updateWritten(fileOffset, id: id, by: downloadTask) else { return }
    report([id])
  }

  /// Notes the bytes a transfer has written, unless another transfer has replaced it after a handoff or a restart.
  private func updateWritten(_ bytes: Int64, id: String, by task: URLSessionDownloadTask) -> Bool {
    lock.withLock {
      guard ownsRecord(task, id: id) else { return false }
      written[id] = bytes
      return true
    }
  }

  /// Whether `task` still speaks for the record. A task that a handoff replaced stays in `handedOff` until its own
  /// completion, so its late callbacks are refused even after its replacement has finished and left `tasks`.
  /// Call with `lock` held.
  private func ownsRecord(_ task: URLSessionTask, id: String) -> Bool {
    if let current = tasks[id] { return current === task }
    return !handedOff.contains(ObjectIdentifier(task))
  }

  /// The file at `location` is deleted when this returns, so it is judged and moved here.
  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let id = downloadTask.taskDescription, let record = journal.record(id: id) else { return }
    // A transfer that another one has replaced, after a handoff or a restart, must not overwrite its file.
    guard lock.withLock({ ownsRecord(downloadTask, id: id) }) else { return }
    let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    let response = downloadTask.response as? HTTPURLResponse
    if let failure = BackgroundDownloadPolicy.judgeFinishedFile(
      status: response?.statusCode, receivedBytes: size, expectedBytes: record.expectedSize,
      requestedURL: downloadTask.originalRequest?.url, finalURL: response?.url ?? downloadTask.currentRequest?.url) {
      journal.setResumeData(nil, id: id)
      journal.update(id: id, state: .failed(failure))
      return
    }
    let destination = journal.arrivedFile(id: id)
    do {
      try? FileManager.default.removeItem(at: destination)
      try ImportStaging.stagedMove(fromPath: location.path, toPath: destination.path)
      journal.setResumeData(nil, id: id)
      journal.update(id: id, state: .arrived)
    } catch {
      Self.log.error("Could not keep a finished download: \(error.localizedDescription, privacy: .public)")
      journal.update(id: id, state: .failed(BackgroundDownloadPolicy.judgeStoreError(error)))
    }
  }

  /// A background transfer started from a foreground transfer's resume data that failed before any answer came
  /// back: the background session would not take the data, so the transfer starts over from its request, once.
  private func restartRejectedResume(of task: URLSessionTask, id: String, after error: any Error) -> Bool {
    lock.withLock { () -> Bool in
      guard let request = resumedInHandoff.removeValue(forKey: ObjectIdentifier(task)),
            task.response == nil, (error as NSError).code != NSURLErrorCancelled,
            tasks[id] === task, journal.record(id: id)?.state == .running, let session
      else { return false }
      let restart = session.downloadTask(with: request)
      restart.taskDescription = id
      restart.countOfBytesClientExpectsToReceive = task.countOfBytesClientExpectsToReceive
      tasks[id] = restart
      written[id] = 0
      restart.resume()
      return true
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    guard let id = task.taskDescription else { return }
    // A foreground transfer stopped to move to the background session goes on there; one that finished
    // first is handled as usual.
    let (setAside, replaced) = lock.withLock { () -> (Bool, Bool) in
      let taskID = ObjectIdentifier(task)
      // Once the move has run, the record belongs to its replacement, or the move answered the waiters.
      if handedOff.remove(taskID) != nil { return (true, tasks[id] !== task) }
      guard handingOff.contains(taskID) else { return (false, false) }
      // Its resume data has not come yet: the move carries it on, or answers its waiters.
      completedInHandoff.insert(taskID)
      return (true, false)
    }
    if replaced { return }
    if setAside, error != nil { return }
    if let error, restartRejectedResume(of: task, id: id, after: error) { return }
    let result: Result<URL, any Error>
    if let error {
      let failure = BackgroundDownloadPolicy.judgeError(error)
      if journal.record(id: id) == nil {
        // Released while it was stopping: nothing is kept for it.
      } else if failure.keepsResumeData {
        if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
          journal.setResumeData(data, id: id)
        }
      } else {
        journal.setResumeData(nil, id: id)
      }
      if journal.record(id: id)?.state != .arrived { journal.update(id: id, state: .failed(failure)) }
      result = .failure(BackgroundDownloadError(failure: failure))
    } else {
      switch journal.record(id: id)?.state {
      case .arrived: result = .success(journal.arrivedFile(id: id))
      case .failed(let failure): result = .failure(BackgroundDownloadError(failure: failure))
      case .running:
        journal.update(id: id, state: .failed(.incomplete))
        result = .failure(BackgroundDownloadError(failure: .incomplete))
      case nil: result = .failure(BackgroundDownloadError(failure: .cancelled))
      }
    }
    let resumed = lock.withLock { () -> [Waiter] in
      resumedInHandoff.removeValue(forKey: ObjectIdentifier(task))
      if tasks[id] === task {
        tasks.removeValue(forKey: id)
        foregroundIDs.remove(id)
      }
      return waiters.removeValue(forKey: id) ?? []
    }
    resumed.forEach { $0.resume(with: result) }
    report([id])
    if case .success = result, let job = journal.record(id: id)?.job, !resumed.isEmpty,
       journal.records(forJob: job.key).allSatisfy({ $0.state == .arrived }) {
      beginFinishing(job)
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    let completion = lock.withLock { () -> (() -> Void)? in
      defer { eventsCompletion = nil }
      // The session is made at launch, so the system can finish delivering before the app
      // delegate hands over its completion handler; `handleEvents` then calls it at once.
      eventsDelivered = eventsCompletion == nil
      return eventsCompletion
    }
    DispatchQueue.main.async { completion?() }
  }

  /// Apple documents that tasks in a background session follow redirects without asking, so this runs
  /// only for the foreground session. It follows a redirect on the same origin, as the background session
  /// would, and stops at any other; `judgeFinishedFile` rejects a transfer that ended on another origin.
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    guard let from = task.originalRequest?.url, let to = request.url,
          BackgroundDownloadPolicy.sameOrigin(from, to) else { return completionHandler(nil) }
    completionHandler(request)
  }
}
