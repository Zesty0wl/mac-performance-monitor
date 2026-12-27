import Foundation
import MacPerfMonitorCore
import MacPerfMonitorIPC
import MacPerfMonitorRemote

/// `mpm share`: sets up remote monitoring from Terminal, for a Mac without a
/// screen. It only passes the request to the running app. Deliberately not
/// offered by `mpm mcp`, so an AI agent cannot turn sharing on through it.
let shareUsage = """
    Let paired Macs on the local network view this Mac in Explorer. They can
    only look. Mac Performance Monitor must be running here.

    Usage:
      mpm share on [--allow ADDRESSES]   Start sharing. ADDRESSES is a list such as
                                         192.168.1.0/24,192.168.2.15. Without it, the
                                         current list is kept, or this Mac's own
                                         networks are used the first time.
      mpm share pair                     Print a code to paste into the viewing Mac.
                                         It works once, for ten minutes.
      mpm share status                   Allowed addresses, paired viewers, who is connected
      mpm share remove NAME              Stop a viewer from seeing this Mac
      mpm share off                      Stop sharing. Pairings are kept.
    """

func runShare(_ options: Options) {
    let command: ShareCommand
    switch options.positional.first {
    case "on":
        let list = options.flags["--allow"]?.split(whereSeparator: { $0 == "," || $0 == " " })
        if options.switches.contains("--allow") || list?.isEmpty == true {
            fail("name at least one address after --allow")
        }
        command = .on(allow: list?.map(String.init))
    case "off": command = .off
    case "pair": command = .pair
    case "status": command = .status
    case "remove":
        let name = options.positional.dropFirst().joined(separator: " ")
        guard !name.isEmpty else { fail("name the viewer to remove. See: mpm share status") }
        command = .remove(name: name)
    case nil, "help":
        print(shareUsage)
        return
    case let other?: fail("unknown command: share \(other)\n\n\(shareUsage)")
    }

    let answer: ShareAnswer
    do {
        answer = try ShareControl.send(
            command,
            directory: MacPerfMonitorDatabase.defaultURL().deletingLastPathComponent(),
            requirement: HelperConstants.peerRequirement(
                forIdentifier: AppIdentity.bundleIdentifier))
    } catch ShareControl.Failure.notRunning {
        fail(
            "Mac Performance Monitor is not running for this user, so nothing was changed. Open it, then try again."
        )
    } catch ShareControl.Failure.notTheApp {
        fail(
            "Something other than this copy of Mac Performance Monitor answered, so nothing was sent. Use the mpm inside the running app."
        )
    } catch { fail("the app did not answer. Try again.") }

    switch answer {
    case .refused(let reason): fail(reason)
    case .report(let report):
        if let code = report.code {
            print(
                "On the other Mac: Explorer > Add a Mac, then paste this code. It works once, for ten minutes.\n"
            )
            print(code)
        } else {
            print(describe(report))
        }
    }
}

private func describe(_ report: ShareReport) -> String {
    var lines: [String] = []
    if report.isSharing {
        lines.append(report.port.map { "Sharing: on, port \($0)" } ?? "Sharing: on, not running")
    } else {
        lines.append("Sharing: off")
    }
    if let problem = report.problem { lines.append("Problem: \(problem)") }
    if !report.allowed.isEmpty {
        lines.append("Allowed addresses: \(report.allowed.joined(separator: ", "))")
    }
    lines.append("History: \(report.isRecording ? "recording" : "not recording")")
    if report.viewers.isEmpty {
        lines.append("Paired viewers: none")
    } else {
        lines.append("Paired viewers:")
        for viewer in report.viewers {
            let seen =
                viewer.isConnected
                ? "connected now"
                : viewer.lastSeen.map {
                    "last connected \($0.formatted(date: .abbreviated, time: .shortened))"
                } ?? "never connected"
            let from = viewer.address.map { ", paired from \($0)" } ?? ""
            let key = viewer.key.map { " [\($0)]" } ?? ""
            lines.append(
                "  \(viewer.name)\(key) (\(seen)\(from))\(viewer.isNew == true ? " NEW" : "")")
        }
    }
    return lines.joined(separator: "\n")
}
