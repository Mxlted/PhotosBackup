import Foundation
import Photos

enum BackupConnection: String, CaseIterable, Identifiable {
    case wifiOnly
    case wifiAndCellular

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wifiOnly: return "Wi-Fi Only"
        case .wifiAndCellular: return "Wi-Fi & Cellular"
        }
    }

    var detail: String {
        switch self {
        case .wifiOnly: return "Wait for Wi-Fi before uploading"
        case .wifiAndCellular: return "Back up wherever you are"
        }
    }
}

@MainActor
final class BackupPreferences: ObservableObject {
    private enum Key {
        static let selectedAlbumIDs = "backup.selectedAlbumIDs"
        static let automaticBackup = "backup.automatic"
        static let connection = "backup.connection"
        static let completedOnboarding = "app.completedOnboarding"
        static let concurrentUploads = "backup.concurrentUploads"
        static let storageSaver = "backup.storageSaver"
        static let useQuota = "backup.useQuota"
        static let backUpLivePhotoMotion = "backup.livePhotoMotion"
        static let showBlackScreenStatus = "backup.showBlackScreenStatus"
    }

    @Published var selectedAlbumIDs: Set<String> { didSet { saveAlbumIDs() } }
    @Published var automaticBackup: Bool { didSet { defaults.set(automaticBackup, forKey: Key.automaticBackup) } }
    @Published var connection: BackupConnection { didSet { defaults.set(connection.rawValue, forKey: Key.connection) } }
    @Published var completedOnboarding: Bool { didSet { defaults.set(completedOnboarding, forKey: Key.completedOnboarding) } }
    @Published var concurrentUploads: Int { didSet { defaults.set(concurrentUploads, forKey: Key.concurrentUploads) } }
    @Published var storageSaver: Bool { didSet { defaults.set(storageSaver, forKey: Key.storageSaver) } }
    @Published var useQuota: Bool { didSet { defaults.set(useQuota, forKey: Key.useQuota) } }
    @Published var backUpLivePhotoMotion: Bool { didSet { defaults.set(backUpLivePhotoMotion, forKey: Key.backUpLivePhotoMotion) } }
    @Published var showBlackScreenStatus: Bool { didSet { defaults.set(showBlackScreenStatus, forKey: Key.showBlackScreenStatus) } }

    @Published var backUpOriginals: Bool { didSet { defaults.set(backUpOriginals, forKey: "backup.originals") } }
    @Published var restoreAutoLockAfterBackup: Bool { didSet { defaults.set(restoreAutoLockAfterBackup, forKey: "backup.restoreAutoLock") } }
    @Published var backupNotifications: Bool { didSet { defaults.set(backupNotifications, forKey: "backup.notifications") } }
    @Published var selectionRules: BackupSelectionRules { didSet { save(selectionRules, key: "backup.selectionRules.v1") } }
    @Published var admissionSettings: BackupAdmissionSettings { didSet { save(admissionSettings, key: "backup.admission.v1") } }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        backUpOriginals = defaults.bool(forKey: "backup.originals")
        restoreAutoLockAfterBackup = defaults.bool(forKey: "backup.restoreAutoLock")
        backupNotifications = defaults.bool(forKey: "backup.notifications")
        selectionRules = defaults.data(forKey: "backup.selectionRules.v1")
            .flatMap { try? JSONDecoder().decode(BackupSelectionRules.self, from: $0) } ?? .init()
        admissionSettings = defaults.data(forKey: "backup.admission.v1")
            .flatMap { try? JSONDecoder().decode(BackupAdmissionSettings.self, from: $0) } ?? .init()
        selectedAlbumIDs = Set(defaults.stringArray(forKey: Key.selectedAlbumIDs) ?? [])
        automaticBackup = defaults.object(forKey: Key.automaticBackup) as? Bool ?? true
        connection = BackupConnection(rawValue: defaults.string(forKey: Key.connection) ?? "") ?? .wifiOnly
        completedOnboarding = defaults.bool(forKey: Key.completedOnboarding)
        // `object(forKey:)` rather than `integer(forKey:)`: an unset key reads
        // as 0, which is not a legal concurrency and would clamp to 1.
        concurrentUploads = UploadQueue.clampedConcurrency(
            defaults.object(forKey: Key.concurrentUploads) as? Int ?? 2)
        storageSaver = defaults.bool(forKey: Key.storageSaver)
        useQuota = defaults.bool(forKey: Key.useQuota)
        // Off until asked for: turning it on uploads the motion of every Live
        // Photo already backed up, a few MB each, which an update should not
        // start on its own.
        backUpLivePhotoMotion = defaults.bool(forKey: Key.backUpLivePhotoMotion)
        showBlackScreenStatus = defaults.object(forKey: Key.showBlackScreenStatus) as? Bool ?? true
    }

    func toggle(albumID: String) {
        if selectedAlbumIDs.contains(albumID) { selectedAlbumIDs.remove(albumID) }
        else { selectedAlbumIDs.insert(albumID) }
    }

    func resetOnboarding() { completedOnboarding = false }

    private func saveAlbumIDs() {
        defaults.set(Array(selectedAlbumIDs).sorted(), forKey: Key.selectedAlbumIDs)
    }
}

