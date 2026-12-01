// SPDX-License-Identifier: MIT
import Foundation

/// Memory that runs away over hours or days, which the hour-long growth rule
/// (`ProcessGrowthMonitor`) cannot confirm: a part of macOS far above the size
/// it normally keeps, and a long-lived process whose footprint keeps climbing
/// hour after hour.
///
/// fseventsd on macOS 27.3 beta 1 is the case this exists for. It normally
/// holds 5 to 30 MB. In November 2026 it grew by up to 2 GB an hour while
/// agents worked, reaching 72 GB in one uptime and 36 GB in the next. That is
/// less than 3% of a 128 GB Mac's memory in any one hour, so the hour-long rule
/// only ever watched it. See docs/adaptive-alerts.md.
public enum RunawayMemory {
    /// Parts of macOS that normally stay small, and the memory above which one
    /// is certainly not working as designed. Kept short on purpose: large system
    /// processes (WindowServer, Virtualization framework VMs, XProtect scans,
    /// Rosetta's oahd-helper) legitimately pass 2 GB and are left to the
    /// growth rule below.
    public static let ceilings: [String: UInt64] = [
        // Normally 5 to 30 MB. 2 GB as the app shows sizes (binary units).
        "fseventsd": 2 * 1_073_741_824
    ]

    /// The ceiling that applies to `process`: one of `ceilings`, running from
    /// the system volume (or from an executable path that could not be read).
    public static func ceiling(for process: ProcessSample) -> UInt64? {
        guard let bytes = ceilings[process.name] else { return nil }
        if let path = process.executablePath, !path.hasPrefix("/System/") { return nil }
        return bytes
    }

    /// The memory a ceiling is checked against: the footprint when it could be
    /// read, otherwise the resident size, which a reader without the footprint
    /// can still report. Nil when neither is known.
    public static func measuredBytes(_ process: ProcessSample) -> UInt64? {
        if process.footprintReadable { return process.physFootprint }
        return process.residentSize > 0 ? process.residentSize : nil
    }

    /// Thresholds for `longGrowth`. The defaults flagged fseventsd, and only
    /// fseventsd, when replayed hour by hour over ten days of this app's hourly
    /// history on a busy development Mac (7,541 processes with six or more
    /// hours recorded). Halving the growth floor added Claude Code sessions,
    /// Chrome and Electron renderers that grew 0.5 to 0.7 GB in a working day.
    public struct GrowthConfig: Sendable, Equatable {
        /// The trailing span of hourly averages that is judged.
        public var window: TimeInterval = 24 * 3600
        /// The judged points must span at least this long.
        public var minimumSpan: TimeInterval = 6 * 3600
        public var minimumPoints = 6
        /// Growth from the mean of the first two points to the mean of the
        /// last two.
        public var minimumGrowth: Double = 1_073_741_824
        /// Share of point-to-point changes that must be increases.
        public var minimumRisingShare = 0.7
        /// No single step may carry more than this share of the growth, which
        /// tells a working set that stepped up once and held from a leak.
        public var maximumStepShare = 0.5
        public var minimumRSquared = 0.8
        /// The last `recentPoints` must still climb at `minimumRecentRate` of
        /// the window's fitted rate, so growth that has levelled off clears.
        public var recentPoints = 4
        public var minimumRecentRate = 0.25

        public init() {}

        public static let `default` = GrowthConfig()
    }

    /// Steady growth found by `longGrowth`.
    public struct Growth: Sendable, Equatable {
        public var start: Date
        public var end: Date
        /// Mean of the first two points, bytes.
        public var baseline: Double
        /// Mean of the last two points, bytes.
        public var current: Double
        /// Fitted growth rate, bytes per second.
        public var slope: Double
        public var rSquared: Double

        public var growth: Double { current - baseline }

        public init(
            start: Date, end: Date, baseline: Double, current: Double, slope: Double,
            rSquared: Double
        ) {
            self.start = start
            self.end = end
            self.baseline = baseline
            self.current = current
            self.slope = slope
            self.rSquared = rSquared
        }
    }

