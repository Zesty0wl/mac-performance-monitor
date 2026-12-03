// SPDX-License-Identifier: MIT
import Foundation

/// When the app registers, or registers again, the privileged helper's launchd
/// job. Pure, so the rules are tested without ServiceManagement; `HelperManager`
/// applies them.
///
/// Registering is not free: on macOS 26 and 27 every `SMAppService.register()`
/// mints a new Background Task Management generation, and piling those up made
/// RunningBoard launch duplicate copies of the app. So the app registers only
/// when it must. A changed signing team is one such time. The helper's
/// LaunchDaemon plist carries a launch constraint naming the team the helper
/// was signed by, and launchd keeps the constraint from the registration, not
/// from the bundle on disk. When a build signed by another team replaces the
/// app, launchd refuses to start the new helper (posix_spawn fails with ESRCH,
/// "Could not find and/or execute program", exit 78, retried every ten
/// seconds) until the job is registered again. That happened on 2026-11-24 at
/// 16:17, when a local Apple Development build replaced the Developer ID
/// release, and system processes went unrecorded for a week.
public enum HelperRegistrationPolicy {
    /// `SMAppService.Status`, without importing ServiceManagement.
    public enum Status: Sendable, Equatable {
        case notRegistered
        case enabled
        case requiresApproval
        case notFound
        case unknown
    }

    public enum Action: Sendable, Equatable {
        case none
        /// Register a dropped registration (a reinstall replaced the bundle).
        case register
        /// Unregister and register again, so launchd's job and its launch
        /// constraint follow the running build.
        case reregister
    }

    /// What to do when the app reads the helper's status (launch, activation,
    /// after the user changes the setting).
    ///
    /// - Parameters:
    ///   - registeredTeam: the signing team of the build that last registered
    ///     the helper, or nil when unknown (a registration made before the app
    ///     recorded it).
    ///   - currentTeam: the running app's signing team, nil for an ad-hoc build.
    ///     An ad-hoc build never takes over another build's registration by
    ///     itself: its helper carries no launch constraint, and a development
    ///     build and the installed app would otherwise trade the registration
    ///     back and forth. Repair still does it on request.
    public static func onRefresh(
        wantsHelper: Bool, status: Status, registeredTeam: String?, currentTeam: String?
    ) -> Action {
        guard wantsHelper else { return .none }
        switch status {
        case .notRegistered, .notFound:
            return .register
        case .enabled, .requiresApproval:
            if let registeredTeam, let currentTeam, registeredTeam != currentTeam {
                return .reregister
            }
            return .none
        case .unknown:
            return .none
        }
    }

    /// How many recoveries (stop the helper, reconnect) may fail before the
    /// app registers the helper again.
    public static let recoveriesBeforeReregistering = 2

    /// Whether to register again after recoveries kept failing while the
    /// registration reads as enabled. This catches the same stale launchd job
    /// when the registering team was not recorded. At most once per build and
    /// team, so a helper that cannot work never loops through registrations;
    /// the user is told instead (`CoverageGap`) and can repair it by hand.
    /// Signed builds only, as in `onRefresh`.
    public static func reregisterAfterFailedRecoveries(
        _ failedRecoveries: Int, currentTeam: String?, attemptKey: String,
        lastAttemptKey: String?
    ) -> Bool {
        currentTeam != nil && failedRecoveries >= recoveriesBeforeReregistering
            && attemptKey != lastAttemptKey
    }

    /// The key that limits `reregisterAfterFailedRecoveries` to once per build
    /// and signing team.
    public static func attemptKey(build: String, team: String?) -> String {
        "\(build)|\(team ?? "-")"
    }
}
