import Foundation
import UniformTypeIdentifiers

/// A one-time selection. Only the app-owned copies made after confirmation
/// enter the queue. Neither provider URLs nor bookmarks go into the snapshot.
struct MediaFolderScan: Sendable {
    let folder: URL
    let resolvedRoot: URL
    let accountScope: String
    private(set) var files: [URL] = []
    private(set) var knownBytes: Int64 = 0
    private(set) var unknownSizes = 0
    private(set) var unreadable = 0

    static func read(_ folder: URL, accountScope: String) throws -> Self {
        try Task.checkCancellation()
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var result: Result<Self, Error>?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.immediatelyAvailableMetadataOnly], error: &error) { root in
            result = Result {
                var scan = Self(folder: folder, resolvedRoot: root.resolvingSymlinksInPath().standardizedFileURL,
                                accountScope: accountScope)
                try scan.enumerate(root)
                return scan
            }
        }
        guard let result else { throw error ?? CocoaError(.fileReadUnknown) as NSError }
        return try result.get()
    }

    private mutating func enumerate(_ root: URL) throws {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                        .isHiddenKey, .isPackageKey, .contentTypeKey, .fileSizeKey]
        let values = try root.resourceValues(forKeys: keys)
        guard values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        var failures = 0
        guard let contents = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsPackageDescendants], errorHandler: { _, _ in
                failures += 1
                return !Task.isCancelled
            }) else { throw CocoaError(.fileReadNoPermission) }
        // iCloud can list both a placeholder and its downloaded counterpart
        // during a scan. Count the real path once and prefer its actual size.
        var candidates: [URL: Int64] = [:]
        for case let url as URL in contents {
            try Task.checkCancellation()
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: keys) }
            catch {
                failures += 1
                contents.skipDescendants()
                continue
            }
            guard values.isSymbolicLink != true, values.isPackage != true else {
                contents.skipDescendants()
                continue
            }
            let name = url.lastPathComponent
            if values.isDirectory == true {
                if values.isHidden == true || name.hasPrefix(".") { contents.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true else { continue }
            let suffix = ".icloud"
            if name.hasPrefix("."), name.hasSuffix(suffix), name.count > suffix.count + 1 {
                let visible = String(name.dropFirst().dropLast(suffix.count))
                guard !visible.hasPrefix("."), MediaFileImporter.isMedia(UTType(filenameExtension: (visible as NSString).pathExtension)) else { continue }
                let file = url.deletingLastPathComponent().appendingPathComponent(visible)
                if candidates[file] == nil { candidates[file] = -1 }
            } else if !name.hasPrefix("."), values.isHidden != true,
                      MediaFileImporter.isMedia(values.contentType ?? UTType(filenameExtension: url.pathExtension)) {
                candidates[url] = values.fileSize.map(Int64.init) ?? -1
            }
        }
        try Task.checkCancellation()
        unreadable = failures
        files = candidates.keys.sorted { $0.absoluteString < $1.absoluteString }
        for size in candidates.values {
            if size < 0 { unknownSizes += 1 }
            else { knownBytes = BackupAdmissionPolicy.saturatedSum([knownBytes, size]) }
        }
    }
}
