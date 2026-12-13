import Foundation
import UIKit

/// The two session operations used by the transport. An injected session lets
/// offline tests deliver relaunch events without starting system transfers.
protocol BackgroundUploadSession: Sendable {
    func getAllTasks(completionHandler: @escaping @Sendable ([URLSessionTask]) -> Void)
    func uploadTask(with request: URLRequest, fromFile fileURL: URL) -> URLSessionUploadTask
}

extension URLSession: BackgroundUploadSession {}

/// Delegate-driven file transport owned for the lifetime of the process. The
/// URL session itself is owned by iOS, so PUTs keep running while the app is
/// suspended or terminated and are reattached by their queue-item UUID.
final class BackgroundFileUploadTransport: NSObject, FileUploadTransport, @unchecked Sendable {
    static let shared = BackgroundFileUploadTransport()
    static let sessionIdentifier = "com.g8row.photosbackup.background-upload"

    let continuesAfterProcessExit = true

    struct StoredResult: Codable, Equatable, Sendable {
        let url: URL?
        let statusCode: Int?
        let headers: [String: String]
        let body: Data
        let errorCode: Int?
        let errorDescription: String?

        func fileUploadResult() throws -> FileUploadResult {
            if errorCode == NSURLErrorCancelled { throw CancellationError() }
            if let detail = errorDescription {
                throw GPMCError(kind: .transport, message: BackgroundFileUploadTransport.describeFailure(detail, code: errorCode))
            }
            guard let url, let statusCode,
                  let response = HTTPURLResponse(url: url, statusCode: statusCode,
                                                 httpVersion: "HTTP/1.1", headerFields: headers) else {
                throw GPMCError(message: "Invalid server response.")
            }
            return FileUploadResult(data: body, response: response)
        }
    }

    private typealias Waiter = CheckedContinuation<FileUploadResult, Error>
    private let lock = NSLock()
    private let delegateQueue: OperationQueue
    private let sessionLock = NSLock()
    private var storedSession: (any BackgroundUploadSession)?
    private let sessionFactory: (URLSessionConfiguration, URLSessionDelegate, OperationQueue) -> any BackgroundUploadSession
    private let resultsDirectory: URL
    private var waiters: [UUID: [Waiter]] = [:]
    private var progressHandlers: [UUID: @Sendable (Int64, Int64) -> Void] = [:]
    private var responseBodies: [Int: Data] = [:]
    private var starting: Set<UUID> = []
    private var discarded: Set<UUID> = []
    private var relaunchCompletions: [() -> Void] = []
    /// Last time each live transfer reported bytes on the wire, so a wedged
    /// task can be failed instead of sitting on "Uploading" forever.
    private struct TransferProgress: Equatable {
        let attempt = UUID()
        var lastActivity = Date()
        var bytesSent: Int64 = 0
        var grantedGrace = false
    }
    private var tracked: [UUID: TransferProgress] = [:]
    // A retry reuses the row UUID. The old task's cancellation callback
    // must never masquerade as the result of its replacement.
    private var timedOutTasks: Set<Int> = []
    private var watchdog: Timer?
    private var eventsFinished = false
    private var eventsDrainer: (@Sendable () async -> Void)?
    /// Results delivered since iOS last woke the app for this session, for the
    /// summary logged when it finishes delivering them.
    private var deliveredSucceeded = 0
    private var deliveredFailed = 0

    /// Swift lazy properties do not synchronize concurrent first access. Upload,
    /// diagnostics and UIKit restoration can all be the first caller.
    private var session: any BackgroundUploadSession {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let storedSession { return storedSession }
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 7 * 24 * 60 * 60
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        // A background session's configuration is fixed once the session
        // exists, so this has to allow for the widest concurrency the user can
        // choose. The queue is what actually limits how many run at a time.
        configuration.httpMaximumConnectionsPerHost = UploadQueue.concurrencyRange.upperBound
        let created = sessionFactory(configuration, self, delegateQueue)
        storedSession = created
        return created
    }

