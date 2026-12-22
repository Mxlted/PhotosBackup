import Foundation
import SwiftUI

struct UploadOptions: Equatable, Sendable {
    /// Upload against the account's storage quota rather than as a device backup.
    var useQuota = false
    /// Ask Google to re-encode ("Storage saver") instead of keeping the original.
    var storageSaver = false
    /// Background processing must never spend its short CPU window downloading
    /// a cloud-only PhotoKit resource. Foreground work may opt back in.
    var allowsICloudDownload = true
    /// Picker-only copies cannot establish originals or paired-motion requirements.
    var requiresVariantMetadata = false
    /// A single worker's completed PUT. Passing the decoded response through
    /// admission prevents a missing or corrupt result from starting a new PUT.
    var restoredTransfer: BackgroundFileUploadTransport.StoredResult?
}

/// One row of the activity list.
struct UploadItem: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case queued
        case waitingToRetry(attempt: Int)
        case waitingForICloud
        case exporting
        case hashing(fraction: Double)
        case checkingDuplicate
        case uploading(fraction: Double)
        case finalizing
        case alreadyBackedUp
        case done
        case cancelled
        case failed(reason: String, retryable: Bool)

        var isFinished: Bool {
            switch self {
            case .alreadyBackedUp, .done, .cancelled, .failed: return true
            default: return false
            }
        }
        var isWorking: Bool {
            switch self {
            case .exporting, .hashing, .checkingDuplicate, .uploading, .finalizing: return true
            default: return false
            }
        }
        /// 0…1 for a progress bar; nil where there is nothing meaningful to show.
        var fraction: Double? {
            switch self {
            case .hashing(let f): return f * 0.1
            case .checkingDuplicate: return 0.1
            case .uploading(let f): return 0.1 + f * 0.85
            case .finalizing: return 0.95
            case .alreadyBackedUp, .done: return 1
            default: return nil
            }
        }
        var label: String {
            switch self {
            case .queued: return "Waiting"
            case .waitingToRetry(let attempt): return "Retrying (attempt \(attempt + 1))"
            case .waitingForICloud: return "Will download from iCloud when you open the app"
            case .exporting: return "Preparing"
            case .hashing: return "Checking"
            case .checkingDuplicate: return "Looking for a copy"
            case .uploading: return "Uploading"
            case .finalizing: return "Finishing"
            case .alreadyBackedUp: return "Already backed up"
            case .done: return "Backed up"
            // Only ever the user's own doing now, so it says so: "Cancelled"
            // on its own read as a failure the app would not explain.
            case .cancelled: return "Stopped by you"
            case .failed(let reason, _): return reason
            }
        }
    }

    let id: UUID
    let source: MediaSource
    var name: String
    var byteCount: Int64
    var state: State
    var attempts: Int
    var mediaKey: String?
    var checkpoint: UploadCheckpoint?
    /// How many times the process died while this row was being prepared.
    /// See `UploadQueue.noteInterruptedPreparations`.
    var interruptedPreparations = 0

    init(id: UUID = UUID(), source: MediaSource, name: String = "Preparing…") {
        self.id = id; self.source = source; self.name = name
        byteCount = 0; state = .queued; attempts = 0
        if case .importedFile(let file) = source {
            self.name = file.filename
            byteCount = file.byteCount
        }
    }
}

/// What a worker tells the queue while it runs one item.
enum UploadEvent: Equatable, Sendable {
    case described(name: String, byteCount: Int64)
    case state(UploadItem.State)
    case checkpoint(UploadCheckpoint?)
}

typealias UploadEventSink = @Sendable (UploadEvent) async -> Void
typealias UploadWorker = @Sendable (UUID, MediaSource, UploadCheckpoint?, UploadOptions, @escaping UploadEventSink) async throws -> UploadOutcome
typealias UploadCheckpointCleaner = @Sendable (UUID, UploadCheckpoint) async -> Void

private extension MediaSource {
    /// Album scans can contain the same asset through multiple selected albums.
    /// Stable keys keep automatic enqueue linear even for large libraries.
    var queueDeduplicationKey: String? {
        switch self {
        case .asset(let identifier): return "asset:\(identifier)"
        case .file(let url): return "file:\(url.standardizedFileURL.path)"
        case .importedFile(let file): return "import:" + file.id.uuidString
        case .picked: return nil
        case .livePhotoMotion(let identifier): return UploadQueue.motionKeyPrefix + identifier
        case .editBase(let identifier): return UploadQueue.editBaseKeyPrefix + identifier
        case .original(let identifier): return "original:" + identifier
        case .originalMotion(let identifier): return "originalmotion:" + identifier
        }
    }

    var isEditBase: Bool {
        if case .editBase = self { return true }
        return false
    }

    var isLivePhotoMotion: Bool {
        if case .originalMotion = self { return true }
        if case .livePhotoMotion = self { return true }
        return false
    }
}

/// One failure, kept after its row is gone so support has something to read.
struct UploadFailure: Identifiable, Equatable {
    let id = UUID()
    let date = Date()
    let name: String
    let reason: String
    /// `google.rpc.Code` when Google sent one, for a reader who needs the
    /// canonical code rather than the prose.
    let statusCode: Int?

    var summary: String {
        let stamp = date.formatted(date: .omitted, time: .standard)
        return statusCode.map { "\(stamp)  \(name)  [code \($0)]  \(reason)" }
            ?? "\(stamp)  \(name)  \(reason)"
    }
}

/// The activity queue: a bounded number of items in flight, per-item progress,
/// cancellation, and retry with backoff.
///
/// Retry deliberately does *not* re-do what `GPMCClient` already handles — that
/// actor refreshes an access token that is near expiry and spends one forced
/// re-auth on a mid-flight 401/403. What is left over, and lives here, is the
/// whole-item retry for transport and 5xx failures, and the hard stop when the
/// credential itself is refused: no other item in the queue can succeed either,
/// so the queue halts and waits for the account to be reconnected.
@MainActor
final class UploadQueue: ObservableObject {
    @Published private(set) var items: [UploadItem] = []
    /// Non-nil when the queue stopped itself because the account needs attention.
    @Published private(set) var haltReason: String?
    @Published private(set) var attentionProblem: BackupNotificationMessage.Kind?
    @Published private(set) var admissionPauseReason: String?
    @Published private(set) var admissionStatusReason: String?
    private var admissionMonitor: BackupAdmissionMonitor?
    /// Non-nil while the selected connection policy does not permit uploads.
    @Published private(set) var networkPauseReason: String?
    /// Set when iOS ends a background execution window before the queue drains.
    @Published private(set) var systemPauseReason: String?
    /// Set while Google refuses requests for going over its per-minute limit
    /// (HTTP 429). Every row shares that limit, so the whole queue waits it out:
    /// a row retrying a second or two later only meets the same refusal, and
    /// fails once its attempts run out. Clears itself when the wait ends.
    @Published private(set) var rateLimitPauseReason: String?
    private var rateLimitTask: Task<Void, Never>?
    private var rateLimitDelay = UploadQueue.rateLimitBaseDelay
    static let rateLimitBaseDelay: Double = 60
    static let rateLimitMaxDelay: Double = 600
    /// A durable user pause. Current uploads finish; new uploads wait.
    /// Resets the scan cursor: a pause changes which rows count as startable,
    /// so rows the scan already skipped have to be reconsidered.
    @Published private(set) var isUserPaused = false { didSet { scanCursor = 0 } }
    /// A non-fatal warning when the durable queue cannot be read or written.
    @Published private(set) var persistenceWarning: String?
    @Published var options = UploadOptions()
    /// The most recent failures, newest first, and how many there have been in
    /// this session. A row's reason lives on the row, which Retry and Clear
    /// Finished both take away — so the only record of what Google actually
    /// said used to disappear exactly when someone went looking for it. Bounded,
    /// in memory only, and read by Diagnostics.
    @Published private(set) var recentFailures: [UploadFailure] = []
    @Published private(set) var failureCount = 0
    /// Rows that stopped needing work in this session, whether they reached a
    /// finished state or left the queue resolved. It only grows, so progress
    /// measured from it stays monotonic when Clear Finished takes rows away.
    private(set) var settledRowCount = 0
    private static let recentFailureLimit = 25

    /// Called once when Google refuses the credential, so the account state can follow.
    var onCredentialRejected: ((Error) -> Void)?

    /// How many uploads the user may run at once. Bounded at the top because
    /// each in-flight item stages a full-size copy on disk and hashes it end to
    /// end, so the ceiling costs real disk and CPU, and because the background
    /// session's per-host connection limit is fixed when that session is
    /// created — going wider than that limit would not widen the transfers.
    nonisolated static let concurrencyRange = 1...10

    private(set) var maxConcurrent: Int
    let maxAttempts: Int
    private let worker: UploadWorker
    private let sleeper: @Sendable (Double) async -> Void
    private let persistence: UploadQueuePersisting?
    private let checkpointCleaner: UploadCheckpointCleaner?
    private let storedResult: (UUID) -> BackgroundFileUploadTransport.StoredResult?
    private var running: [UUID: Task<Void, Never>] = [:]
    private var userCancelled: Set<UUID> = []
    private var requeueCancelled: Set<UUID> = []
    /// Running rows a `cancelAll` stopped, which are dropped when they settle
    /// instead of persisted as durable "skip this source" markers. Kept per row
    /// so a Stop can never change what a later single-row cancel means.
    private var stoppedInFlight: Set<UUID> = []
    private var accountIdentifier: String?
    /// The durable per-account set of sources known to be backed up. Published
    /// because the dashboard's "Backed up" metric is derived from its count.
    @Published private(set) var completedSourceKeys: Set<String> = []
    /// One inexpensive signal for album progress. Watching the entire ledger
    /// from SwiftUI retains a copy across each insertion on a large library.
    private(set) var albumProgressRevision: UInt64 = 0
    @Published private(set) var backupSession: BackupSession?
    @Published private(set) var remoteConfirmations: [String: Date] = [:]
    var activeAccountScope: String? { accountIdentifier.map(BackupSession.accountScope) }
    private var discoveryOwners: Set<UUID> = []
    private var scopedDiscoveryOwners: Set<UUID> = []
    private var completedScopeInBatch = false
    private var discoveryFailed = false
    var isDiscovering: Bool { !discoveryOwners.isEmpty }
    var onSessionChange: ((BackupSession) -> Void)?
    private var lastRecordedSession: BackupSession?

