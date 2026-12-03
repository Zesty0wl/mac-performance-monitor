// SPDX-License-Identifier: MIT
import Foundation

/// A stretch of process scans in which full coverage was wanted but no process
/// was read through the privileged helper.
public struct CoverageGap: Sendable, Equatable, Codable {
    public enum Reason: String, Sendable, Codable {
        /// Registered and approved, or meant to be, yet the helper reads nothing.
        case notResponding
        /// macOS is holding the helper until the user approves it in System
        /// Settings.
        case awaitingApproval
    }

    public var since: Date
    public var reason: Reason

    public init(since: Date, reason: Reason) {
        self.since = since
        self.reason = reason
    }

    /// How long a gap lasts before it is raised as an alert: long enough for
    /// the app's own recovery (reconnect, then re-register) to have run.
    public static let alertAfter: TimeInterval = 600
}

/// Notices when the user has turned on full coverage but the root helper is
/// not reading anything, so the app silently records only the user's own
/// processes.
///
/// That is how fseventsd's leak went unseen for a week: on 2026-11-24 at 16:17
/// the installed app was replaced by a build signed by a different team, launchd
/// refused to start the helper the old build had registered (its launch
/// constraint named the old team), and the history went on filling with the
/// user's processes as if nothing had changed. See "Lost Coverage" in
/// docs/adaptive-alerts.md.
public struct HelperCoverageWatch: Sendable {
    public private(set) var gap: CoverageGap?

    public init() {}

    /// Fold in one process scan. `helperReads` counts the processes the scan
    /// read through the helper; `unreadable` those it could read neither
    /// directly nor through the helper.
    public mutating func update(
        now: Date, wanted: Bool, awaitingApproval: Bool, helperReads: Int, unreadable: Int
    ) {
        // Nothing to cover, or the helper answered: coverage is working.
        guard wanted, unreadable > 0, helperReads == 0 else {
            gap = nil
            return
        }
        let reason: CoverageGap.Reason = awaitingApproval ? .awaitingApproval : .notResponding
        if gap == nil {
            gap = CoverageGap(since: now, reason: reason)
        } else {
            gap?.reason = reason
        }
    }

    public mutating func reset() { gap = nil }
}

/// What the latest process scan says about full coverage, for the app's
/// helper management and its coverage line.
public struct HelperCoverageReport: Sendable, Equatable {
    /// Set while full coverage is wanted but the helper reads nothing.
    public var gap: CoverageGap?
    /// Whether the latest scan read at least one process through the helper.
    public var helperAnswered: Bool

    public init(gap: CoverageGap? = nil, helperAnswered: Bool = false) {
        self.gap = gap
        self.helperAnswered = helperAnswered
    }
}