    /// Judge a series of hourly footprint averages for steady, continuing
    /// growth. Points that are not finite or are negative are ignored; the
    /// series need not be sorted.
    public static func longGrowth(
        _ series: [(date: Date, bytes: Double)], config: GrowthConfig = .default
    ) -> Growth? {
        let points = series.filter { $0.bytes.isFinite && $0.bytes >= 0 }
            .sorted { $0.date < $1.date }
        guard let last = points.last else { return nil }
        let window = points.filter { last.date.timeIntervalSince($0.date) <= config.window }
        guard window.count >= max(config.minimumPoints, 4), let first = window.first,
            last.date.timeIntervalSince(first.date) >= config.minimumSpan
        else { return nil }

        let baseline = (window[0].bytes + window[1].bytes) / 2
        let current = (window[window.count - 2].bytes + window[window.count - 1].bytes) / 2
        let growth = current - baseline
        guard growth >= config.minimumGrowth else { return nil }

        let steps = zip(window, window.dropFirst()).map { $1.bytes - $0.bytes }
        let rising = Double(steps.filter { $0 > 0 }.count) / Double(steps.count)
        guard rising >= config.minimumRisingShare,
            (steps.max() ?? 0) <= growth * config.maximumStepShare
        else { return nil }

        let origin = first.date
        func fit(_ points: ArraySlice<(date: Date, bytes: Double)>) -> LinearRegression? {
            LinearRegression.fit(points.map { (x: $0.date.timeIntervalSince(origin), y: $0.bytes) })
        }
        guard let overall = fit(window[...]), overall.slope > 0,
            overall.rSquared >= config.minimumRSquared,
            let recent = fit(window.suffix(max(3, config.recentPoints))),
            recent.slope >= overall.slope * config.minimumRecentRate
        else { return nil }

        return Growth(
            start: first.date, end: last.date, baseline: baseline, current: current,
            slope: overall.slope, rSquared: overall.rSquared)
    }

    // MARK: - Alert conditions

    /// A daemon above its ceiling. Critical from ten times the ceiling or a
    /// tenth of the Mac's memory, whichever is larger.
    static func ceilingCondition(
        _ process: ProcessSample, ceiling: UInt64, measured: UInt64, totalRAM: UInt64,
        startedAt: Date
    ) -> AlertCondition {
        let critical = Double(measured) >= max(Double(ceiling) * 10, Double(totalRAM) / 10)
        return AlertCondition(
            Alert(
                kind: .runawayMemory,
                title: t("%@ is using far more memory than normal", process.displayName),
                body: t(
                    "It is using %1$@ and normally stays under %2$@.",
                    ByteFormat.string(measured), ByteFormat.string(ceiling)) + " "
                    + t("Restarting the Mac resets it."),
                identity: process.id, processName: process.displayName,
                executablePath: process.executablePath, date: process.timestamp,
                severity: critical ? .critical : .warning,
                evidence: AlertEvidence(
                    start: startedAt, end: process.timestamp, baseline: Double(ceiling),
                    current: Double(measured), signal: "daemonCeiling")),
            recoveryDelay: 600, escalationDelta: escalation(totalRAM))
    }

    /// A long-lived process growing steadily for hours. Critical once it holds
    /// a quarter of the Mac's memory.
    static func growthCondition(
        _ process: ProcessSample, growth: Growth, totalRAM: UInt64
    ) -> AlertCondition {
        let hours = max(1, (growth.end.timeIntervalSince(growth.start) / 3600).rounded())
        return AlertCondition(
            Alert(
                kind: .runawayMemory,
                title: t("%@ keeps using more memory", process.displayName),
                body: t(
                    "Usage grew from %1$@ to %2$@ in %3$@ hours and is still rising.",
                    AlertText.bytes(growth.baseline), AlertText.bytes(growth.current),
                    String(format: "%.0f", hours)),
                identity: process.id, processName: process.displayName,
                executablePath: process.executablePath, date: process.timestamp,
                severity: growth.current >= Double(totalRAM) / 4 ? .critical : .warning,
                evidence: AlertEvidence(
                    start: growth.start, end: growth.end, baseline: growth.baseline,
                    current: growth.current, rate: growth.slope, signal: "longGrowth")),
            recoveryDelay: 600, escalationDelta: escalation(totalRAM))
    }

    /// A further notice only after another 5 GB or 5% of memory, so a leak
    /// that keeps going is reported again every several hours, not every scan.
    private static func escalation(_ totalRAM: UInt64) -> Double {
        max(5 * 1_073_741_824, Double(totalRAM) * 0.05)
    }
}
