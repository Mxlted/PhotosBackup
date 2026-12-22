import XCTest
@testable import PhotosBackup

@MainActor
final class PhotoLibraryChangeTrackerTests: XCTestCase {
    private let context = "person@example.com\u{1F}album"
    private let source = MediaSource.asset(localIdentifier: "photo")

    private func tracker() -> (PhotoLibraryChangeTracker, URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("changes.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false), url)
    }

    private func revision(_ time: Double) -> PhotoLibraryChangeTracker.AssetRevision {
        .init(modified: Date(timeIntervalSince1970: time), hasAdjustments: true)
    }

    func testMetadataChangesKeepUneditedBackupsButEditsAndRevertsAreRechecked() async {
        let (tracker, _) = tracker()
        let original = PhotoLibraryChangeTracker.AssetRevision(modified: Date(timeIntervalSince1970: 1), hasAdjustments: false)
        let metadataChange = PhotoLibraryChangeTracker.AssetRevision(modified: Date(timeIntervalSince1970: 2), hasAdjustments: false)
        await tracker.commit(tracker.makeScan(sources: [source], revisions: ["photo": original], context: context))
        XCTAssertTrue(tracker.makeScan(sources: [source], revisions: ["photo": metadataChange], context: context).editedSources.isEmpty)
        let edit = tracker.makeScan(sources: [source], revisions: ["photo": revision(3)], context: context)
        XCTAssertEqual(edit.editedSources, [source])
        await tracker.commit(edit)
        XCTAssertEqual(tracker.makeScan(sources: [source], revisions: ["photo": metadataChange], context: context).editedSources, [source])
        XCTAssertEqual(tracker.makeScan(sources: [source], revisions: ["photo": revision(4)], context: context).editedSources, [source],
                       "a second edit in the same editor must not be missed")
    }

    func testFullScanDetectsAnEditAfterRelaunchWithoutChangeHistory() async {
        let (tracker, url) = tracker()
        let first = tracker.makeScan(sources: [source], revisions: ["photo": revision(1)], context: context)
        XCTAssertEqual(first.editedSources, [source], "unknown revisions must be checked once")
        await tracker.commit(first)

        let restored = PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false)
        XCTAssertTrue(restored.makeScan(sources: [source], revisions: ["photo": revision(1)],
                                        context: context).editedSources.isEmpty)
        XCTAssertEqual(restored.makeScan(sources: [source], revisions: ["photo": revision(2)],
                                         context: context).editedSources, [source])
    }

    func testUncommittedScanDoesNotHideAnEdit() async {
        let (tracker, _) = tracker()
        await tracker.commit(tracker.makeScan(sources: [source], revisions: ["photo": revision(1)], context: context))
        _ = tracker.makeScan(sources: [source], revisions: ["photo": revision(2)], context: context)
        XCTAssertEqual(tracker.makeScan(sources: [source], revisions: ["photo": revision(2)],
                                        context: context).editedSources, [source])
    }

    func testAccountOrSelectionChangeCannotReuseAnotherBaseline() async {
        let (tracker, _) = tracker()
        await tracker.commit(tracker.makeScan(sources: [source], revisions: ["photo": revision(1)], context: context))
        for next in ["other@example.com\u{1F}album", "person@example.com\u{1F}other-album"] {
            XCTAssertEqual(tracker.makeScan(sources: [source], revisions: ["photo": revision(1)],
                                            context: next).editedSources, [source])
        }
    }

    func testOldTokenOnlySnapshotRechecksExistingAssets() async throws {
        let (tracker, url) = tracker()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy: [String: String] = ["context": context, "token": Data([1]).base64EncodedString()]
        try JSONEncoder().encode(legacy).write(to: url)
        let scan = tracker.makeScan(sources: [source], revisions: ["photo": revision(1)], context: context)
        XCTAssertEqual(scan.editedSources, [source])
        await tracker.commit(scan)
        XCTAssertTrue(tracker.makeScan(sources: [source], revisions: ["photo": revision(1)],
                                       context: context).editedSources.isEmpty)
    }