struct PhotoAlbum: Identifiable, Equatable {
    /// Stable id for the synthetic album that backs up the entire library.
    static let allPhotosID = "photosbackup.all-photos"

    let id: String
    let title: String
    let count: Int
    let symbol: String
    /// `nil` for the synthetic "All Photos" album, which spans the whole
    /// library rather than a single collection.
    let collection: PHAssetCollection?

    var isAllPhotos: Bool { id == Self.allPhotosID }

    static func == (lhs: PhotoAlbum, rhs: PhotoAlbum) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.count == rhs.count
    }
}

@MainActor
final class PhotoAlbumStore: ObservableObject {
    @Published private(set) var albums: [PhotoAlbum] = []
    // An album can swap members without changing its title or total.
    private(set) var refreshRevision: UInt64 = 0
    @Published private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var isLoading = false
    /// Backed-up item counts per album id, filled in lazily off the main actor.
    @Published private(set) var backedUpCounts: [String: Int] = [:]

    private var includeAllBurstFrames: Bool
    private var refreshTask: Task<Void, Never>?
    private var countsTask: Task<Void, Never>?
    private var countingAlbums: Set<String> = []
    private var countingAccount: String?
    private var lastCountsRefreshStartedAt = Date.distantPast
    /// Shortest gap between two backed-up recounts. One recount enumerates every
    /// asset in every selected album — the whole library when "All Photos" is
    /// selected — and the trigger is the completion ledger, which moves once per
    /// uploaded photo. Without a floor a long backup keeps a full-library
    /// PhotoKit scan running end to end, competing with the uploads themselves.
    private static let countsRefreshInterval: TimeInterval = 2

    init(includeAllBurstFrames: Bool = false) {
        self.includeAllBurstFrames = includeAllBurstFrames
    }

    func setIncludeAllBurstFrames(_ include: Bool) {
        guard include != includeAllBurstFrames else { return }
        includeAllBurstFrames = include
        resetCounts()
        refreshInBackground()
    }

    var canRead: Bool { authorization == .authorized || authorization == .limited }
    /// True when the user granted access to a hand-picked subset. Every fetch is
    /// then scoped to that subset, so counts are not library-wide.
    var isLimited: Bool { authorization == .limited }

    func requestAccess() async {
        authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if canRead { await refresh() }
    }