    init(resultsDirectory: URL? = nil,
         sessionFactory: @escaping (URLSessionConfiguration, URLSessionDelegate, OperationQueue) -> any BackgroundUploadSession = {
             URLSession(configuration: $0, delegate: $1, delegateQueue: $2)
         }) {
        self.resultsDirectory = resultsDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotosBackup", isDirectory: true)
            .appendingPathComponent("BackgroundUploadResults", isDirectory: true)
        self.sessionFactory = sessionFactory
        let queue = OperationQueue()
        queue.name = "PhotosBackup.BackgroundUploadDelegate"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        delegateQueue = queue
        super.init()
        // Do not create `session` here. On an iOS relaunch, UIKit must first
        // provide and let us store its completion handler in handleEvents().
        // Creating the session earlier can deliver all queued delegate messages
        // before that handler exists.
    }

    func upload(_ request: URLRequest, fromFile file: URL, transferID: UUID,
                progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> FileUploadResult {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var shouldReconcile = false
                var wasCancelled = false
                lock.lock()
                // Cancellation may finish its task lookup before this waiter
                // is registered and remove the transient discard marker.
                if Task.isCancelled || discarded.contains(transferID) {
                    wasCancelled = true
                } else {
                    waiters[transferID, default: []].append(continuation)
                    progressHandlers[transferID] = progress
                    if tracked[transferID] == nil {
                        tracked[transferID] = TransferProgress()
                        starting.insert(transferID)
                        shouldReconcile = true
                    }
                }
                lock.unlock()

                if wasCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if let stored = loadResult(for: transferID) {
                    resolve(transferID, with: stored)
                } else if shouldReconcile {
                    startWatchdogIfNeeded()
                    reconcileOrStart(request, file: file, transferID: transferID)
                }
            }
        } onCancel: {
            self.discardAndCancel(transferID: transferID)
        }
    }

    /// A transfer that has moved no bytes for this long is treated as wedged.
    /// The session's seven-day request timeout plus `waitsForConnectivity`
    /// means URLSession itself will never give up on it.
    private static let stallTimeout: TimeInterval = 15 * 60

    func cancel(transferID: UUID) async {
        discardAndCancel(transferID: transferID)
    }

    private func noteProgress(for transferID: UUID, bytesSent: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard var progress = tracked[transferID], bytesSent > progress.bytesSent else { return }
        progress.lastActivity = Date()
        progress.bytesSent = bytesSent
        progress.grantedGrace = false
        tracked[transferID] = progress
    }

    private func startWatchdogIfNeeded() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.watchdog == nil else { return }
            self.lock.lock()
            let idle = self.tracked.isEmpty
            self.lock.unlock()
            guard !idle else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                self?.failStalledTransfers()
            }
            timer.tolerance = 15
            self.watchdog = timer
        }
    }

    private func stopWatchdogIfIdle() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let idle = self.tracked.isEmpty
            self.lock.unlock()
            guard idle else { return }
            self.watchdog?.invalidate()
            self.watchdog = nil
        }
    }

    /// Timers and delegate callbacks stop during suspension, while iOS can
    /// keep sending bytes. Compare a live task snapshot before timing out.
    func failStalledTransfers(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.stallTimeout)
        lock.lock()
        let candidates = tracked.filter { $0.value.lastActivity < cutoff }
        lock.unlock()
        guard !candidates.isEmpty else { return }
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            self.delegateQueue.addOperation {
                self.reconcileStalls(candidates, tasks: tasks, now: now)
            }
        }
    }

    private func reconcileStalls(_ candidates: [UUID: TransferProgress], tasks: [URLSessionTask], now: Date) {
        var stalled = 0
        for (id, snapshot) in candidates {
            let task = currentTask(for: id, in: tasks)
            let stored = loadResult(for: id)
            let sent = task?.countOfBytesSent ?? 0
            let state = task?.state
            let taskIdentifier = task?.taskIdentifier
            lock.lock()
            // Enumeration can race progress, a receipt, Stop, or a new
            // attempt for the same row. Only act on the original observation.
            guard tracked[id] == snapshot else { lock.unlock(); continue }
            if let stored {
                lock.unlock()
                resolve(id, with: stored)
                continue
            }
            let advanced = sent > snapshot.bytesSent
            if advanced || (!snapshot.grantedGrace && (state == .completed || state == .suspended)) {
                tracked[id]?.lastActivity = now
                tracked[id]?.bytesSent = max(sent, snapshot.bytesSent)
                tracked[id]?.grantedGrace = !advanced
                let reporter = progressHandlers[id]
                lock.unlock()
                if advanced { reporter?(sent, max(sent, task?.countOfBytesExpectedToSend ?? 0)) }
                if state == .suspended { task?.resume() }
                continue
            }
            if let taskIdentifier { timedOutTasks.insert(taskIdentifier) }
            lock.unlock()
            stalled += 1
            task?.cancel()
            resolve(id, with: StoredResult(
                url: nil, statusCode: nil, headers: [:], body: Data(),
                errorCode: URLError.timedOut.rawValue,
                errorDescription: "the upload stopped making progress"
            ))
        }
        if stalled > 0 {
            DiagnosticEventLog.shared.record(
                "transport",
                "Cancelled \(stalled) transfer(s) after 900 seconds without progress",
                level: .warning
            )
        }
    }

    func forget(transferID: UUID) async {
        try? FileManager.default.removeItem(at: resultURL(for: transferID))
        clearRuntimeState(for: transferID)
    }

    /// Completed results normally disappear after commit. A crash, queue reset,
    /// or account switch can leave a small orphan behind. The age grace period
    /// prevents cleanup from racing a result that a delegate has just written.
    func purgeResults(
        excluding retainedIDs: Set<UUID>,
        olderThan cutoff: Date = Date().addingTimeInterval(-24 * 60 * 60)
    ) async {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: resultsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for child in children {
            guard child.pathExtension == "json",
                  let id = UUID(uuidString: child.deletingPathExtension().lastPathComponent),
                  !retainedIDs.contains(id),
                  let values = try? child.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: child)
        }
    }

    func diagnosticSnapshot() async -> BackgroundTransferDiagnosticSnapshot {
        let tasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
        var states: [String: Int] = [:]
        var sent: Int64 = 0
        var expected: Int64 = 0
        for task in tasks {
            let state: String
            switch task.state {
            case .running: state = "running"
            case .suspended: state = "suspended"
            case .canceling: state = "canceling"
            case .completed: state = "completed"
            @unknown default: state = "unknown"
            }
            states[state, default: 0] += 1
            sent += max(0, task.countOfBytesSent)
            expected += max(0, task.countOfBytesExpectedToSend)
        }

        let resultFiles = (try? FileManager.default.contentsOfDirectory(
            at: resultsDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let resultBytes = resultFiles.reduce(Int64(0)) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }

        let runtime = runtimeCounts()
        return BackgroundTransferDiagnosticSnapshot(
            taskStates: states,
            bytesSent: sent,
            bytesExpected: expected,
            storedResultCount: resultFiles.count,
            storedResultBytes: resultBytes,
            waiterCount: runtime.waiters,
            startingCount: runtime.starting,
            progressTrackedCount: runtime.tracked,
            awaitingRelaunchDrain: runtime.awaitingDrain
        )
    }

    /// Synchronous, so the lock is never held across a suspension point.
    private func runtimeCounts() -> (waiters: Int, starting: Int, tracked: Int, awaitingDrain: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (waiters.values.reduce(0) { $0 + $1.count }, starting.count, tracked.count,
                eventsFinished || !relaunchCompletions.isEmpty)
    }

    private func clearRuntimeState(for transferID: UUID) {
        lock.lock()
        waiters[transferID] = nil
        progressHandlers[transferID] = nil
        starting.remove(transferID)
        tracked[transferID] = nil
        lock.unlock()
        stopWatchdogIfIdle()
    }

    /// Installed by the composition root. iOS's relaunch completion is delayed
    /// until the durable receipt has had a chance to reach Google's commit RPC.
    func setEventsDrainer(_ drainer: @escaping @Sendable () async -> Void) {
        lock.lock()
        eventsDrainer = drainer
        lock.unlock()
        finishRelaunchIfPossible()
    }

    func handleEvents(completionHandler: @escaping () -> Void) {
        lock.lock()
        eventsFinished = false
        deliveredSucceeded = 0
        deliveredFailed = 0
        relaunchCompletions.append(completionHandler)
        lock.unlock()
        DiagnosticEventLog.shared.record("transport", "iOS woke the app to deliver background upload results")
        _ = session
        finishRelaunchIfPossible()
    }

    private func reconcileOrStart(_ request: URLRequest, file: URL, transferID: UUID) {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            // Serialize receipt delivery and reconciliation. A completion may
            // arrive while getAllTasks is taking its snapshot; re-read durable
            // results before interpreting an absent task as a new PUT.
            self.delegateQueue.addOperation {
                self.reconcile(tasks, request: request, file: file, transferID: transferID)
            }
        }
    }

    private func currentTask(for id: UUID, in tasks: [URLSessionTask]) -> URLSessionTask? {
        lock.lock()
        let expired = timedOutTasks
        lock.unlock()
        return tasks.first { $0.taskDescription == id.uuidString && !expired.contains($0.taskIdentifier) }
    }

    private func reconcile(_ tasks: [URLSessionTask], request: URLRequest, file: URL, transferID: UUID) {
        let existingTask = currentTask(for: transferID, in: tasks)
        lock.lock()
        let hasWaiter = !(waiters[transferID]?.isEmpty ?? true)
        if !hasWaiter {
            starting.remove(transferID)
            let shouldDiscard = discarded.contains(transferID)
            if existingTask == nil { discarded.remove(transferID) }
            lock.unlock()
            if shouldDiscard { existingTask?.cancel() }
            return
        }
        lock.unlock()
        if let stored = loadResult(for: transferID) {
            resolve(transferID, with: stored)
            return
        }
        if let task = existingTask {
            lock.lock()
            let shouldDiscard = discarded.contains(transferID)
            starting.remove(transferID)
            let reporter = progressHandlers[transferID]
            lock.unlock()
            if shouldDiscard {
                task.cancel()
                return
            }
            noteProgress(for: transferID, bytesSent: task.countOfBytesSent)
            reporter?(task.countOfBytesSent, max(task.countOfBytesExpectedToSend, task.countOfBytesSent))
            if task.state == .suspended { task.resume() }
            DiagnosticEventLog.shared.record(
                "transport",
                "Reattached to an upload that iOS kept transferring in the background"
            )
            return
        }

        guard FileManager.default.fileExists(atPath: file.path) else {
            DiagnosticEventLog.shared.record(
                "transport",
                "An upload's staged copy was missing, so it could not be handed to iOS; the item will be prepared again",
                level: .warning
            )
            resolve(transferID, with: StoredResult(
                url: request.url, statusCode: nil, headers: [:], body: Data(),
                errorCode: NSFileNoSuchFileError,
                errorDescription: "The staged upload file is missing."
            ))
            return
        }
        lock.lock()
        let wasDiscarded = discarded.contains(transferID)
        if wasDiscarded {
            starting.remove(transferID)
            discarded.remove(transferID)
        }
        lock.unlock()
        guard !wasDiscarded else { return }
        // Create outside the lock: `uploadTask(with:fromFile:)` must not
        // run while holding `lock`. `starting` still contains the ID, so a
        // concurrent cancel either finds this task via `getAllTasks` or
        // leaves its marker for the re-check below.
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = transferID.uuidString
        lock.lock()
        let racedDiscard = discarded.contains(transferID)
            || (waiters[transferID]?.isEmpty ?? true)
        starting.remove(transferID)
        lock.unlock()
        if racedDiscard {
            task.cancel()
            return
        }
        task.resume()
    }

    private func cancelTask(transferID: UUID) {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            if let task = self.currentTask(for: transferID, in: tasks) {
                task.cancel()
                return
            }
            self.lock.lock()
            if !self.starting.contains(transferID) {
                self.discarded.remove(transferID)
            }
            self.lock.unlock()
        }
    }

    private func discardAndCancel(transferID: UUID) {
        try? FileManager.default.removeItem(at: resultURL(for: transferID))
        lock.lock()
        discarded.insert(transferID)
        let continuations = waiters.removeValue(forKey: transferID) ?? []
        progressHandlers[transferID] = nil
        tracked[transferID] = nil
        lock.unlock()
        stopWatchdogIfIdle()
        // Checked continuations are not resumed automatically when their Swift
        // task is cancelled. Always release callers before discarding the URL
        // session delegate completion, otherwise UploadQueue.running can retain
        // the worker forever and block every subsequent account.
        for continuation in continuations { continuation.resume(throwing: CancellationError()) }
        cancelTask(transferID: transferID)
    }

    /// Turn a URL-loading failure into something a failed row can be acted on.
    /// `localizedDescription` is "unknown error" for `NSURLErrorUnknown`, which
    /// is exactly the code the Simulator returns for every background-session
    /// upload — background sessions are not supported there, so a row that says
    /// only "unknown error" sends you hunting for a bug that is not in the app.
    static func describeFailure(_ detail: String, code: Int?) -> String {
        let vague = detail.isEmpty || detail.localizedCaseInsensitiveContains("unknown error")
        guard vague else { return "Could not reach Google: \(detail)" }
#if targetEnvironment(simulator)
        if code == NSURLErrorUnknown {
            return "The Simulator cannot run background uploads. Try this on a device."
        }
#endif
        guard let code else { return "Could not reach Google: the upload failed." }
        return "Could not reach Google: URLError \(code)."
    }

    private func resolve(_ transferID: UUID, with stored: StoredResult) {
        lock.lock()
        let continuations = waiters.removeValue(forKey: transferID) ?? []
        progressHandlers[transferID] = nil
        starting.remove(transferID)
        tracked[transferID] = nil
        lock.unlock()
        stopWatchdogIfIdle()
        guard !continuations.isEmpty else { return }

        let outcome = Result { try stored.fileUploadResult() }
        for continuation in continuations { continuation.resume(with: outcome) }
    }

    private func resultURL(for transferID: UUID) -> URL {
        resultsDirectory.appendingPathComponent(transferID.uuidString).appendingPathExtension("json")
    }

    func loadResult(for transferID: UUID) -> StoredResult? {
        try? JSONDecoder().decode(StoredResult.self, from: Data(contentsOf: resultURL(for: transferID)))
    }

    private func store(_ result: StoredResult, for transferID: UUID) {
        do {
            try FileManager.default.createDirectory(at: resultsDirectory, withIntermediateDirectories: true)
            let url = resultURL(for: transferID)
            try JSONEncoder().encode(result).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            // A live waiter still receives the result below. If there is no live
            // waiter, the queue checkpoint deliberately remains and retries PUT.
        }
    }

    private func finishRelaunchIfPossible() {
        lock.lock()
        guard eventsFinished, !relaunchCompletions.isEmpty, let drainer = eventsDrainer else {
            lock.unlock()
            return
        }
        eventsFinished = false
        let completions = relaunchCompletions
        relaunchCompletions = []
        lock.unlock()
        Task {
            let started = Date()
            await drainer()
            DiagnosticEventLog.shared.record(
                "transport",
                "Handed control back to iOS after \(Int(Date().timeIntervalSince(started).rounded())) s of handling upload results"
            )
            // iOS may suspend the process as soon as the handler runs.
            DiagnosticEventLog.shared.flush()
            await MainActor.run { completions.forEach { $0() } }
        }
    }
}

