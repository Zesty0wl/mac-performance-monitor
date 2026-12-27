import Foundation
import GRDB

extension SampleStore {
    /// Everything Explorer draws for one window, from the tier that suits its
    /// width. This Mac and a paired viewer both ask here, so they agree.
    public func explorerWindow(
        _ domain: ClosedRange<Date>, identities: [ProcessIdentity],
        maximumPointCount: Int = 60_000
    ) throws -> ExplorerWindowData {
        let duration = domain.upperBound.timeIntervalSince(domain.lowerBound)
        var tier = try finestGranularityCovering(from: domain.lowerBound, to: domain.upperBound)
        if tier != .raw, duration <= 2 * 86_400 {
            tier = try finestCompleteTier(from: domain.lowerBound)
        }
        if duration > 2 * 86_400 {
            tier = .hour
        } else if duration > 2 * 3600, tier == .raw {
            tier = .minute
        }
        return try ExplorerWindowData(
            domain: domain, granularity: tier,
            system: systemHistory(
                from: domain.lowerBound, to: domain.upperBound, granularity: tier),
            processes: explorerProcessHistories(
                identities: identities, from: domain.lowerBound, to: domain.upperBound,
                granularity: tier, maximumPointCount: maximumPointCount))
    }

    /// The finest rows that miss nothing recorded since `start`. A Mac that
    /// began recording inside the window has no rows reaching back to its
    /// start, and its coarser averages only repeat the same readings.
    private func finestCompleteTier(from start: Date) throws -> HistoryWindow.Granularity {
        try databasePool.read { db in
            let start = start.timeIntervalSince1970
            /// Whether this table ends a bucket after `start` and before `first`.
            /// The bucket that holds `first` repeats it, so it does not count.
            func holdsOlder(_ table: String, width: Double, than first: Double) throws -> Bool {
                try Double.fetchOne(
                    db,
                    sql: """
                        SELECT bucket FROM \(table) WHERE bucket > ? AND bucket < ?
                        AND bucket + COALESCE(bucket_seconds, ?) > ?
                        AND bucket + COALESCE(bucket_seconds, ?) <= ? LIMIT 1
                        """,
                    arguments: [start - 3600, first, width, start, width, first]) != nil
            }
            let raw =
                try Double.fetchOne(db, sql: "SELECT MIN(timestamp) FROM system_samples")
                ?? .greatestFiniteMagnitude
            let minute =
                try Double.fetchOne(db, sql: "SELECT MIN(bucket) FROM system_minute")
                ?? .greatestFiniteMagnitude
            if try !holdsOlder("system_minute", width: 60, than: raw),
                try !holdsOlder("system_hour", width: 3600, than: raw)
            {
                return .raw
            }
            return try holdsOlder("system_hour", width: 3600, than: minute) ? .hour : .minute
        }
    }

    public func explorerObservations(
        at date: Date, freshness: TimeInterval
    ) throws -> [ExplorerProcessObservation] {
        let tier = try finestGranularityCovering(from: date, to: date)
        var moment = date
        if tier == .raw {
            // A scan says what happened since the one before it, so the scan
            // that explains this moment is the next one, if it was made soon.
            moment = try databasePool.read { db in
                try Double.fetchOne(
                    db,
                    sql: """
                        SELECT MIN(timestamp) FROM process_samples
                        WHERE timestamp >= ? AND timestamp <= ?
                        """,
                    arguments: [
                        date.timeIntervalSince1970, date.timeIntervalSince1970 + freshness,
                    ]
                ).map(Date.init(timeIntervalSince1970:)) ?? date
            }
        }
        let rows = try explorerProcessesAt(
            moment, granularity: tier, rawFreshness: freshness, limit: 1000)
        return Self.busiest(rows)
    }

    /// The processes that matter by any measure, in CPU order. Keeping only
    /// the busiest by CPU would leave out an idle one that holds the memory.
    static func busiest(
        _ rows: [ExplorerProcessObservation], perMetric: Int = 60
    ) -> [ExplorerProcessObservation] {
        var kept = Set<ProcessIdentity>()
        for metric in [
            ExplorerProcessMetric.cpu, .footprint, .gpu, .network, .energyImpact,
        ] {
            for row in rows.filter({ ($0.point.values[metric] ?? 0) > 0 }).sorted(by: {
                ($0.point.values[metric] ?? 0) > ($1.point.values[metric] ?? 0)
            }).prefix(perMetric) { kept.insert(row.id) }
        }
        return rows.filter { kept.contains($0.id) }
    }