    private var completionLedgerHealthy = true
    private var completionLedgerOverrides: [String: [String]] = [:]
    /// Same reasoning as `isUserPaused`: this narrows what `pump` may start.
    private var drainsBackgroundCompletionsOnly = false { didSet { scanCursor = 0 } }
    private var persistScheduled = false
    private var persistTask: Task<Void, Never>?
    private var lastPersistAt = Date.distantPast
    /// Every snapshot write goes through this queue, so an immediate write
    /// from the main actor always lands after one already on its way.
    private let saveQueue = DispatchQueue(label: "PhotosBackup.UploadQueue.save", qos: .userInitiated)
    /// Callers waiting for the next snapshot to reach disk. One write covers
    /// everyone who was waiting when it was built.
    private var saveWaiters: [CheckedContinuation<Void, Never>] = []
    private var backgroundSaveRequested = false
    private var isSavingInBackground = false
    /// Counts snapshots, so a background write that an immediate one overtook
    /// does not report its older result over the newer.
    private var saveGeneration = 0
    static let persistMinInterval: TimeInterval = 1
    /// See `PreparationMarkerStoring`. Nil where the guard is not exercised.
    private let preparationMarkers: PreparationMarkerStoring?
    /// Rows between their start and a prepared checkpoint, mirrored to
    /// `preparationMarkers` while the guard is armed.
    private var preparingIDs: Set<UUID> = []
    /// Off until the coordinator says the app is executing; see
    /// `setPreparationGuardArmed`.
    private var preparationGuardArmed = false
    /// A row the process has died on this many times is skipped, so a single
    /// item that reliably takes the app down cannot stop every relaunch from
    /// making progress on the rest.
    static let interruptedPreparationLimit = 2

    // MARK: - Derived state
    //
    // A whole-library queue is tens of thousands of rows. Every aggregate below
    // used to be a `filter` over all of them, recomputed by SwiftUI on both the
    // dashboard and the activity list for every publish — and there is a publish
    // for every progress tick. Together with the linear `firstIndex` lookups on
    // the event path, and a `pump` that rescanned the whole finished prefix on
    // every completion, the queue's cost grew with the square of its length.
    // That is what made the activity list, navigation and the backup itself all
    // slow down as a large backup progressed. Everything here is maintained
    // incrementally instead, so the per-event cost no longer depends on how many
    // rows the queue holds.

    private struct RowCounts {
        /// Rows that are not finished — the queue's "still to do" count.
        var unfinished = 0
        var failed = 0
        var waitingForICloud = 0
        /// `.done` plus `.alreadyBackedUp`.
        var completed = 0
        var finished = 0
    }

    private var counts = RowCounts()
    /// Row offset by id, so the event path does not scan for its own row.
    private var indexByID: [UUID: Int] = [:]
    private var indexBySourceKey: [String: Int] = [:]
    /// Dedup keys for every row `items` currently holds, whatever its state, so
    /// an automatic rescan does not rebuild that set from the whole queue.
    private var queuedSourceKeys: Set<String> = []
    /// Rows whose state carries a live progress fraction. Never more than
    /// `maxConcurrent` of them, so `overallFraction` sums a handful of rows
    /// rather than the entire queue.
    private var fractionalIDs: Set<UUID> = []
    /// Where the search for the next startable row left off. `setState` pulls it
    /// back whenever an earlier row returns to `.queued`, and the pause flags
    /// reset it because they change which rows count as startable.
    private var scanCursor = 0

    private func index(of id: UUID) -> Int? { indexByID[id] }

    private func tally(_ state: UploadItem.State, by delta: Int) {
        switch state {
        case .done, .alreadyBackedUp: counts.completed += delta; counts.finished += delta
        case .failed: counts.failed += delta; counts.finished += delta
        case .cancelled: counts.finished += delta
        case .waitingForICloud: counts.waitingForICloud += delta; counts.unfinished += delta
        default: counts.unfinished += delta
        }
    }

    /// The one place a row's state changes, so the counters, the progress set
    /// and the scan cursor cannot drift away from `items`.
    private func setState(_ state: UploadItem.State, at index: Int) {
        let id = items[index].id
        if state.isFinished, !items[index].state.isFinished { settledRowCount += 1 }
        tally(items[index].state, by: -1)
        tally(state, by: 1)
        items[index].state = state
        if !state.isFinished, state.fraction != nil { fractionalIDs.insert(id) }
        else { fractionalIDs.remove(id) }
        if state == .queued { scanCursor = min(scanCursor, index) }
    }

    /// Append rows and extend the derived state to cover them.
    private func appendRows(_ rows: [UploadItem]) {
        guard !rows.isEmpty else { return }
        indexByID.reserveCapacity(items.count + rows.count)
        for (offset, row) in rows.enumerated() {
            indexByID[row.id] = items.count + offset
            if let key = row.source.queueDeduplicationKey { indexBySourceKey[key] = items.count + offset }
            if let key = row.source.queueDeduplicationKey { queuedSourceKeys.insert(key) }
            tally(row.state, by: 1)
        }
        scanCursor = min(scanCursor, items.count)
        items.append(contentsOf: rows)
    }

    /// Recompute everything derived from `items`. Row offsets shift on removal,
    /// so every path that removes or replaces rows ends here — all of them are
    /// user actions or a one-off restore, never the per-tick event path.
    private func rebuildDerivedState() {
        counts = RowCounts()
        indexByID.removeAll(keepingCapacity: true)
        indexBySourceKey.removeAll(keepingCapacity: true)
        queuedSourceKeys.removeAll(keepingCapacity: true)
        fractionalIDs.removeAll(keepingCapacity: true)
        scanCursor = 0
        indexByID.reserveCapacity(items.count)
        for (offset, item) in items.enumerated() {
            indexByID[item.id] = offset
            if let key = item.source.queueDeduplicationKey { indexBySourceKey[key] = offset }
            if let key = item.source.queueDeduplicationKey { queuedSourceKeys.insert(key) }
            tally(item.state, by: 1)
            if !item.state.isFinished, item.state.fraction != nil { fractionalIDs.insert(item.id) }
        }
    }

    init(worker: @escaping UploadWorker,
         maxConcurrent: Int = 2,
         maxAttempts: Int = 3,
         persistence: UploadQueuePersisting? = nil,
         checkpointCleaner: UploadCheckpointCleaner? = nil,
         storedResult: @escaping (UUID) -> BackgroundFileUploadTransport.StoredResult? = { _ in nil },
         preparationMarkers: PreparationMarkerStoring? = nil,
         sleeper: @escaping @Sendable (Double) async -> Void = { seconds in
             try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
         }) {
        self.worker = worker
        self.maxConcurrent = Self.clampedConcurrency(maxConcurrent)
        self.maxAttempts = max(1, maxAttempts)
        self.persistence = persistence
        self.checkpointCleaner = checkpointCleaner
        self.storedResult = storedResult
        self.preparationMarkers = preparationMarkers
        self.sleeper = sleeper
    }

    // MARK: - Aggregates for the UI

    var activeCount: Int { counts.unfinished }
    var failedCount: Int { counts.failed }
    /// Items held back because their bytes are only in iCloud. They are not
    /// stalled — they resume when the app is foregrounded — but they do sit in
    /// `activeCount`, so the UI has to be able to explain them.
    var deferredForICloudCount: Int { counts.waitingForICloud }
    var isIdle: Bool { counts.unfinished == 0 }
    /// Whether the activity list has anything to clear.
    var hasFinishedItems: Bool { counts.finished > 0 }
    /// Whether any unfinished row can still make progress on its own. Rows
    /// parked on an iCloud download are unfinished but inert until the export
    /// can fetch their bytes, so a caller that waits on `activeCount` alone
    /// would wait on them forever.
    var hasWorkableItems: Bool { counts.unfinished > counts.waitingForICloud }
    var pauseReason: String? {
        haltReason
            ?? (isUserPaused ? "You paused backup. Tap Resume to continue." : nil)
            ?? networkPauseReason
            ?? systemPauseReason
            ?? rateLimitPauseReason
            ?? admissionPauseReason
    }
    var retainedStagingURLs: Set<URL> {
        Set(items.flatMap { item -> [URL] in
            var files = item.checkpoint.map { [$0.fileURL] } ?? []
            if case .importedFile(let file) = item.source,
               item.state != .done, item.state != .alreadyBackedUp { files.append(file.url) }
            return files
        })
    }
    var retainedTransferIDs: Set<UUID> {
        Set(items.compactMap { item in item.checkpoint?.prepared == nil ? nil : item.id })
    }
    var runningCount: Int { running.count }
    /// Running rows whose bytes are already moving in an iOS background
    /// transfer, which keeps going after the app is suspended.
    var runningBackgroundTransferCount: Int {
        running.keys.reduce(0) { count, id in
            guard let index = indexByID[id], items[index].checkpoint?.isBackgroundTransfer == true else { return count }
            return count + 1
        }
    }
    /// Cancelled and failed rows are excluded, finished ones count as a whole
    /// item, and the only rows left with a moving fraction are the ones actually
    /// in flight — so this sums at most `maxConcurrent` rows however long the
    /// queue is. Both the dashboard hero and the activity header read it on
    /// every publish, which is why it may not walk the queue.
    var overallFraction: Double {
        let tracked = counts.unfinished + counts.completed
        guard tracked > 0 else { return 0 }
        var sum = Double(counts.completed)
        for id in fractionalIDs {
            guard let index = indexByID[id] else { continue }
            sum += items[index].state.fraction ?? 0
        }
        return sum / Double(tracked)
    }

    // MARK: - Commands

