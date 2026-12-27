import Foundation

/// Whether a reading has stayed over its limit, by the rule the CPU and GPU
/// alerts use: eight seconds and three readings to start, then back below 80%
/// of the limit to stop. The gap between the two keeps a load that hovers
/// around its limit from flickering.
public struct SustainedLoad: Sendable, Equatable {
    static let duration: TimeInterval = 8

    public private(set) var isActive = false
    private var first: Date?
    private var last: Date?
    private var since: Date?
    private var samples = 0

    public init() {}

    /// Nil until readings have been watched for long enough to judge.
    public var verdict: Bool? {
        if isActive { return true }
        guard let first, let last, last.timeIntervalSince(first) >= Self.duration else {
            return nil
        }
        return false
    }

    public mutating func add(
        _ value: Double?, at date: Date, limit: Double, maximumGap: TimeInterval = 30
    ) {
        guard let value, value.isFinite else {
            self = SustainedLoad()
            return
        }
        if let last {
            if date == last { return }
            if date < last || date.timeIntervalSince(last) > maximumGap { self = SustainedLoad() }
        }
        first = first ?? date
        last = date
        if value >= limit {
            since = since ?? date
            samples += 1
            if let since, date.timeIntervalSince(since) >= Self.duration, samples >= 3 {
                isActive = true
            }
        } else {
            since = nil
            samples = 0
            if value < limit * 0.8 { isActive = false }
        }
    }
}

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
        /// Whether each has been over its limit for a while (`SustainedLoad`).
        /// Nil until there is enough to judge: one busy second is not a busy Mac.
        public var cpuBusy: Bool?
        public var gpuBusy: Bool?
        /// False while a memory warning is too new to call a state. A critical
        /// level is always reported at once.
        public var memoryWarningHeld: Bool
        public var topCPU: User?
        public var topGPU: User?
        public var topMemory: User?
        public var lowDiskPercent: Double

        public init(
            system: SystemSample?, cpuBusy: Bool? = nil, gpuBusy: Bool? = nil,
            topCPU: User? = nil, topGPU: User? = nil, topMemory: User? = nil,
            memoryWarningHeld: Bool = true, limits: AlertConfig = .default
        ) {
            self.system = system
            self.cpuBusy = cpuBusy
            self.gpuBusy = gpuBusy
            self.topCPU = topCPU
            self.memoryWarningHeld = memoryWarningHeld
            self.topGPU = topGPU
            self.topMemory = topMemory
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

        if let busy = input.cpuBusy {
            checked.append(.processor)
            if busy {
                add(.processor, .busy, t("The processor is working hard"), input.topCPU)
            }
        }
        if let busy = input.gpuBusy {
            checked.append(.graphics)
            if busy {
                add(.graphics, .busy, t("The GPU is working hard"), input.topGPU)
            }
        }
        if let system = input.system {
            // A new warning is neither reported nor called fine.
            let undecided = system.pressureLevel == .warning && !input.memoryWarningHeld
            if system.pressureSampleValid != false, !undecided {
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
