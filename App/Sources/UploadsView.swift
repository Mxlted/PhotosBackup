import Combine
import SwiftUI

struct UploadsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var account: PhotosAccount
    @EnvironmentObject private var queue: UploadQueue
    @EnvironmentObject private var preferences: BackupPreferences
    @EnvironmentObject private var automaticBackup: AutomaticBackupCoordinator
    let onBlackScreen: () -> Void
    @State private var showPicker = false
    @State private var filePicker: FilePicker.Mode?
    @State private var showingStopBackupConfirmation = false
    @State private var inspectedFailure: FailureDetail?
    @State private var filter: ActivityFilter = .all
    @State private var search = ""
    @State private var visibleLimit = ActivityQuery.pageSize
    @State private var selectingFailures = false
    @State private var selectedFailures: Set<UUID> = []
    @StateObject private var browser = ActivityBrowser()
    @StateObject private var fileImport = FileImportController()

    /// The full text of one failed row, or of every row that failed the same
    /// way, snapshotted when it is tapped. The rows themselves can be retried or
    /// cleared while the sheet is open.
    private struct FailureDetail: Identifiable {
        let id = UUID()
        let itemIDs: [UUID]
        let names: [String]
        let reason: String
        var unlistedCount: Int { itemIDs.count - names.count }
    }

    private static let browsingAnchor = "activity-browsing"

    var body: some View {
        NavigationView {
            ScrollViewReader { scroll in
                List {
                    if !queue.items.isEmpty { overviewSection }
                    if let reason = queue.pauseReason { pausedSection(reason) }
                    else if let reason = queue.admissionStatusReason {
                        Section {
                            Label("Waiting to continue", systemImage: "clock")
                                .font(.subheadline.weight(.semibold))
                            Text(reason).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let warning = queue.persistenceWarning { persistenceWarningSection(warning) }
                    if queue.failedCount > 0, !browser.failureGroups.isEmpty { failuresSection(scroll) }
                    manualBackupSection
                    if queue.items.isEmpty { emptySection }
                    else {
                        browsingSection
                        activitySection
                    }
                    Section {
                        BlackScreenBackupControls(onStart: onBlackScreen)
                            .padding(.vertical, 4)
                    }
                    if !queue.items.isEmpty { activityHelpSection }
                }
            }
            .listStyle(.insetGrouped)
            .backupListBackground()
            .navigationTitle("Activity")
            .searchable(text: $search, prompt: "Search photos and videos")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !queue.items.isEmpty {
                        Menu { queueManagementActions } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("Backup actions")
                    }
                }
            }
            .sheet(isPresented: $showPicker) {
                PhotoPicker { sources in enqueue(sources) }.ignoresSafeArea()
            }
            .sheet(item: $filePicker) { mode in
                FilePicker(mode: mode) { urls in
                    filePicker = nil
                    guard let first = urls.first else { return }
                    Task {
                        if mode == .folder {
                            await fileImport.previewFolder(first, for: queue)
                        } else {
                            await fileImport.importFiles(urls, into: queue,
                                protectFreeStorage: preferences.admissionSettings.protectFreeStorage)
                        }
                    }
                }.ignoresSafeArea()
            }
            .onChange(of: queue.activeAccountScope) { _ in
                filePicker = nil
                fileImport.cancel()
            }
            .sheet(item: $inspectedFailure) { failure in failureSheet(failure) }
            .alert("Files import", isPresented: Binding(
                get: { fileImport.notice != nil }, set: { if !$0 { fileImport.notice = nil } }
            )) {
                Button("OK", role: .cancel) { fileImport.notice = nil }
            } message: { Text(fileImport.notice ?? "") }
            .confirmationDialog(
                "Stop all backups?",
                isPresented: $showingStopBackupConfirmation,
                titleVisibility: .visible
            ) {
                Button("Stop Backup", role: .destructive) { stopBackup() }
                Button("Keep Backing Up", role: .cancel) {}
            } message: {
                Text(stopBackupMessage)
            }
        }
        .navigationViewStyle(.stack)
        .onReceive(queue.$items.throttle(for: .milliseconds(300), scheduler: RunLoop.main, latest: true)) { items in
            browser.refresh(items, filter: filter, search: search, limit: visibleLimit)
        }
        .onChange(of: filter) { _ in visibleLimit = ActivityQuery.pageSize; refreshBrowser() }
        .onChange(of: search) { _ in visibleLimit = ActivityQuery.pageSize; refreshBrowser() }
        .onChange(of: browser.failedIDs) { selectedFailures.formIntersection($0) }
        .onDisappear { browser.stop() }
    }

    /// Photos picked by hand are checked against Google even when the app
    /// remembers them as backed up: picking one is how someone asks "is this
    /// really backed up?", and the hash lookup settles it without re-uploading
    /// anything Google already has.
    private func enqueue(_ sources: [MediaSource]) {
        guard !sources.isEmpty else { return }
        Task { await automaticBackup.enqueueManualSelection(sources) }
    }

    private var overviewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    FeatureIcon(symbol: queue.isIdle ? "tray" : "arrow.up.circle", size: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(activityTitle).font(.title3.weight(.semibold))
                        Text(activitySubtitle).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if !queue.isIdle {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: queue.overallFraction).tint(BackupTheme.blue)
                        Text("\(queue.overallFraction.formatted(.percent.precision(.fractionLength(0)))) of current backup")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                HStack(spacing: 0) {
                    activityMetric("Remaining", value: queue.activeCount, color: BackupTheme.blue)
                    Spacer(minLength: 12)
                    activityMetric("Backed up", value: browser.counts[.completed, default: 0], color: .primary)
                    Spacer(minLength: 12)
                    activityMetric("Attention", value: queue.failedCount, color: queue.failedCount > 0 ? .orange : .secondary)
                }
            }
            .backupCard()
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    private var activityTitle: String {
        if queue.pauseReason != nil { return "Backup is paused" }
        if queue.activeCount > 0 { return "Your backup is in progress" }
        if queue.failedCount > 0 { return "A few items need attention" }
        return "No uploads waiting"
    }

    private var activitySubtitle: String {
        if queue.pauseReason != nil { return "Your progress is here when you’re ready." }
        if queue.activeCount > 0 { return "Follow your photos and videos below." }
        if queue.failedCount > 0 { return "See what went wrong below, then retry." }
        return "Review your recent activity below."
    }

    private func activityMetric(_ title: String, value: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(value.formatted()).font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(color)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var manualBackupSection: some View {
        Section {
            Button { showPicker = true } label: {
                HStack(spacing: 12) {
                    FeatureIcon(symbol: "photo.badge.plus", size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Add photos or videos").font(.headline).foregroundStyle(.primary)
                        Text("Choose up to 50 items to back up").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "plus.circle.fill")
                        .font(.title3).foregroundStyle(BackupTheme.blue)
                }
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .disabled(!account.status.isUsable)
            if let preview = fileImport.folderPreview {
                folderPreview(preview)
            } else {
                fileButton(.files, symbol: "doc.badge.plus", title: "Add from Files",
                           detail: "Choose individual photos or videos")
                fileButton(.folder, symbol: "folder.badge.plus", title: "Add a folder",
                           detail: "Preview photos and videos in all subfolders")
            }
            if let progress = fileImport.progress {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(progress).font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { fileImport.cancel() }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Cancel remaining file imports")
                }
            }
        } footer: {
            if !account.status.isUsable { Text("Connect a Google Photos account before starting a backup.") }
            else { Text("Files uploads back up each selected file as it is. Your source files stay in place.") }
        }
    }

    private func fileButton(_ mode: FilePicker.Mode, symbol: String, title: String, detail: String) -> some View {
        Button { filePicker = mode } label: {
            HStack(spacing: 12) {
                FeatureIcon(symbol: symbol, size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "plus.circle.fill")
                    .font(.title3).foregroundStyle(BackupTheme.blue)
            }
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .disabled(!account.status.isUsable || fileImport.progress != nil)
    }

    private func folderPreview(_ preview: MediaFolderScan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(preview.folder.lastPathComponent, systemImage: "folder").font(.headline)
            let size = ByteCountFormatter.string(fromByteCount: preview.knownBytes, countStyle: .file)
            let total = preview.files.count == 1 ? "1 file" : "\(preview.files.count.formatted()) files"
            Text(preview.unknownSizes == 0 ? "\(total) · \(size)" : "\(total) · Total size unavailable")
                .font(.subheadline.weight(.medium))
            Text("Includes subfolders. This one-time import may download files to this iPhone before upload.")
                .font(.footnote).foregroundStyle(.secondary)
            if preview.unreadable > 0 {
                let skipped = preview.unreadable == 1 ? "1 item" : "\(preview.unreadable.formatted()) items"
                Label("\(skipped) couldn’t be checked and will be skipped.",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if dynamicTypeSize.isAccessibilitySize { VStack(alignment: .leading) { folderActions } }
            else { HStack { folderActions } }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var folderActions: some View {
        Button("Import") {
            Task {
                await fileImport.importPreviewedFolder(into: queue,
                    protectFreeStorage: preferences.admissionSettings.protectFreeStorage)
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!account.status.isUsable)
        Button("Cancel", role: .cancel) { fileImport.cancel() }.buttonStyle(.bordered)
    }

    private func pausedSection(_ reason: String) -> some View {
        Section {
            Label("Backup Paused", systemImage: "pause.circle.fill").foregroundStyle(.orange)
            Text(reason).font(.footnote).foregroundStyle(.secondary)
            if queue.canResume {
                Button("Resume Backup") { queue.resumeBackup() }.disabled(!account.status.isUsable)
            }
        }
    }

    /// Why uploads failed, ahead of everything else. Grouping keeps one cause to
    /// one row; the list below still has every file.
    private func failuresSection(_ scroll: ScrollViewProxy) -> some View {
        Section {
            ForEach(browser.failureGroups.prefix(3)) { group in
                Button {
                    inspectedFailure = FailureDetail(itemIDs: group.ids, names: group.names, reason: group.reason)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.reason).font(.subheadline).foregroundStyle(.primary).lineLimit(3)
                            Text(DashboardBackupStatus.items(group.ids.count)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the full error message and retry options")
            }
            if browser.failureGroups.count > 3 {
                Button("Show all failed items") {
                    search = ""
                    filter = .failed
                    withAnimation { scroll.scrollTo(Self.browsingAnchor, anchor: .top) }
                }
            }
            Button { queue.retryAllFailed() } label: {
                Label(queue.failedCount == 1 ? "Retry 1 Item" : "Retry All \(queue.failedCount.formatted()) Items",
                      systemImage: "arrow.clockwise")
                    .font(.body.weight(.semibold))
            }
            .disabled(!account.status.isUsable)
        } header: {
            Text("Needs attention")
        }
    }

    @ViewBuilder
    private var queueManagementActions: some View {
        Group {
            if queue.activeCount > 0 || queue.isUserPaused {
                if queue.isUserPaused {
                    Button {
                        queue.resumeUserPausedUploads()
                    } label: {
                        Label("Resume Backup", systemImage: "play.circle")
                    }
                    .disabled(!account.status.isUsable)
                } else if queue.pauseReason == nil {
                    Button {
                        queue.pauseAfterCurrentUploads()
                    } label: {
                        Label("Pause After Current Uploads", systemImage: "pause.circle")
                    }
                }

                if queue.activeCount > 0 {
                    Button(role: .destructive) {
                        showingStopBackupConfirmation = true
                    } label: {
                        Label("Stop Backup", systemImage: "stop.circle")
                    }
                }
            }

            if queue.failedCount > 0 {
                Button {
                    queue.retryAllFailed()
                } label: {
                    Label("Retry Items Needing Attention", systemImage: "arrow.clockwise.circle")
                }
            }

            if queue.hasFinishedItems {
                Button {
                    queue.clearFinished()
                } label: {
                    Label("Clear Finished Activity", systemImage: "checkmark.circle")
                }
            }
        }
    }

    private func persistenceWarningSection(_ warning: String) -> some View {
        Section {
            Label("Progress couldn’t be saved", systemImage: "externaldrive.badge.exclamationmark")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
            Text(warning).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var emptySection: some View {
        Section {
            EmptyState(symbol: "tray", title: "No backup activity", message: "Photos you back up manually or from selected albums will appear here.")
                .listRowBackground(Color.clear)
        }
    }

    private var activitySection: some View {
        Section {
            if browser.rows.isEmpty {
                Text("No matching photos or videos.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(browser.rows) { item in activityRow(item) }
            if browser.rows.count < browser.matchingCount {
                Button("Show more activity") {
                    visibleLimit += ActivityQuery.pageSize
                    refreshBrowser()
                }
            }
        } header: {
            HStack {
                Text("Recent activity")
                Spacer()
                Text("\(browser.rows.count) of \(browser.matchingCount)")
            }
        } footer: {
            if filter == .all, search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               browser.rows.count < browser.matchingCount {
                Text("Showing current activity, upcoming uploads, and recent completions. Search or show more to find older items.")
            }
            if queue.deferredForICloudCount > 0 {
                Text("\(queue.deferredForICloudCount) items need to download from iCloud first. Keep the app open to finish them.")
            }
        }
    }

    private func refreshBrowser() { browser.refresh(queue.items, filter: filter, search: search, limit: visibleLimit) }

    private var browsingSection: some View {
        Section {
            Picker("Show", selection: $filter) {
                ForEach(ActivityFilter.allCases) { category in
                    Text("\(filterTitle(category)) (\(browser.counts[category, default: 0]))").tag(category)
                }
            }
            .id(Self.browsingAnchor)
            if queue.failedCount > 0 {
                Toggle("Select items needing attention", isOn: $selectingFailures)
                    .onChange(of: selectingFailures) { if !$0 { selectedFailures.removeAll() } }
            }
            if selectingFailures {
                Button("Select All Shown") {
                    selectedFailures = Set(browser.rows.filter { ActivityFilter.failed.includes($0.state) }.map(\.id))
                }
                Button("Retry Selected (\(selectedFailures.count))") {
                    queue.retrySelectedFailed(selectedFailures)
                    selectedFailures.removeAll()
                }
                .disabled(selectedFailures.isEmpty || !account.status.isUsable)
            }
        }
    }

    private var activityHelpSection: some View {
        Section {
            DisclosureGroup("About this activity") {
                Text("Each row is a file. Live Photo motion and original versions can appear separately, so this count may be higher than your number of photos.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Filters and search only change this list. Photos you choose manually are included even when they don’t match your automatic backup rules.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .font(.subheadline)
        }
    }

    private func filterTitle(_ filter: ActivityFilter) -> String {
        switch filter {
        case .all: return "All activity"
        case .pending: return "Waiting"
        case .processing: return "In progress"
        case .failed: return "Needs attention"
        case .iCloud: return "Waiting for iCloud"
        case .completed: return "Backed up"
        }
    }

    private var stopBackupMessage: String {
        if preferences.automaticBackup {
            return "Uploads in progress will be cancelled, the queue will be cleared, and Automatic Backup will be turned off. Photos already backed up are not affected."
        }
        return "Uploads in progress will be cancelled and the queue will be cleared. Photos already backed up are not affected."
    }

    private func stopBackup() {
        preferences.automaticBackup = false
        queue.cancelAll()
    }

    private func activityRow(_ item: UploadItem) -> some View {
        HStack(spacing: 12) {
            if selectingFailures && ActivityFilter.failed.includes(item.state) {
                Button {
                    if !selectedFailures.insert(item.id).inserted { selectedFailures.remove(item.id) }
                } label: {
                    Image(systemName: selectedFailures.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(BackupTheme.blue)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(selectedFailures.contains(item.id) ? "Deselect" : "Select") \(item.name)")
                .accessibilityValue(selectedFailures.contains(item.id) ? "Selected" : "Not selected")
            }
            if case .failed(let reason, _) = item.state {
                Button {
                    inspectedFailure = FailureDetail(itemIDs: [item.id], names: [item.name], reason: reason)
                } label: {
                    activityRowContent(item)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the full error message and retry options")
            } else {
                activityRowContent(item)
                    .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 8)
        .swipeActions {
            if item.state.isFinished {
                if item.state != .done && item.state != .alreadyBackedUp {
                    Button("Retry") { queue.retry(item.id) }.tint(BackupTheme.blue)
                }
            } else {
                Button("Cancel", role: .destructive) { queue.cancel(item.id) }
            }
        }
    }

    private func activityRowContent(_ item: UploadItem) -> some View {
        HStack(spacing: 12) {
            ActivityThumbnail(source: item.source, symbol: symbol(item.state), tint: tint(item.state))
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.name).font(.subheadline.weight(.medium)).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    if item.byteCount > 0 {
                        Text(item.byteCount.formatted(.byteCount(style: .file)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if case .failed(let reason, _) = item.state {
                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                } else {
                    Text(item.state.label).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let fraction = item.state.fraction, item.state.isWorking {
                    ProgressView(value: fraction).tint(BackupTheme.blue)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The whole reason, selectable and copyable. A support report is only as
    /// good as the text the reporter can actually get out of the app.
    private func failureSheet(_ failure: FailureDetail) -> some View {
        NavigationView {
            List {
                Section("What happened") {
                    Text(failure.reason)
                        .font(.footnote)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Button {
                        UIPasteboard.general.string = (failure.names
                            + (failure.unlistedCount > 0 ? ["and \(failure.unlistedCount.formatted()) more"] : [])
                            + [failure.reason]).joined(separator: "\n")
                    } label: {
                        Label("Copy Details", systemImage: "doc.on.doc")
                    }
                    Button {
                        queue.retrySelectedFailed(Set(failure.itemIDs))
                        inspectedFailure = nil
                    } label: {
                        Label(failure.itemIDs.count == 1 ? "Retry This Item"
                                : "Retry \(DashboardBackupStatus.buttonItems(failure.itemIDs.count))", systemImage: "arrow.clockwise")
                    }
                }
                Section(failure.itemIDs.count == 1 ? "Item" : DashboardBackupStatus.items(failure.itemIDs.count)) {
                    ForEach(Array(failure.names.enumerated()), id: \.offset) { Text($0.element).font(.subheadline) }
                    if failure.unlistedCount > 0 {
                        Text("and \(failure.unlistedCount.formatted()) more").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .backupListBackground()
            .navigationTitle("Upload Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { inspectedFailure = nil }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func symbol(_ state: UploadItem.State) -> String {
        switch state {
        case .done, .alreadyBackedUp: return "checkmark"
        case .failed: return "exclamationmark"
        case .cancelled: return "xmark"
        case .queued, .waitingToRetry, .waitingForICloud: return "clock"
        default: return "arrow.up"
        }
    }

    private func tint(_ state: UploadItem.State) -> Color {
        switch state {
        case .done, .alreadyBackedUp: return .green
        case .failed: return .red
        case .cancelled, .waitingToRetry, .waitingForICloud: return .orange
        default: return BackupTheme.blue
        }
    }
}
