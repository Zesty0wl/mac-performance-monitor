// SPDX-License-Identifier: MIT
import XCTest

@testable import MacPerfMonitorCore
@testable import MacPerfMonitorIPC

final class AppIdentityTests: XCTestCase {
    /// Installed helpers are registered and approved under these exact names, and
    /// the history lives in this folder. Changing one strands every user.
    func testOfficialBuildKeepsItsNames() throws {
        try XCTSkipUnless(AppIdentity.isOfficial, "built with its own bundle identifier")
        XCTAssertEqual(HelperConstants.appBundleIdentifier, "uk.co.bzwrd.macperfmonitor")
        XCTAssertEqual(HelperConstants.machServiceName, "uk.co.bzwrd.macperfmonitor.helper")
        XCTAssertEqual(HelperConstants.daemonPlistName, "uk.co.bzwrd.macperfmonitor.helper.plist")
        XCTAssertEqual(AppIdentity.supportDirectoryName, "MacPerformanceMonitor")
    }

    func testHelperNamesFollowTheBundleIdentifier() {
        let id = AppIdentity.bundleIdentifier
        XCTAssertEqual(HelperConstants.appBundleIdentifier, id)
        XCTAssertEqual(HelperConstants.machServiceName, id + ".helper")
        XCTAssertEqual(HelperConstants.daemonPlistName, id + ".helper.plist")
    }

    func testAnotherBuildKeepsItsHistoryApart() {
        XCTAssertEqual(
            AppIdentity.supportDirectoryName(for: "com.example.macperfmonitor"),
            "com.example.macperfmonitor")
    }
}
