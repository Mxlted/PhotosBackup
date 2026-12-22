import XCTest
@testable import PhotosBackup

final class OnboardingFlowTests: XCTestCase {
    func testStepsRunInOrderAndTheCheckIsPartOfConnecting() {
        XCTAssertEqual(OnboardingStep.welcome.next, .connect)
        XCTAssertEqual(OnboardingStep.connect.next, .photos, "only a fresh sign-in shows the check")
        XCTAssertEqual(OnboardingStep.verify.next, .photos)
        XCTAssertEqual(OnboardingStep.done.next, .done)
        XCTAssertEqual(OnboardingStep.allCases.map(\.position), [1, 2, 2, 3, 4, 5, 6])
        XCTAssertEqual(OnboardingStep.count, 6)
    }

    func testBackNeverReturnsToAFinishedCheck() {
        XCTAssertNil(OnboardingStep.welcome.previous)
        XCTAssertEqual(OnboardingStep.verify.previous, .connect)
        XCTAssertEqual(OnboardingStep.photos.previous, .connect)
        XCTAssertEqual(OnboardingStep.done.previous, .preferences)
    }

    private func connection(checking: Bool = false, usable: Bool = false, new: Bool = false,
                            master: ProbeStep.State = .pending, photos: ProbeStep.State = .pending,
                            read: ProbeStep.State = .pending) -> OnboardingConnection {
        OnboardingConnection(checking: checking, accountUsable: usable, isNewSignIn: new,
                             masterToken: master, photosToken: photos, readAccess: read)
    }

    func testCheckOffersSignInWheneverThereIsNoAccountToCheck() {
        XCTAssertEqual(connection(), .signInNeeded(failed: false))
        XCTAssertEqual(connection(master: .failed), .signInNeeded(failed: true))
        XCTAssertEqual(connection(master: .passed, photos: .failed), .signInNeeded(failed: true))
        XCTAssertEqual(connection(master: .passed, photos: .skipped, read: .skipped), .signInNeeded(failed: true),
                       "a device-bound token leaves no account behind")
        XCTAssertEqual(connection(usable: true, master: .failed), .signInNeeded(failed: true),
                       "a failed switch must not look like the new account connected")
    }

    func testANewSignInIsConnectedOnlyAfterItsReadCheck() {
        XCTAssertEqual(connection(checking: true, usable: true), .checking, "the previous account must not show through")
        XCTAssertEqual(connection(usable: true, new: true, master: .passed, photos: .passed, read: .passed), .connected)
        XCTAssertEqual(connection(usable: true, new: true, master: .passed, photos: .passed, read: .failed), .unconfirmed)
        XCTAssertEqual(connection(usable: true), .connected, "a restored account has no exchange to wait for")
    }

    func testSetupOnlyClaimsToBeReadyWhenABackupCanStart() {
        func readiness(_ usable: Bool, _ photos: Bool, _ albums: Int) -> OnboardingReadiness {
            OnboardingReadiness(accountUsable: usable, canReadPhotos: photos, albumCount: albums)
        }
        XCTAssertEqual(readiness(false, true, 2), .needsAccount)
        XCTAssertEqual(readiness(true, false, 2), .needsPhotoAccess)
        XCTAssertEqual(readiness(true, true, 0), .needsAlbums)
        XCTAssertEqual(readiness(true, true, 1), .ready)
    }

    func testStorageLineDescribesTheSetting() {
        XCTAssertEqual(DashboardBackupStatus.storageMode(useQuota: false), "Set not to use Google storage")
        XCTAssertEqual(DashboardBackupStatus.storageMode(useQuota: true), "Set to use Google storage")
    }
}
