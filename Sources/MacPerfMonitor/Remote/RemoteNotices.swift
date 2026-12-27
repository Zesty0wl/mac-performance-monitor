import Foundation
import MacPerfMonitorCore
import MacPerfMonitorRemote

/// A notification about remote monitoring.
struct RemoteNotice: Equatable {
    enum Destination: Equatable {
        case settings
        /// Explorer, on this Mac and at this evidence when there is only one.
        case explorer(Fingerprint?, AlertInvestigation?)
    }

    var id: String
    var title: String
    var body: String
    var destination: Destination
}

/// Decides what is worth telling somebody about the Macs they watch: each
/// warning once, each disappearance once, and everything new in one message.
struct RemoteNotices {
    /// A warning that clears and returns within this time is the same one.
    static let quietPeriod: TimeInterval = 600
    static let offlineDelay: TimeInterval = 120

    private struct Pending {
        var name: String
        var alerts: [Alert] = []
        var isOffline = false
    }

    private var lastActive: [Fingerprint: [String: Date]] = [:]
    private var reportedOffline: Set<Fingerprint> = []
    private var pending: [Fingerprint: Pending] = [:]

    mutating func saw(_ alerts: [Alert], from mac: Fingerprint, name: String, at now: Date) {
        let first = lastActive[mac] == nil
        var known = lastActive[mac] ?? [:]
        for alert in alerts where alert.severity > .watching && alert.snoozedUntil == nil {
            let isNew = known[alert.id].map { now.timeIntervalSince($0) > Self.quietPeriod } ?? true
            known[alert.id] = now
            // On first contact, an old warning is not news.
            if isNew, !first || now.timeIntervalSince(alert.date) < Self.quietPeriod {
                var entry = pending[mac] ?? Pending(name: name)
                entry.alerts.append(alert)
                pending[mac] = entry
            }
        }
        lastActive[mac] = known.filter { now.timeIntervalSince($0.value) <= Self.quietPeriod }
        reportedOffline.remove(mac)
        pending[mac]?.isOffline = false
    }

    mutating func offline(_ mac: Fingerprint, name: String, seconds: TimeInterval?) {
        guard let seconds, seconds >= Self.offlineDelay,
            reportedOffline.insert(mac).inserted
        else { return }
        pending[mac, default: Pending(name: name)].isOffline = true
    }

    mutating func forget(_ mac: Fingerprint) {
        lastActive[mac] = nil
        pending[mac] = nil
        reportedOffline.remove(mac)
    }

    mutating func take() -> RemoteNotice? {
        let news = pending.filter { $0.value.isOffline || !$0.value.alerts.isEmpty }
            .sorted { $0.value.name < $1.value.name }
        pending = [:]
        guard let first = news.first else { return nil }
        if news.count == 1 {
            let (mac, entry) = first
            if entry.alerts.isEmpty {
                return RemoteNotice(
                    id: "remote", title: t("%@ is offline", entry.name),
                    body: t("It has not answered for two minutes."),
                    destination: .explorer(mac, nil))
            }
            let single = entry.alerts.count == 1
            return RemoteNotice(
                id: "remote",
                title: single
                    ? "\(entry.name): \(entry.alerts[0].title)"
                    : t("%1$@ has %2$@ warnings", entry.name, String(entry.alerts.count)),
                body: single
                    ? entry.alerts[0].body
                    : entry.alerts.prefix(4).map(\.title).joined(separator: "\n"),
                destination: .explorer(mac, AlertInvestigation(alerts: entry.alerts)))
        }
        let lines = news.prefix(6).map { _, entry in
            let what =
                entry.alerts.isEmpty
                ? t("Offline") : entry.alerts.map(\.title).prefix(3).joined(separator: ", ")
            return "\(entry.name): \(what)"
        }
        return RemoteNotice(
            id: "remote", title: t("%@ Macs need attention", String(news.count)),
            body: lines.joined(separator: "\n"), destination: .explorer(nil, nil))
    }
}
