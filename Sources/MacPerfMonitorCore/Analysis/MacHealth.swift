import Foundation

/// The Dashboard's one-line answer to "is this Mac all right?".
///
/// It judges by the limits the alerts use, so the page and a notification never
/// disagree, and it only claims what it could read: a part with no reading is
/// left out of `checked` rather than called fine.
public struct MacHealth: Sendable, Equatable {
    /// An app, or a loose process, and its share of what is being used (0...1).
    public struct User: Sendable, Equatable {
        public var name: String
        public var identity: ProcessIdentity
        public var share: Double

        public init(name: String, identity: ProcessIdentity, share: Double) {
            self.name = name
            self.identity = identity
            self.share = share
        }
    }

    public struct Finding: Sendable, Equatable {
        public var area: AskArea
        public var status: AskStatus
        public var headline: String
        public var detail: String?
        /// The app named in `detail`, when one stands out.
        public var cause: ProcessIdentity?
    }

    public struct Input: Sendable {
        public var system: SystemSample?
        /// Means over the last minute, 0...100. Nil until there is enough to
        /// judge: one busy second is not a busy Mac.
        public var cpuPercent: Double?
        public var gpuPercent: Double?
        public var topCPU: User?
        public var topGPU: User?
        public var topMemory: User?
        public var busyCPUPercent: Double
        public var busyGPUPercent: Double
        public var lowDiskPercent: Double

        public init(
            system: SystemSample?, cpuPercent: Double? = nil, gpuPercent: Double? = nil,
            topCPU: User? = nil, topGPU: User? = nil, topMemory: User? = nil,
            limits: AlertConfig = .default
        ) {
            self.system = system
            self.cpuPercent = cpuPercent
            self.gpuPercent = gpuPercent
            self.topCPU = topCPU
            self.topGPU = topGPU
            self.topMemory = topMemory
            busyCPUPercent = Double(limits.highCPUThresholdPercent)
            busyGPUPercent = Double(limits.highGPUThresholdPercent)
            lowDiskPercent = Double(limits.lowDiskSpaceThresholdPercent)
        }
    }

    /// Most serious first. Empty when everything checked is fine.
    public var findings: [Finding]
    public var checked: [AskArea]

    public init(findings: [Finding] = [], checked: [AskArea] = []) {
        self.findings = findings
        self.checked = checked
    }

    public var status: AskStatus {
        findings.first?.status ?? (checked.isEmpty ? .unknown : .calm)
    }

    public var headline: String {
        if let first = findings.first { return first.headline }
        return checked.isEmpty ? t("Waiting for the first readings") : t("Running normally")
    }

    public var detail: String? {
        guard let first = findings.first else {
            guard !checked.isEmpty else { return nil }
            return t("Checked: %@", checked.map(\.title).formatted(.list(type: .and)))
        }
        let others = findings.dropFirst().map(\.headline)
        let also =
            others.isEmpty ? nil : t("Also: %@", others.formatted(.list(type: .and)))
        let parts = [first.detail, also].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Below this share, naming an app would blame it for others' work.
    static let standoutShare = 0.3

    public static func judge(_ input: Input) -> MacHealth {
        var findings: [Finding] = []
        var checked: [AskArea] = []
        func add(
            _ area: AskArea, _ status: AskStatus, _ headline: String, _ user: User? = nil,
            detail: String? = nil
        ) {
            let cause = user.flatMap { $0.share >= standoutShare ? $0 : nil }
            findings.append(
                Finding(
                    area: area, status: status, headline: headline,
                    detail: detail ?? cause.map { t("%@ is using the most.", $0.name) },
                    cause: cause?.identity))
        }

        if let cpu = input.cpuPercent {
            checked.append(.processor)
            if cpu >= input.busyCPUPercent {
                add(.processor, .busy, t("The processor is working hard"), input.topCPU)
            }
        }
        if let gpu = input.gpuPercent {
            checked.append(.graphics)
            if gpu >= input.busyGPUPercent {
                add(.graphics, .busy, t("The GPU is working hard"), input.topGPU)
            }
        }
        if let system = input.system {
            if system.pressureSampleValid != false {
                checked.append(.memory)
                switch system.pressureLevel {
                case .normal: break
                case .warning:
                    add(.memory, .unusual, t("Memory is getting tight"), input.topMemory)
                case .critical:
                    add(.memory, .attention, t("Memory is very short"), input.topMemory)
                }
            }
            if let total = system.bootVolumeTotalBytes, total > 0,
                let available = system.bootVolumeUsableBytes
            {
                checked.append(.storage)
                let percent = Double(min(available, total)) / Double(total) * 100
                if percent < input.lowDiskPercent {
                    let critical = percent < input.lowDiskPercent / 2
                    add(
                        .storage, critical ? .attention : .unusual,
                        critical
                            ? t("Startup disk is almost full")
                            : t("Startup disk is running low on space"),
                        detail: t("%@ is left.", ByteFormat.string(available)))
                }
            }
            if let heat = system.thermalPressure {
                checked.append(.heat)
                if heat >= .serious {
                    add(
                        .heat, .attention, t("Running hot"),
                        detail: t("macOS may be slowing this Mac down to cool it."))
                }
            }
        }
        // Stable, so equal findings keep the order above.
        let ranked = findings.enumerated().sorted {
            ($1.element.status, $0.offset) < ($0.element.status, $1.offset)
        }.map(\.element)
        return MacHealth(findings: ranked, checked: checked)
    }
}
