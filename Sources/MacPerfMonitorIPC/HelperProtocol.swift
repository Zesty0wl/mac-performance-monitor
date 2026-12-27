import Foundation
import MacPerfMonitorCore

/// Stable identifiers shared by the app and the privileged helper. Centralised
/// here so the LaunchDaemon plist, the Mach service, the SMAppService
/// registration, and the code-signing checks can never drift apart. The values
/// are compiled in (`AppIdentity`).
public enum HelperConstants {
    /// Reverse-DNS label used for the LaunchDaemon, its Mach service name, and
    /// (with the `.plist` suffix) the SMAppService registration plist.
    public static let machServiceName = AppIdentity.helperIdentifier

    /// File name of the LaunchDaemon property list bundled under
    /// `Contents/Library/LaunchDaemons/`, passed to `SMAppService.daemon`.
    public static let daemonPlistName = AppIdentity.helperPlistName

    /// Bundle identifier of the app, pinned by the helper when it validates a
    /// connecting client.
    public static let appBundleIdentifier = AppIdentity.bundleIdentifier

    /// The only signals the root helper will deliver: quit, force quit,
    /// suspend and resume.
    public static let allowedSignals: Set<Int32> = [SIGTERM, SIGKILL, SIGSTOP, SIGCONT]

    /// The `nice` values the root helper will set, the full range
    /// `setpriority` accepts.
    public static let niceRange: ClosedRange<Int32> = -20...20

    /// Build the code-signing requirement used to pin the *peer* of an XPC
    /// connection. The peer must carry the given code `identifier`, be anchored
    /// to Apple (`anchor apple generic`), and belong to the **same Apple
    /// Developer team as this running process** — the team is read from our own
    /// signature at runtime (`ownTeamIdentifier`) rather than hardcoded, so a
    /// clone signed with any developer's certificate works unchanged. The app
    /// and helper are always co-signed, so their teams match.
    ///
    /// Returns nil when the running code has no team identifier — an ad-hoc or
    /// unsigned local build. The app then connects to its helper unpinned; the
    /// root helper never does, see `clientRequirement(appBundle:)`.
    public static func peerRequirement(forIdentifier identifier: String) -> String? {
        guard let team = ownTeamIdentifier() else { return nil }
        return "identifier \"\(identifier)\" and anchor apple generic "
            + "and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// The requirement the root helper puts on every client. Never nil: an
    /// unpinned root listener would serve any local process.
    ///
    /// A signed build pins the app's identifier and team. An ad-hoc build has
    /// no team, and its identifier proves nothing (any ad-hoc binary can claim
    /// one), so it pins the exact code of the app it shipped in: the cdhash of
    /// `appBundle`'s executable, read when the helper starts. If even that
    /// cannot be read, `never` rejects everyone.
    public static func clientRequirement(appBundle: URL) -> String {
        if let pinned = peerRequirement(forIdentifier: appBundleIdentifier) { return pinned }
        guard let hash = codeDirectoryHash(ofCodeAt: appBundle) else { return "never" }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return "identifier \"\(appBundleIdentifier)\" and cdhash H\"\(hex)\""
    }
}

/// The XPC interface the root helper exposes to the app. It is deliberately
/// small and every connection is pinned to the genuine app's code signature
/// (`peerRequirement(forIdentifier:)`) before any request is served, so no other
/// process can drive the root daemon.
///
/// Most methods only *read* process data. The two mutating methods are tightly
/// constrained. `terminateProcess` accepts only the four signals behind the
/// app's Quit, Force Quit, Suspend and Resume commands
/// (`HelperConstants.allowedSignals`), refuses pid <= 1, signals exactly one
/// process (never a process group), and only the process the user chose
/// (checked by start time), so even though it runs as root it cannot be turned
/// into a general-purpose signal-injection tool. `setProcessPriority` applies
/// the same pid and start-time checks and only changes a `nice` value.
///
/// The pin proves which app is calling, not which user is running it, and the
/// daemon serves every account on the Mac. So terminating, memory tools and
/// descriptor listing act on another user's process only for an administrator
/// (see `HelperCaller`); a standard account can still use them on its own
/// processes.
///
/// `runMemoryTool` lets the caller pick only *which* of a fixed set of
/// Apple-signed tools to run (by enum raw value), never the path or arguments,
/// and the sole variable — the PID — is validated and passed as its own
/// argument with no shell, so it cannot be turned into arbitrary code execution.
/// `readANEPower` uses a fixed powermetrics command with no caller arguments.
/// Each client holds a short lease; the shared subprocess stops when leases end.
///
/// PIDs are boxed as `NSNumber` for the Objective-C XPC bridge, and reads reply
/// with JSON-encoded value types (`[RawProcessRead]`, `[OpenFileDescriptor]`,
/// both encoded in `MacPerfMonitorCore`) so the custom types never need
/// NSSecureCoding plumbing.
@objc public protocol MacPerfMonitorHelperProtocol {
    /// Read whatever root can for the given PIDs, replying with JSON-encoded
    /// `[RawProcessRead]`, or `nil` if encoding failed.
    func readProcesses(_ pids: [NSNumber], reply: @escaping (Data?) -> Void)