    /// Enumerating collections and counting their assets is slow enough on a
    /// large library to drop frames, so it runs off the main actor and only the
    /// finished list is published. Concurrent callers share one pass.
    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard canRead else {
            resetCounts()
            albums = []
            return
        }
        isLoading = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isLoading = false; self.refreshTask = nil }
            while true {
                let allFrames = self.includeAllBurstFrames
                let loaded = await Task.detached(priority: .userInitiated) {
                    Self.loadAlbums(allBurstFrames: allFrames)
                }.value
                // A save can race an older refresh. Its totals must never be
                // published with the new preference.
                guard allFrames == self.includeAllBurstFrames else { continue }
                self.refreshRevision &+= 1
                self.albums = loaded
                return
            }
        }
        refreshTask = task
        await task.value
    }

    /// Fire-and-forget variant for `onAppear`, which cannot await.
    func refreshInBackground() {
        guard refreshTask == nil else { return }
        Task { await refresh() }
    }

    private nonisolated static func loadAlbums(allBurstFrames: Bool) -> [PhotoAlbum] {
        let options = MediaLibrary.fetchOptions(allBurstFrames: allBurstFrames)
        var result: [PhotoAlbum] = []
        var seen = Set<String>()
        func append(_ collection: PHAssetCollection) {
            guard seen.insert(collection.localIdentifier).inserted else { return }
            let fetch = PHAsset.fetchAssets(in: collection, options: options)
            guard fetch.count > 0 else { return }
            result.append(PhotoAlbum(
                id: collection.localIdentifier,
                title: collection.localizedTitle ?? "Untitled Album",
                count: fetch.count,
                symbol: symbol(for: collection),
                collection: collection
            ))
        }

        let smart = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
        smart.enumerateObjects { collection, _, _ in append(collection) }
        let user = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        user.enumerateObjects { collection, _, _ in append(collection) }

        var ordered = result.sorted { lhs, rhs in
            if lhs.symbol == "camera.fill" { return true }
            if rhs.symbol == "camera.fill" { return false }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }

        // A synthetic album for the entire library, always pinned to the top.
        let allCount = PHAsset.fetchAssets(with: options).count
        if allCount > 0 {
            ordered.insert(PhotoAlbum(
                id: PhotoAlbum.allPhotosID,
                title: "All Photos",
                count: allCount,
                symbol: "photo.on.rectangle.angled",
                collection: nil
            ), at: 0)
        }
        return ordered
    }

    private func resetCounts() {
        countsTask?.cancel()
        countsTask = nil
        lastCountsRefreshStartedAt = .distantPast
        backedUpCounts = [:]
    }

    /// A long recount can outlast many uploads. Let it finish and coalesce
    /// any changes into one more pass instead of repeatedly starting over.
    func refreshBackedUpCounts(for albumIDs: Set<String>, queue: UploadQueue) {
        let account = queue.activeAccountScope
        guard canRead, !albumIDs.isEmpty else { resetCounts(); return }
        if countingAlbums != albumIDs || countingAccount != account {
            resetCounts()
            countingAlbums = albumIDs
            countingAccount = account
        }
        guard countsTask == nil else { return }
        countsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.countsTask = nil } }
            while !Task.isCancelled {
                let elapsed = max(0, Date().timeIntervalSince(self.lastCountsRefreshStartedAt))
                if elapsed < Self.countsRefreshInterval {
                    try? await Task.sleep(nanoseconds: UInt64((Self.countsRefreshInterval - elapsed) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                }
                self.lastCountsRefreshStartedAt = Date()
                let albumsVersion = self.refreshRevision
                let ledgerVersion = queue.albumProgressRevision
                let targets = self.albums.filter { albumIDs.contains($0.id) }
                let allFrames = self.includeAllBurstFrames
                let lookup = queue.backedUpAssetLookup()
                let worker = Task.detached(priority: .utility) {
                    Self.countBackups(in: targets, allBurstFrames: allFrames, isBackedUp: lookup)
                }
                let counts = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
                guard !Task.isCancelled, queue.activeAccountScope == account else { return }
                guard self.refreshRevision == albumsVersion else { continue }
                self.backedUpCounts = counts
                if queue.albumProgressRevision == ledgerVersion { return }
            }
        }
    }

    /// Stream counts so overlapping albums don't need full identifier arrays.
    private nonisolated static func countBackups(in albums: [PhotoAlbum], allBurstFrames: Bool,
                                                  isBackedUp: @escaping @Sendable (String) -> Bool) -> [String: Int] {
        let options = MediaLibrary.fetchOptions(allBurstFrames: allBurstFrames)
        var counts: [String: Int] = [:]
        for album in albums {
            if Task.isCancelled { break }
            let assets = album.collection.map { PHAsset.fetchAssets(in: $0, options: options) }
                ?? PHAsset.fetchAssets(with: options)
            var count = 0
            assets.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                if isBackedUp(asset.localIdentifier) { count += 1 }
            }
            counts[album.id] = count
        }
        return counts
    }

    nonisolated static func symbol(for collection: PHAssetCollection) -> String {
        switch collection.assetCollectionSubtype {
        case .smartAlbumUserLibrary: return "camera.fill"
        case .smartAlbumScreenshots: return "iphone"
        case .smartAlbumSelfPortraits: return "person.crop.square"
        case .smartAlbumFavorites: return "heart.fill"
        case .smartAlbumVideos: return "video.fill"
        case .smartAlbumLivePhotos: return "livephoto"
        case .smartAlbumRecentlyAdded: return "clock.fill"
        default: return "rectangle.stack.fill"
        }
    }
}
