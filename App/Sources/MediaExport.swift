import CryptoKit
import Foundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Where one queued item came from. Everything reaches `GPMCClient.upload` as a
/// plain file on disk, so this is only ever a recipe for producing that file.
enum MediaSource: Equatable, Sendable {
    /// A `PHAsset` local identifier. Preferred: it carries the original
    /// filename and capture date, which a picker copy loses.
    case asset(localIdentifier: String)
    /// A picker selection we could not resolve to an asset (no library
    /// permission, or a cloud-only item chosen through the limited picker).
    /// Carries the item provider so the file is copied lazily at export time.
    case picked(PickedItem)
    /// An existing file. Used by tests and by anything that already staged one.
    case file(URL)
    /// A durable, app-owned copy selected from Files. Retained for retries
    /// until the queue completes or removes the item.
    case importedFile(ImportedMediaFile)
    /// The motion of the Live Photo with this `PHAsset` identifier: its paired
    /// video, attached to the still already backed up so the item plays as a
    /// Live Photo and the Google Photos app's Free up space can offer it.
    case livePhotoMotion(localIdentifier: String)
    /// The version of the photo with this `PHAsset` identifier that the Google
    /// Photos app's own edit was applied on (`.adjustmentBasePhoto`): the
    /// camera's Portrait blur or crop, before Google's edit. The Google Photos
    /// app counts a photo it edited as backed up only once the account holds
    /// this version (seen on device on 2026-09-19); the finished edit and the
    /// original do not count.
    case editBase(localIdentifier: String)
    /// Unedited still or standalone video, independently remembered from the
    /// current appearance. Never substitutes a rendered resource.
    case original(localIdentifier: String)
    /// Unedited Live Photo motion, attached to the unedited still's hash.
    case originalMotion(localIdentifier: String)
}

/// A picked item with no resolvable asset id. Wraps the provider so the file
/// can be copied lazily at export time. Reference identity is enough for the
/// queue's dedup, and picked items are never persisted.
final class PickedItem: @unchecked Sendable, Equatable {
    let provider: NSItemProvider
    init(_ provider: NSItemProvider) { self.provider = provider }
    static func == (lhs: PickedItem, rhs: PickedItem) -> Bool { lhs === rhs }
}

struct ExportedMedia: Equatable, Sendable {
    let url: URL
    let filename: String
    let modified: Date
    let byteCount: Int64
    /// False for `.file` sources, which the exporter does not own and must not delete.
    let temporary: Bool
    /// For a Live Photo motion: SHA-1 of the still the motion belongs to, the
    /// dedup key of the item it is attached to.
    var pairedStillHash: Data? = nil
}

