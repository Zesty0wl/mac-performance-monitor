// SPDX-License-Identifier: MIT
import XCTest

@testable import MacPerfMonitorIPC

final class HelperRegistrationPolicyTests: XCTestCase {
    private let developerID = "8352865GK4"
    private let appleDevelopment = "FA7B38WA5T"

    /// 2026-11-24 16:17: an Apple Development build replaced the Developer ID
    /// release whose registration launchd still held. The app must register
    /// again so the launch constraint names the new team.
    func testReregistersWhenTheSigningTeamChanged() {
        for status: HelperRegistrationPolicy.Status in [.enabled, .requiresApproval] {
            XCTAssertEqual(
                HelperRegistrationPolicy.onRefresh(
                    wantsHelper: true, status: status, registeredTeam: developerID,
                    currentTeam: appleDevelopment),
                .reregister, "\(status)")
        }
    }

    func testLeavesAMatchingOrUnknownRegistrationAlone() {
        // Same team: an in-place update needs no registration (see HelperManager).
        XCTAssertEqual(
            HelperRegistrationPolicy.onRefresh(
                wantsHelper: true, status: .enabled, registeredTeam: developerID,
                currentTeam: developerID),
            .none)
        // Registered before the team was recorded: nothing to compare against;
        // failed recoveries catch a stale job instead.
        XCTAssertEqual(
            HelperRegistrationPolicy.onRefresh(
                wantsHelper: true, status: .enabled, registeredTeam: nil,
                currentTeam: appleDevelopment),
            .none)
    }

    func testRegistersADroppedRegistration() {
        for status: HelperRegistrationPolicy.Status in [.notRegistered, .notFound] {
            XCTAssertEqual(
                HelperRegistrationPolicy.onRefresh(
                    wantsHelper: true, status: status, registeredTeam: developerID,
                    currentTeam: appleDevelopment),
                .register)
        }
    }

    func testDoesNothingWhenFullCoverageIsOff() {
        for status: HelperRegistrationPolicy.Status in [
            .notRegistered, .enabled, .requiresApproval, .notFound, .unknown,
        ] {
            XCTAssertEqual(
                HelperRegistrationPolicy.onRefresh(
                    wantsHelper: false, status: status, registeredTeam: developerID,
                    currentTeam: appleDevelopment),
                .none)
        }
    }

    func testReregistersAfterFailedRecoveriesOncePerBuildAndTeam() {
        let key = HelperRegistrationPolicy.attemptKey(build: "316.3", team: appleDevelopment)
        XCTAssertEqual(key, "316.3|FA7B38WA5T")
        XCTAssertFalse(
            HelperRegistrationPolicy.reregisterAfterFailedRecoveries(
                1, currentTeam: appleDevelopment, attemptKey: key, lastAttemptKey: nil))
        XCTAssertTrue(
            HelperRegistrationPolicy.reregisterAfterFailedRecoveries(
                2, currentTeam: appleDevelopment, attemptKey: key, lastAttemptKey: nil))
        // Already tried for this build and team: never loop.
        XCTAssertFalse(
            HelperRegistrationPolicy.reregisterAfterFailedRecoveries(
                5, currentTeam: appleDevelopment, attemptKey: key, lastAttemptKey: key))
        // A new build may try once more.
        XCTAssertTrue(
            HelperRegistrationPolicy.reregisterAfterFailedRecoveries(
                2, currentTeam: appleDevelopment,
                attemptKey: HelperRegistrationPolicy.attemptKey(
                    build: "317", team: appleDevelopment),
                lastAttemptKey: key))
        XCTAssertEqual(HelperRegistrationPolicy.attemptKey(build: "1", team: nil), "1|-")
    }

    /// An ad-hoc development build never takes over the installed app's
    /// registration by itself; Repair can still do it on request.
    func testAnAdHocBuildNeverReregistersByItself() {
        XCTAssertEqual(
            HelperRegistrationPolicy.onRefresh(
                wantsHelper: true, status: .enabled, registeredTeam: developerID,
                currentTeam: nil),
            .none)
        XCTAssertFalse(
            HelperRegistrationPolicy.reregisterAfterFailedRecoveries(
                9, currentTeam: nil, attemptKey: "1|-", lastAttemptKey: nil))
        // A dropped registration is still restored, as before.
        XCTAssertEqual(
            HelperRegistrationPolicy.onRefresh(
                wantsHelper: true, status: .notRegistered, registeredTeam: developerID,
                currentTeam: nil),
            .register)
    }
}