    public func explorerRecord(
        at date: Date, freshness: TimeInterval
    ) throws -> ExplorerMachineRecord? {
        try explorerMachineRecordAt(
            date, granularity: finestGranularityCovering(from: date, to: date),
            rawFreshness: freshness)
    }
}

/// Explorer's history queries over a connection that cannot write, for
/// answering another Mac. It has its own database pool, so its reads never
/// queue behind, or hold up, the app's own.
public final class ExplorerHistoryReader: @unchecked Sendable {
    private let pool: DatabasePool
    private let store: SampleStore

    public init(url: URL = MacPerfMonitorDatabase.defaultURL()) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var config = Configuration()
        config.readonly = true
        config.maximumReaderCount = 2
        config.busyMode = .timeout(5)
        config.qos = .utility
        config.prepareDatabase { try $0.execute(sql: "PRAGMA query_only = ON") }
        pool = try DatabasePool(path: url.path, configuration: config)
        store = SampleStore(pool: pool)
    }

    /// Steps down to minute rows when raw process rows exceed the limit,
    /// rather than failing.
    public func window(
        _ domain: ClosedRange<Date>, identities: [ProcessIdentity], maximumPointCount: Int
    ) throws -> ExplorerWindowData {
        do {
            return try store.explorerWindow(
                domain, identities: identities, maximumPointCount: maximumPointCount)
        } catch ProcessHistoryReadError.pointLimitExceeded
            where domain.upperBound.timeIntervalSince(domain.lowerBound) <= 2 * 86_400
        {
            // Longer windows already use hour rows, which are fewer still.
            return try ExplorerWindowData(
                domain: domain, granularity: .minute,
                system: store.systemHistory(
                    from: domain.lowerBound, to: domain.upperBound, granularity: .minute),
                processes: store.explorerProcessHistories(
                    identities: identities, from: domain.lowerBound, to: domain.upperBound,
                    granularity: .minute, maximumPointCount: maximumPointCount))
        }
    }

    public func search(_ domain: ClosedRange<Date>, query: String) throws -> [ExplorerProcess] {
        try store.explorerProcesses(
            from: domain.lowerBound, to: domain.upperBound, search: query)
    }

    public func observations(
        at date: Date, freshness: TimeInterval
    ) throws -> [ExplorerProcessObservation] {
        try store.explorerObservations(at: date, freshness: freshness)
    }

    public func record(at date: Date, freshness: TimeInterval) throws -> ExplorerMachineRecord? {
        try store.explorerRecord(at: date, freshness: freshness)
    }

    /// Stops queries that are running now. They fail with an error.
    public func interrupt() { pool.interrupt() }
}

/// Written by hand so that an unknown metric from a newer version is skipped,
/// and so raw rows, whose bounds equal their values, are sent once.
extension ExplorerProcessPoint: Codable {
    private enum CodingKeys: String, CodingKey {
        case date, duration, weight, values, minima, maxima, startsNewRun
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func metrics(_ key: CodingKeys) throws -> [ExplorerProcessMetric: Double]? {
            try container.decodeIfPresent([String: Double].self, forKey: key).map { raw in
                Dictionary(
                    uniqueKeysWithValues: raw.compactMap { name, value in
                        ExplorerProcessMetric(rawValue: name).map { ($0, value) }
                    })
            }
        }
        let values = try metrics(.values) ?? [:]
        self.init(
            date: try container.decode(Date.self, forKey: .date),
            duration: try container.decode(TimeInterval.self, forKey: .duration),
            weight: try container.decode(Double.self, forKey: .weight), values: values,
            minima: try metrics(.minima) ?? values, maxima: try metrics(.maxima) ?? values,
            startsNewRun: try container.decode(Bool.self, forKey: .startsNewRun))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        func named(_ metrics: [ExplorerProcessMetric: Double]) -> [String: Double] {
            Dictionary(uniqueKeysWithValues: metrics.map { ($0.key.rawValue, $0.value) })
        }
        try container.encode(date, forKey: .date)
        try container.encode(duration, forKey: .duration)
        try container.encode(weight, forKey: .weight)
        try container.encode(named(values), forKey: .values)
        if minima != values { try container.encode(named(minima), forKey: .minima) }
        if maxima != values { try container.encode(named(maxima), forKey: .maxima) }
        try container.encode(startsNewRun, forKey: .startsNewRun)
    }
}