    /// What one `enqueue` call did. `reachedLimit` is the part callers with a
    /// change token care about: when the limit cut the batch short, some
    /// sources were never looked at, so the caller must not record the scan as
    /// fully handled.
    struct EnqueueOutcome {
        let accepted: [UUID]
        let reachedLimit: Bool
    }

    @discardableResult
    func enqueue(_ sources: [MediaSource], skippingExisting: Bool = false, limit: Int? = nil) -> [UUID] {
        enqueueReportingLimit(sources, skippingExisting: skippingExisting, limit: limit).accepted
    }

    @discardableResult
    func enqueueReportingLimit(_ sources: [MediaSource],
                               skippingExisting: Bool = false,
                               limit: Int? = nil) -> EnqueueOutcome {
        enqueue(sources, skippingExisting: skippingExisting, limit: limit) { persistNow() }
    }

    /// `save` is how the new rows reach disk: at once for a command that
    /// reports back, in the background for rows an upload adds as it finishes.
    private func enqueue(_ sources: [MediaSource], skippingExisting: Bool, limit: Int?,
                         save: () -> Void) -> EnqueueOutcome {
        var reachedLimit = false
        var accepted: [UploadItem] = []
        // A failed row is already the durable retry handle for its source, and
        // so is a cancelled one: automatic rescans must not append another
        // identical row on every window, and a cancellation the user made
        // deliberately must not silently undo itself on the next scan. Both are
        // released by Retry or Clear Finished in the Activity UI.
        // `queuedSourceKeys` tracks the rows already present, so this no longer
        // rebuilds a key set over the whole queue every time a scan window runs.
        var acceptedKeys: Set<String> = []
        var consideredIDs: Set<UUID> = []
        for source in sources {
            if skippingExisting {
                if let key = source.queueDeduplicationKey {
                    if let existing = indexBySourceKey[key], items[existing].state != .done,
                       items[existing].state != .alreadyBackedUp { consideredIDs.insert(items[existing].id) }
                    guard !completedSourceKeys.contains(key), !queuedSourceKeys.contains(key),
                          acceptedKeys.insert(key).inserted else { continue }
                } else {
                    let isAlreadyTracked = items.contains { $0.source == source }
                    if isAlreadyTracked || accepted.contains(where: { $0.source == source }) { continue }
                }
            }
            // A tail of already-backed-up rows is not a truncated batch.
            // Only withhold the PhotoKit token for an actual new obligation.
            if let limit, accepted.count >= max(0, limit) {
                reachedLimit = true
                break
            }
            accepted.append(UploadItem(source: source))
        }
        let previousMemberCount = backupSession?.itemIDs.count
        if !accepted.isEmpty { ensureSession() }
        backupSession?.itemIDs.formUnion(accepted.map(\.id))
        backupSession?.itemIDs.formUnion(consideredIDs)
        appendRows(accepted)
        if !accepted.isEmpty || previousMemberCount != backupSession?.itemIDs.count || persistenceWarning != nil {
            save()
        }
        pump()
        if !accepted.isEmpty {
            DiagnosticEventLog.shared.record(
                "queue",
                "Queued \(accepted.count) new item\(accepted.count == 1 ? "" : "s"); the queue holds \(items.count), \(activeCount) unfinished"
                    + (reachedLimit ? "; batch limit reached, the rest waits for the next scan" : "")
            )
        }
        return EnqueueOutcome(accepted: accepted.map(\.id), reachedLimit: reachedLimit)
    }

    /// Where a scanned selection stands once nothing new was added for it.
    /// "Nothing new to queue" is not "backed up": a source is also skipped when
    /// it is still waiting, has failed, or was cancelled by hand.
    struct SelectionStanding: Equatable {
        var waiting = 0
        var failed = 0
        var cancelled = 0
        var isBackedUp: Bool { waiting == 0 && failed == 0 && cancelled == 0 }
    }

    func standing(of sources: [MediaSource]) -> SelectionStanding {
        var standing = SelectionStanding()
        var seen: Set<String> = []
        for source in sources {
            guard let key = source.queueDeduplicationKey, seen.insert(key).inserted else { continue }
            guard let index = indexBySourceKey[key] else {
                if !completedSourceKeys.contains(key) { standing.waiting += 1 }
                continue
            }
            switch items[index].state {
            case .done, .alreadyBackedUp: break
            case .failed: standing.failed += 1
            case .cancelled: standing.cancelled += 1
            default: standing.waiting += 1
            }
        }
        return standing
    }

    func cancel(_ id: UUID) {
        guard let index = index(of: id), !items[index].state.isFinished else { return }
        userCancelled.insert(id)
        if let task = running[id] {
            task.cancel()
        } else {
            setState(.cancelled, at: index)
            userCancelled.remove(id)
            requeueCancelled.remove(id)
            cleanCheckpoint(for: index)
            persistNow()
        }
    }

    /// Stop everything and discard the queue. Unlike a single-row cancel, the
    /// resulting rows are dropped rather than kept as durable "don't retry this"
    /// markers — Stop means start over, so a later rescan must be free to pick
    /// these sources up again.
    ///
    /// Deliberately does not go through `cancel(_:)` row by row. That path
    /// writes the whole snapshot for every row it touches, so stopping a
    /// full-library queue meant thousands of encode-and-replace passes over a
    /// file that is itself thousands of rows long — all on the main actor,
    /// which locked the UI up for as long as it took. One pass, one write.
    func cancelAll() {
        discoveryOwners.removeAll()
        scopedDiscoveryOwners.removeAll()
        completedScopeInBatch = false
        discoveryFailed = true
        backupSession?.wasStopped = true
        isUserPaused = false
        for index in items.indices where !items[index].state.isFinished {
            let id = items[index].id
            if let task = running[id] {
                // Settles in `finish`, which drops the row rather than keeping
                // it, because it is in `stoppedInFlight`.
                userCancelled.insert(id)
                stoppedInFlight.insert(id)
                task.cancel()
            } else {
                userCancelled.remove(id)
                requeueCancelled.remove(id)
                setState(.cancelled, at: index)
                cleanCheckpoint(for: index, discardingSource: true)
            }
        }
        let before = items.count
        items.removeAll { $0.state == .cancelled }
        let removed = before - items.count
        rebuildDerivedState()
        persistNow()
        DiagnosticEventLog.shared.record(
            "queue",
            "Stop Backup cleared \(removed) unfinished item\(removed == 1 ? "" : "s")"
                + (!stoppedInFlight.isEmpty ? "; uploads in progress are being cancelled" : "")
        )
    }

    static func clampedConcurrency(_ value: Int) -> Int {
        min(concurrencyRange.upperBound, max(concurrencyRange.lowerBound, value))
    }

    /// Change how many uploads run at once. Raising it starts more immediately;
    /// lowering it never cancels work already in flight, it just stops the queue
    /// starting replacements until the count falls back within the new limit.
    func setMaxConcurrent(_ value: Int) {
        let clamped = Self.clampedConcurrency(value)
        guard clamped != maxConcurrent else { return }
        maxConcurrent = clamped
        objectWillChange.send()
        pump()
    }

    /// Stop scheduling new work without throwing away queue state or staged
    /// files. The pause is durable: it survives the queue draining and a
    /// relaunch, and only an explicit resume or stop clears it. Anything else
    /// would let an automatic rescan quietly restart work the user paused.
    func pauseAfterCurrentUploads() {
        guard !isUserPaused else { return }
        isUserPaused = true
        persistNow()
        DiagnosticEventLog.shared.record("queue", "You paused backup; uploads already running will finish")
    }

    func resumeUserPausedUploads() {
        guard isUserPaused else { return }
        isUserPaused = false
        persistNow()
        DiagnosticEventLog.shared.record("queue", "You resumed backup")
        pump()
    }

    /// Whether a tap on Resume can restart the queue. The other pause reasons
    /// (no Wi-Fi, a rate limit, iOS taking time back) clear on their own.
    var canResume: Bool { haltReason != nil || isUserPaused }

    /// The one Resume the UI offers. A queue can be stopped by Google and
    /// paused by hand at once, and one tap has to clear both.
    func resumeBackup() {
        if haltReason != nil { resume() }
        resumeUserPausedUploads()
    }

    func retry(_ id: UUID) {
        guard let index = index(of: id), items[index].state.isFinished,
              items[index].state != .done, items[index].state != .alreadyBackedUp else { return }
        requeue(at: index)
        persistNow()
        pump()
    }

    /// Same one-pass-one-write rule as `cancelAll`: retrying row by row would
    /// rewrite the entire snapshot once per failure.
    func retryAllFailed() {
        releaseFailures { _ in true }
    }

    /// Requeue failures a later attempt could plausibly fix, and report how
    /// many were released.
    ///
    /// The per-item retry with backoff only covers one worker run; once an item
    /// exhausts `maxAttempts` it lands in `.failed`, where the dedup treats it
    /// as a durable handle and no automatic scan ever touches it again. Without
    /// this, a transient network blip parks those photos until someone notices
    /// and taps Retry — which is not what a backup is for. Errors marked
    /// non-retryable (a missing asset, a refused credential) are left alone.
    @discardableResult
    func retryRetryableFailures() -> Int {
        releaseFailures { $0 }
    }

    /// Requeue every failed row whose `retryable` flag the predicate accepts,
    /// in a single pass with a single snapshot write. Returns how many moved.
    @discardableResult
    private func releaseFailures(_ isIncluded: (Bool) -> Bool) -> Int {
        var released = 0
        for index in items.indices {
            guard case .failed(_, let retryable) = items[index].state, isIncluded(retryable) else { continue }
            requeue(at: index)
            released += 1
        }
        guard released > 0 else { return 0 }
        persistNow()
        DiagnosticEventLog.shared.record(
            "queue",
            "Released \(released) failed item\(released == 1 ? "" : "s") for another attempt"
        )
        pump()
        return released
    }

