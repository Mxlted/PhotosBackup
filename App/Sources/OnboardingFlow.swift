import Foundation

/// The order of setup. Pages are only reached through these moves, so sign-in
/// cannot be passed without either an account or a deliberate "Connect later".
enum OnboardingStep: Int, CaseIterable {
    case welcome, connect, verify, photos, albums, preferences, done

    /// Checking a new sign-in is the second half of connecting, not its own step.
    var position: Int { rawValue < OnboardingStep.verify.rawValue ? rawValue + 1 : rawValue }
    static let count = OnboardingStep.done.position

    var next: OnboardingStep {
        switch self {
        case .connect, .verify: return .photos
        default: return OnboardingStep(rawValue: rawValue + 1) ?? .done
        }
    }

    /// Nil on the first page. The check is only shown straight after a sign-in,
    /// so going back skips it.
    var previous: OnboardingStep? {
        switch self {
        case .verify, .photos: return .connect
        default: return OnboardingStep(rawValue: rawValue - 1)
        }
    }
}

/// What the check page knows about a sign-in. Every case has an action that
/// can change it; none leaves a button with nothing to do.
enum OnboardingConnection: Equatable {
    case checking
    case connected
    /// The account was accepted but its first request did not get through.
    case unconfirmed
    /// There is no account to check, so only signing in can help.
    case signInNeeded(failed: Bool)

    init(checking: Bool, accountUsable: Bool, isNewSignIn: Bool,
         masterToken: ProbeStep.State?, photosToken: ProbeStep.State?, readAccess: ProbeStep.State?) {
        if checking { self = .checking }
        // A skipped Photos token is a device-bound one, which cannot be used.
        else if masterToken == .failed || photosToken == .failed || photosToken == .skipped { self = .signInNeeded(failed: true) }
        else if !accountUsable { self = .signInNeeded(failed: false) }
        // A restored account has no exchange result; restoring it is enough here
        // and Settings still offers a check.
        else if !isNewSignIn || readAccess == .passed { self = .connected }
        else { self = .unconfirmed }
    }
}

/// What still has to happen before anything is backed up.
enum OnboardingReadiness: Equatable {
    case needsAccount, needsPhotoAccess, needsAlbums, ready

    init(accountUsable: Bool, canReadPhotos: Bool, albumCount: Int) {
        if !accountUsable { self = .needsAccount }
        else if !canReadPhotos { self = .needsPhotoAccess }
        else if albumCount == 0 { self = .needsAlbums }
        else { self = .ready }
    }
}
