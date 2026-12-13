import Foundation
import Combine
import UniformTypeIdentifiers

/// Store a relative identity, not the app container's absolute path, which
/// can change when iOS updates or restores the app.
struct ImportedMediaFile: Codable, Equatable, Sendable {
    let id: UUID
    let filename: String
    let byteCount: Int64
    let modified: Date

    var directory: URL { MediaExporter.root.appendingPathComponent(id.uuidString, isDirectory: true) }
    var url: URL { directory.appendingPathComponent((filename as NSString).lastPathComponent) }
}

enum MediaFileImporter {
    enum Failure: LocalizedError {
        case unsupported
        case empty
        case incompleteCopy
        case insufficientSpace

        var errorDescription: String? {
            switch self {
            case .unsupported: return "Choose a photo or video file."
            case .empty: return "This file is empty."
            case .incompleteCopy: return "The copy was incomplete. Try selecting this file again."
            case .insufficientSpace: return "There isn’t enough free space to safely copy the next file."
            }
        }
    }

    static func isMedia(_ type: UTType?) -> Bool {
        type?.conforms(to: .image) == true || type?.conforms(to: .movie) == true
    }

    static func importFile(_ source: URL, in folder: URL? = nil, protectFreeStorage: Bool = false) async throws -> ImportedMediaFile {
        let work = Task.detached(priority: .userInitiated) {
            try copy(source, in: folder, protectFreeStorage: protectFreeStorage)
        }
        return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
    }

    private static func copy(_ source: URL, in folder: URL?, protectFreeStorage: Bool) throws -> ImportedMediaFile {
        try Task.checkCancellation()
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<ImportedMediaFile, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result {
                try Task.checkCancellation()
                if let folder {
                    // A provider can replace a directory between preview and
                    // copy. Never follow a replacement link outside the pick.
                    let root = folder.pathComponents
                    let path = readable.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                    guard path.count > root.count, path.starts(with: root) else { throw Failure.unsupported }
                }
                let values = try readable.resourceValues(forKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .contentTypeKey, .fileSizeKey, .contentModificationDateKey
                ])
                let type = values.contentType ?? UTType(filenameExtension: source.pathExtension)
                guard values.isRegularFile == true, values.isSymbolicLink != true, isMedia(type) else {
                    throw Failure.unsupported
                }
                if let size = values.fileSize, size <= 0 { throw Failure.empty }
                if folder != nil || protectFreeStorage {
                    let headroom = protectFreeStorage ? BackupAdmissionPolicy.storageHeadroom : 0
                    let estimate = values.fileSize.map(Int64.init) ?? (protectFreeStorage ? BackupAdmissionPolicy.unknownItemReservation : 0)
                    let needed = BackupAdmissionPolicy.saturatedSum([estimate, headroom])
                    let available = AppStorageUsage.availableCapacityOnCurrentVolume()
                    guard available.map({ $0 >= needed }) ?? !protectFreeStorage else { throw Failure.insufficientSpace }
                }
                let destination = try MediaExporter.stage(named: source.lastPathComponent)
                do {
                    try FileManager.default.copyItem(at: readable, to: destination)
                    let copy = try destination.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard copy.isRegularFile == true, copy.isSymbolicLink != true, let size = copy.fileSize, size > 0,
                          values.fileSize == nil || values.fileSize == size else {
                        throw Failure.incompleteCopy
                    }
                    try FileManager.default.setAttributes(
                        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                        ofItemAtPath: destination.path)
                    try Task.checkCancellation()
                    return ImportedMediaFile(id: UUID(uuidString: destination.deletingLastPathComponent().lastPathComponent)!,
                        filename: destination.lastPathComponent, byteCount: Int64(size),
                        modified: values.contentModificationDate ?? Date())
                } catch {
                    MediaExporter.discardStagedFile(destination)
                    throw error
                }
            }
        }
        if let result { return try result.get() }
        throw coordinationError ?? CocoaError(.fileReadUnknown) as NSError
    }

    static func discard(_ file: ImportedMediaFile) async {
        await Task.detached(priority: .utility) {
            MediaExporter.discardStagedFile(file.url)
        }.value
    }
}

/// One file is copied and durably queued at a time, so a failed provider read
/// doesn't discard the rest of a selection. Discovery ownership prevents a
/// delayed copy from adding work after Stop or an account change.
@MainActor
final class FileImportController: ObservableObject {
    @Published private(set) var progress: String?
    @Published private(set) var folderPreview: MediaFolderScan?
    @Published var notice: String?
    private let importer: (@Sendable (URL) async throws -> ImportedMediaFile)?
    private var scanTask: Task<MediaFolderScan, Error>?
    private var copyTask: Task<ImportedMediaFile, Error>?
    private var cancelled = false