    func testPartialBatchRemembersInvalidationButDoesNotAdvanceHistory() async throws {
        let (tracker, url) = tracker()
        await tracker.commit(tracker.makeScan(sources: [source], revisions: ["photo": revision(1)],
                                        context: context, nextToken: Data([1])))
        let changed = tracker.makeScan(sources: [source], revisions: ["photo": revision(2)],
                                        context: context, nextToken: Data([2]), fullScan: false)
        await tracker.commit(changed, advanceToken: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(json["token"] as? String, Data([1]).base64EncodedString())
        XCTAssertTrue(tracker.makeScan(sources: [source], revisions: ["photo": revision(2)],
                                       context: context, fullScan: false).editedSources.isEmpty,
                      "a bounded rescan must not repeatedly cancel the same revision")
    }

    func testIncrementalScanKeepsUnchangedRevisionsAndDropsDeletedOnes() async {
        let (tracker, _) = tracker()
        let other = MediaSource.asset(localIdentifier: "other")
        await tracker.commit(tracker.makeScan(sources: [source, other], revisions: ["photo": revision(1), "other": revision(1)],
                                        context: context))
        await tracker.commit(tracker.makeScan(sources: [source], revisions: ["photo": revision(2)], context: context,
                                        fullScan: false))
        XCTAssertTrue(tracker.makeScan(sources: [other], revisions: ["other": revision(1)],
                                       context: context, fullScan: false).editedSources.isEmpty)
        await tracker.commit(tracker.makeScan(sources: [], revisions: [:], context: context,
                                        fullScan: false, deleted: ["other"]))
        XCTAssertEqual(tracker.makeScan(sources: [other], revisions: ["other": revision(1)],
                                        context: context, fullScan: false).editedSources, [other])
    }

    func testUnknownModificationDateIsNotTreatedAsProofOfAnUnchangedAsset() async {
        let (tracker, _) = tracker()
        let unknown = PhotoLibraryChangeTracker.AssetRevision(modified: nil, hasAdjustments: false)
        await tracker.commit(tracker.makeScan(sources: [source], revisions: ["photo": unknown], context: context))
        XCTAssertEqual(tracker.makeScan(sources: [source], revisions: ["photo": unknown],
                                        context: context).editedSources, [source])
    }

    func testBoundedScanDoesNotLoseUnqueuedEditsOrRestartQueuedOnes() async {
        let (tracker, url) = tracker()
        let sources = (0..<3).map { MediaSource.asset(localIdentifier: "photo-\($0)") }
        let old = Dictionary(uniqueKeysWithValues: (0..<3).map { ("photo-\($0)", revision(1)) })
        let new = Dictionary(uniqueKeysWithValues: (0..<3).map { ("photo-\($0)", revision(2)) })
        await tracker.commit(tracker.makeScan(sources: sources, revisions: old, context: context))

        let persistence = MemoryUploadQueuePersistence()
        let queue = UploadQueue(worker: WorkerScript([]).worker(), persistence: persistence)
        queue.setNetworkAccess(allowed: false)
        queue.activateAccount("person@example.com")
        let scan = tracker.makeScan(sources: sources, revisions: new, context: context)
        queue.invalidateChangedSources(scan.editedSources)
        let batch = queue.enqueueReportingLimit(scan.sources, skippingExisting: true, limit: 2)
        XCTAssertTrue(batch.reachedLimit)
        await tracker.commit(scan, advanceToken: false)
        let originalIDs = queue.items.map(\.id)

        let restored = UploadQueue(worker: WorkerScript([]).worker(), persistence: persistence)
        restored.setNetworkAccess(allowed: false)
        restored.activateAccount("person@example.com")
        let next = PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false).makeScan(sources: sources, revisions: new, context: context)
        XCTAssertTrue(next.editedSources.isEmpty)
        restored.invalidateChangedSources(next.editedSources)
        XCTAssertEqual(restored.enqueueReportingLimit(next.sources, skippingExisting: true, limit: 2).accepted.count, 1)
        XCTAssertEqual(Array(restored.items.prefix(2).map(\.id)), originalIDs)
        XCTAssertEqual(restored.items.count, 3)
    }
}

