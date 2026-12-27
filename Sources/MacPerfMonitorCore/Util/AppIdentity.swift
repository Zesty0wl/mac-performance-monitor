// SPDX-License-Identifier: MIT
import CMacPerfMonitor
import Foundation

/// Which build of the app this is: the official one, or somebody's own build
/// with its own bundle identifier (see "Your own build" in CONTRIBUTING.md).
///
/// Everything two builds on one Mac must not share is named from here: the
/// privileged helper, the recorded history and the caches. The identifiers are
/// compiled in and cannot change at run time.
public enum AppIdentity {
    /// The bundle identifier of the official releases.
    public static let officialBundleIdentifier = "uk.co.bzwrd.macperfmonitor"

    public static let bundleIdentifier = String(cString: cmacperfmonitor_app_id())

    /// The helper's launchd label, Mach service name and code identifier.
    public static let helperIdentifier = String(cString: cmacperfmonitor_helper_id())

    public static let helperPlistName = String(cString: cmacperfmonitor_helper_plist())

    public static let isOfficial = bundleIdentifier == officialBundleIdentifier

    /// The folder in Application Support that holds the recorded history.
    public static let supportDirectoryName = supportDirectoryName(for: bundleIdentifier)

    /// The official build keeps the name it has always used; any other build
    /// gets its own, so two builds never write to one database.
    static func supportDirectoryName(for bundleIdentifier: String) -> String {
        bundleIdentifier == officialBundleIdentifier ? "MacPerformanceMonitor" : bundleIdentifier
    }
}