/// Turns a `MediaSource` into a file `GPMCClient.upload` can read, and cleans
/// up after itself. Owned files live in protected, backup-excluded Application
/// Support so iOS cannot evict a body that its background session still needs.
actor MediaExporter {
    enum Failure: LocalizedError, Equatable {
        case missingAsset
        case noResource
        case unreadable(String)
        case liveOnly
        case noMotion
        case noEditBase
        case noOriginal
        case noOriginalMotion
        case noRenderedEdit
        case iCloudDownloadRequired
        var errorDescription: String? {
            switch self {
            case .missingAsset: return "That item is no longer in your photo library."
            case .noResource: return "That item has no file to upload."
            case .liveOnly: return "That item has no still photo or standalone video to upload."
            case .noMotion: return "That Live Photo has no motion to back up."
            case .noEditBase: return "That photo has no Google Photos edit to back up the base of."
            case .noOriginal: return "Photos could not provide this item's unedited original. Its original backup is incomplete."
            case .noOriginalMotion: return "Photos could not provide the original Live Photo motion. Its original backup is incomplete."
            case .noRenderedEdit: return "Photos could not provide the current rendered edit. Keep the app open and retry after Photos has finished preparing the edit."
            case .iCloudDownloadRequired: return "That item is only in iCloud. It will continue when the app is open."
            case .unreadable(let detail): return "Could not read that item: \(detail)"
            }
        }
    }

    static let directoryName = "gpmc-uploads"

    static var root: URL {
        // Background URLSession upload bodies must not live in Caches: iOS may
        // evict that directory while a multi-hour task still owns the file.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Moves a system-owned temp file into our staging directory. Static so the
    /// `Transferable` closure, which runs wherever the system pleases, can use it.
    static func adopt(_ file: URL) throws -> URL {
        let destination = try stage(named: file.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: file, to: destination)
            return destination
        } catch {
            Self.discardStagedFile(destination)
            throw error
        }
    }

    /// Copy a picked item provider's file into staging. `loadFileRepresentation`
    /// hands back a URL valid only inside its closure, so the copy happens there.
    static func copyToStaging(from provider: NSItemProvider) async throws -> URL {
        let movie = UTType.movie.identifier
        let image = UTType.image.identifier
        let typeID: String
        if provider.hasItemConformingToTypeIdentifier(movie) { typeID = movie }
        else if provider.hasItemConformingToTypeIdentifier(image) { typeID = image }
        else { throw Failure.noResource }
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, error in
                if let url {
                    do { continuation.resume(returning: try adopt(url)) }
                    catch { continuation.resume(throwing: error) }
                } else {
                    continuation.resume(throwing: error ?? Failure.noResource)
                }
            }
        }
    }

    /// Cleanup may have taken its snapshot before an export, picker copy or
    /// Files import even started. Protect creation through discard across all
    /// exporter instances. On relaunch the saved queue supplies ownership.
    private final class StagingProtection: @unchecked Sendable {
        let lock = NSLock()
        var directories: Set<URL> = []
    }
    private static let protection = StagingProtection()

    static func stage(named name: String) throws -> URL {
        protection.lock.lock()
        defer { protection.lock.unlock() }
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )
        try? (directory as NSURL).setResourceValue(true, forKey: .isExcludedFromBackupKey)
        protection.directories.insert(directory.standardizedFileURL)
        let basename = (name as NSString).lastPathComponent
        let safe = ["", ".", "..", "/"].contains(basename) ? "item" : basename
        return directory.appendingPathComponent(safe, isDirectory: false)
    }

    static func releaseProtection(for file: URL) {
        protection.lock.lock()
        defer { protection.lock.unlock() }
        protection.directories.remove(file.standardizedFileURL.deletingLastPathComponent())
    }

    static func discardStagedFile(_ file: URL) {
        let directory = file.standardizedFileURL.deletingLastPathComponent()
        guard directory.deletingLastPathComponent() == root.standardizedFileURL,
              UUID(uuidString: directory.lastPathComponent) != nil else { return }
        releaseProtection(for: file)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Remove only orphaned staging directories. Files named by restored queue
    /// checkpoints may still be feeding an iOS-owned background upload.
    func purge(excluding retainedFiles: Set<URL> = []) {
        let retainedDirectories = Set(retainedFiles.map { $0.standardizedFileURL.deletingLastPathComponent() })
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: Self.root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for child in children where !retainedDirectories.contains(child.standardizedFileURL) {
            Self.protection.lock.lock()
            let inUse = Self.protection.directories.contains(child.standardizedFileURL)
            Self.protection.lock.unlock()
            // Each owner creates a new UUID. An existing orphan can never
            // become the staging directory of another export.
            if !inUse { try? FileManager.default.removeItem(at: child) }
        }
    }

    func export(_ source: MediaSource, allowsNetworkAccess: Bool = true) async throws -> ExportedMedia {
        switch source {
        case .file(let url):
            return try describe(url, filename: url.lastPathComponent, modified: nil, temporary: false)
        case .importedFile(let file):
            return try describe(file.url, filename: file.filename, modified: file.modified, temporary: false)
        case .asset(let identifier):
            return try await exportAsset(identifier, allowsNetworkAccess: allowsNetworkAccess)
        case .picked(let picked):
            let url = try await Self.copyToStaging(from: picked.provider)
            do {
                return try describe(url, filename: url.lastPathComponent, modified: nil, temporary: true)
            } catch {
                Self.discardStagedFile(url)
                throw error
            }
        case .livePhotoMotion(let identifier):
            return try await exportMotion(identifier, allowsNetworkAccess: allowsNetworkAccess)
        case .editBase(let identifier):
            return try await exportEditBase(identifier, allowsNetworkAccess: allowsNetworkAccess)
        case .original(let identifier):
            return try await exportOriginal(identifier, allowsNetworkAccess: allowsNetworkAccess)
        case .originalMotion(let identifier):
            return try await exportMotion(identifier, original: true, allowsNetworkAccess: allowsNetworkAccess)
        }
    }

    /// Remove a staged file once the queue is finished with it.
    func discard(_ media: ExportedMedia) {
        guard media.temporary else { return }
        Self.discardStagedFile(media.url)
    }

    /// The resource to upload, in order of preference: the one the Google Photos
    /// app would upload itself. That is the rendered edit for an edited asset and
    /// the original otherwise, and its Free up space only counts a photo on this
    /// iPhone as backed up when the account holds those exact bytes — an edited
    /// photo backed up as its original never qualifies. This includes the many
    /// Live Photos the camera saves with an adjustment already applied.
    ///
    /// The list follows the asset's media type. An edited video keeps a
    /// rendered still (`.fullSizePhoto`) beside its rendered video; a single
    /// edited-first list uploaded that still in place of the video, so the
    /// Google Photos app never counted the video as backed up (seen on device
    /// on 2026-09-19).
    ///
    /// `.pairedVideo` / `.fullSizePairedVideo` are the Live Photo motion track.
    /// Live Photo motion is uploaded by a separate follow-up row, so only the
    /// still or the plain video is uploaded here.
    static func uploadResourceTypes(for mediaType: PHAssetMediaType, edited: Bool) -> [PHAssetResourceType] {
        let photo: [PHAssetResourceType] = edited ? [.fullSizePhoto] : [.photo, .fullSizePhoto]
        let video: [PHAssetResourceType] = edited ? [.fullSizeVideo] : [.video, .fullSizeVideo]
        switch mediaType {
        case .image: return photo
        case .video: return video
        default: return photo + video
        }
    }

    /// The paired video attached as a Live Photo's motion: the rendered edit's
    /// video for an edited asset, as the Google Photos app attaches it.
    static func motionResourceTypes(edited: Bool) -> [PHAssetResourceType] {
        edited ? [.fullSizePairedVideo] : [.pairedVideo]
    }

    /// Original preservation must fail visibly when the original is absent;
    /// falling back to FullSize resources would silently record the edit twice.
    static func originalResourceTypes(for mediaType: PHAssetMediaType) -> [PHAssetResourceType] {
        switch mediaType {
        case .image: return [.photo]
        case .video: return [.video]
        default: return []
        }
    }

    private func exportOriginal(_ identifier: String, allowsNetworkAccess: Bool) async throws -> ExportedMedia {
        guard let asset = MediaLibrary.asset(identifier) else {
            throw Failure.missingAsset
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = Self.originalResourceTypes(for: asset.mediaType)
            .compactMap({ type in resources.first { $0.type == type } }).first else {
            throw Failure.noOriginal
        }
        return try await stage(resource, as: resource.originalFilename, of: asset,
                               allowsNetworkAccess: allowsNetworkAccess)
    }

    /// A rendered edit is named `FullSizeRender.heic`. Upload it under the
    /// original's name instead, with the rendition's file type.
    static func uploadFilename(original: String?, rendition: String) -> String {
        guard let original, !original.isEmpty else { return rendition }
        let originalType = (original as NSString).pathExtension
        let renditionType = (rendition as NSString).pathExtension
        guard !renditionType.isEmpty, renditionType.lowercased() != originalType.lowercased() else { return original }
        let type = originalType == originalType.uppercased() ? renditionType.uppercased() : renditionType.lowercased()
        return (original as NSString).deletingPathExtension + "." + type
    }

    private func exportAsset(_ identifier: String, allowsNetworkAccess: Bool) async throws -> ExportedMedia {
        guard let asset = MediaLibrary.asset(identifier) else {
            throw Failure.missingAsset
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred = Self.uploadResourceTypes(for: asset.mediaType, edited: asset.hasAdjustments)
        guard let resource = preferred.compactMap({ type in resources.first { $0.type == type } }).first else {
            if asset.hasAdjustments { throw Failure.noRenderedEdit }
            throw resources.isEmpty ? Failure.noResource : Failure.liveOnly
        }
        let original = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename
        let filename = Self.uploadFilename(original: original, rendition: resource.originalFilename)
        return try await stage(resource, as: filename, of: asset, allowsNetworkAccess: allowsNetworkAccess)
    }

    /// The format the Google Photos app records its own edits in.
    static let googlePhotosEditFormat = "com.google.photos.editing.filtering.nondestructive"

    /// Whether a photo carries a version an edit was stacked on. Reads only the
    /// resource list; the export confirms the edit is the Google Photos app's.
    /// Photos edited only by the camera or in Apple Photos have none.
    static func hasEditBase(_ asset: PHAsset) -> Bool {
        asset.mediaType == .image && asset.hasAdjustments
            && PHAssetResource.assetResources(for: asset).contains { $0.type == .adjustmentBasePhoto }
    }

    /// The version a Google Photos edit was applied on, staged under the
    /// original's name. Any other stacked edit settles without an upload: the
    /// Google Photos app is only known to check this version for its own.
    private func exportEditBase(_ identifier: String, allowsNetworkAccess: Bool) async throws -> ExportedMedia {
        guard let asset = MediaLibrary.asset(identifier) else {
            throw Failure.missingAsset
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let base = resources.first(where: { $0.type == .adjustmentBasePhoto }) else {
            throw Failure.noEditBase
        }
        guard let adjustment = resources.first(where: { $0.type == .adjustmentData }) else {
            throw Failure.unreadable("the photo's edit information is missing")
        }
        guard try await Self.adjustmentFormat(of: adjustment, allowsNetworkAccess: allowsNetworkAccess)
                == Self.googlePhotosEditFormat else { throw Failure.noEditBase }
        let original = resources.first { $0.type == .photo }?.originalFilename
        let filename = Self.uploadFilename(original: original, rendition: base.originalFilename)
        return try await stage(base, as: filename, of: asset, allowsNetworkAccess: allowsNetworkAccess)
    }

    /// An unreadable adjustment is not proof that there is no Google Photos
    /// edit. Propagate failures so the queue never records it as backed up.
    private static func adjustmentFormat(of resource: PHAssetResource, allowsNetworkAccess: Bool) async throws -> String {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowsNetworkAccess
        let collector = DataCollector()
        do {
            try await PHAssetResourceManager.default().readData(for: resource, options: options) {
                collector.append($0)
            }
        } catch {
            throw readFailure(error, allowsNetworkAccess: allowsNetworkAccess)
        }
        return try adjustmentFormat(from: collector.data)
    }

    static func adjustmentFormat(from data: Data) throws -> String {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let format = plist["adjustmentFormatIdentifier"] as? String, !format.isEmpty else {
            throw Failure.unreadable("the photo's edit information could not be verified")
        }
        return format
    }

    /// A Live Photo's paired video, plus the hash of the still it belongs to.
    /// The still is hashed as it streams in rather than staged: only its hash
    /// is needed, to name the item the motion is attached to.
    private func exportMotion(_ identifier: String, original: Bool = false,
                              allowsNetworkAccess: Bool) async throws -> ExportedMedia {
        guard let asset = MediaLibrary.asset(identifier) else {
            throw Failure.missingAsset
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let edited = !original && asset.hasAdjustments
        func first(_ types: [PHAssetResourceType]) -> PHAssetResource? {
            types.compactMap { type in resources.first { $0.type == type } }.first
        }
        guard let video = first(Self.motionResourceTypes(edited: edited)) else {
            throw original ? Failure.noOriginalMotion : Failure.noMotion
        }
        let stillTypes = original ? Self.originalResourceTypes(for: .image)
            : Self.uploadResourceTypes(for: .image, edited: edited)
        guard let still = first(stillTypes) else { throw original ? Failure.noOriginal : Failure.noResource }
        let stillHash = try await Self.sha1(of: still, allowsNetworkAccess: allowsNetworkAccess)
        let original = resources.first { $0.type == .pairedVideo }?.originalFilename
        let filename = Self.uploadFilename(original: original, rendition: video.originalFilename)
        var media = try await stage(video, as: filename, of: asset, allowsNetworkAccess: allowsNetworkAccess)
        media.pairedStillHash = stillHash
        return media
    }

    private func stage(_ resource: PHAssetResource, as filename: String, of asset: PHAsset,
                       allowsNetworkAccess: Bool) async throws -> ExportedMedia {
        let destination = try Self.stage(named: filename)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowsNetworkAccess
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: destination, options: options)
        } catch {
            Self.discardStagedFile(destination)
            throw Self.readFailure(error, allowsNetworkAccess: allowsNetworkAccess)
        }
        do {
            return try describe(destination, filename: destination.lastPathComponent,
                                modified: asset.creationDate ?? asset.modificationDate, temporary: true)
        } catch {
            // `describe` rejects an empty file. The write itself succeeded, so
            // the earlier cleanup did not run and the directory would linger
            // until the next launch's purge.
            Self.discardStagedFile(destination)
            throw error
        }
    }

    private static func sha1(of resource: PHAssetResource, allowsNetworkAccess: Bool) async throws -> Data {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowsNetworkAccess
        let hasher = StreamingSHA1()
        do {
            try await PHAssetResourceManager.default().readData(for: resource, options: options) {
                hasher.update($0)
            }
        } catch {
            throw readFailure(error, allowsNetworkAccess: allowsNetworkAccess)
        }
        try Task.checkCancellation()
        return hasher.finalize()
    }

    private static func readFailure(_ error: Error, allowsNetworkAccess: Bool) -> Error {
        if Task.isCancelled { return CancellationError() }
        let nsError = error as NSError
        if !allowsNetworkAccess, nsError.domain == PHPhotosErrorDomain, nsError.code == 3164 {
            return Failure.iCloudDownloadRequired
        }
        return Failure.unreadable(error.localizedDescription)
    }

    private func describe(_ url: URL, filename: String, modified: Date?, temporary: Bool) throws -> ExportedMedia {
        if temporary {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values?.fileSize ?? 0)
        guard size > 0 else { throw Failure.unreadable("the file is empty") }
        return ExportedMedia(url: url, filename: filename.isEmpty ? url.lastPathComponent : filename,
                             modified: modified ?? values?.contentModificationDate ?? Date(),
                             byteCount: size, temporary: temporary)
    }
}

/// Photo library permission, kept separate so the picker can be used without it
/// and the asset path can simply be skipped when it is not granted.
enum MediaLibrary {
    /// The same choice applies to album totals, previews, history and scans.
    /// Burst membership is independent of the user's Hidden album.
    static func fetchOptions(allBurstFrames: Bool, newestFirst: Bool = false) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = allBurstFrames
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue
        )
        if newestFirst { options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)] }
        return options
    }

    /// Resolve only the requested frame. Changing preferences must not make
    /// a queued frame disappear, or expand a manual selection to its siblings.
    static func asset(_ identifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: fetchOptions(allBurstFrames: true)).firstObject
    }

    static var isReadable: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    @discardableResult
    static func requestReadAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    /// Prefer asset identifiers so filenames and capture dates survive; fall
    /// back to the item provider for a lazy copy when the library is off limits.
    static func sources(forPickerResults results: [PHPickerResult]) -> [MediaSource] {
        let readable = isReadable
        return results.map { result in
            if readable, let identifier = result.assetIdentifier { return .asset(localIdentifier: identifier) }
            return .picked(PickedItem(result.itemProvider))
        }
    }
}