    init(importer: (@Sendable (URL) async throws -> ImportedMediaFile)? = nil) {
        self.importer = importer
    }

    func previewFolder(_ folder: URL, for queue: UploadQueue) async {
        guard progress == nil, let account = queue.activeAccountScope else { return }
        notice = nil
        folderPreview = nil
        progress = "Checking folder…"
        cancelled = false
        defer { scanTask = nil; progress = nil }
        let scan = Task.detached(priority: .userInitiated) { try MediaFolderScan.read(folder, accountScope: account) }
        scanTask = scan
        do {
            let preview = try await withTaskCancellationHandler(operation: { try await scan.value }, onCancel: { scan.cancel() })
            guard !Task.isCancelled, !cancelled, queue.activeAccountScope == account else { return }
            if preview.files.isEmpty {
                notice = preview.unreadable == 0 ? "No photos or videos were found in this folder or its subfolders."
                    : "No readable photos or videos were found. Check folder access in Files and try again."
            } else {
                folderPreview = preview
            }
        } catch {
            if !Task.isCancelled, !cancelled, queue.activeAccountScope == account {
                notice = "Couldn’t read the selected folder. \(error.localizedDescription)"
            }
        }
    }

    func importPreviewedFolder(into queue: UploadQueue, protectFreeStorage: Bool) async {
        guard let preview = folderPreview else { return }
        folderPreview = nil
        guard queue.activeAccountScope == preview.accountScope else { return }
        let accessed = preview.folder.startAccessingSecurityScopedResource()
        defer { if accessed { preview.folder.stopAccessingSecurityScopedResource() } }
        await importFiles(preview.files, into: queue, protectFreeStorage: protectFreeStorage, folder: preview.resolvedRoot)
    }

    func importFiles(_ urls: [URL], into queue: UploadQueue, protectFreeStorage: Bool = false, folder: URL? = nil) async {
        guard !urls.isEmpty, progress == nil, folderPreview == nil, queue.activeAccountScope != nil else { return }
        let owner = queue.beginDiscovery(requiresCompleteScope: false)
        var complete = false
        var failures: [String] = []
        notice = nil
        cancelled = false
        defer {
            copyTask = nil
            progress = nil
            queue.endDiscovery(owner, complete: complete)
        }
        for (index, url) in urls.enumerated() {
            guard !Task.isCancelled, !cancelled, queue.ownsDiscovery(owner) else { return }
            progress = "Importing file \(index + 1) of \(urls.count)…"
            do {
                let importer = self.importer
                let work = Task {
                    if let importer { return try await importer(url) }
                    return try await MediaFileImporter.importFile(url, in: folder, protectFreeStorage: protectFreeStorage)
                }
                copyTask = work
                let file = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                copyTask = nil
                guard !Task.isCancelled, !cancelled, queue.ownsDiscovery(owner) else {
                    await MediaFileImporter.discard(file)
                    return
                }
                queue.enqueue([.importedFile(file)], skippingExisting: true)
                if queue.persistenceWarning != nil {
                    notice = "Import stopped because the queue couldn’t be saved. Keep the app open and check Activity before trying again."
                    return
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, !cancelled, queue.ownsDiscovery(owner) else { return }
                let failure = error as NSError
                if failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteOutOfSpaceError {
                    notice = "Import stopped at file \(index + 1) of \(urls.count). Free up some space on this iPhone and try again."
                    return
                }
                if case MediaFileImporter.Failure.insufficientSpace = error {
                    notice = "Import stopped at file \(index + 1) of \(urls.count). \(error.localizedDescription) Earlier uploads stay in Activity."
                    return
                }
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        complete = failures.isEmpty && queue.persistenceWarning == nil
        if !failures.isEmpty {
            let detail = failures.prefix(5).joined(separator: "\n\n")
            notice = "Couldn’t import \(failures.count) of \(urls.count) files. Any other selected files were added to Activity.\n\n" + detail
                + (failures.count > 5 ? "\n\nAnd \(failures.count - 5) more." : "")
        }
    }

    func cancel() {
        folderPreview = nil
        guard progress != nil else { return }
        cancelled = true
        progress = "Cancelling import…"
        scanTask?.cancel()
        copyTask?.cancel()
    }
}
