import SwiftUI

/// Queue history cannot prove that the current album selection was scanned.
struct DashboardBackupStatus {
    let title: String
    let detail: String

    init(accountUsable: Bool, signInRejected: Bool = false, pauseReason: String?, remaining: Int, failed: Int,
         completed: Int, hasSelectedAlbums: Bool) {
        if signInRejected {
            title = "Sign in again"
            detail = remaining > 0
                ? "Google no longer accepts the saved sign-in. \(Self.items(remaining)) will continue after you sign in."
                : "Google no longer accepts the saved sign-in."
        } else if !accountUsable {
            title = "Connect to back up"
            detail = "Keep a copy of your photos and videos in Google Photos."
        } else if let pauseReason {
            title = "Backup paused"
            detail = pauseReason
        } else if remaining > 0 {
            title = "Backing up…"
            detail = "\(Self.items(remaining)) remaining"
        } else if failed > 0 {
            title = "Backup needs attention"
            detail = "\(Self.items(failed)) couldn’t be backed up."
        } else {
            title = completed > 0 ? "No uploads waiting" : "Ready to back up"
            detail = hasSelectedAlbums
                ? "No pending uploads. Use Back Up Now to check your selected albums."
                : "Choose albums to protect"
        }
    }

    static func items(_ count: Int) -> String { "\(count.formatted()) item\(count == 1 ? "" : "s")" }
    static func storageMode(useQuota: Bool) -> String {
        useQuota ? "Set to use Google storage" : "Set not to use Google storage"
    }
    /// Title case, for button labels.
    static func buttonItems(_ count: Int) -> String { "\(count.formatted()) Item\(count == 1 ? "" : "s")" }
}

/// The one action Home leads with, so the button always answers the status
/// written above it.
enum DashboardPrimaryAction: Equatable {
    case connect, signInAgain, resume, retryFailed(Int), chooseAlbums, backUpNow

    init(accountUsable: Bool, signInRejected: Bool, canResume: Bool, pauseReason: String?,
         remaining: Int, failed: Int, hasSelectedAlbums: Bool) {
        if signInRejected { self = .signInAgain }
        else if !accountUsable { self = .connect }
        else if canResume { self = .resume }
        else if pauseReason == nil, remaining == 0, failed > 0 { self = .retryFailed(failed) }
        else if !hasSelectedAlbums { self = .chooseAlbums }
        else { self = .backUpNow }
    }
}