extension BackgroundFileUploadTransport: URLSessionDataDelegate, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        responseBodies[dataTask.taskIdentifier, default: Data()].append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard let value = task.taskDescription, let transferID = UUID(uuidString: value) else { return }
        lock.lock()
        guard !timedOutTasks.contains(task.taskIdentifier) else { lock.unlock(); return }
        let reporter = progressHandlers[transferID]
        lock.unlock()
        noteProgress(for: transferID, bytesSent: totalBytesSent)
        reporter?(totalBytesSent, max(totalBytesExpectedToSend, totalBytesSent))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let value = task.taskDescription, let transferID = UUID(uuidString: value) else { return }
        lock.lock()
        let body = responseBodies.removeValue(forKey: task.taskIdentifier) ?? Data()
        let shouldDiscard = timedOutTasks.remove(task.taskIdentifier) != nil || discarded.remove(transferID) != nil
        lock.unlock()
        if shouldDiscard { return }
        let http = task.response as? HTTPURLResponse
        let headers = http?.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            result[String(describing: pair.key)] = String(describing: pair.value)
        } ?? [:]
        let urlError = error as? URLError
        let stored = StoredResult(
            url: http?.url ?? task.originalRequest?.url,
            statusCode: http?.statusCode,
            headers: headers,
            body: body,
            errorCode: urlError?.errorCode,
            errorDescription: error?.localizedDescription
        )
        store(stored, for: transferID)
        let succeeded = error == nil && (http.map { (200..<300).contains($0.statusCode) } ?? false)
        lock.lock()
        if succeeded { deliveredSucceeded += 1 } else { deliveredFailed += 1 }
        lock.unlock()
        // Successes are summarised when iOS finishes delivering; one entry per
        // photo would crowd a large backup's failures out of the timeline.
        if !succeeded, urlError?.code != .cancelled {
            let what = error.map { GPMCError.describeTransport($0) + (urlError.map { " (URLError \($0.errorCode))" } ?? "") }
                ?? "Google answered HTTP \(http?.statusCode.description ?? "without a status")"
            DiagnosticEventLog.shared.record(
                "transport",
                "A background upload did not complete: \(what); response \(body.count) bytes",
                level: .warning
            )
        }
        resolve(transferID, with: stored)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        eventsFinished = true
        let succeeded = deliveredSucceeded
        let failed = deliveredFailed
        deliveredSucceeded = 0
        deliveredFailed = 0
        lock.unlock()
        DiagnosticEventLog.shared.record(
            "transport",
            "iOS finished delivering background upload results: \(succeeded) transferred, \(failed) did not",
            level: failed > 0 ? .warning : .info
        )
        finishRelaunchIfPossible()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Not called when iOS merely prewarms the process, so everything recorded
    /// here describes a real launch. It cannot say which kind: with scenes, the
    /// application state is still `.background` here even when the user opened
    /// the app. "Opened the app" or the background run that follows says that.
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let version = DiagnosticProcessInfo.appVersion
        if let previous = AppSessionTracker.beginLaunch(inBackground: false, version: version) {
            DiagnosticEventLog.shared.record("lifecycle", previous.message, level: previous.level)
        }
        var conditions = [
            "version \(version)",
            "iOS \(UIDevice.current.systemVersion)",
            "Background App Refresh \(DiagnosticProcessInfo.backgroundRefresh(application.backgroundRefreshStatus))",
            "Low Power Mode \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")",
        ]
        if !application.isProtectedDataAvailable { conditions.append("device locked") }
        DiagnosticEventLog.shared.record(
            "lifecycle",
            "App process started; " + conditions.joined(separator: "; "),
            level: application.backgroundRefreshStatus == .available ? .info : .warning
        )
        DiagnosticSystemObserver.shared.start()
        CrashDiagnosticsCollector.shared.start()
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundFileUploadTransport.sessionIdentifier else {
            completionHandler()
            return
        }
        BackgroundFileUploadTransport.shared.handleEvents(completionHandler: completionHandler)
    }
}
