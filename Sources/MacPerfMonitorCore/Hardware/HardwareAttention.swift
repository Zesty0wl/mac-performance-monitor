import Foundation

/// Something about the hardware worth a look: a volume nearly full, a battery
/// asking for service, a port with a warning. Only what the inventory itself
/// reports; nothing is guessed.
public struct HardwareAttention: Identifiable, Hashable, Sendable {
    public var title: String
    public var detail: String
    public var systemImage: String
    /// The page that explains it.
    public var nodeID: String
    /// Worse than a warning: hardly any room left.
    public var isCritical: Bool

    public var id: String { nodeID + title + detail }

    public static func items(
        for facts: HardwareFacts, lowDiskPercent: Double
    ) -> [HardwareAttention] {
        var items = facts.userVolumes.compactMap { volume -> HardwareAttention? in
            guard let level = volume.spaceLevel(lowDiskPercent: lowDiskPercent), level != .fine,
                let free = volume.usableBytes ?? volume.freeBytes
            else { return nil }
            return HardwareAttention(
                title: level == .critical
                    ? t("%@ is almost full", volume.name)
                    : t("%@ is running low on space", volume.name),
                detail: t(
                    "%1$@ available of %2$@", ByteFormat.string(free),
                    ByteFormat.string(volume.capacityBytes)),
                systemImage: "internaldrive", nodeID: "storage", isCritical: level == .critical)
        }
        if let battery = facts.battery,
            facts.batteryNeedsService == true || battery.isHealthy == false
        {
            items.append(
                HardwareAttention(
                    title: t("The battery needs service"),
                    detail: battery.healthPercent.map {
                        t("%@%% maximum capacity", "\(Int($0.rounded()))")
                    } ?? battery.condition ?? "",
                    systemImage: "battery.25percent", nodeID: "power", isCritical: false))
        }
        for port in facts.ports ?? [] {
            for finding in port.findings where finding.severity == .warning {
                items.append(
                    HardwareAttention(
                        title: "\(port.title): \(finding.title)", detail: finding.detail,
                        systemImage: port.systemImage, nodeID: port.nodeID, isCritical: false))
            }
        }
        return items
    }
}

extension HardwareFacts.Volume {
    public enum SpaceLevel: Sendable { case fine, low, critical }

    /// Nil when it cannot be judged: no free figure, or a disk image,
    /// backup disk or read-only volume, which are full by design. The startup volume is
    /// sealed, so it reports itself read-only, and is judged all the same.
    public func spaceLevel(lowDiskPercent: Double) -> SpaceLevel? {
        let isStartup = mountPoint == "/" || mountPoint == "/System/Volumes/Data"
        guard capacityBytes > 0, let free = usableBytes ?? freeBytes, isDiskImage != true,
            isBackup != true,
            isWritable != false || isStartup
        else { return nil }
        let percent = Double(min(free, capacityBytes)) / Double(capacityBytes) * 100
        if percent < lowDiskPercent / 2 { return .critical }
        return percent < lowDiskPercent ? .low : .fine
    }
}

extension HardwareFacts.Display {
    /// "3008 x 1692 at 60 Hz" from macOS's "3008 x 1692 @ 60.00Hz".
    public var shortResolution: String? {
        guard let resolution else { return nil }
        let parts = resolution.components(separatedBy: " @ ")
        guard parts.count == 2, parts[1].hasSuffix("Hz"), let rate = Double(parts[1].dropLast(2))
        else { return resolution }
        let text = rate == rate.rounded() ? "\(Int(rate))" : String(format: "%.2f", rate)
        return t("%1$@ at %2$@ Hz", parts[0], text)
    }
}

extension HardwareFacts {
    /// Mounted volumes a person uses: the startup disk and anything under
    /// /Volumes. Volumes in one APFS container share their capacity and (to
    /// within a few MB) their free space, so each container appears once.
    public var overviewVolumes: [Volume] { Array(userVolumes.prefix(6)) }

    var userVolumes: [Volume] {
        func rank(_ volume: Volume) -> Int {
            switch volume.mountPoint ?? "" {
            case "/": return 0
            case let mount where mount.hasPrefix("/Volumes/"): return 1
            case "/System/Volumes/Data": return 2
            default: return 3
            }
        }
        let visible = (volumes ?? []).enumerated().filter { rank($0.element) < 3 }
            .sorted {
                // A backup kept beside other volumes must not stand for them.
                (rank($0.element), $0.element.isBackup == true ? 1 : 0, $0.offset)
                    < (rank($1.element), $1.element.isBackup == true ? 1 : 0, $1.offset)
            }
        var seen = Set<String>()
        var picked: [Volume] = []
        for (_, volume) in visible {
            if let container = volume.container, !seen.insert(container).inserted { continue }
            picked.append(volume)
        }
        return picked
    }
}

// MARK: - Identifiers

/// Leaves out of a report what identifies this Mac, its owner or its network:
/// serial numbers, network names and addresses, unique IDs, account and
/// computer names. Device names stay, because the report would say little
/// without them.
public enum HardwarePrivacy {
    /// Labels as written in the code, before translation.
    private static let labels: Set<String> = [
        "Address", "Addresses", "IP addresses", "ARP resolved hardware address",
        "ARP resolved IP address", "Network signature", "Network signature hash",
        "Computer name", "Host name", "User", "Unique ID", "Switch UID", "ID", "Platform", "URI",
        "BSSID", "SSID", "Network", "Destination", "Destination address", "Router", "Routers",
        "Servers", "Server", "DNS servers", "Domain", "Search domains", "Additional routes",
        "Exceptions", "Mounted from",
    ]

