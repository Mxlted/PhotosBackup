import XCTest
@testable import PhotosBackup

private extension NSLock {
    func sync<T>(_ body: () -> T) -> T { lock(); defer { unlock() }; return body() }
}

@MainActor
final class QueueWriteCoalescingTests: XCTestCase {
    private final class Store: UploadQueuePersisting {
        var snapshot: UploadQueueSnapshot?
        var saves = 0
        var storesCompletionLedgerSeparately: Bool { true }
        func load() throws -> UploadQueueSnapshot? { snapshot }
        func save(_ snapshot: UploadQueueSnapshot) throws { self.snapshot = snapshot; saves += 1 }
    }

    func testDuplicateFollowUpsDoNotRewriteAFullQueueOrMakeAnExactBatchLookTruncated() {
        let store = Store()
        let queue = UploadQueue(worker: WorkerScript([]).worker(), persistence: store)
        queue.setNetworkAccess(allowed: false)
        queue.activateAccount("account")
        let queued = (0..<1_000).map { MediaSource.asset(localIdentifier: "photo-\($0)") }
        queue.enqueue(queued, skippingExisting: true)
        let extra = MediaSource.asset(localIdentifier: "new")
        let batch = queue.enqueueReportingLimit([extra, extra] + queued, skippingExisting: true, limit: 1)
        XCTAssertEqual(batch.accepted.count, 1)
        XCTAssertFalse(batch.reachedLimit)
        let saves = store.saves
        let repeated = queue.enqueueReportingLimit(queued, skippingExisting: true, limit: 0)
        XCTAssertFalse(repeated.reachedLimit)
        XCTAssertEqual(store.saves, saves)
        XCTAssertEqual(store.snapshot?.items.count, 1_001)
        XCTAssertTrue(queue.enqueueReportingLimit([.asset(localIdentifier: "newer")], skippingExisting: true, limit: 0).reachedLimit)
    }

    func testOrdinaryProgressIsBatchedButSuspensionAndCheckpointsFlushImmediately() async throws {
        let store = Store()
        let described = expectation(description: "ordinary progress emitted")
        let checkpointed = expectation(description: "checkpoint persisted")
        let gate = SleepGate()
        let checkpoint = UploadCheckpoint(filePath: "/fixture/body.jpg", filename: "body.jpg", modified: Date(),
                                          byteCount: 32, temporary: false, prepared: nil)
        let queue = UploadQueue(worker: { _, _, _, _, emit in
            for index in 0..<8 {
                await emit(.described(name: "Update \(index)", byteCount: Int64(index)))
                await Task.yield()
            }
            described.fulfill()
            await gate.sleep(1)
            await emit(.checkpoint(checkpoint))
            checkpointed.fulfill()
            try await Task.sleep(nanoseconds: 10_000_000_000)
            throw CancellationError()
        }, persistence: store)
        queue.activateAccount("person@example.com")
        queue.enqueue([.asset(localIdentifier: "photo")])
        let initialSaves = store.saves
        await fulfillment(of: [described], timeout: 2)
        XCTAssertEqual(store.saves, initialSaves, "a burst of progress should not rewrite the whole queue")
        queue.flushPendingWrites()
        XCTAssertEqual(store.snapshot?.items.first?.name, "Update 7")
        XCTAssertEqual(store.saves, initialSaves + 1)
        gate.open()
        await fulfillment(of: [checkpointed], timeout: 2)
        XCTAssertEqual(store.snapshot?.items.first?.checkpoint, checkpoint)
        XCTAssertEqual(store.saves, initialSaves + 2, "the checkpoint must reach disk before the worker continues")
        queue.cancelAll()
    }

    // MARK: - Writes away from the main actor

    /// Records where each write ran, and can hold or fail background writes.
    private final class BackgroundStore: UploadQueuePersisting, @unchecked Sendable {
        private let lock = NSLock()
        private var _snapshot: UploadQueueSnapshot?
        private var _threads: [Bool] = []
        private var _fails = false
        private var _active = 0
        private var _overlapped = false
        let hold = DispatchSemaphore(value: 0)
        private var _holdsNext = false

        var snapshot: UploadQueueSnapshot? { lock.sync { _snapshot } }
        /// One entry per write, true when it ran on the main thread.
        var writesOnMain: [Bool] { lock.sync { _threads } }
        var overlapped: Bool { lock.sync { _overlapped } }
        var isWriting: Bool { lock.sync { _active > 0 } }
        func holdNextWrite() { lock.sync { _holdsNext = true } }
        func setFails(_ fails: Bool) { lock.sync { _fails = fails } }

        var storesCompletionLedgerSeparately: Bool { true }
        var backgroundSave: (@Sendable (UploadQueueSnapshot) throws -> Void)? { { try self.write($0, onMain: false) } }
        func load() throws -> UploadQueueSnapshot? { snapshot }
        func save(_ snapshot: UploadQueueSnapshot) throws { try write(snapshot, onMain: true) }

        private func write(_ snapshot: UploadQueueSnapshot, onMain: Bool) throws {
            let holds: Bool = lock.sync {
                if _active > 0 { _overlapped = true }
                _active += 1
                _threads.append(onMain)
                defer { if !onMain { _holdsNext = false } }
                return _holdsNext && !onMain
            }
            if holds { _ = hold.wait(timeout: .now() + 5) }
            defer { lock.sync { _active -= 1 } }
            if lock.sync({ _fails }) { throw CocoaError(.fileWriteOutOfSpace) }
            lock.sync { _snapshot = snapshot }
        }
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    nonisolated private static let checkpoint = UploadCheckpoint(filePath: "/fixture/body.jpg", filename: "body.jpg", modified: Date(),
                                                     byteCount: 32, temporary: false, prepared: nil)