extension PHAssetResourceManager {
    func readData(for resource: PHAssetResource, options: PHAssetResourceRequestOptions,
                  consume: @escaping (Data) throws -> Void) async throws {
        try await PhotoResourceReader.read(start: { data, completion in
            self.requestData(for: resource, options: options,
                             dataReceivedHandler: data, completionHandler: completion)
        }, cancel: { self.cancelDataRequest($0) }, consume: consume)
    }

    func writeData(for resource: PHAssetResource, toFile url: URL, options: PHAssetResourceRequestOptions) async throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try await readData(for: resource, options: options) { try handle.write(contentsOf: $0) }
    }
}

/// PhotoKit invokes the data and completion handlers on a serial queue. Keep
/// consuming each chunk there, and cancel the underlying request on expiration
/// or a consumer failure instead of waiting for a cloud resource to finish.
enum PhotoResourceReader {
    typealias Start = (@escaping (Data) -> Void, @escaping (Error?) -> Void) -> PHAssetResourceDataRequestID

    static func read(start: Start, cancel: @escaping @Sendable (PHAssetResourceDataRequestID) -> Void,
                     consume: @escaping (Data) throws -> Void) async throws {
        try Task.checkCancellation()
        let readFailure = PhotoResourceReadFailure()
        let cancellation = PhotoResourceRequestCancellation(cancel: cancel)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let requestID = start({ data in
                        guard readFailure.error == nil else { return }
                        do { try consume(data) }
                        catch { readFailure.record(error); cancellation.cancel() }
                    }, { error in
                        if let failure = readFailure.error { continuation.resume(throwing: failure) }
                        else if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
                    cancellation.setRequestID(requestID)
                }
            } onCancel: {
                cancellation.cancel()
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
    }
}

/// SHA-1 fed from PhotoKit's data callbacks, which arrive on its own queue.
private final class StreamingSHA1: @unchecked Sendable {
    private let lock = NSLock()
    private var hasher = Insecure.SHA1()