@MainActor
final class BackupScopePersistenceTests: XCTestCase {
    private func tracker() -> (PhotoLibraryChangeTracker, URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("changes.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false), url)
    }

    private func descriptor(_ tracker: PhotoLibraryChangeTracker, account: String = "account", rules: BackupSelectionRules = .init()) -> BackupScopeDescriptor {
        tracker.scope(selectedAlbumIDs: ["album"], accountIdentifier: account, rules: rules, authorization: 3)
    }

    private func scan(_ tracker: PhotoLibraryChangeTracker, scope: BackupScopeDescriptor) -> PhotoLibraryChangeTracker.Scan {
        let manifest = BackupScopeManifest(scope: scope, scannedAt: Date(timeIntervalSince1970: 100),
                                           assets: [.init(identifier: "a", requiredKeys: ["asset:a"])],
                                           excludedCount: 0, unavailableMetadataCount: 0)
        return tracker.makeScan(sources: [.asset(localIdentifier: "a")],
                                revisions: ["a": .init(modified: Date(timeIntervalSince1970: 1), hasAdjustments: false)],
                                context: scope.fingerprint, scope: scope, manifest: manifest)
    }

    func testCoverageRequiresCommittedCompleteHandoffAndRevalidationAfterRelaunch() async {
        let (tracker, url) = tracker()
        let scope = descriptor(tracker)
        let prepared = scan(tracker, scope: scope)
        XCTAssertNil(tracker.coverage(for: scope))
        let committed1 = await tracker.commit(prepared, advanceToken: false)
        XCTAssertTrue(committed1)
        XCTAssertNil(tracker.coverage(for: scope), "a bounded incomplete handoff cannot claim scanned coverage")
        XCTAssertNil(tracker.lastSuccessfulScan(for: scope), "an incomplete first handoff has no successful scan date")
        let committed2 = await tracker.commit(prepared)
        XCTAssertTrue(committed2)
        XCTAssertNotNil(tracker.coverage(for: scope))
        let relaunched = PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false)
        XCTAssertNil(relaunched.coverage(for: scope), "Photos access/history must be checked again")
        XCTAssertEqual(relaunched.lastSuccessfulScan(for: scope), Date(timeIntervalSince1970: 100))
    }

