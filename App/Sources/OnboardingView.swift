import Photos
import SwiftUI
import UIKit

struct OnboardingView: View {
    @EnvironmentObject private var account: PhotosAccount
    @EnvironmentObject private var log: ProbeLog
    @EnvironmentObject private var probe: AccountConnector
    @EnvironmentObject private var preferences: BackupPreferences
    @EnvironmentObject private var albums: PhotoAlbumStore
    @Environment(\.openURL) private var openURL

    @State private var step = OnboardingStep.welcome
    @State private var appeared = false
    @State private var showingConnect = false
    /// Covers the moment between the sign-in window closing and the exchange
    /// starting, when the previous account's state is still showing.
    @State private var checkingSignIn = false

    private let gpmcURL = URL(string: "https://github.com/xob0t/gpmc")!

    var body: some View {
        ZStack {
            BackupTheme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                ZStack {
                    switch step {
                    case .welcome: welcome
                    case .connect: connectAccount
                    case .verify: connectionCheck
                    case .photos: permission
                    case .albums: chooseFolders
                    case .preferences: connectionPreference
                    case .done: complete
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .tint(BackupTheme.blue)
        .fullScreenCover(isPresented: $showingConnect) {
            AccountConnectView(
                onCaptured: { token in
                    showingConnect = false
                    checkSignIn { await probe.ingestWebToken(token) }
                },
                onCancel: { showingConnect = false }
            )
        }
        .onAppear {
            guard !appeared else { return }
            appeared = true
            albums.refreshInBackground()
        }
        .onChange(of: step) { _ in
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }

    private var topBar: some View {
        VStack(spacing: 12) {
            HStack {
                Button { if let previous = step.previous { go(to: previous) } } label: {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .disabled(step.previous == nil)
                .opacity(step.previous == nil ? 0 : 1)
                .accessibilityLabel("Back")
                Spacer()
                Text("Set up Photos Backup")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(step.position) of \(OnboardingStep.count)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44)
            }
            ProgressView(value: Double(step.position), total: Double(OnboardingStep.count))
                .tint(BackupTheme.blue)
                .accessibilityLabel("Setup progress")
                .accessibilityValue("Step \(step.position) of \(OnboardingStep.count)")
        }
        // Stays in view while the page scrolls, so like a navigation bar it
        // stops growing before it crowds the page out.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, 24)
        .padding(.top, 4)
    }

    private var welcome: some View {
        onboardingPage(
            artwork: AnyView(
                ZStack {
                    Circle().fill(BackupTheme.blue.opacity(0.05)).frame(width: 204, height: 204)
                    Circle().fill(BackupTheme.blue.opacity(0.07)).frame(width: 156, height: 156)
                    AppMark(size: 96)
                }
            ),
            eyebrow: "Welcome",
            title: "Back up without using Google storage",
            message: "Photos Backup copies the albums you choose to Google Photos. By default, uploads are sent so they don’t count against your Google storage.",
            primaryTitle: "Get started",
            primaryAction: next,
            notice: "This is unofficial. Google may change how storage is counted, or interrupt access, at any time.",
            credit: "Built with GPMC by xob0t"
        )
    }

    private var permission: some View {
        onboardingPage(
            artwork: AnyView(
                ZStack {
                    Circle().fill(BackupTheme.blue.opacity(0.07)).frame(width: 196, height: 196)
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 78, weight: .medium))
                        .foregroundStyle(BackupTheme.blue)
                }
            ),
            eyebrow: "Photo access",
            title: photoAccessDenied ? "Photo access is off" : "Your library, your choice",
            message: photoAccessDenied
                ? "Photos Backup can’t see your albums. Turn on Photos access in Settings, or continue and do it later."
                : "Allow photo access to choose albums and individual photos. Only the items you choose to back up are sent to Google Photos.",
            primaryTitle: permissionButtonTitle,
            primaryAction: {
                Task {
                    if albums.authorization == .notDetermined {
                        await albums.requestAccess()
                        if albums.canRead { next() }
                    } else if albums.canRead {
                        next()
                    } else {
                        openAppSettings()
                    }
                }
            },
            secondaryTitle: photoAccessDenied ? "Continue without access" : nil,
            secondaryAction: next
        )
        .onAppear { albums.refreshInBackground() }
    }

    private var connectAccount: some View {
        onboardingPage(
            artwork: AnyView(
                ZStack {
                    Circle().fill(BackupTheme.blue.opacity(0.07)).frame(width: 196, height: 196)
                    Image(systemName: "person.badge.key.fill")
                        .font(.system(size: 74, weight: .medium))
                        .foregroundStyle(BackupTheme.blue)
                }
            ),
            eyebrow: "Your Google account",
            title: account.status.isUsable ? "You’re connected" : "Sign in with Google",
            message: account.status.isUsable
                ? "Backups will go to \(connectedAccountName)."
                : "Choose the Google account where your backups will live. Sign in in the next window, then tap I agree.",
            primaryTitle: account.status.isUsable ? "Continue" : "Connect Google account",
            primaryAction: { if account.status.isUsable { next() } else { showingConnect = true } },
            secondaryTitle: account.status.isUsable ? "Use a different account" : "Connect later",
            secondaryAction: { if account.status.isUsable { showingConnect = true } else { next() } }
        )
    }

    /// Google sometimes leaves the address out, which is stored as "unknown".
    private var connectedAccountName: String {
        guard let email = account.status.email, email.contains("@") else { return "your Google account" }
        return email
    }

    private var connectionCheck: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 28)
                    ZStack {
                        Circle().fill(connectionTint.opacity(0.07)).frame(width: 196, height: 196)
                        Circle().stroke(connectionTint.opacity(0.18), lineWidth: 8).frame(width: 154, height: 154)
                        if connection == .checking {
                            ProgressView().controlSize(.large).tint(connectionTint).scaleEffect(1.35)
                        } else {
                            Image(systemName: connectionSymbol)
                                .font(.system(size: 72, weight: .medium)).foregroundStyle(connectionTint)
                        }
                    }
                    Spacer(minLength: 28)
                    Text(connectionEyebrow).font(.subheadline.weight(.semibold)).foregroundStyle(BackupTheme.blue)
                    Text(connectionTitle).font(.system(.largeTitle, design: .rounded).weight(.semibold)).multilineTextAlignment(.center).padding(.top, 9)
                    Text(connectionMessage).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3).padding(.top, 12)
                    Spacer(minLength: 28)
                    connectionActions
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .hiddenScrollIndicators()
        }
    }

    @ViewBuilder private var connectionActions: some View {
        switch connection {
        case .checking:
            Button("Checking…") {}.buttonStyle(PrimaryButtonStyle()).disabled(true)
        case .connected:
            Button("Continue") { next() }.buttonStyle(PrimaryButtonStyle())
        case .unconfirmed:
            Button("Check again") { checkSignIn { await probe.rerunReadAccess() } }.buttonStyle(PrimaryButtonStyle())
            secondaryButton("Sign in again") { showingConnect = true }
        case .signInNeeded:
            Button("Sign in with Google") { showingConnect = true }.buttonStyle(PrimaryButtonStyle())
            secondaryButton(account.status.isUsable ? "Keep current account" : "Connect later") { next() }
        }
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .padding(.top, 8)
    }

    private var chooseFolders: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 7) {
                    Text("Your albums").font(.subheadline.weight(.semibold)).foregroundStyle(BackupTheme.blue)
                    Text("Choose your albums").font(.system(.largeTitle, design: .rounded).weight(.semibold)).multilineTextAlignment(.center)
                    Text("Pick the albums to back up. You can change these anytime.")
                        .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 20)

                if albums.canRead {
                    LazyVStack(spacing: 10) {
                        ForEach(albums.albums) { album in
                            AlbumSelectionRow(album: album, isSelected: preferences.selectedAlbumIDs.contains(album.id)) {
                                preferences.toggle(albumID: album.id)
                            }
                        }
                        if albums.isLoading {
                            ProgressView("Loading albums…")
                                .padding(.vertical, 24)
                        } else if albums.albums.isEmpty {
                            EmptyState(symbol: "photo.on.rectangle", title: "No albums yet", message: "Add photos to your library, then choose albums from the Albums tab.")
                        }
                    }
                    .padding(20)
                } else {
                    EmptyState(symbol: "photo.badge.exclamationmark", title: "Photo access is off", message: "You can choose albums later after allowing photo access in Settings.")
                }
            }

            VStack(spacing: 10) {
                Button(preferences.selectedAlbumIDs.isEmpty ? "Choose later" : "Continue") { next() }
                    .buttonStyle(PrimaryButtonStyle())
                Text(preferences.selectedAlbumIDs.isEmpty ? "No albums selected" : "\(preferences.selectedAlbumIDs.count) \(preferences.selectedAlbumIDs.count == 1 ? "album" : "albums") selected")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(20)
        }
    }

    private var connectionPreference: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 30)
                    FeatureIcon(symbol: "wifi", size: 76)
                    Text("Back up on your terms")
                        .font(.system(.largeTitle, design: .rounded).weight(.semibold)).multilineTextAlignment(.center).padding(.top, 24)
                    Text("Choose the connection that works for you.")
                        .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 10)

                    VStack(spacing: 12) {
                        ForEach(BackupConnection.allCases) { option in
                            Button { preferences.connection = option } label: {
                                HStack(spacing: 14) {
                                    FeatureIcon(symbol: option == .wifiOnly ? "wifi" : "antenna.radiowaves.left.and.right", size: 44)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(option.title).font(.headline).foregroundStyle(.primary)
                                        Text(option.detail).font(.subheadline).foregroundStyle(.secondary)
                                            .multilineTextAlignment(.leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer()
                                    Image(systemName: preferences.connection == option ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).foregroundStyle(preferences.connection == option ? BackupTheme.blue : .secondary)
                                }
                                .backupCard(padding: 18)
                                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(preferences.connection == option ? BackupTheme.blue.opacity(0.6) : .clear, lineWidth: 1.5))
                            }
                            .buttonStyle(CardButtonStyle())
                            .accessibilityAddTraits(preferences.connection == option ? .isSelected : [])
                        }
                    }
                    .padding(.top, 28)

                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Automatic backup", isOn: $preferences.automaticBackup)
                            .font(.subheadline.weight(.semibold))
                        Text("Checks your selected albums for new photos. iOS controls when backups can run in the background.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .backupCard(padding: 18)
                    .padding(.top, 18)
                    Spacer(minLength: 28)
                    Button("Continue") { next() }.buttonStyle(PrimaryButtonStyle())
                }
                .padding(24)
                .frame(minHeight: geometry.size.height)
            }
            .hiddenScrollIndicators()
        }
    }

    private var complete: some View {
        onboardingPage(
            artwork: AnyView(
                ZStack {
                    Circle().fill(completionTint.opacity(0.08)).frame(width: 196, height: 196)
                    Image(systemName: completionSymbol)
                        .font(.system(size: 80, weight: .medium))
                        .foregroundStyle(completionTint)
                }
            ),
            eyebrow: readiness == .ready ? "All set" : "Almost done",
            title: completionTitle,
            message: completionMessage,
            primaryTitle: "Open Photos Backup",
            primaryAction: finish
        )
    }

    private func onboardingPage(
        artwork: AnyView,
        eyebrow: String,
        title: String,
        message: String,
        primaryTitle: String,
        primaryAction: @escaping () -> Void,
        secondaryTitle: String? = nil,
        secondaryAction: @escaping () -> Void = {},
        notice: String? = nil,
        credit: String? = nil
    ) -> some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 28)
                    artwork
                    Spacer(minLength: 28)
                    Text(eyebrow).font(.subheadline.weight(.semibold)).foregroundStyle(BackupTheme.blue)
                    Text(title).font(.system(.largeTitle, design: .rounded).weight(.semibold)).multilineTextAlignment(.center).padding(.top, 9)
                    Text(message).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3).padding(.top, 12)
                    if let notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(14)
                            .frame(maxWidth: .infinity)
                            .background(BackupTheme.secondaryBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .padding(.top, 20)
                    }
                    Spacer(minLength: 28)
                    Button(primaryTitle, action: primaryAction).buttonStyle(PrimaryButtonStyle())
                    if let secondaryTitle {
                        secondaryButton(secondaryTitle, action: secondaryAction)
                    }
                    if let credit {
                        Link(credit, destination: gpmcURL)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 44)
                            .padding(.top, 4)
                            .accessibilityHint("Opens the GPMC project on GitHub")
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
                .frame(minHeight: geometry.size.height)
            }
            .hiddenScrollIndicators()
        }
    }

    private var permissionButtonTitle: String {
        switch albums.authorization {
        case .authorized, .limited: return "Continue"
        case .denied, .restricted: return "Open Settings"
        default: return "Allow photo access"
        }
    }

    private var photoAccessDenied: Bool {
        albums.authorization == .denied || albums.authorization == .restricted
    }

    private var readiness: OnboardingReadiness {
        OnboardingReadiness(accountUsable: account.status.isUsable, canReadPhotos: albums.canRead,
                            albumCount: preferences.selectedAlbumIDs.count)
    }

    private var completionTint: Color { readiness == .ready ? .green : BackupTheme.blue }

    private var completionSymbol: String {
        switch readiness {
        case .needsAccount: return "person.badge.key.fill"
        case .needsPhotoAccess, .needsAlbums: return "photo.on.rectangle.angled"
        case .ready: return "checkmark.icloud.fill"
        }
    }

    private var completionTitle: String {
        switch readiness {
        case .needsAccount: return "Connect when you’re ready"
        case .needsPhotoAccess: return "Photo access is off"
        case .needsAlbums: return "Choose albums when you’re ready"
        case .ready: return "You’re ready to begin"
        }
    }

    private var completionMessage: String {
        switch readiness {
        case .needsAccount:
            return "Nothing is backed up until you connect your Google account. You can do that from Home."
        case .needsPhotoAccess:
            return "Your Google account is connected. Allow photo access in Settings, then choose albums from the Albums tab."
        case .needsAlbums:
            return "Your Google account is connected, but nothing is selected yet. Choose albums from the Albums tab to back them up."
        case .ready:
            let count = preferences.selectedAlbumIDs.count
            if preferences.automaticBackup {
                return "Your Google account is connected and automatic backup is on for \(count) \(count == 1 ? "album" : "albums")."
            }
            return "Your Google account is connected and \(count) \(count == 1 ? "album is" : "albums are") selected. Start a backup whenever you’re ready."
        }
    }

    private func next() { go(to: step.next) }
    private func go(to destination: OnboardingStep) {
        withAnimation(.easeInOut(duration: 0.25)) { step = destination }
    }
    private func finish() { preferences.completedOnboarding = true }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }

    private var connection: OnboardingConnection {
        OnboardingConnection(checking: checkingSignIn || probe.running, accountUsable: account.status.isUsable,
                             isNewSignIn: probe.lastResult != nil,
                             masterToken: logState(ProbeLog.masterToken), photosToken: logState(ProbeLog.photosToken),
                             readAccess: logState(ProbeLog.readAccess))
    }

    private var connectionTint: Color {
        switch connection {
        case .connected: return .green
        case .unconfirmed, .signInNeeded(failed: true): return .orange
        default: return BackupTheme.blue
        }
    }

    private var connectionSymbol: String {
        switch connection {
        case .connected: return "checkmark.icloud.fill"
        case .unconfirmed, .signInNeeded(failed: true): return "exclamationmark.icloud.fill"
        default: return "iphone.and.arrow.forward"
        }
    }

    private var connectionEyebrow: String {
        switch connection {
        case .checking: return "Connecting to Google Photos"
        case .connected: return "Account connected"
        case .unconfirmed, .signInNeeded(failed: true): return "Connection needs attention"
        case .signInNeeded: return "Your Google account"
        }
    }

    private var connectionTitle: String {
        switch connection {
        case .checking: return "Checking your account…"
        case .connected: return "You’re connected"
        case .unconfirmed: return "Couldn’t check Google Photos"
        case .signInNeeded(let failed): return failed ? "Let’s try that again" : "Finish connecting"
        }
    }

    private var connectionMessage: String {
        switch connection {
        case .checking: return "Making sure your account can connect to Google Photos."
        case .connected: return "Your Google Photos account is ready. Next, choose what you’d like to back up."
        case .unconfirmed: return "You’re signed in, but Google Photos didn’t respond as expected. Check your internet connection, then try again."
        case .signInNeeded(let failed):
            return failed
                ? "We couldn’t finish connecting to Google Photos. Try signing in again, then tap I agree."
                : "Sign in and tap I agree in the next window to finish connecting."
        }
    }

    private func logState(_ id: String) -> ProbeStep.State? {
        log.steps.first(where: { $0.id == id })?.state
    }

    /// Show the check page while `work` runs, then move on if it succeeded.
    private func checkSignIn(_ work: @escaping () async -> Void) {
        checkingSignIn = true
        go(to: .verify)
        Task {
            await work()
            checkingSignIn = false
            guard connection == .connected else { return }
            try? await Task.sleep(nanoseconds: 700_000_000)
            if step == .verify, connection == .connected { next() }
        }
    }
}

struct AlbumSelectionRow: View {
    let album: PhotoAlbum
    let isSelected: Bool
    var backedUpCount: Int? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                FeatureIcon(symbol: album.symbol, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(album.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(isSelected ? BackupTheme.blue : .secondary)
            }
            .backupCard(padding: 16)
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(isSelected ? BackupTheme.blue.opacity(0.55) : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(isSelected ? "Deselect album" : "Select album")
    }

    private var detail: String {
        guard let backedUpCount else { return "\(album.count.formatted()) items" }
        if backedUpCount >= album.count, album.count > 0 { return "All \(album.count.formatted()) backed up" }
        return "\(backedUpCount.formatted()) of \(album.count.formatted()) backed up"
    }
}
