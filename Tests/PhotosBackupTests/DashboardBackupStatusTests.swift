import XCTest
@testable import PhotosBackup

final class DashboardBackupStatusTests: XCTestCase {
    func testPastCompletionsDoNotProveTheCurrentSelectionIsBackedUp() {
        let status = DashboardBackupStatus(accountUsable: true, pauseReason: nil,
                                           remaining: 0, failed: 0, completed: 500, hasSelectedAlbums: true)
        XCTAssertEqual(status.title, "No uploads waiting")
        XCTAssertEqual(status.detail, "No pending uploads. Use Back Up Now to check your selected albums.")
    }

    func testNewSelectionWithoutQueueHistoryDoesNotClaimCompletion() {
        let status = DashboardBackupStatus(accountUsable: true, pauseReason: nil,
                                           remaining: 0, failed: 0, completed: 0, hasSelectedAlbums: true)
        XCTAssertEqual(status.title, "Ready to back up")
        XCTAssertTrue(status.detail.contains("Back Up Now"))
    }

    func testNoSelectionDirectsUserToChooseAlbums() {
        let status = DashboardBackupStatus(accountUsable: true, pauseReason: nil,
                                           remaining: 0, failed: 0, completed: 500, hasSelectedAlbums: false)
        XCTAssertEqual(status.detail, "Choose albums to protect")
    }

    func testAccountPausePendingAndFailureStatesKeepTheirPriority() {
        let disconnected = DashboardBackupStatus(accountUsable: false, pauseReason: "Waiting for Wi-Fi",
                                                 remaining: 2, failed: 1, completed: 500, hasSelectedAlbums: true)
        XCTAssertEqual(disconnected.title, "Connect to back up")
        let paused = DashboardBackupStatus(accountUsable: true, pauseReason: "Waiting for Wi-Fi",
                                           remaining: 2, failed: 1, completed: 500, hasSelectedAlbums: true)
        XCTAssertEqual(paused.title, "Backup paused")
        XCTAssertEqual(paused.detail, "Waiting for Wi-Fi")
        let pending = DashboardBackupStatus(accountUsable: true, pauseReason: nil,
                                            remaining: 2, failed: 1, completed: 500, hasSelectedAlbums: true)
        XCTAssertEqual(pending.title, "Backing up…")
        XCTAssertEqual(pending.detail, "2 items remaining")
        let failed = DashboardBackupStatus(accountUsable: true, pauseReason: nil,
                                           remaining: 0, failed: 1, completed: 500, hasSelectedAlbums: true)
        XCTAssertEqual(failed.title, "Backup needs attention")
    }

    func testCountsReadNaturallyForOneItem() {
        let failed = DashboardBackupStatus(accountUsable: true, pauseReason: nil,
                                           remaining: 0, failed: 1, completed: 0, hasSelectedAlbums: true)
        XCTAssertEqual(failed.detail, "1 item couldn’t be backed up.")
        XCTAssertEqual(DashboardBackupStatus.items(2), "2 items")
    }

    func testRejectedSignInSaysTheQueueContinues() {
        let status = DashboardBackupStatus(accountUsable: false, signInRejected: true, pauseReason: "Refused",
                                           remaining: 36, failed: 0, completed: 6, hasSelectedAlbums: true)
        XCTAssertEqual(status.title, "Sign in again")
        XCTAssertTrue(status.detail.contains("36 items will continue"))
    }

    private func action(usable: Bool = true, rejected: Bool = false, canResume: Bool = false, pause: String? = nil,
                        remaining: Int = 0, failed: Int = 0, albums: Bool = true) -> DashboardPrimaryAction {
        DashboardPrimaryAction(accountUsable: usable, signInRejected: rejected, canResume: canResume,
                               pauseReason: pause, remaining: remaining, failed: failed, hasSelectedAlbums: albums)
    }

    func testPrimaryActionAnswersTheStatusShown() {
        XCTAssertEqual(action(), .backUpNow)
        XCTAssertEqual(action(albums: false), .chooseAlbums)
        XCTAssertEqual(action(usable: false), .connect)
        XCTAssertEqual(action(usable: false, rejected: true, canResume: true, pause: "Refused", remaining: 3), .signInAgain)
        XCTAssertEqual(action(canResume: true, pause: "Out of storage", remaining: 36, failed: 2), .resume)
        XCTAssertEqual(action(failed: 10), .retryFailed(10))
        XCTAssertEqual(action(failed: 10, albums: false), .retryFailed(10), "files added by hand can fail too")
        XCTAssertEqual(action(remaining: 5, failed: 10), .backUpNow, "a run in progress is not a failure state")
        XCTAssertEqual(action(pause: "Waiting for Wi-Fi", remaining: 5), .backUpNow, "a tap cannot bring Wi-Fi back")
    }

    // MARK: - What a run that queued nothing may claim

    private typealias Coordinator = AutomaticBackupCoordinator

    @MainActor func testOnlyACompleteCheckOfAFinishedSelectionClaimsEverythingIsBackedUp() {
        let finished = UploadQueue.SelectionStanding()
        XCTAssertEqual(Coordinator.outcomeWithNothingQueued(hasMatches: true, scanComplete: true, standing: finished), .allBackedUp)
        XCTAssertEqual(Coordinator.outcomeWithNothingQueued(hasMatches: false, scanComplete: true, standing: finished), .nothingMatches)
        XCTAssertEqual(Coordinator.outcomeWithNothingQueued(hasMatches: true, scanComplete: false, standing: finished), .partlyChecked)
        for unfinished in [UploadQueue.SelectionStanding(waiting: 1), .init(failed: 1), .init(cancelled: 1)] {
            let outcome = Coordinator.outcomeWithNothingQueued(hasMatches: true, scanComplete: true, standing: unfinished)
            XCTAssertEqual(outcome, .unfinished(unfinished))
            XCTAssertFalse(DashboardView.message(for: outcome).contains("already backed up"))
        }
    }
}
