// SPDX-License-Identifier: MIT
import Foundation
import GRDB

extension SampleStore {
    /// Steady multi-hour growth (`RunawayMemory.longGrowth`) for the given live
    /// processes, judged on their recorded hourly footprint averages.
    ///
    /// Reads only complete hours, and only for processes old enough to have the
    /// minimum span, so a scan touches a few dozen rows per long-lived process.
    /// Hours whose average footprint is zero (the footprint could not be read)
    /// are skipped rather than read as a drop.
    public func longGrowthBoard(
        liveIdentities: Set<ProcessIdentity>,
        now: Date = Date(),
        config: RunawayMemory.GrowthConfig = .default
    ) throws -> [ProcessIdentity: RunawayMemory.Growth] {
        let end = now.timeIntervalSince1970
        let oldest = end - config.minimumSpan
        let candidates = liveIdentities.filter { $0.startTime.timeIntervalSince1970 <= oldest }
        guard !candidates.isEmpty else { return [:] }
        // One more hour than the window, so the window's first hour is whole.
        let since = end - config.window - 3600
        return try databasePool.read { db in
            // One indexed lookup per process: the identity's unique key, then
            // its range of the hourly tier's primary key.
            let hourStatement = try db.makeStatement(
                sql: """
                    SELECT h.bucket, h.footprint_avg FROM processes p
                    JOIN process_hour h ON h.process_id = p.id
                    WHERE p.pid = ? AND p.start_time = ? AND h.bucket >= ?
                        AND h.bucket + 3600 <= ? AND h.footprint_avg > 0
                    ORDER BY h.bucket
                    """)
            var findings: [ProcessIdentity: RunawayMemory.Growth] = [:]
            for identity in candidates {
                var series: [(date: Date, bytes: Double)] = []
                let rows = try Row.fetchCursor(
                    hourStatement,
                    arguments: [identity.pid, identity.startTime.timeIntervalSince1970, since, end])
                while let row = try rows.next() {
                    let bucket: Double = row[0]
                    series.append(
                        (Date(timeIntervalSince1970: bucket), Double(SQLInt.read(row[1]))))
                }
                if let growth = RunawayMemory.longGrowth(series, config: config) {
                    findings[identity] = growth
                }
            }
            return findings
        }
    }
}