    @discardableResult
    func retrySelectedFailed(_ ids: Set<UUID>) -> Int {
        var count = 0
        for id in ids {
            guard let index = index(of: id), running[id] == nil,
                  case .failed = items[index].state else { continue }
            requeue(at: index)
            count += 1
        }
        if count > 0 { persistNow(); pump() }
        return count
    }

    private func requeue(at index: Int) {
        ensureSession()
        backupSession?.itemIDs.insert(items[index].id)
        let asset = sessionAssetKey(items[index])
        backupSession?.failedAssets.remove(asset)
        backupSession?.stoppedAssets.remove(asset)
        items[index].attempts = 0
        // A retry the user asked for gets a fresh allowance from the crash guard.
        items[index].interruptedPreparations = 0
        setState(.queued, at: index)
    }

    func clearFinished() {
        let before = items.count
        for index in items.indices where items[index].state.isFinished {
            cleanCheckpoint(for: index, discardingSource: true)
        }
        items.removeAll { $0.state.isFinished }
        rebuildDerivedState()
        persistNow()
        if before > items.count {
            DiagnosticEventLog.shared.record("queue", "Cleared \(before - items.count) finished items from the activity list")
        }
    }

    /// Number of distinct sources the queue knows are backed up for the
    /// connected account. This is the count the dashboard shows and the one the
    /// Settings verify action uses to explain what will be re-checked: it is a
    /// set, so re-verifying an item that is already in the cloud re-records the
    /// same key and the total does not move.
    ///
    /// Live Photo motions and Google Photos edit bases are recorded in the same
    /// ledger under their own keys but are not counted: they add to a photo
    /// already counted here.
    private(set) var completedSourceCount = 0

    private static func countsAsSource(_ key: String) -> Bool {
        !key.hasPrefix(motionKeyPrefix) && !key.hasPrefix(editBaseKeyPrefix)
            && !key.hasPrefix("original:") && !key.hasPrefix("originalmotion:")
    }

    /// Ledger prefix of a Google Photos edit's base version, keyed by asset.
    nonisolated static let editBaseKeyPrefix = "editbase:"

    /// Ledger prefix of a Live Photo motion, keyed by its asset identifier.
    nonisolated static let motionKeyPrefix = "motion:"

    /// Live Photos whose motion is attached in Google Photos.
    var completedMotionCount: Int { completedSourceKeys.lazy.filter { $0.hasPrefix(Self.motionKeyPrefix) }.count }

    /// Asks, for each source that finishes, what else should back up after it.
    /// Wired to queue a Live Photo's motion once its still is in the account,
    /// since the motion is committed onto that still.
    var followUpSources: (@MainActor (MediaSource) -> [MediaSource])?

    /// A snapshot test for "is this library asset already backed up", safe to
    /// hand to a background task computing per-album progress.
    func backedUpAssetLookup() -> @Sendable (String) -> Bool {
        let keys = completedSourceKeys
        return { identifier in keys.contains("asset:\(identifier)") }
    }

    /// Forget remembered completions so the next enqueue re-checks them against
    /// Google (hash lookup) and re-uploads anything deleted in the cloud.
    /// Finished rows for the same sources are removed as well, otherwise the
    /// in-memory dedup in `enqueue(skippingExisting:)` would skip them again.
    /// Returns the number of sources forgotten.
    @discardableResult
    func forgetCompletedSources(for sources: [MediaSource]) -> Int {
        let directKeys = Set(sources.compactMap(\.queueDeduplicationKey))
        let forgotten = directKeys.intersection(completedSourceKeys).count
        let keys = Self.relatedKeys(for: sources).intersection(completedSourceKeys)
        guard !keys.isEmpty else { return 0 }
        completedSourceCount -= keys.lazy.filter(Self.countsAsSource).count
        if keys.contains(where: { $0.hasPrefix("asset:") }) { albumProgressRevision &+= 1 }
        completedSourceKeys.subtract(keys)
        remoteConfirmations = remoteConfirmations.filter { !keys.contains($0.key) }
        items.removeAll { item in
            guard item.state.isFinished,
                  let key = item.source.queueDeduplicationKey else { return false }
            return keys.contains(key)
        }
        rebuildDerivedState()
        if let accountIdentifier, let persistence {
            do {
                // This reads and rewrites the snapshot file too.
                try saveQueue.sync { try persistence.removeCompletedSourceKeys(keys, for: accountIdentifier) }
                if completionLedgerHealthy { persistenceWarning = nil }
            } catch {
                completionLedgerHealthy = false
                persistenceWarning = "Upload completion could not be saved: \(error.localizedDescription)"
            }
        }
        persistNow()
        DiagnosticEventLog.shared.record(
            "queue",
            "Forgot \(keys.count) remembered backup\(keys.count == 1 ? "" : "s") so they are checked against Google again"
        )
        return forgotten
    }

    /// A still, its attached motion, and its pre-edit base all describe the
    /// same asset revision. Rechecking only the still leaves stale companion
    /// completions suppressing their follow-up uploads.
    private static func relatedKeys(for sources: [MediaSource]) -> Set<String> {
        var keys = Set(sources.compactMap(\.queueDeduplicationKey))
        for source in sources {
            guard case .asset(let id) = source else { continue }
            keys.insert(motionKeyPrefix + id)
            keys.insert(editBaseKeyPrefix + id)
        }
        return keys
    }

    /// An edit can arrive while the old revision is staged or transferring.
    /// Retire those rows as well as completions. New UUIDs ensure late events
    /// from cancelled workers cannot finish or overwrite the replacement row.
    /// Deliberate user cancellations remain skip markers.
    func invalidateChangedSources(_ sources: [MediaSource]) {
        guard !sources.isEmpty else { return }
        forgetCompletedSources(for: sources)
        let keys = Self.relatedKeys(for: sources)
        var removed: Set<UUID> = []
        for index in items.indices {
            let item = items[index]
            guard item.state != .cancelled, !userCancelled.contains(item.id),
                  let key = item.source.queueDeduplicationKey, keys.contains(key) else { continue }
            running[item.id]?.cancel()
            requeueCancelled.remove(item.id)
            cleanCheckpoint(for: index)
            clearPreparationMarker(item.id)
            if !item.state.isFinished { settledRowCount += 1 }
            removed.insert(item.id)
        }
        guard !removed.isEmpty else { return }
        items.removeAll { removed.contains($0.id) }
        rebuildDerivedState()
        persistNow()
    }

    /// Forget + re-enqueue in one step for Settings. The worker's hash lookup
    /// short-circuits items still in the cloud to `alreadyBackedUp`; only
    /// genuinely missing bytes are uploaded again.
    struct Reverification {
        let forgotten: Int
        let outcome: EnqueueOutcome
        var enqueued: Int { outcome.accepted.count }
    }

    @discardableResult
    func reverify(_ sources: [MediaSource], limit: Int? = nil) -> Reverification {
        // A previously completed still can have an old motion transfer still
        // running. Retire that work before scheduling a fresh still/recheck.
        let completed = sources.filter {
            !Self.relatedKeys(for: [$0]).isDisjoint(with: completedSourceKeys)
        }
        let forgotten = forgetCompletedSources(for: sources)
        invalidateChangedSources(completed)
        let outcome = enqueueReportingLimit(sources, skippingExisting: true, limit: limit)
        return Reverification(forgotten: forgotten, outcome: outcome)
    }

