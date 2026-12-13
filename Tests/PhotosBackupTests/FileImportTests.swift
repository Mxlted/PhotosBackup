import XCTest
@testable import PhotosBackup

@MainActor
final class FileImportTests: XCTestCase {
    private func source(_ name: String = "photo.jpg", data: Data = Data(repeating: 7, count: 2048)) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return url
    }

    private func imported(_ source: URL) async throws -> ImportedMediaFile {
        let file = try await MediaFileImporter.importFile(source)
        addTeardownBlock { await MediaFileImporter.discard(file) }
        return file
    }

    private func queue(store: UploadQueuePersisting? = nil, worker: UploadWorker? = nil) -> UploadQueue {
        let queue = UploadQueue(worker: worker ?? WorkerScript([]).worker(), maxAttempts: 1, persistence: store)
        queue.setNetworkAccess(allowed: false)
        queue.activateAccount("files@example.com")
        return queue
    }

    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testImportCopiesBytesNameAndDateWithoutChangingTheSource() async throws {
        let source = try source("Holiday.MOV")
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        let first = try await imported(source)
        let second = try await imported(source)
        XCTAssertNotEqual(first.url, second.url, "same filenames must not overwrite an earlier selection")
        XCTAssertEqual(first.filename, "Holiday.MOV")
        XCTAssertEqual(first.byteCount, 2048)
        XCTAssertEqual(first.modified.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(try Data(contentsOf: first.url), try Data(contentsOf: source))
        let exported = try await MediaExporter().export(.importedFile(first))
        XCTAssertEqual(exported.filename, first.filename)
        XCTAssertFalse(exported.temporary, "queue ownership must survive checkpoint cleanup on a retry")
        await MediaFileImporter.discard(first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
    }

    func testUnsupportedEmptyMissingAndDirectorySelectionsAreRejected() async throws {
        let pdf = try source("document.pdf")
        let empty = try source("empty.jpg", data: Data())
        let missing = pdf.deletingLastPathComponent().appendingPathComponent("missing.jpg")
        for url in [pdf, empty, missing, pdf.deletingLastPathComponent()] {
            do {
                let file = try await MediaFileImporter.importFile(url)
                await MediaFileImporter.discard(file)
                XCTFail("Unexpectedly imported \(url.lastPathComponent)")
            } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        }
    }

    func testFolderPreviewIsRecursiveAndCopiesOnlyConfirmedMediaIntoDurableRows() async throws {
        let first = try source("IMG_0001.JPG", data: Data([1]))
        let root = first.deletingLastPathComponent()
        let nested = root.appendingPathComponent("Trips/Day 1", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([2, 3]).write(to: nested.appendingPathComponent(first.lastPathComponent))
        try Data([4, 5, 6]).write(to: nested.appendingPathComponent("movie.MOV"))
        try Data([7]).write(to: nested.appendingPathComponent("notes.pdf"))
        try Data([8]).write(to: root.appendingPathComponent(".hidden.jpg"))
        let hidden = root.appendingPathComponent(".private", isDirectory: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data([9]).write(to: hidden.appendingPathComponent("private.png"))
        let other = try source("outside.png")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.png"), withDestinationURL: other)
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("linked"), withDestinationURL: other.deletingLastPathComponent())

        let store = MemoryUploadQueuePersistence()
        let queue = queue(store: store)
        let controller = FileImportController()
        await controller.previewFolder(root, for: queue)
        let preview = try XCTUnwrap(controller.folderPreview, controller.notice ?? "")
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertNil(queue.backupSession)
        XCTAssertEqual(preview.files.map(\.lastPathComponent), ["IMG_0001.JPG", "IMG_0001.JPG", "movie.MOV"])
        XCTAssertEqual(preview.knownBytes, 6)
        XCTAssertEqual(preview.unknownSizes, 0)
        // New contents are not implicitly selected after the preview.
        try Data([10]).write(to: nested.appendingPathComponent("later.jpg"))
        await controller.importPreviewedFolder(into: queue, protectFreeStorage: false)
        defer { queue.cancelAll() }
        XCTAssertNil(controller.folderPreview)
        XCTAssertNil(controller.notice)
        let copies = try queue.items.map { item -> ImportedMediaFile in
            guard case .importedFile(let file) = item.source else { throw CocoaError(.fileReadUnknown) }
            return file
        }
        XCTAssertEqual(try copies.map { try Data(contentsOf: $0.url) }, [Data([1]), Data([2, 3]), Data([4, 5, 6])])
        XCTAssertEqual(Set(copies.map(\.id)).count, 3)
        let saved = try JSONEncoder().encode(XCTUnwrap(store.snapshot))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(root.lastPathComponent))
        XCTAssertEqual(store.snapshot?.items.count, 3)
        XCTAssertEqual(try Data(contentsOf: first), Data([1]))
    }

    func testFolderPlaceholderIsCountedOnceAndNeverUploadedAsTheMedia() async throws {
        let visible = try source("cloud.heic", data: Data([1, 2]))
        let root = visible.deletingLastPathComponent()
        for name in [".cloud.heic.icloud", ".other.jpg.icloud", "..secret.png.icloud", ".notes.txt.icloud"] {
            try Data([7, 8, 9]).write(to: root.appendingPathComponent(name))
        }
        let queue = queue()
        let controller = FileImportController()
        await controller.previewFolder(root, for: queue)
        let plan = try XCTUnwrap(controller.folderPreview)
        XCTAssertEqual(plan.files.map(\.lastPathComponent), ["cloud.heic", "other.jpg"])
        XCTAssertEqual(plan.knownBytes, 2)
        XCTAssertEqual(plan.unknownSizes, 1)
        await controller.importPreviewedFolder(into: queue, protectFreeStorage: false)
        defer { queue.cancelAll() }
        XCTAssertEqual(queue.items.map(\.name), ["cloud.heic"])
        XCTAssertEqual(queue.items.first?.byteCount, 2)
        XCTAssertTrue(controller.notice?.contains("other.jpg") == true)
        XCTAssertFalse(queue.backupSession?.scanComplete ?? true)
    }

    func testFolderPreviewCannotCrossAccountsAndCancellationLeavesNoSession() async throws {
        let folder = try source().deletingLastPathComponent()
        let queue = queue()
        let controller = FileImportController()
        await controller.previewFolder(folder, for: queue)
        XCTAssertNotNil(controller.folderPreview)
        controller.cancel()
        await controller.importPreviewedFolder(into: queue, protectFreeStorage: false)
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertNil(queue.backupSession)
        await controller.previewFolder(folder, for: queue)
        queue.activateAccount("other@example.com")
        await controller.importPreviewedFolder(into: queue, protectFreeStorage: false)
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertNil(controller.folderPreview)
        XCTAssertNil(queue.backupSession)
    }

    func testFolderReplacementLinkAfterPreviewCannotImportOutsideTheSelection() async throws {
        let root = try source("notes.txt").deletingLastPathComponent()
        let nested = root.appendingPathComponent("initial", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1]).write(to: nested.appendingPathComponent("photo.jpg"))
        let outside = try source("photo.jpg").deletingLastPathComponent()
        let queue = queue()
        let controller = FileImportController()
        await controller.previewFolder(root, for: queue)
        XCTAssertEqual(controller.folderPreview?.files.count, 1)
        try FileManager.default.removeItem(at: nested)
        try FileManager.default.createSymbolicLink(at: nested, withDestinationURL: outside)
        await controller.importPreviewedFolder(into: queue, protectFreeStorage: false)
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertNotNil(controller.notice)
    }

    func testImportStopsAtStorageFailureAndKeepsEarlierCopies() async throws {
        let file = try await imported(source())
        let queue = queue()
        let controller = FileImportController { url in
            if url.lastPathComponent == "first.jpg" { return file }
            XCTAssertEqual(url.lastPathComponent, "second.jpg")
            throw MediaFileImporter.Failure.insufficientSpace
        }
        await controller.importFiles([try source("first.jpg"), try source("second.jpg"), try source("third.jpg")], into: queue)
        XCTAssertEqual(queue.items.map(\.source), [.importedFile(file)])
        XCTAssertTrue(controller.notice?.contains("2 of 3") == true)
        XCTAssertFalse(queue.backupSession?.scanComplete ?? true)
        queue.cancelAll()
    }

    func testPendingFileRestoresWithoutACheckpointAndSurvivesStorageCleanup() async throws {
        let file = try await imported(source())
        let store = MemoryUploadQueuePersistence()
        let first = queue(store: store)
        first.enqueue([.importedFile(file)])
        let data = try JSONEncoder().encode(XCTUnwrap(store.snapshot))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(MediaExporter.root.path),
                       "source identity must survive an app container path change")
        let decoded = try JSONDecoder().decode(UploadQueueSnapshot.self, from: data)
        MediaExporter.releaseProtection(for: file.url) // Model a new process.
        let restored = queue(store: MemoryUploadQueuePersistence(snapshot: decoded))
        XCTAssertEqual(restored.items.first?.source, .importedFile(file))
        XCTAssertEqual(restored.items.first?.name, file.filename)
        XCTAssertEqual(restored.items.first?.byteCount, file.byteCount)
        XCTAssertEqual(restored.retainedStagingURLs, [file.url])
        await MediaExporter().purge(excluding: restored.retainedStagingURLs)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
    }

    func testFailureRetainsImportedBytesForRetryThenCompletionRemovesOnlyTheCopy() async throws {
        let source = try source()
        let file = try await imported(source)
        let script = WorkerScript([.fail(GPMCError(kind: .server(503), message: "Try later")),
                                   .succeed(.uploaded(mediaKey: "key"))])
        let queue = queue(worker: script.worker())
        let id = queue.enqueue([.importedFile(file)])[0]
        queue.setNetworkAccess(allowed: true)
        await eventually { queue.failedCount == 1 }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertTrue(queue.retainedStagingURLs.contains(file.url))
        queue.retry(id)
        await eventually { queue.items.first?.state == .done && !FileManager.default.fileExists(atPath: file.url.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testClearAndStopRemoveQueuedCopiesBeforeTheyHaveCheckpoints() async throws {
        for stop in [false, true] {
            let file = try await imported(source())
            let queue = queue()
            let id = queue.enqueue([.importedFile(file)])[0]
            if stop { queue.cancelAll() }
            else {
                queue.cancel(id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
                queue.clearFinished()
            }
            await eventually { !FileManager.default.fileExists(atPath: file.url.path) }
            XCTAssertTrue(queue.items.isEmpty)
        }
    }

    func testPartialSelectionQueuesReadableFilesAndReportsFailures() async throws {
        let store = MemoryUploadQueuePersistence()
        let queue = queue(store: store)
        let controller = FileImportController()
        await controller.importFiles([try source(), try source("unsupported.pdf")], into: queue)
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(store.snapshot?.items.count, 1)
        XCTAssertTrue(controller.notice?.contains("1 of 2") == true)
        XCTAssertNil(controller.progress)
        XCTAssertFalse(queue.isDiscovering)
        XCTAssertFalse(queue.backupSession?.scanComplete ?? true)
        queue.cancelAll()
    }

    func testStopOrAccountSwitchDuringCopyCannotQueueIntoANewSession() async throws {
        for switchAccount in [false, true] {
            let file = try await imported(source())
            let queue = queue()
            let controller = FileImportController { _ in
                await MainActor.run {
                    if switchAccount { queue.activateAccount("other@example.com") }
                    else { queue.cancelAll() }
                }
                return file
            }
            await controller.importFiles([try source()], into: queue)
            XCTAssertTrue(queue.items.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
            XCTAssertNil(controller.progress)
        }
    }

    func testFilesDoNotClaimPhotosLibraryComponentsOrCoverage() async throws {
        let file = try await imported(source())
        let source = MediaSource.importedFile(file)
        XCTAssertNil(source.assetIdentifier)
        XCTAssertEqual(source.backupComponentKey, "import:" + file.id.uuidString)
        let queue = queue()
        let scopeOwner = queue.beginDiscovery()
        queue.endDiscovery(scopeOwner, complete: false)
        let controller = FileImportController { _ in file }
        await controller.importFiles([try self.source()], into: queue)
        XCTAssertFalse(queue.backupSession?.scanComplete ?? true)
        XCTAssertTrue(queue.backupSession?.scopeScanOutstanding == true)
        queue.cancelAll()
    }

    func testCleanupCannotDeleteACopyAwaitingItsQueueHandoff() async throws {
        let file = try await imported(source())
        await MediaExporter().purge()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        let queue = queue()
        queue.enqueue([.importedFile(file)])
        // A cleanup that started before enqueue may still have an empty snapshot.
        await MediaExporter().purge()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        queue.cancelAll()
        await eventually { !FileManager.default.fileExists(atPath: file.url.path) }
    }

    func testCancelImportDiscardsALateCopyWithoutStoppingPreviouslyQueuedWork() async throws {
        let file = try await imported(source())
        let queue = queue()
        queue.enqueue([.asset(localIdentifier: "previous")])
        let started = expectation(description: "copy started")
        let controller = FileImportController { _ in
            started.fulfill()
            // A provider may finish its copy even after cancellation.
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return file
        }
        let task = Task { await controller.importFiles([try! self.source()], into: queue) }
        await fulfillment(of: [started], timeout: 2)
        controller.cancel()
        await task.value
        XCTAssertEqual(queue.items.map(\.source), [.asset(localIdentifier: "previous")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertNil(controller.progress)
    }
}
