// SPDX-License-Identifier: MIT
import GRDB
import XCTest

@testable import MacPerfMonitorCore

final class LongGrowthBoardTests: XCTestCase {
    private var tempURL: URL!
    private var store: SampleStore!

    /// On an hour boundary, like the hourly tier's buckets.
    private let now = Date(timeIntervalSince1970: 1_700_006_400)
    private let gb = 1_000_000_000.0

    override func setUpWithError() throws {
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macperfmonitor-longgrowth-\(UUID().uuidString).sqlite")
        store = try SampleStore(url: tempURL)
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: tempURL)
        try? FileManager.default.removeItem(at: tempURL.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: tempURL.appendingPathExtension("shm"))
    }

    /// Record a process and its hourly footprint averages, the last one being
    /// the hour that just ended.
    @discardableResult
    private func record(
        pid: Int32, name: String, started: Date, hourlyGigabytes: [Double]
    ) throws -> ProcessIdentity {
        try store.databasePool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO processes (pid, start_time, name, uid, architecture,
                        is_translated, first_seen, last_seen)
                    VALUES (?, ?, ?, 0, 'arm64', 0, ?, ?)
                    """,
                arguments: [
                    pid, started.timeIntervalSince1970, name, started.timeIntervalSince1970,
                    now.timeIntervalSince1970,
                ])
            let id = db.lastInsertedRowID
            for (index, value) in hourlyGigabytes.enumerated() {
                let hoursAgo = Double(hourlyGigabytes.count - index)
                let bytes = Int64(value * gb)
                try db.execute(
                    sql: """
                        INSERT INTO process_hour (process_id, bucket, footprint_min,
                            footprint_avg, footprint_max, cpu_avg, samples)
                        VALUES (?, ?, ?, ?, ?, 100, 3600)
                        """,
                    arguments: [
                        id, now.timeIntervalSince1970 - hoursAgo * 3600, bytes, bytes, bytes,
                    ])
            }
        }
        return ProcessIdentity(pid: pid, startTime: started)
    }

    func testFindsSteadyGrowthInTheHourlyHistory() throws {
        let started = now.addingTimeInterval(-10 * 3600)
        let leaking = try record(
            pid: 357, name: "fseventsd", started: started,
            hourlyGigabytes: [29.04, 31.39, 32.56, 33.33, 33.79, 34.97, 35.79])
        let steady = try record(
            pid: 426, name: "WindowServer", started: started,
            hourlyGigabytes: [1.9, 2.0, 1.8, 1.9, 2.0, 1.9, 1.9])

        let board = try store.longGrowthBoard(liveIdentities: [leaking, steady], now: now)
        XCTAssertEqual(Set(board.keys), [leaking])
        let growth = try XCTUnwrap(board[leaking])
        XCTAssertEqual(growth.current, 35.38 * gb, accuracy: 1e6)
        XCTAssertEqual(growth.end, now.addingTimeInterval(-3600))
    }

    func testSkipsYoungAndExitedProcessesAndUnreadableHours() throws {
        // Started four hours ago: too young to judge, whatever its rows say.
        let young = try record(
            pid: 900, name: "young", started: now.addingTimeInterval(-4 * 3600),
            hourlyGigabytes: [1, 2, 3, 4, 5, 6, 7])
        // Growing, but no longer live.
        try record(
            pid: 901, name: "exited", started: now.addingTimeInterval(-20 * 3600),
            hourlyGigabytes: [1, 2, 3, 4, 5, 6, 7])
        // Steady growth with unreadable (zero) hours in between: the zeros are
        // gaps, not drops.
        let gappy = try record(
            pid: 902, name: "gappy", started: now.addingTimeInterval(-20 * 3600),
            hourlyGigabytes: [1, 0, 2, 3, 0, 4, 5, 6, 7])

        let board = try store.longGrowthBoard(liveIdentities: [young, gappy], now: now)
        XCTAssertEqual(Set(board.keys), [gappy])
    }
}