    func testCheckpointsAreOnDiskBeforeTheWorkerContinuesWithoutUsingTheMainActor() async throws {
        let store = BackgroundStore()
        let seen = Counter()
        let queue = UploadQueue(worker: { id, _, _, _, emit in
            await emit(.checkpoint(Self.checkpoint))
            if store.snapshot?.items.first(where: { $0.id == id })?.checkpoint == Self.checkpoint { seen.bump() }
            while true { try await Task.sleep(nanoseconds: 2_000_000) }
        }, maxConcurrent: 5, persistence: store)
        queue.activateAccount("person@example.com")
        queue.enqueue((0..<5).map { .asset(localIdentifier: "photo-\($0)") })
        let before = store.writesOnMain.count
        await until { seen.value == 5 }
        let writes = store.writesOnMain.dropFirst(before)
        XCTAssertFalse(writes.isEmpty)
        XCTAssertFalse(writes.contains(true), "a checkpoint must not hold the main actor")
        XCTAssertLessThanOrEqual(writes.count, 5)
        XCTAssertFalse(store.overlapped)
        queue.cancelAll()
    }

    func testAnImmediateWriteWaitsForAndReplacesOneAlreadyRunning() async throws {
        let store = BackgroundStore()
        let proceeded = Counter()
        let queue = UploadQueue(worker: { _, _, _, _, emit in
            await emit(.checkpoint(Self.checkpoint))
            proceeded.bump()
            while true { try await Task.sleep(nanoseconds: 2_000_000) }
        }, maxConcurrent: 1, persistence: store)
        queue.activateAccount("person@example.com")
        store.holdNextWrite()
        queue.enqueue([.asset(localIdentifier: "photo")])
        await until { store.isWriting }
        XCTAssertEqual(proceeded.value, 0)
        let hold = store.hold
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { hold.signal() }
        queue.pauseAfterCurrentUploads()
        XCTAssertEqual(store.snapshot?.isUserPaused, true, "the newer state has to be the one on disk")
        XCTAssertFalse(store.overlapped)
        await until { proceeded.value == 1 }
        XCTAssertEqual(store.snapshot?.isUserPaused, true)
        queue.cancelAll()
    }

    func testAFailedBackgroundWriteWarnsAndStillReleasesTheWorker() async throws {
        let store = BackgroundStore()
        let gate = SleepGate(), proceeded = Counter()
        let queue = UploadQueue(worker: { _, _, _, _, emit in
            await gate.sleep(1)
            await emit(.checkpoint(Self.checkpoint))
            proceeded.bump()
            while true { try await Task.sleep(nanoseconds: 2_000_000) }
        }, maxConcurrent: 1, persistence: store)
        queue.activateAccount("person@example.com")
        queue.enqueue([.asset(localIdentifier: "photo")])
        XCTAssertNil(queue.persistenceWarning)
        store.setFails(true)
        gate.open()
        await until { proceeded.value == 1 }
        XCTAssertNotNil(queue.persistenceWarning)
        store.setFails(false)
        queue.pauseAfterCurrentUploads()
        XCTAssertNil(queue.persistenceWarning)
        queue.cancelAll()
    }

    /// Switching accounts while the old account's write is still running must
    /// leave the new account's queue on disk.
    func testAnAccountSwitchIsNotOverwrittenByTheOldAccountsWrite() async throws {
        let store = BackgroundStore()
        let queue = UploadQueue(worker: { _, _, _, _, emit in
            await emit(.checkpoint(Self.checkpoint))
            while true { try await Task.sleep(nanoseconds: 2_000_000) }
        }, maxConcurrent: 1, persistence: store)
        queue.activateAccount("first@example.com")
        store.holdNextWrite()
        queue.enqueue([.asset(localIdentifier: "photo")])
        await until { store.isWriting }
        let hold = store.hold
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { hold.signal() }
        queue.activateAccount("second@example.com")
        await until { queue.runningCount == 0 }
        queue.flushPendingWrites()
        XCTAssertEqual(store.snapshot?.accountIdentifier, "second@example.com")
        XCTAssertEqual(store.snapshot?.items, [])
        XCTAssertTrue(queue.items.isEmpty)
    }

    /// The real store: a whole upload survives being read back by a new queue.
    func testTheFileStoreKeepsBackgroundCheckpointsForARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileUploadQueuePersistence(url: directory.appendingPathComponent("queue.json"))
        let proceeded = Counter()
        let queue = UploadQueue(worker: { _, _, _, _, emit in
            await emit(.checkpoint(Self.checkpoint))
            proceeded.bump()
            while true { try await Task.sleep(nanoseconds: 2_000_000) }
        }, maxConcurrent: 1, persistence: store)
        queue.activateAccount("person@example.com")
        queue.enqueue([.asset(localIdentifier: "photo")])
        await until { proceeded.value == 1 }
        XCTAssertEqual(try store.load()?.items.first?.checkpoint?.filename, "body.jpg")
        queue.cancelAll()
    }
}