    static func isIdentifier(englishLabel label: String) -> Bool {
        labels.contains(label) || isCovered(englishLabel: label)
            || label.hasPrefix("Proxy server") || label.lowercased().contains("mac address")
    }

    static func isCovered(englishLabel label: String) -> Bool {
        let lower = label.lowercased()
        return ["serial n", "uuid", "udid", "unique id", "switch uid"].contains {
            lower.contains($0)
        }
    }

    public static var placeholder: String { t("Left out") }

    public static func redacted(_ snapshot: HardwareSnapshot) -> HardwareSnapshot {
        let known = identifiers(in: snapshot.sections)
        var copy = snapshot
        for index in copy.sections.indices {
            copy.sections[index].root = redact(copy.sections[index].root, known: known)
            var facts = redact(copy.sections[index].facts, known: known)
            if facts.serialNumber != nil { facts.serialNumber = placeholder }
            copy.sections[index].facts = facts
        }
        return copy
    }

    /// One item on its own, without anything the whole inventory knows to be
    /// an identifier.
    public static func redacted(
        _ node: HardwareNode, in sections: [HardwareSection]
    ) -> HardwareNode {
        redact(node, known: identifiers(in: sections))
    }

    /// Every identifying value, longest first, so one quoted inside another
    /// value (a printer's address, a mount path) goes too.
    private static func identifiers(in sections: [HardwareSection]) -> [String] {
        let values =
            sections.flatMap { $0.root.flattened() }.flatMap(\.properties)
            .filter(\.isIdentifier).map(\.value) + sections.compactMap(\.facts.serialNumber)
        // A Mac nobody renamed is called "Mac Studio": that is its model, and
        // removing it everywhere would leave the report saying nothing.
        let ordinary = values.filter { value in
            sections.contains { $0.facts.productName?.hasPrefix(value) == true }
                || value == t("Hidden without Location Services access")
        }
        return Set(values.filter { $0.count >= 8 }).subtracting(ordinary)
            .sorted { $0.count > $1.count }
    }

    private static let patterns: [NSRegularExpression] = [
        // UUIDs and hardware addresses.
        #"\b[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\b"#,
        #"\b[0-9A-Fa-f]{1,2}([:-][0-9A-Fa-f]{1,2}){5}\b"#,
        // A hardware address run together, as in a printer's default name.
        #"(?<![0-9A-Za-z])[A-Z]{0,4}(?=[0-9]*[A-F])(?=[A-F]*[0-9])[0-9A-F]{12}(?![0-9A-Za-z])"#,
        // Private network addresses, whole ones only: "10.15.7" is a version.
        #"(?<![\d.])(10\.\d{1,3}|127\.\d{1,3}|169\.254|172\.(1[6-9]|2\d|3[01])|192\.168)(\.\d{1,3}){2}(?![\d]|\.\d)"#,
        // A file server or printer, with any account name.
        #"(?<![:\w/])//[^/\s]+"#, #"(?<=(smb|afp|nfs|ftp|ipp)://)[^/\s]+"#,
        #"(?<=(ipps|cifs)://)[^/\s]+"#,
        #"(?<=(lpd|dnssd)://)[^/\s]+"#, #"(?<=socket://)[^/\s]+"#,
        #"(?<=/Users/)[^/\s]+"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Anything shaped a little like an IPv6 address; the system decides.
    private static let ipv6Candidate = try! NSRegularExpression(
        pattern: #"(?<![\w:.])[0-9A-Fa-f:]*:[0-9A-Fa-f]*:[0-9A-Fa-f:]*(?![\w:])"#)

    private static func isIPv6(_ text: String) -> Bool {
        var address = in6_addr()
        return text.count > 2 && inet_pton(AF_INET6, text, &address) == 1
    }

    static func scrub(_ text: String, known: [String]) -> String {
        var result = text
        for value in known where result.contains(value) {
            result = result.replacingOccurrences(of: value, with: placeholder)
        }
        for pattern in patterns {
            result = pattern.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: NSRegularExpression.escapedTemplate(for: placeholder))
        }
        let candidates = ipv6Candidate.matches(
            in: result, range: NSRange(result.startIndex..., in: result))
        for match in candidates.reversed() {
            guard let range = Range(match.range, in: result), isIPv6(String(result[range])) else {
                continue
            }
            result.replaceSubrange(range, with: placeholder)
        }
        return result
    }

    private static func redact(_ node: HardwareNode, known: [String]) -> HardwareNode {
        var copy = node
        copy.id = scrub(node.id, known: known)
        copy.title = scrub(node.title, known: known)
        copy.subtitle = node.subtitle.map { scrub($0, known: known) }
        for index in copy.properties.indices {
            let property = copy.properties[index]
            copy.properties[index].value =
                property.isIdentifier ? placeholder : scrub(property.value, known: known)
        }
        copy.children = node.children.map { redact($0, known: known) }
        return copy
    }

    /// Every text in the facts, whatever fields they gain later. Facts that
    /// cannot be checked are dropped rather than let through.
    private static func redact(_ facts: HardwareFacts, known: [String]) -> HardwareFacts {
        func walk(_ value: Any) -> Any {
            switch value {
            case let text as String: return scrub(text, known: known)
            case let list as [Any]: return list.map(walk)
            case let record as [String: Any]: return record.mapValues(walk)
            default: return value
            }
        }
        guard let data = try? JSONEncoder().encode(facts),
            let object = try? JSONSerialization.jsonObject(with: data),
            let scrubbed = try? JSONSerialization.data(withJSONObject: walk(object)),
            let decoded = try? JSONDecoder().decode(HardwareFacts.self, from: scrubbed)
        else { return HardwareFacts() }
        return decoded
    }
}