    /// List a process's open file descriptors as root, replying with
    /// JSON-encoded `[OpenFileDescriptor]` (possibly empty), or `nil` if
    /// encoding failed. Lets the app inspect descriptors for system and
    /// other-user processes the unprivileged reader cannot see.
    func listFileDescriptors(_ pid: NSNumber, reply: @escaping (Data?) -> Void)

    /// List a process's threads as root, replying with JSON-encoded
    /// `[ThreadSnapshot]`, or `nil` when the process is gone, the caller may
    /// not inspect it, or encoding failed. Read with libproc, so no task port
    /// is taken. Lets the app show threads for system and other-user processes.
    func listThreads(_ pid: NSNumber, reply: @escaping (Data?) -> Void)

    /// List the files mapped into a process's memory (its executable and the
    /// libraries it loaded) as root, replying with JSON-encoded `[MappedFile]`,
    /// or `nil` when the process is gone, the caller may not inspect it, or
    /// encoding failed. Read with libproc, so no task port is taken.
    func listMappedFiles(_ pid: NSNumber, reply: @escaping (Data?) -> Void)

    /// Send a signal to a process as root. `signal` must be one of
    /// `HelperConstants.allowedSignals` (`SIGTERM`, `SIGKILL`, `SIGSTOP`,
    /// `SIGCONT`); any other value, or pid <= 1, is rejected.
    /// `startedAt` is the process's start time (seconds since 1970) when the
    /// user chose it: if the pid now belongs to a different process, nothing is
    /// signalled and the reply is `ESRCH`. The reply is `0` on success or the
    /// POSIX `errno`. Lets the app quit, force-quit, suspend and resume system
    /// and other-user processes the user cannot signal directly. A helper from
    /// before suspend and resume existed replies `EINVAL` to those two.
    func terminateProcess(
        _ pid: NSNumber, startedAt: NSNumber, signal: NSNumber, reply: @escaping (Int32) -> Void)

    /// Set a process's `nice` value as root. `nice` must lie within
    /// `HelperConstants.niceRange`; pid <= 1 is rejected, and `startedAt` is
    /// checked exactly as in `terminateProcess`. The reply is `0` on success or
    /// the POSIX `errno`. Only root may raise a priority (lower a nice value),
    /// or change the priority of another user's process.
    func setProcessPriority(
        _ pid: NSNumber, startedAt: NSNumber, nice: NSNumber, reply: @escaping (Int32) -> Void)

    /// Run one of the allow-listed Apple memory tools (`footprint`, `heap`,
    /// `leaks`) against a PID as root, replying with its combined stdout/stderr
    /// as UTF-8 `Data`, or `nil` on failure. `tool` is a `MemoryInspection.Tool`
    /// raw value; the helper rejects any value outside that enum and any pid <= 1,
    /// then runs only the fixed absolute binary path that enum maps to — it never
    /// trusts a caller-supplied command string. Lets the app's memory inspector
    /// examine system and other-user processes it cannot read unprivileged
    /// (the tools carry the `com.apple.system-task-ports` entitlement, so as root
    /// they can attach where a direct read is denied).
    func runMemoryTool(_ tool: NSNumber, pid: NSNumber, reply: @escaping (Data?) -> Void)

    func readANEPower(reply: @escaping @Sendable (Data?) -> Void)
    func stopANEPower(reply: @escaping () -> Void)

    /// Liveness and version probe.
    func ping(reply: @escaping (String) -> Void)

    /// Ask the root daemon to exit so an app update can replace its binary
    /// cleanly. Sparkle (and `install.sh`) only know about the app bundle, not
    /// this LaunchDaemon, so the app calls this just before an update installs —
    /// mirroring the pkg installer's `preinstall`. The reply is sent immediately
    /// before the daemon exits; the new helper binary is demand-launched on the
    /// next connection. The SMAppService registration and the user's approval are
    /// untouched.
    func terminateForUpdate(reply: @escaping () -> Void)
}