    /// Select and restore the durable queue for the connected account. A queue
    /// is never reused for a different Google account.
    func activateAccount(_ identifier: String?) {
        let next = identifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = next.flatMap { $0.isEmpty ? nil : $0 }
        guard normalized != accountIdentifier else { return }

        if accountIdentifier != nil {
            persistNow()
            for index in items.indices { cleanCheckpoint(for: index, discardingSource: true) }
            for task in running.values { task.cancel() }
        }
        // These rows are gone, so nothing about how they settle matters now.
        userCancelled = []
        requeueCancelled = []
        stoppedInFlight = []
        discoveryOwners.removeAll()
        scopedDiscoveryOwners.removeAll()
        completedScopeInBatch = false
        discoveryFailed = false
        backupSession = nil
        lastRecordedSession = nil
        remoteConfirmations = [:]
        accountIdentifier = normalized
        items = []
        rebuildDerivedState()
        completedSourceCount = 0
        albumProgressRevision &+= 1
        completedSourceKeys = []
        completionLedgerHealthy = true
        haltReason = nil
        attentionProblem = nil
        endRateLimitPause()
        isUserPaused = false
        persistenceWarning = nil

        guard let normalized, let persistence else { return }
        do {
            let saved = try persistence.load()
            if saved?.version == UploadQueueSnapshot.version {
                // The snapshot save before an account switch may also have
                // failed. Keep newer in-memory invalidations until a later
                // successful save can make them durable.
                completionLedgerOverrides.merge(saved?.completionLedgerOverrides ?? [:]) { current, _ in current }
            }
            let snapshot = saved.flatMap {
                $0.version == UploadQueueSnapshot.version && $0.accountIdentifier == normalized ? $0 : nil
            }
            try restoreCompletions(from: snapshot, for: normalized, persistence: persistence)
            guard let snapshot else {
                _ = takePreparationMarkers()
                persistNow()
                DiagnosticEventLog.shared.record(
                    "queue",
                    "Opened an empty upload queue for the connected account; \(completedSourceKeys.count) items remembered as backed up"
                )
                return
            }
            isUserPaused = snapshot.isUserPaused ?? false
            backupSession = snapshot.backupSession
            remoteConfirmations = snapshot.remoteConfirmations ?? [:]
            // An interrupted discovery never acquires completion on relaunch.
            if backupSession?.outcome == .scanning { backupSession?.scanComplete = false }

            items = snapshot.items.compactMap { stored in
                if let key = stored.mediaSource.queueDeduplicationKey,
                   completedSourceKeys.contains(key) {
                    // The completion ledger can outlive a killed snapshot write.
                    // Do not invent uploaded/duplicate/byte results that were lost.
                    backupSession?.hasUnmeasuredOutcomes = true
                    return nil
                }
                var item = UploadItem(id: stored.id, source: stored.mediaSource, name: stored.name)
                item.byteCount = stored.byteCount
                item.attempts = stored.attempts
                item.checkpoint = stored.checkpoint
                item.interruptedPreparations = stored.interruptedPreparations ?? 0
                if stored.cancelled == true {
                    item.state = .cancelled
                } else if let reason = stored.failureReason {
                    item.state = .failed(reason: reason, retryable: stored.failureRetryable)
                } else {
                    item.state = .queued
                }
                return item
            }
            rebuildDerivedState()
            backupSession?.itemIDs.formUnion(items.filter { !$0.state.isFinished }.map(\.id))
            if persistence.storesCompletionLedgerSeparately,
               !snapshot.completedSourceKeys.isEmpty || completionLedgerOverrides[normalized] != nil {
                persistNow()
            }
            DiagnosticEventLog.shared.record(
                "queue",
                "Restored the upload queue: \(items.count) rows, \(activeCount) unfinished, \(failedCount) failed; \(completedSourceKeys.count) items remembered as backed up"
                    + (isUserPaused ? "; paused by you" : "")
            )
            let interrupted = takePreparationMarkers()
            if !interrupted.isEmpty { noteInterruptedPreparations(interrupted) }
            persistNow()
            pump()
        } catch {
            persistenceWarning = "The saved upload queue could not be restored: \(error.localizedDescription)"
            DiagnosticEventLog.shared.record(
                "persistence",
                "Queue restore failed: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    /// Recover a failed ledger update before returning to compact snapshots.
    /// Keep overrides for other accounts until each ledger has been repaired.
    private func restoreCompletions(from snapshot: UploadQueueSnapshot?, for identifier: String,
                                    persistence: UploadQueuePersisting) throws {
        defer { completedSourceCount = completedSourceKeys.lazy.filter(Self.countsAsSource).count }
        if let override = completionLedgerOverrides[identifier] {
            completedSourceKeys = Set(override)
            if persistence.storesCompletionLedgerSeparately {
                do {
                    let ledgerKeys = Set(try persistence.loadCompletedSourceKeys(for: identifier))
                    try persistence.removeCompletedSourceKeys(
                        ledgerKeys.subtracting(completedSourceKeys), for: identifier)
                    try persistence.recordCompletedSourceKeys(override, for: identifier)
                } catch {
                    completionLedgerHealthy = false
                    persistenceWarning = "Upload completion could not be saved: \(error.localizedDescription)"
                }
            }
        } else {
            completedSourceKeys = Set(snapshot?.completedSourceKeys ?? [])
            completedSourceKeys.formUnion(try persistence.loadCompletedSourceKeys(for: identifier))
            if persistence.storesCompletionLedgerSeparately {
                // Batch legacy snapshot migration rather than opening one file
                // handle for every previously completed library item.
                do { try persistence.recordCompletedSourceKeys(snapshot?.completedSourceKeys ?? [], for: identifier) }
                catch { completionLedgerHealthy = false }
            }
        }
    }

    /// Write any coalesced snapshot immediately. Called when the app is about
    /// to be suspended, where the next main-actor turn may never come.
    func flushPendingWrites() {
        guard persistScheduled || backgroundSaveRequested || isSavingInBackground || !saveWaiters.isEmpty else { return }
        persistNow()
    }

    /// Clear the halt after the account has been reconnected; everything that
    /// was stopped mid-flight went back to `queued` and picks up here.
    func resume() {
        if haltReason != nil { DiagnosticEventLog.shared.record("queue", "Resumed the stopped queue") }
        haltReason = nil
        attentionProblem = nil
        persistNow()
        pump()
    }

    /// Apply the current user-selected connection policy. Losing an allowed
    /// transport cancels in-flight work and requeues it so no upload can leak
    /// onto cellular after Wi-Fi disappears.
    func setNetworkAccess(allowed: Bool, pauseReason: String? = nil) {
        let nextReason = allowed ? nil : (pauseReason ?? "Waiting for an allowed connection")
        guard networkPauseReason != nextReason else { return }
        networkPauseReason = nextReason
        DiagnosticEventLog.shared.record(
            "queue",
            // Info, not warning: a pause is the policy working. A report's
            // summary still names it when it is what holds the queue.
            allowed ? "Network policy allows uploads" : "Network policy paused uploads: \(nextReason ?? "unknown")"
        )
        if allowed { pump() }
        // A background transfer keeps the `allowsCellularAccess` it was created
        // with, so iOS will happily finish it over cellular after the policy
        // says otherwise. Losing an allowed transport therefore has to cancel
        // those too — unlike a background-window expiry, which leaves them
        // running on purpose. The staged file survives, so a retry only repeats
        // the hash and the upload-URL request.
        else { cancelRunningForRequeue(includingBackgroundTransfers: true) }
    }

    /// Arm the crash-loop guard while the app executes with iOS's blessing —
    /// open, or inside a background window — and disarm it when the process is
    /// about to be suspended. A suspended process can be killed at any moment
    /// without anything having gone wrong, so a marker left behind then would
    /// wrongly count against whatever row was being prepared.
    func setPreparationGuardArmed(_ armed: Bool) {
        preparationGuardArmed = armed
        guard !armed, !preparingIDs.isEmpty else { return }
        preparingIDs = []
        preparationMarkers?.save([])
    }

    /// Called by the background-task expiration handler. Work remains queued
    /// for the next system execution window or foreground launch.
    func suspendForBackgroundExpiration() {
        systemPauseReason = "Paused until iOS gives the app more time"
        setPreparationGuardArmed(false)
        DiagnosticEventLog.shared.record(
            "queue",
            "Paused new work until iOS gives the app more time; \(activeCount) unfinished, \(runningBackgroundTransferCount) still transferring in iOS"
        )
        cancelRunningForRequeue()
        flushPendingWrites()
    }

    func resumeSystemWork() {
        drainsBackgroundCompletionsOnly = false
        systemPauseReason = nil
        pump()
    }

    /// A background-URLSession wake is for consuming transfer results, not for
    /// starting a fresh library export. Set this before queue restoration.
    /// Prefer `noteBackgroundTransferCompletionsPending()` before restoration
    /// (sets the filter without pumping an empty queue), then call this after
    /// the queue is restored and policy applied to start the drain.
    func resumeBackgroundTransferCompletions() {
        drainsBackgroundCompletionsOnly = true
        systemPauseReason = nil
        pump()
    }

    /// Mark that a background-URLSession wake is pending without starting work
    /// yet. Call this before `activateAccount` so its internal pump already
    /// runs in drains-only mode instead of starting fresh exports.
    func noteBackgroundTransferCompletionsPending() {
        drainsBackgroundCompletionsOnly = true
        systemPauseReason = nil
    }

    func finishBackgroundTransferCompletions() {
        drainsBackgroundCompletionsOnly = false
        suspendForBackgroundExpiration()
    }

    func setICloudDownloadsAllowed(_ allowed: Bool) {
        guard options.allowsICloudDownload != allowed else { return }
        options.allowsICloudDownload = allowed
        if allowed {
            for index in items.indices where items[index].state == .waitingForICloud {
                setState(.queued, at: index)
            }
            persist()
            pump()
        } else {
            cancelRunningForRequeue()
        }
    }

    /// Wait for all unfinished queue work. Cancellation is how a background
    /// task tells this loop that its execution window has expired.
    func waitUntilSettled(until deadline: Date? = nil) async -> Bool {
        while !isIdle {
            if Task.isCancelled { return false }
            if let deadline, Date() >= deadline { return false }
            if haltReason != nil || networkPauseReason != nil || systemPauseReason != nil { return false }
            if (isUserPaused || admissionPauseReason != nil) && running.isEmpty { return false }
            if running.isEmpty && !hasWorkableItems {
                return haltReason == nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return haltReason == nil
    }

    /// Used by the app delegate relaunch path. Do not hold iOS's completion
    /// handler for unrelated queued work; only wait until received PUT results
    /// have either committed or been durably retained. The deadline leaves
    /// margin for iOS's ~30s relaunch window while covering an auth refresh
    /// plus the small commit RPC.
    func waitUntilBackgroundTransfersHandled() async {
        // A second delivery can arrive without an execution-mode transition,
        // after the cursor already passed those rows.
        if drainsBackgroundCompletionsOnly || isUserPaused {
            scanCursor = 0
            pump()
        }
        defer { flushPendingWrites() }
        let deadline = Date().addingTimeInterval(25)
        var confirming = Set<UUID>()
        while !running.isEmpty {
            // Keep waiting through the handoff from clearing the checkpoint
            // to recording the completion ledger, even if the result is gone.
            confirming.formIntersection(running.keys)
            for id in running.keys where !confirming.contains(id) {
                guard let index = index(of: id), let checkpoint = items[index].checkpoint else { continue }
                if checkpoint.prepared?.receipt != nil || (checkpoint.isBackgroundTransfer && storedResult(id) != nil) {
                    confirming.insert(id)
                }
            }
            if confirming.isEmpty { return }
            if let reason = networkPauseReason ?? systemPauseReason {
                DiagnosticEventLog.shared.record("queue", "Stopped waiting for upload confirmations: \(reason)")
                return
            }
            if Task.isCancelled { return }
            if Date() >= deadline {
                let unconfirmed = items.filter { $0.checkpoint?.prepared?.receipt != nil }.count
                DiagnosticEventLog.shared.record(
                    "queue",
                    "Used up iOS's relaunch time with \(unconfirmed) transferred upload\(unconfirmed == 1 ? "" : "s") not yet confirmed by Google; they are kept and confirmed at the next opportunity",
                    level: .warning
                )
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: - Logical session boundaries

    private func ensureSession(scanComplete: Bool = true) {
        if backupSession == nil || backupSession?.outcome.isComplete == true || backupSession?.outcome == .stopped {
            backupSession = BackupSession(scanComplete: scanComplete)
            backupSession?.itemIDs = Set(items.filter { !$0.state.isFinished }.map(\.id))
        }
    }

    @discardableResult
    func beginDiscovery(requiresCompleteScope: Bool = true) -> UUID {
        ensureSession(scanComplete: false)
        if discoveryOwners.isEmpty { discoveryFailed = false; completedScopeInBatch = false }
        if requiresCompleteScope {
            backupSession?.scopeScanOutstanding = true
            backupSession?.unavailableAssets = []
        }
        backupSession?.scanComplete = false
        let id = UUID()
        discoveryOwners.insert(id)
        if requiresCompleteScope { scopedDiscoveryOwners.insert(id) }
        persistNow()
        return id
    }

    func ownsDiscovery(_ owner: UUID) -> Bool { discoveryOwners.contains(owner) }

    func endDiscovery(_ owner: UUID, complete: Bool) {
        guard discoveryOwners.remove(owner) != nil else { return }
        if scopedDiscoveryOwners.remove(owner) != nil && complete { completedScopeInBatch = true }
        if !complete { discoveryFailed = true }
        if discoveryOwners.isEmpty {
            if completedScopeInBatch && !discoveryFailed { backupSession?.scopeScanOutstanding = false }
            backupSession?.scanComplete = !discoveryFailed && backupSession?.scopeScanOutstanding != true
        }
        persistNow()
    }

    func invalidateSessionScope() {
        guard backupSession?.outcome.isComplete != true else { return }
        backupSession?.scanComplete = false
        backupSession?.scopeScanOutstanding = true
        persistNow()
    }

    private func sessionAssetKey(_ item: UploadItem) -> String {
        item.source.assetIdentifier.map { "asset:" + $0 }
            ?? item.source.queueDeduplicationKey ?? item.id.uuidString
    }

    private func refreshBackupSession() {
        // Session changes remain visible immediately. Ordinary progress can
        // share a snapshot write, but a settled session must be durable before
        // it triggers notifications or releases the idle-timer override.
        let session = updatedBackupSession(durable: completionLedgerHealthy)
        if session?.outcome.isComplete == true { persistNow() }
        else { publishSession(session); persist() }
    }

    private func updatedBackupSession(durable: Bool = true) -> BackupSession? {
        guard var session = backupSession else { return nil }
        guard !durable || !session.outcome.isComplete || activeCount > 0 || isDiscovering else { return session }
        var pending = 0
        var failed: Set<String> = [], deferred: Set<String> = [], cancelled: Set<String> = []
        for item in items where session.itemIDs.contains(item.id) {
            if !item.state.isFinished { pending += 1 }
            switch item.state {
            case .failed: failed.insert(sessionAssetKey(item))
            case .waitingForICloud: deferred.insert(sessionAssetKey(item))
            case .cancelled: cancelled.insert(sessionAssetKey(item))
            default: break
            }
        }
        session.evaluate(discovering: isDiscovering, pending: pending, failed: failed, deferred: deferred,
                         cancelled: cancelled, paused: pauseReason != nil, halted: haltReason != nil,
                         durable: durable, now: Date())
        return session
    }

    private func publishSession(_ session: BackupSession?) {
        guard let session else { return }
        if backupSession != session { backupSession = session }
        if lastRecordedSession != session, let scope = activeAccountScope {
            lastRecordedSession = session
            AutomaticBackupRunHistory.recordSession(session, accountScope: scope)
            onSessionChange?(session)
        }
    }

    // MARK: - Scheduling

    private func pump() {
        guard haltReason == nil, networkPauseReason == nil, systemPauseReason == nil,
              rateLimitPauseReason == nil else { return }
        let limit = min(maxConcurrent, admissionMonitor?.decision.concurrencyLimit ?? maxConcurrent)
        while running.count < limit, let next = nextStartable() {
            start(at: next.index, result: next.result)
        }
    }

    /// The next row that could start now, resuming from `scanCursor` instead of
    /// the front of the queue. A full-library backup finishes rows front to
    /// back, so scanning from zero on every completion re-walked the entire
    /// finished prefix — the queue got slower the more of it had succeeded, and
    /// the cost landed on the main actor between every pair of uploads.
    private func nextStartable() -> (index: Int, result: BackgroundFileUploadTransport.StoredResult?)? {
        while scanCursor < items.count {
            let item = items[scanCursor]
            if item.state == .queued {
                let prerequisite: String? = {
                    switch item.source {
                    case .livePhotoMotion(let id): return "asset:" + id
                    case .originalMotion(let id): return "original:" + id
                    default: return nil
                    }
                }()
                if let prerequisite, !completedSourceKeys.contains(prerequisite),
                   let baseIndex = indexBySourceKey[prerequisite] {
                    switch items[baseIndex].state {
                    case .failed:
                        setState(.failed(reason: "The required still image has not completed. Retry both components.", retryable: true), at: scanCursor)
                        persist()
                    case .cancelled: setState(.cancelled, at: scanCursor); persist()
                    case .waitingForICloud: setState(.waitingForICloud, at: scanCursor); persist()
                    default: break
                    }
                    scanCursor += 1
                    continue
                }
                // A prepared upload URL alone is not evidence that a PUT
                // finished (or even started). Delivery and Pause may consume
                // real results only, even if the staged file still exists.
                if let checkpoint = item.checkpoint {
                    if checkpoint.prepared?.receipt != nil { return (scanCursor, nil) }
                    if checkpoint.isBackgroundTransfer, let result = storedResult(item.id) {
                        return (scanCursor, result)
                    }
                }
                if !drainsBackgroundCompletionsOnly && !isUserPaused {
                    if let checkpoint = item.checkpoint, FileManager.default.fileExists(atPath: checkpoint.filePath) {
                        return (scanCursor, nil)
                    }
                    if admissionMonitor?.reservePreparation(id: item.id,
                        estimatedBytes: item.byteCount > 0 ? item.byteCount : nil) ?? true { return (scanCursor, nil) }
                }
            }
            scanCursor += 1
        }
        return nil
    }

    func installAdmissionMonitor(_ monitor: BackupAdmissionMonitor) {
        admissionMonitor = monitor
        monitor.onDecisionChange = { [weak self] decision in
            self?.admissionDecisionChanged(decision)
        }
        admissionDecisionChanged(monitor.decision)
    }

    private func admissionDecisionChanged(_ decision: BackupAdmissionDecision) {
        admissionPauseReason = decision.allowsNewPreparation ? nil : decision.reason
        admissionStatusReason = decision.reason
        scanCursor = 0
        refreshBackupSession()
        pump()
    }

    private func wakeDependentMotion(for source: MediaSource) {
        let key: String
        switch source {
        case .asset(let id): key = "motion:" + id
        case .original(let id): key = "originalmotion:" + id
        default: return
        }
        if let index = indexBySourceKey[key], items[index].state == .queued {
            scanCursor = min(scanCursor, index)
        }
    }

    private func start(at index: Int, result: BackgroundFileUploadTransport.StoredResult?) {
        let id = items[index].id
        setState(.exporting, at: index)
        items[index].attempts += 1
        // Marked until the row reaches a prepared checkpoint, and written
        // before the worker starts: the export this guards against can take the
        // process down at once. See `PreparationMarkerStoring`.
        if preparationGuardArmed, items[index].checkpoint?.prepared == nil, let preparationMarkers {
            preparingIDs.insert(id)
            preparationMarkers.save(preparingIDs)
        }
        let source = items[index].source
        let checkpoint = items[index].checkpoint
        var options = self.options
        options.restoredTransfer = result
        let worker = self.worker
        running[id] = Task { [weak self] in
            let outcome: Result<UploadOutcome, Error>
            do {
                outcome = .success(try await worker(id, source, checkpoint, options) { [weak self] event in
                    await self?.receive(event, for: id)
                })
            }
            catch { outcome = .failure(error) }
            self?.finish(id, outcome)
        }
    }

    private func receive(_ event: UploadEvent, for id: UUID) async {
        apply(event, to: id)
        // The durable hand-off to the background transfer: a checkpoint must be
        // on disk before the worker proceeds, not on the next turn.
        if case .checkpoint = event, index(of: id) != nil { await persistAndWait() }
    }

    private func apply(_ event: UploadEvent, to id: UUID) {
        guard let index = index(of: id) else {
            // A PhotoKit export can finish after an edit or account switch
            // removed the row, before it ever had a checkpoint to clean.
            if case .checkpoint(let late?) = event, late.temporary, late.prepared == nil,
               let cleaner = checkpointCleaner {
                Task { await cleaner(id, late) }
            }
            return
        }
        switch event {
        case .described(let name, let byteCount):
            items[index].name = name; items[index].byteCount = byteCount
            persist()
        case .state(let state):
            guard !items[index].state.isFinished else { return }
            setState(state, at: index)
        case .checkpoint(let checkpoint):
            items[index].checkpoint = checkpoint
            if checkpoint != nil { admissionMonitor?.releaseReservation(id: id) }
            if checkpoint?.prepared != nil { clearPreparationMarker(id) }
        }
    }

    private func finish(_ id: UUID, _ outcome: Result<UploadOutcome, Error>) {
        running[id] = nil
        admissionMonitor?.releaseReservation(id: id)
        clearPreparationMarker(id)
        // Taken for every outcome, not only a failure. An upload can succeed
        // in the moment it is cancelled, and a claim left behind then outlives
        // the run it was about.
        let wasCancelledByUser = userCancelled.remove(id) != nil
        let wasInterruptedByApp = requeueCancelled.remove(id) != nil
        let wasStopped = stoppedInFlight.remove(id) != nil
        defer {
            if let index = index(of: id) { wakeDependentMotion(for: items[index].source) }
            refreshBackupSession(); pump()
        }
        guard let index = index(of: id) else { return }
        switch outcome {
        case .success(let result):
            let settled: UploadItem.State = { if case .alreadyBackedUp = result { return .alreadyBackedUp } else { return .done } }()
            items[index].mediaKey = result.mediaKey
            setState(settled, at: index)
            if let key = items[index].source.queueDeduplicationKey,
               completedSourceKeys.insert(key).inserted, Self.countsAsSource(key) {
                completedSourceCount += 1
                if key.hasPrefix("asset:") { albumProgressRevision &+= 1 }
            }
            rateLimitDelay = Self.rateLimitBaseDelay
            items[index].checkpoint = nil
            if let key = items[index].source.queueDeduplicationKey {
                if !result.mediaKey.isEmpty { remoteConfirmations[key] = Date() }
            }
            let item = items[index]
            let componentKey = (item.source.queueDeduplicationKey ?? "picked") + ":" + item.id.uuidString
            if !result.mediaKey.isEmpty {
                backupSession?.components[componentKey] = .init(asset: sessionAssetKey(item),
                    uploaded: settled == .done, bytes: item.byteCount > 0 ? item.byteCount : nil)
            }
            backupSession?.failedAssets.remove(sessionAssetKey(item))
            recordCompletion(for: items[index])
            persist()
            cleanCheckpoint(for: index, discardingSource: true)
            if let followUps = followUpSources?(items[index].source), !followUps.isEmpty {
                _ = enqueue(followUps, skippingExisting: true, limit: nil) { requestBackgroundSave() }
            }
        case .failure(let error):
            // What the row was doing when it failed, before any of the
            // branches below overwrite it.
            let stage = items[index].state
            if wasCancelledByUser {
                setState(.cancelled, at: index)
                cleanCheckpoint(for: index, discardingSource: wasStopped)
                if wasStopped {
                    items.remove(at: index)
                    rebuildDerivedState()
                }
                persist()
                return
            }
            // Policy, credential and background-expiration pauses all cancel
            // in-flight work for requeue. A later pump restarts it unchanged,
            // including the attempt: the item did nothing wrong, and a few
            // dropped connections must not leave its first real error final.
            if wasInterruptedByApp {
                refundAttempt(at: index)
                setState(.queued, at: index)
                persist()
                return
            }
            if error is CancellationError {
                // Nothing the user did: `cancel` and the requeue paths above
                // both claim their rows before this, so reaching here means the
                // work was interrupted on its own — a staging read dropped as
                // the app was suspended, say. Marking that `.cancelled` left a
                // bare "Cancelled" row that explained nothing, sat in the list
                // for good, and reappeared beside the same photo once a later
                // scan backed it up (issue #19). Treat it as the interruption
                // it is: retry it, and if it keeps happening say so in words.
                let attempt = items[index].attempts
                if attempt < maxAttempts {
                    setState(.waitingToRetry(attempt: attempt), at: index)
                    persist()
                    scheduleRetry(id, after: min(30, pow(2, Double(attempt))))
                } else {
                    let interrupted = "Backing this item up kept being interrupted before it finished."
                    setState(.failed(reason: interrupted, retryable: true), at: index)
                    recordFailure(name: items[index].name, reason: interrupted, status: nil, stage: stage)
                    cleanCheckpoint(for: index)
                    persist()
                }
                return
            }
            if error as? MediaExporter.Failure == .iCloudDownloadRequired {
                refundAttempt(at: index)
                setState(.waitingForICloud, at: index)
                persist()
                DiagnosticEventLog.shared.record(
                    "upload",
                    "Held back an item whose original is only in iCloud; it continues when the app is open and can download it"
                )
                return
            }
            if error as? MediaExporter.Failure == .missingAsset {
                backupSession?.unavailableAssets.insert(sessionAssetKey(items[index]))
                backupSession?.scanComplete = false
                // Deleted from the photo library while it waited — which is what
                // freeing space on the iPhone does to rows still queued for the
                // same photos. Nothing is left to back up and nothing needs the
                // user: drop the row rather than fail it.
                cleanCheckpoint(for: index)
                // The row is settled, not merely gone: a continued backup
                // measures its total as settled plus unfinished, and dropping
                // one without counting it walked that total backwards.
                settledRowCount += 1
                items.remove(at: index)
                rebuildDerivedState()
                persist()
                DiagnosticEventLog.shared.record(
                    "queue",
                    "Dropped a queued item that was deleted from the photo library before it was backed up"
                )
                return
            }
            let gpmc = error as? GPMCError
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // A refused credential and a full account both mean no other item
            // can succeed either, so the queue stops rather than failing every
            // remaining row one at a time. The row goes back to `queued` and
            // picks up where it left off when the user resumes.
            if let gpmc, gpmc.kind == .credentialRejected || gpmc.kind == .tokenBound
                || gpmc.kind == .storageFull {
                refundAttempt(at: index)
                setState(.queued, at: index)
                persist()
                halt(gpmc)
                return
            }
            if case .server(429)? = gpmc?.kind {
                // Google's limit, not this row's fault: give the attempt back
                // and requeue the row behind the pause.
                refundAttempt(at: index)
                setState(.queued, at: index)
                persist()
                pauseForRateLimit(reason)
                return
            }
            let retryable = gpmc?.isRetryable ?? false
            if retryable, items[index].attempts < maxAttempts {
                let attempt = items[index].attempts
                setState(.waitingToRetry(attempt: attempt), at: index)
                persist()
                scheduleRetry(id, after: min(30, pow(2, Double(attempt))))
                // No attempt number, so a burst of the same failure folds into
                // a single timeline entry.
                DiagnosticEventLog.shared.record(
                    "upload",
                    "Will retry an upload after a temporary failure while \(Self.stageDescription(stage)): \(reason)",
                    level: .warning
                )
            } else {
                setState(.failed(reason: reason, retryable: retryable), at: index)
                recordFailure(name: items[index].name, reason: reason, status: gpmc?.status, stage: stage)
                cleanCheckpoint(for: index)
                persist()
            }
        }
    }

    /// `start` counts every run. Give one back when what ended it was not the
    /// item's own failure.
    private func refundAttempt(at index: Int) {
        items[index].attempts = max(0, items[index].attempts - 1)
    }

    private func halt(_ error: GPMCError) {
        guard haltReason == nil else { return }
        haltReason = error.message
        attentionProblem = error.kind == .storageFull ? .remoteStorage : .account
        recordFailure(name: "Backup stopped", reason: error.message, status: error.status)
        DiagnosticEventLog.shared.record(
            "queue",
            error.kind == .storageFull
                ? "Stopped the queue: the Google account is out of storage, so no other upload can succeed"
                : "Stopped the queue: Google refused the credential, so no other upload can succeed until the account is connected again",
            level: .error
        )
        cancelRunningForRequeue()
        // Only a credential failure asks the app to reconnect the account. A
        // full account stops the queue just as hard, but the fix is in Google,
        // and prompting for a reconnection there would send the user nowhere.
        if error.kind == .credentialRejected || error.kind == .tokenBound {
            onCredentialRejected?(error)
        }
    }

    /// Keep the newest failures and drop the oldest, so a long backup that goes
    /// wrong in one way does not bury the one that went wrong differently.
    private func recordFailure(name: String, reason: String, status: GoogleStatus?,
                               stage: UploadItem.State? = nil) {
        failureCount += 1
        recentFailures.insert(UploadFailure(name: name, reason: reason, statusCode: status?.rawCode), at: 0)
        if recentFailures.count > Self.recentFailureLimit { recentFailures.removeLast() }
        // The name stays out of the log: it is a filename. The stage says where
        // it went wrong, Google's code and reason say what Google said.
        let during = stage.map { " while \(Self.stageDescription($0))" } ?? ""
        let code = status.map { " [Google code \($0.rawCode)]" } ?? ""
        DiagnosticEventLog.shared.record("upload", "An upload failed\(during)\(code): \(reason)", level: .error)
    }

    /// What a row was doing, for a sentence that says where a failure happened.
    static func stageDescription(_ state: UploadItem.State) -> String {
        switch state {
        case .exporting: return "exporting it from Photos"
        case .hashing: return "reading the file"
        case .checkingDuplicate: return "asking Google for an existing copy"
        case .uploading: return "uploading"
        case .finalizing: return "finishing it in Google Photos"
        default: return "starting"
        }
    }

    private func cancelRunningForRequeue(includingBackgroundTransfers: Bool = false) {
        for (id, task) in running {
            if !includingBackgroundTransfers,
               let index = index(of: id),
               items[index].checkpoint?.isBackgroundTransfer == true {
                continue
            }
            requeueCancelled.insert(id)
            task.cancel()
        }
    }

    /// Stop starting rows until Google's per-minute limit has had time to reset.
    /// The wait doubles while Google keeps refusing, up to ten minutes, and
    /// drops back to a minute after the next success.
    private func pauseForRateLimit(_ reason: String) {
        // Rows already in flight when the limit hit come back here too; one
        // pause covers them all.
        guard rateLimitTask == nil else { return }
        let delay = rateLimitDelay
        rateLimitDelay = min(Self.rateLimitMaxDelay, rateLimitDelay * 2)
        let minutes = Int(delay / 60)
        rateLimitPauseReason = "Google asked the app to slow down. Backup continues in "
            + (minutes <= 1 ? "a minute." : "\(minutes) minutes.")
        DiagnosticEventLog.shared.record(
            "queue",
            "Google limited how many requests the app may make, so new work waits \(Int(delay)) s: \(reason)",
            level: .warning
        )
        let sleeper = self.sleeper
        rateLimitTask = Task { [weak self] in
            await sleeper(delay)
            guard let self, !Task.isCancelled else { return }
            self.rateLimitTask = nil
            self.rateLimitPauseReason = nil
            self.pump()
        }
    }

    private func endRateLimitPause() {
        rateLimitTask?.cancel()
        rateLimitTask = nil
        rateLimitPauseReason = nil
        rateLimitDelay = Self.rateLimitBaseDelay
    }

    private func scheduleRetry(_ id: UUID, after seconds: Double) {
        let sleeper = self.sleeper
        Task { [weak self] in
            await sleeper(seconds)
            guard let self else { return }
            guard let index = self.index(of: id) else { return }
            guard case .waitingToRetry = self.items[index].state else { return }
            self.setState(.queued, at: index)
            self.persist()
            self.pump()
        }
    }

    /// Batch ordinary progress writes when completions have a healthy separate
    /// ledger. Checkpoints, user actions and suspension still flush immediately.
    private func persist() {
        guard let persistence, accountIdentifier != nil else { return }
        if !completionLedgerHealthy { persistNow(); return }
        guard !persistScheduled else { return }
        persistScheduled = true
        let wait = persistence.storesCompletionLedgerSeparately
            ? max(0, Self.persistMinInterval - Date().timeIntervalSince(lastPersistAt)) : 0
        persistTask = Task { @MainActor [weak self] in
            if wait > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                catch { return }
            }
            guard !Task.isCancelled, let self, self.persistScheduled else { return }
            self.requestBackgroundSave()
        }
    }

    /// Return once everything changed so far is on disk, without holding the
    /// main actor for the write. Encoding a library-sized queue takes long
    /// enough to drop frames, and every upload passes several checkpoints.
    private func persistAndWait() async {
        guard canSaveInBackground else { persistNow(); return }
        await withCheckedContinuation { continuation in
            saveWaiters.append(continuation)
            requestBackgroundSave()
        }
    }

    private var canSaveInBackground: Bool {
        accountIdentifier != nil && completionLedgerHealthy && persistence?.backgroundSave != nil
    }

    /// Start writing on the next main-actor turn, or straight after the write
    /// already running. Requests that arrive meanwhile share one snapshot.
    private func requestBackgroundSave() {
        guard canSaveInBackground else { persistNow(); return }
        backgroundSaveRequested = true
        guard !isSavingInBackground else { return }
        isSavingInBackground = true
        Task {
            while backgroundSaveRequested { await saveOnceInBackground() }
            isSavingInBackground = false
        }
    }

    private func saveOnceInBackground() async {
        let session = updatedBackupSession(durable: completionLedgerHealthy)
        // A settled session triggers notifications once it is published, and
        // is only published once it is saved. Keep that as one step.
        guard canSaveInBackground, session?.outcome.isComplete != true,
              let accountIdentifier, let persistence, let save = persistence.backgroundSave
        else { persistNow(); return }
        let waiters = beginSave()
        let generation = saveGeneration
        publishSession(session)
        let snapshot = makeSnapshot(for: accountIdentifier, session: session, persistence: persistence)
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            saveQueue.async { continuation.resume(returning: Result { try save(snapshot) }) }
        }
        if generation == saveGeneration { finishSave(result) }
        for waiter in waiters { waiter.resume() }
    }

    /// Whatever was scheduled or requested is covered by the snapshot about to
    /// be built. Returns the callers to resume once it has been written.
    private func beginSave() -> [CheckedContinuation<Void, Never>] {
        persistTask?.cancel()
        persistTask = nil
        persistScheduled = false
        backgroundSaveRequested = false
        saveGeneration += 1
        lastPersistAt = Date()
        defer { saveWaiters = [] }
        return saveWaiters
    }

    private func finishSave(_ result: Result<Void, Error>) {
        switch result {
        case .success:
            if completionLedgerHealthy { persistenceWarning = nil }
        case .failure(let error):
            publishSession(updatedBackupSession(durable: false))
            persistenceWarning = "Upload progress could not be saved: \(error.localizedDescription)"
            DiagnosticEventLog.shared.record(
                "persistence",
                "Queue save failed: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    /// Write before returning. Used where a later flush would be too late:
    /// commands that report their result, and anything that runs as the process
    /// is about to be suspended.
    private func persistNow() {
        let waiters = beginSave()
        defer { for waiter in waiters { waiter.resume() } }
        let candidateSession = updatedBackupSession(durable: completionLedgerHealthy)
        guard let accountIdentifier, let persistence else { publishSession(candidateSession); return }
        let snapshot = makeSnapshot(for: accountIdentifier, session: candidateSession, persistence: persistence)
        let result = saveQueue.sync { Result { try persistence.save(snapshot) } }
        finishSave(result)
        if case .success = result { publishSession(candidateSession) }
    }

    private func makeSnapshot(for accountIdentifier: String, session: BackupSession?,
                              persistence: UploadQueuePersisting) -> UploadQueueSnapshot {
        let storedItems = items.compactMap { item -> PersistedUploadItem? in
            guard let source = PersistedMediaSource(item.source)
                    ?? item.checkpoint.map({ .file($0.filePath) }) else { return nil }
            let interruptions = item.interruptedPreparations > 0 ? item.interruptedPreparations : nil
            let motion: Bool? = item.source.isLivePhotoMotion ? true : nil
            let original: Bool? = {
                switch item.source { case .original, .originalMotion: return true; default: return nil }
            }()
            let editBase: Bool? = item.source.isEditBase ? true : nil
            switch item.state {
            case .alreadyBackedUp, .done:
                return nil
            case .cancelled:
                // Kept so a deliberate cancellation is not silently undone by
                // the next automatic scan. Cleared by Retry or Clear Finished.
                return PersistedUploadItem(id: item.id, source: source, name: item.name,
                                           byteCount: item.byteCount, attempts: item.attempts,
                                           failureReason: nil, failureRetryable: false,
                                           checkpoint: nil, cancelled: true, motion: motion, editBase: editBase, original: original)
            case .failed(let reason, let retryable):
                return PersistedUploadItem(id: item.id, source: source, name: item.name,
                                           byteCount: item.byteCount, attempts: item.attempts,
                                           failureReason: reason, failureRetryable: retryable,
                                           checkpoint: item.checkpoint,
                                           interruptedPreparations: interruptions, motion: motion, editBase: editBase, original: original)
            default:
                // Working and retry-delay states intentionally restore queued.
                return PersistedUploadItem(id: item.id, source: source, name: item.name,
                                           byteCount: item.byteCount, attempts: item.attempts,
                                           failureReason: nil, failureRetryable: false,
                                           checkpoint: item.checkpoint,
                                           interruptedPreparations: interruptions, motion: motion, editBase: editBase, original: original)
            }
        }
        if completionLedgerHealthy {
            completionLedgerOverrides[accountIdentifier] = nil
        } else {
            completionLedgerOverrides[accountIdentifier] = Array(completedSourceKeys)
        }
        return UploadQueueSnapshot(
            version: UploadQueueSnapshot.version,
            accountIdentifier: accountIdentifier,
            items: storedItems,
            completedSourceKeys: persistence.storesCompletionLedgerSeparately && completionLedgerHealthy
                ? [] : Array(completedSourceKeys),
            isUserPaused: isUserPaused,
            completionLedgerOverrides: completionLedgerOverrides.isEmpty ? nil : completionLedgerOverrides,
            backupSession: session, remoteConfirmations: remoteConfirmations
        )
    }

    private func recordCompletion(for item: UploadItem) {
        guard let accountIdentifier, let persistence,
              let key = item.source.queueDeduplicationKey,
              persistence.storesCompletionLedgerSeparately else { return }
        do {
            try persistence.recordCompletedSourceKey(key, for: accountIdentifier)
        } catch {
            completionLedgerHealthy = false
            persistenceWarning = "Upload completion could not be saved: \(error.localizedDescription)"
            DiagnosticEventLog.shared.record(
                "persistence",
                "Completion ledger save failed: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    private func cleanCheckpoint(for index: Int, discardingSource: Bool = false) {
        let checkpoint = items[index].checkpoint
        let id = items[index].id
        let source = items[index].source
        items[index].checkpoint = nil
        let cleaner = checkpointCleaner
        let imported: ImportedMediaFile? = {
            if discardingSource, case .importedFile(let file) = source { return file }
            return nil
        }()
        guard checkpoint != nil || imported != nil else { return }
        Task {
            // Stop a background transfer before removing the body it reads.
            if let checkpoint, let cleaner { await cleaner(id, checkpoint) }
            if let imported { await MediaFileImporter.discard(imported) }
        }
    }

    // MARK: - Crash-loop guard

    /// Read and clear the rows the previous process was preparing when it died.
    private func takePreparationMarkers() -> Set<UUID> {
        guard let preparationMarkers else { return [] }
        let marked = preparationMarkers.load()
        preparingIDs = []
        if !marked.isEmpty { preparationMarkers.save([]) }
        return marked
    }

    private func clearPreparationMarker(_ id: UUID) {
        guard preparingIDs.remove(id) != nil else { return }
        preparationMarkers?.save(preparingIDs)
    }

    /// The process died while these rows were being prepared. Each goes to the
    /// back of the queue so everything else gets a turn first, and a row that
    /// has now stopped the app `interruptedPreparationLimit` times is skipped.
    /// Without this, one item that reliably crashes the app — a video too large
    /// to stage, say — is the first thing every relaunch restarts, so the app
    /// closes again on every open and nothing else ever backs up.
    private func noteInterruptedPreparations(_ ids: Set<UUID>) {
        let reason = "Photos Backup closed unexpectedly more than once while preparing this item, so it was skipped to let the rest of the backup continue. Retry it from here, and please send a diagnostic report."
        var movedToBack: [UploadItem] = []
        var skipped = 0
        for index in items.indices where ids.contains(items[index].id) && items[index].state == .queued {
            items[index].interruptedPreparations += 1
            if items[index].interruptedPreparations >= Self.interruptedPreparationLimit {
                // Assigned directly: the derived state is rebuilt below.
                items[index].state = .failed(reason: reason, retryable: false)
                cleanCheckpoint(for: index)
                recordFailure(name: items[index].name, reason: reason, status: nil)
                skipped += 1
            } else {
                movedToBack.append(items[index])
            }
        }
        guard skipped > 0 || !movedToBack.isEmpty else { return }
        let moved = Set(movedToBack.map(\.id))
        items.removeAll { moved.contains($0.id) }
        items.append(contentsOf: movedToBack)
        rebuildDerivedState()
        persistNow()
        DiagnosticEventLog.shared.record(
            "queue",
            "The app stopped while preparing \(skipped + movedToBack.count) item\(skipped + movedToBack.count == 1 ? "" : "s") last time; moved \(movedToBack.count) to the end of the queue and skipped \(skipped) that had stopped it before",
            level: .warning
        )
    }
}