    func update(_ data: Data) {
        lock.lock(); hasher.update(data: data); lock.unlock()
    }

    func finalize() -> Data {
        lock.lock(); defer { lock.unlock() }
        return Data(hasher.finalize())
    }
}

private final class PhotoResourceReadFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func record(_ error: Error) {
        lock.lock()
        if stored == nil { stored = error }
        lock.unlock()
    }
}

private final class PhotoResourceRequestCancellation: @unchecked Sendable {
    private let cancelRequest: @Sendable (PHAssetResourceDataRequestID) -> Void
    private let lock = NSLock()
    private var requestID: PHAssetResourceDataRequestID?
    private var cancelled = false

    init(cancel: @escaping @Sendable (PHAssetResourceDataRequestID) -> Void) { cancelRequest = cancel }

    func setRequestID(_ requestID: PHAssetResourceDataRequestID) {
        lock.lock()
        self.requestID = requestID
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { cancelRequest(requestID) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let requestID = requestID
        lock.unlock()
        if let requestID { cancelRequest(requestID) }
    }
}

/// Gathers a small resource's bytes as `requestData` delivers them.
private final class DataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    var data: Data { lock.lock(); defer { lock.unlock() }; return buffer }
    func append(_ chunk: Data) { lock.lock(); buffer.append(chunk); lock.unlock() }
}