struct DashboardView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var account: PhotosAccount
    @EnvironmentObject private var queue: UploadQueue
    @EnvironmentObject private var preferences: BackupPreferences
    @EnvironmentObject private var albums: PhotoAlbumStore
    @EnvironmentObject private var automaticBackup: AutomaticBackupCoordinator

    let onConnect: () -> Void
    let onAccount: () -> Void
    let onBlackScreen: () -> Void
    let onAlbums: () -> Void
    let onActivity: () -> Void
    @State private var showPicker = false
    @State private var showingStopBackupConfirmation = false
    @State private var runOutcome: AutomaticBackupCoordinator.ManualRunOutcome?
    @State private var isStartingManualRun = false

    private var selectedAlbums: [PhotoAlbum] {
        albums.albums.filter { preferences.selectedAlbumIDs.contains($0.id) }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                LazyVStack(spacing: 20) {
                    accountBanner
                    backupHero
                    if let runNote {
                        Label(runNote, systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                    folderSummary
                    if !queue.items.isEmpty { recentActivity }
                    backupTools
                }
                .frame(maxWidth: 640)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            .background(BackupTheme.background)
            .navigationTitle("Photos Backup")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    accountToolbarItem
                }
            }
            .sheet(isPresented: $showPicker) {
                PhotoPicker { sources in enqueue(sources) }.ignoresSafeArea()
            }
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
            .onAppear {
                albums.refreshInBackground()
                refreshBackedUpCounts()
            }
            .onChange(of: preferences.selectedAlbumIDs) { _ in
                runOutcome = nil
                refreshBackedUpCounts()
            }
            .onChange(of: queue.isIdle) { idle in
                // A result describes the queue it was given for. The note for a
                // run that just started arrives alongside this change, so keep it.
                if idle || runOutcome?.isRunning != true { runOutcome = nil }
            }
            .onChange(of: queue.activeAccountScope) { _ in runOutcome = nil }
            .onChange(of: albums.refreshRevision) { _ in refreshBackedUpCounts() }
            .onChange(of: queue.albumProgressRevision) { _ in refreshBackedUpCounts() }
        }
        .navigationViewStyle(.stack)
    }

    /// Photos picked by hand are checked against Google even when the app
    /// remembers them as backed up: picking one is how someone asks "is this
    /// really backed up?", and the hash lookup settles it without re-uploading
    /// anything Google already has.
    private func enqueue(_ sources: [MediaSource]) {
        guard !sources.isEmpty else { return }
        Task { await automaticBackup.enqueueManualSelection(sources) }
    }

    @ViewBuilder private var accountBanner: some View {
        switch account.status {
        case .loading:
            banner(color: .blue, symbol: "hourglass", title: "Checking your account", message: "Just a moment…")
        case .disconnected:
            EmptyView()
        case .connected:
            if let warning = account.persistenceWarning {
                banner(color: .orange, symbol: "key.slash", title: "Sign-in isn’t saved", message: warning)
            }
        case .rejected:
            // The hero says this and carries the button; Settings has the reason.
            EmptyView()
        }
    }

    private var backupHero: some View {
        VStack(alignment: .leading, spacing: 22) {
            storageLink

            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(backupStatus.title)
                        .font(.system(.title2, design: .rounded).weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(backupStatus.detail)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if !dynamicTypeSize.isAccessibilitySize {
                    ZStack {
                        Circle().fill(heroTint.opacity(0.08))
                        if !queue.isIdle && account.status.isUsable {
                            Circle().stroke(heroTint.opacity(0.12), lineWidth: 4)
                            Circle().trim(from: 0, to: heroProgress)
                                .stroke(heroTint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        Image(systemName: heroSymbol)
                            .font(.system(size: 25, weight: .medium))
                            .foregroundStyle(heroTint)
                    }
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                }
            }

            if account.status.isUsable {
                HStack(alignment: .top, spacing: 8) {
                    metric(value: queue.completedSourceCount.formatted(), label: "Backed up")
                    metric(value: queue.activeCount.formatted(), label: "Remaining")
                    metric(value: queue.failedCount.formatted(), label: "Need attention")
                }
                .padding(.vertical, 16)
                .background(BackupTheme.background.opacity(0.7),
                            in: RoundedRectangle(cornerRadius: 16))
            }

            if queue.pauseReason == nil, let reason = queue.admissionStatusReason {
                Label(reason, systemImage: "pause.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if account.status.isUsable, queue.failedCount > 0 { failureLink }

            primaryAction

            if account.status.isUsable {
                VStack(spacing: 0) {
                    // Retrying cannot fix every failure, so one stuck item must
                    // not take away the way to check for new photos.
                    if case .retryFailed = primary, !selectedAlbums.isEmpty {
                        secondaryAction(isStartingManualRun ? "Checking albums…" : "Back Up Now",
                                        symbol: "arrow.up.circle", action: backUpSelectedAlbums)
                            .disabled(isStartingManualRun)
                    }
                    secondaryAction("Choose individual photos", symbol: "photo.badge.plus") { showPicker = true }
                }
                .padding(.top, -14)
            }

            if account.status.isUsable, !queue.isIdle {
                HStack(spacing: 10) {
                    if queue.pauseReason == nil {
                        Button {
                            queue.pauseAfterCurrentUploads()
                        } label: {
                            Label("Pause", systemImage: "pause.circle")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(BackupTheme.blue)
                        .accessibilityHint("Lets uploads in progress finish, then holds the remaining queue")
                    }

                    Button(role: .destructive) {
                        showingStopBackupConfirmation = true
                    } label: {
                        Label("Stop", systemImage: "stop.circle")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }
        }
        .backupCard(padding: 22)
    }

    /// The reason to use the app, stated as the setting it is: whether Google
    /// honours it is up to Google, and the linked page says so.
    private var storageLink: some View {
        NavigationLink { UploadPreferencesView() } label: {
            HStack(spacing: 8) {
                Image(systemName: "cloud")
                Text(DashboardBackupStatus.storageMode(useQuota: preferences.useQuota))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").font(.caption2.weight(.bold))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(BackupTheme.blue)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens storage and quality settings")
        .padding(.vertical, -13)
    }

    @ViewBuilder private var primaryAction: some View {
        switch primary {
        case .connect:
            Button(action: onConnect) {
                Label("Connect Google Photos", systemImage: "person.crop.circle.badge.plus")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(account.status == .loading)
        case .signInAgain:
            Button(action: onConnect) {
                Label("Sign In Again", systemImage: "person.crop.circle.badge.exclamationmark")
            }
            .buttonStyle(PrimaryButtonStyle())
        case .resume:
            Button { queue.resumeBackup() } label: {
                Label("Resume Backup", systemImage: "play.circle")
            }
            .buttonStyle(PrimaryButtonStyle())
        case .retryFailed(let count):
            Button { queue.retryAllFailed() } label: {
                Label("Retry \(DashboardBackupStatus.buttonItems(count))", systemImage: "arrow.clockwise")
            }
            .buttonStyle(PrimaryButtonStyle())
        case .chooseAlbums:
            Button(action: onAlbums) {
                Label("Choose Albums", systemImage: "rectangle.stack.badge.plus")
            }
            .buttonStyle(PrimaryButtonStyle())
        case .backUpNow:
            Button(action: backUpSelectedAlbums) {
                Label(isStartingManualRun ? "Checking albums…" : "Back Up Now",
                      systemImage: "arrow.up.circle")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isStartingManualRun)
        }
    }

    private func secondaryAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(BackupTheme.blue)
    }

    private var failureLink: some View {
        Button(action: onActivity) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                Text("See why \(DashboardBackupStatus.items(queue.failedCount)) failed")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Activity")
        .padding(.vertical, -10)
    }

    private var backupTools: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let health = automaticBackup.health {
                NavigationLink {
                    BackupHealthView(snapshot: health, onScan: {
                        Task { _ = await automaticBackup.backUpSelectedAlbumsNow() }
                    })
                } label: {
                    detailLink(symbol: "checkmark.shield", title: "Backup details",
                               subtitle: health.scope.isLimited ? "Limited Photos access · Review coverage" : "What’s saved and what needs a check")
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 48)
            }
            NavigationLink { BackupSessionHistoryView() } label: {
                detailLink(symbol: "clock.arrow.circlepath", title: "Backup history",
                           subtitle: "A summary of your recent backups")
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 48)
            DisclosureGroup {
                BlackScreenBackupControls(onStart: onBlackScreen)
                    .padding(.top, 12)
            } label: {
                HStack(spacing: 12) {
                    FeatureIcon(symbol: "moon", size: 36)
                    Text("Long backups").font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .frame(minHeight: 44)
            }
            .tint(BackupTheme.blue)
        }
        .backupCard()
    }

    private func detailLink(symbol: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            FeatureIcon(symbol: symbol, size: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var folderSummary: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Your albums").font(.headline)
                Spacer()
                Button("Manage", action: onAlbums)
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
            if selectedAlbums.isEmpty {
                Text("Choose the albums you’d like to keep in Google Photos. You can change your selection anytime.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(Array(selectedAlbums.prefix(4).enumerated()), id: \.element.id) { index, album in
                    if index > 0 { Divider().padding(.leading, 54) }
                    HStack(spacing: 12) {
                        FeatureIcon(symbol: album.symbol, size: 42)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.title).font(.subheadline.weight(.semibold))
                            Text(progressLabel(for: album)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "photo.on.rectangle")
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                if selectedAlbums.count > 4 {
                    Text("+ \(selectedAlbums.count - 4) more albums")
                        .font(.footnote.weight(.semibold)).foregroundStyle(BackupTheme.blue)
                }
            }
        }
        .backupCard()
    }

    private var recentActivity: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Recent uploads").font(.headline)
                Spacer()
                Button("View all", action: onActivity)
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
            }
            ForEach(Array(queue.items.suffix(3).reversed())) { item in
                HStack(spacing: 12) {
                    ActivityThumbnail(source: item.source, symbol: symbol(item.state), tint: tint(item.state))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(item.state.label).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
        .backupCard()
    }

    private var accountToolbarItem: some View {
        Button(action: onAccount) {
            ZStack {
                Circle().fill(account.status.isUsable ? BackupTheme.blue : Color.secondary.opacity(0.18))
                Image(systemName: account.status.isUsable ? "person.fill" : "person.crop.circle.badge.exclamationmark")
                    .font(.caption.weight(.bold)).foregroundStyle(account.status.isUsable ? .white : .secondary)
            }
            .frame(width: 32, height: 32)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(account.status.isUsable ? "Account connected" : "Account not connected")
        .accessibilityHint("Opens account settings")
    }

    private func banner(color: Color, symbol: String, title: String, message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(color).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(14)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func metric(value: String, label: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.system(.title2, design: .rounded).weight(.semibold).monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private var backupStatus: DashboardBackupStatus {
        DashboardBackupStatus(accountUsable: account.status.isUsable, signInRejected: signInRejected,
                              pauseReason: queue.pauseReason,
                              remaining: queue.activeCount, failed: queue.failedCount,
                              completed: queue.completedSourceCount, hasSelectedAlbums: !selectedAlbums.isEmpty)
    }

    private var signInRejected: Bool {
        if case .rejected = account.status { return true }
        return false
    }

    private var primary: DashboardPrimaryAction {
        DashboardPrimaryAction(accountUsable: account.status.isUsable, signInRejected: signInRejected,
                               canResume: queue.canResume, pauseReason: queue.pauseReason,
                               remaining: queue.activeCount, failed: queue.failedCount,
                               hasSelectedAlbums: !selectedAlbums.isEmpty)
    }

    private var hasIdleFailures: Bool { queue.isIdle && queue.failedCount > 0 }

    private var heroProgress: Double {
        queue.isIdle ? 1 : max(queue.overallFraction, 0.04)
    }

    private var heroTint: Color {
        if !account.status.isUsable || queue.pauseReason != nil { return .orange }
        if hasIdleFailures { return .red }
        return BackupTheme.blue
    }

    private var heroSymbol: String {
        if !account.status.isUsable { return "link" }
        if queue.pauseReason != nil { return "pause.fill" }
        if hasIdleFailures { return "exclamationmark" }
        return queue.isIdle ? "cloud" : "arrow.up"
    }

    private func progressLabel(for album: PhotoAlbum) -> String {
        guard let backedUp = albums.backedUpCounts[album.id] else {
            return "\(album.count.formatted()) items"
        }
        return "\(backedUp.formatted()) of \(album.count.formatted()) backed up"
    }

    private func refreshBackedUpCounts() {
        albums.refreshBackedUpCounts(for: preferences.selectedAlbumIDs, queue: queue)
    }

    private func backUpSelectedAlbums() {
        guard !isStartingManualRun else { return }
        isStartingManualRun = true
        runOutcome = nil
        Task {
            let outcome = await automaticBackup.backUpSelectedAlbumsNow()
            isStartingManualRun = false
            runOutcome = outcome
        }
    }

    /// A run in progress is only described while it is really progressing; the
    /// hero explains a pause or a lost sign-in.
    private var runNote: String? {
        guard let runOutcome, account.status.isUsable else { return nil }
        if runOutcome.isRunning, queue.isIdle || queue.pauseReason != nil { return nil }
        return Self.message(for: runOutcome)
    }

    static func message(for outcome: AutomaticBackupCoordinator.ManualRunOutcome) -> String {
        switch outcome {
        case .noLibraryAccess: return "Allow photo access in Settings to back up your albums."
        case .noAlbumsSelected: return "Choose albums in the Albums tab first."
        case .nothingMatches: return "No photos or videos match your selected albums and backup settings."
        case .allBackedUp: return "Everything selected for backup is already backed up."
        case .partlyChecked: return "Nothing new to add, but some photos couldn’t be checked. Try again in a moment."
        case .unfinished(let standing):
            var parts = ["Nothing new to add."]
            if standing.waiting > 0 { parts.append("Photos already in the queue are still waiting to back up.") }
            if standing.failed > 0 { parts.append("Some items failed. Retry them to finish your backup.") }
            if standing.cancelled > 0 { parts.append("Items you cancelled aren’t backed up. You can retry them in Activity.") }
            return parts.joined(separator: " ")
        case .started(let count): return "Backing up \(DashboardBackupStatus.items(count)). Watch progress in Activity."
        case .rechecking(let count): return "Re-checking \(DashboardBackupStatus.items(count)) against Google Photos."
        }
    }

    private var stopBackupMessage: String {
        if preferences.automaticBackup {
            return "Uploads in progress will be cancelled, the queue will be cleared, and Automatic Backup will be turned off. Photos already backed up are not affected."
        }
        return "Uploads in progress will be cancelled and the queue will be cleared. Photos already backed up are not affected."
    }

    private func stopBackup() {
        runOutcome = nil
        preferences.automaticBackup = false
        queue.cancelAll()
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