    func testIncompleteHandoffPreservesPreviousSuccessfulScanDateAfterRelaunch() async {
        let (tracker, url) = tracker()
        let scope = descriptor(tracker)
        let committed3 = await tracker.commit(scan(tracker, scope: scope))
        XCTAssertTrue(committed3)
        let newer = BackupScopeManifest(scope: scope, scannedAt: Date(timeIntervalSince1970: 200),
                                         assets: [], excludedCount: 0, unavailableMetadataCount: 0)
        let partial = tracker.makeScan(sources: [], revisions: [:], context: scope.fingerprint,
                                       scope: scope, manifest: newer)
        let committed4 = await tracker.commit(partial, advanceToken: false)
        XCTAssertTrue(committed4)
        XCTAssertNil(tracker.coverage(for: scope))
        XCTAssertEqual(tracker.lastSuccessfulScan(for: scope), Date(timeIntervalSince1970: 100))
        let restored = PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false)
        XCTAssertEqual(restored.lastSuccessfulScan(for: scope), Date(timeIntervalSince1970: 100))
        XCTAssertTrue(restored.requiresFullScan(for: scope))
    }

    func testIncrementalChangesPersistCoverageInvalidationAndRequireFullScanAfterRelaunch() async {
        let (tracker, url) = tracker()
        let scope = descriptor(tracker)
        await tracker.commit(scan(tracker, scope: scope))
        XCTAssertFalse(tracker.requiresFullScan(for: scope))
        // Incremental discovery found a new asset, so its old full manifest
        // no longer describes the whole current selection.
        let delta = tracker.makeScan(sources: [.asset(localIdentifier: "new")],
            revisions: ["new": .init(modified: Date(timeIntervalSince1970: 2), hasAdjustments: false)],
            context: scope.fingerprint, nextToken: Data([2]), fullScan: false, scope: scope)
        let committed5 = await tracker.commit(delta)
        XCTAssertTrue(committed5)
        XCTAssertNil(tracker.coverage(for: scope))
        XCTAssertTrue(tracker.requiresFullScan(for: scope))
        let restored = PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false)
        XCTAssertTrue(restored.requiresFullScan(for: scope), "an empty next history batch cannot promote the stale manifest")
        XCTAssertNil(restored.coverage(for: scope))
        XCTAssertEqual(restored.lastSuccessfulScan(for: scope), Date(timeIntervalSince1970: 100), "historical scan date remains available")
    }

    func testPhotoLibraryChangeDuringScanRejectsCommitAndInvalidatesCoverage() async {
        let (tracker, _) = tracker()
        let scope = descriptor(tracker)
        let prepared = scan(tracker, scope: scope)
        let committed6 = await tracker.commit(prepared)
        XCTAssertTrue(committed6)
        tracker.invalidateCoverage()
        XCTAssertNil(tracker.coverage(for: scope))
        let committed7 = await tracker.commit(prepared)
        XCTAssertFalse(committed7)
        XCTAssertNotEqual(descriptor(tracker).fingerprint, scope.fingerprint)
    }

    func testPhotoLibraryChangeDuringTheWriteLeavesCoverageUntrusted() async throws {
        let (tracker, _) = tracker()
        let scope = descriptor(tracker)
        // Large enough that the change below lands while this is being written.
        let ids = (0..<40_000).map { "asset-\($0)" }
        let manifest = BackupScopeManifest(scope: scope, scannedAt: Date(),
                                           assets: ids.map { .init(identifier: $0, requiredKeys: ["asset:" + $0]) },
                                           excludedCount: 0, unavailableMetadataCount: 0)
        let prepared = tracker.makeScan(sources: [], revisions: [:], context: scope.fingerprint, scope: scope, manifest: manifest)
        let commit = Task { await tracker.commit(prepared) }
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertNil(tracker.latestManifest, "the change has to arrive before the write finishes")
        tracker.invalidateCoverage()
        let committed = await commit.value
        XCTAssertTrue(committed)
        XCTAssertNil(tracker.coverage(for: scope))
        XCTAssertTrue(tracker.requiresFullScan(for: descriptor(tracker)))
    }

    func testOverlappingCommitsAreRecordedInOrder() async {
        let (tracker, url) = tracker()
        let scope = descriptor(tracker)
        let base = scan(tracker, scope: scope)
        let newer = tracker.makeScan(sources: [], revisions: ["b": .init(modified: Date(timeIntervalSince1970: 9), hasAdjustments: false)],
                                     context: scope.fingerprint, scope: scope, manifest: nil)
        async let first = tracker.commit(base)
        async let second = tracker.commit(newer, advanceToken: false)
        let results = await [first, second]
        XCTAssertEqual(results, [true, true])
        let restored = PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false)
        XCTAssertNotNil(restored.latestManifest, "the partial batch keeps the manifest recorded just before it")
    }

    func testChangingRulesPreservesKnownRevisionAndExistingBackupHistory() async {
        let (tracker, _) = tracker()
        let first = descriptor(tracker)
        await tracker.commit(scan(tracker, scope: first))
        var rules = BackupSelectionRules(); rules.excludeScreenshots = true
        let narrower = descriptor(tracker, rules: rules)
        let changed = scan(tracker, scope: narrower)
        XCTAssertTrue(changed.editedSources.isEmpty, "rule changes alone must not invalidate completed bytes")
        XCTAssertNil(tracker.coverage(for: narrower))
        await tracker.commit(changed)
        let broader = descriptor(tracker)
        XCTAssertTrue(scan(tracker, scope: broader).editedSources.isEmpty)
        XCTAssertNotNil(tracker.coverage(for: narrower))
    }

    func testBurstOptInForcesEnumerationWithoutForgettingTheRepresentative() async {
        let (tracker, _) = tracker()
        let original = descriptor(tracker)
        await tracker.commit(scan(tracker, scope: original))
        var rules = BackupSelectionRules()
        rules.includeAllBurstFrames = true
        let expanded = descriptor(tracker, rules: rules)
        XCTAssertTrue(tracker.requiresFullScan(for: expanded))
        XCTAssertNil(tracker.coverage(for: expanded))
        XCTAssertNil(tracker.lastSuccessfulScan(for: expanded))
        let extra = MediaSource.asset(localIdentifier: "other-frame")
        let revision = PhotoLibraryChangeTracker.AssetRevision(modified: Date(timeIntervalSince1970: 1), hasAdjustments: false)
        let next = tracker.makeScan(sources: [.asset(localIdentifier: "a"), extra],
                                    revisions: ["a": revision, "other-frame": revision],
                                    context: expanded.fingerprint, scope: expanded)
        XCTAssertEqual(next.editedSources, [extra])
    }

    func testInaccessibleOrOutdatedScopeCannotReplaceTheLastDurableScan() async throws {
        let (tracker, url) = tracker()
        let prior = descriptor(tracker)
        let committed8 = await tracker.commit(scan(tracker, scope: prior))
        XCTAssertTrue(committed8)
        let saved = try Data(contentsOf: url)
        let denied = tracker.scope(selectedAlbumIDs: ["album"], accountIdentifier: "account", authorization: 2)
        let inaccessible = await tracker.scan(scope: denied, forceFullScan: true)
        XCTAssertNil(inaccessible.coverage)
        let committed9 = await tracker.commit(inaccessible)
        XCTAssertFalse(committed9)
        tracker.invalidateCoverage()
        let stale = await tracker.scan(scope: prior)
        XCTAssertTrue(stale.sources.isEmpty)
        let committed10 = await tracker.commit(stale)
        XCTAssertFalse(committed10)
        XCTAssertEqual(try Data(contentsOf: url), saved)
    }

    func testLimitedAccessAndMissingMetadataCannotRelyOnAnEmptyHistoryBatch() async {
        let (tracker, _) = tracker()
        let limited = tracker.scope(selectedAlbumIDs: ["album"], accountIdentifier: "account", authorization: 4)
        await tracker.commit(scan(tracker, scope: limited))
        XCTAssertTrue(tracker.requiresFullScan(for: limited))
        let full = descriptor(tracker)
        let manifest = BackupScopeManifest(scope: full, scannedAt: Date(), assets: [], excludedCount: 0, unavailableMetadataCount: 1)
        await tracker.commit(tracker.makeScan(sources: [], revisions: [:], context: full.fingerprint, scope: full, manifest: manifest))
        XCTAssertTrue(tracker.requiresFullScan(for: full))
    }

    func testExcludedAssetRevisionDoesNotAdvanceAndHideEditsWhenRulesBroaden() async {
        let (tracker, _) = tracker()
        let originalScope = descriptor(tracker)
        await tracker.commit(scan(tracker, scope: originalScope))
        var rules = BackupSelectionRules(); rules.media = .videos
        let narrower = descriptor(tracker, rules: rules)
        // The photo is excluded: discovery must not submit its new revision.
        await tracker.commit(tracker.makeScan(sources: [], revisions: [:], context: narrower.fingerprint,
                                        scope: narrower))
        let broader = descriptor(tracker)
        let edited = tracker.makeScan(sources: [.asset(localIdentifier: "a")],
            revisions: ["a": .init(modified: Date(timeIntervalSince1970: 2), hasAdjustments: true)],
            context: broader.fingerprint, scope: broader)
        XCTAssertEqual(edited.editedSources, [.asset(localIdentifier: "a")])
        let unchanged = scan(tracker, scope: broader)
        XCTAssertTrue(unchanged.editedSources.isEmpty, "an unchanged excluded asset retains its valid history")
    }

    func testAccountChangeNeverReusesAnotherAccountsRevisionOrCoverage() async {
        let (tracker, _) = tracker()
        await tracker.commit(scan(tracker, scope: descriptor(tracker)))
        let other = descriptor(tracker, account: "other")
        XCTAssertEqual(scan(tracker, scope: other).editedSources, [.asset(localIdentifier: "a")])
        XCTAssertNil(tracker.coverage(for: other))
        XCTAssertNil(tracker.lastSuccessfulScan(for: other))
    }

    func testRuleChangeDuringIncrementalBatchRequiresItsOwnFullBaseline() async {
        let (tracker, url) = tracker()
        let first = descriptor(tracker)
        await tracker.commit(scan(tracker, scope: first))
        var rules = BackupSelectionRules(); rules.media = .videos
        let changed = descriptor(tracker, rules: rules)
        let partial = tracker.makeScan(sources: [], revisions: [:], context: changed.fingerprint,
                                       nextToken: Data([9]), fullScan: false, scope: changed)
        await tracker.commit(partial, advanceToken: false)
        XCTAssertNil(tracker.coverage(for: changed))
        XCTAssertNil(PhotoLibraryChangeTracker(url: url, observesLibraryChanges: false).coverage(for: changed))
    }

    func testLibraryIsNotObservedBeforeAccessIsDecided() {
        XCTAssertFalse(PhotoLibraryChangeTracker.canObserve(.notDetermined), "registering would show the system prompt")
        XCTAssertFalse(PhotoLibraryChangeTracker.canObserve(.denied))
        XCTAssertTrue(PhotoLibraryChangeTracker.canObserve(.authorized))
        XCTAssertTrue(PhotoLibraryChangeTracker.canObserve(.limited))
    }
}
