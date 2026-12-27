import Foundation
import GRDB

/// Opens and migrates the MacPerfMonitor SQLite database (via GRDB) and vends the
/// shared `DatabasePool`.
public enum MacPerfMonitorDatabase {
    /// Default on-disk location: ~/Library/Application Support/MacPerformanceMonitor/macperfmonitor.sqlite
    /// (a build with its own bundle identifier uses that as the folder name).
    public static func defaultURL() -> URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        // Full product name to share one Application Support directory with the
        // licensing layer (LicensePaths also uses "MacPerformanceMonitor").
        let dir = base.appendingPathComponent(
            AppIdentity.supportDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("macperfmonitor.sqlite")
    }

    /// Open a pool at `url` (or in-memory when `url` is nil), running migrations.
    public static func makePool(url: URL? = nil) throws -> DatabasePool {
        var config = Configuration()
        config.prepareDatabase { db in
            // NB: only read-safe pragmas here — prepareDatabase also runs on the
            // pool's read-only reader connections, where a write pragma (e.g.
            // `auto_vacuum`) fails. Auto-vacuum is set writer-side below.
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        let pool: DatabasePool
        if let url {
            pool = try DatabasePool(path: url.path, configuration: config)
        } else {
            // In-memory pools are not supported by GRDB; use a temp file.
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("macperfmonitor-\(UUID().uuidString).sqlite")
            pool = try DatabasePool(path: temp.path, configuration: config)
        }
        // Take WAL checkpointing off the per-commit hot path, before anything
        // here writes. SQLite's default auto-checkpoint fires a synchronous
        // checkpoint + fsync at the first commit once the WAL passes 1000
        // pages, which on the per-tick sample inserts meant a full fsync every
        // couple of seconds, the app's #1 CPU cost. It also made launch slow:
        // the app never closes the pool, so the previous session's WAL (up to
        // ~55 MB at 1 s logging) is still there, and the migration and agent
        // view writes below checkpointed all of it synchronously on the main
        // thread (~0.7 s). Disable it on the writer connection (meaningless on
        // the read-only readers, so it is not in prepareDatabase); the sampler
        // checkpoints explicitly off the main thread instead
        // (`SampleStore.checkpoint`), which also flushes the inherited WAL.
        try pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
        }
        try migrator.migrate(pool)
        // Read-only views for AI agents, recreated so they always match the
        // schema just migrated to. Best-effort: agents are optional.
        try? pool.write { db in
            try AgentViews.install(db)
            try AgentViews.recordMacFacts(
                db, cpuCores: ProcessInfo.processInfo.processorCount,
                performanceCores: AgentGuide.sysctlInt("hw.perflevel0.logicalcpu") ?? 0,
                efficiencyCores: AgentGuide.sysctlInt("hw.perflevel1.logicalcpu") ?? 0,
                memoryBytes: ProcessInfo.processInfo.physicalMemory)
        }
        try? ensureIncrementalAutoVacuum(pool)
        return pool
    }

    /// Put the database into incremental auto-vacuum mode (writer-side, since the
    /// pragma cannot run on the pool's read-only connections), so the size cap can
    /// reclaim space. Changing the mode requires a one-time `VACUUM`, which cannot
    /// run inside a transaction; afterwards this is a cheap no-op. Best-effort: a
    /// failure (e.g. low disk) leaves the database usable, just non-shrinking.
    private static func ensureIncrementalAutoVacuum(_ pool: DatabasePool) throws {
        try pool.writeWithoutTransaction { db in
            let mode = try Int.fetchOne(db, sql: "PRAGMA auto_vacuum") ?? 0
            guard mode != 2 else { return }  // 2 == INCREMENTAL, already converted
            try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
            try db.execute(sql: "VACUUM")
        }
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-schema") { db in
            try db.execute(sql: Schema.v1)
        }
        // Carry file descriptors and disk I/O into the minute/hour aggregates so
        // those metrics can be charted over the long (24-hour and 7-day) trend
        // spans, not just the raw 2-hour window. FD keeps the per-bucket peak;
        // disk keeps the per-bucket maximum cumulative counter (it is monotonic,
        // so the maximum is the end-of-bucket total and a rate can be derived
        // between buckets). Existing rows default to zero.
        migrator.registerMigration("v2-fd-disk-aggregates") { db in
            try db.execute(sql: Schema.v2)
        }
        // Carry total CPU into the system minute/hour aggregates so the dashboard
        // CPU timeline has data over the long (24-hour and 7-day) trend spans,
        // not just the raw 2-hour window. `cpu_avg` is the per-bucket mean,
        // `cpu_max` the per-bucket peak; both default to zero for existing rows.
        migrator.registerMigration("v3-system-cpu-aggregates") { db in
            try db.execute(sql: Schema.v3)
        }
        // Carry battery state into the system samples and aggregates (so the
        // battery charge/power/health timelines work over the long trend spans),
        // and per-process energy into the process samples and aggregates (so the
        // Battery tab's top-energy-users leaderboard can be ranked over any
        // window). Mirrors the v3 CPU columns; existing rows default to zero.
        migrator.registerMigration("v4-battery") { db in
            try db.execute(sql: Schema.v4)
        }
        // The "top consumers" leaderboard and leak board aggregate the raw tier
        // over a window, grouped by process. With only the PK (process_id,
        // timestamp) and a lone timestamp index, the planner cannot both seek the
        // timestamp range and group by process without a full PK scan plus a
        // rowid lookup per row — on a busy machine that is ~2M scattered reads of
        // the whole table every refresh, which pegged a core. This composite is
        // ordered to satisfy the GROUP BY in-place and *covers* every column the
        // aggregates touch, so the query is answered from the index alone
        // (planner: "SCAN USING COVERING INDEX", ~7x faster, no table I/O).
        migrator.registerMigration("v5-consumer-covering-index") { db in
            try db.execute(sql: Schema.v5)
        }
        // Carry network throughput into the system samples/aggregates (so the
        // download/upload timelines work over the long trend spans) and the
        // per-process throughput into the process samples/aggregates (so the
        // top-network-apps leaderboard can be ranked over any window). All rates
        // are bytes/second; mirrors the v4 battery/energy columns. Existing rows
        // default to zero, which reads as "no traffic recorded".
        migrator.registerMigration("v6-network") { db in
            try db.execute(sql: Schema.v6)
        }
        // Capture each process's code-signing Team Identifier so process groups
        // can match "everything signed by vendor X", including unbundled root
        // daemons that have no bundle id. Lives on `processes` only — group
        // aggregation resolves a set of process ids first, then filters the
        // sample/aggregate tiers by `process_id IN (…)`, so the minute/hour
        // tables need no new column. Existing rows stay null until re-seen.
        migrator.registerMigration("v7-team-id") { db in
            try db.execute(sql: Schema.v7)
        }
        // Carry per-process peak CPU into the minute/hour aggregates so a group's
        // CPU can be shown as a windowed peak (the "Peak" toggle), not only the
        // mean. `cpu_max` is the bucket's highest raw `cpu_percent`; mirrors the
        // footprint/energy/network peaks already stored beside it. Existing rows
        // default to zero; the group query coalesces a zero up to `cpu_avg`, so a
        // pre-upgrade bucket never reads back as a zero peak.
        migrator.registerMigration("v8-process-cpu-peak") { db in
            try db.execute(sql: Schema.v8)
        }
        // The 6h/24h/7d leaderboards (and the group boards on those windows)
        // aggregate the minute/hour tiers with `WHERE bucket >= ? GROUP BY
        // process_id`. The tiers' only indexes were the (process_id, bucket) PK
        // and a bare bucket index — neither covers the aggregated columns, so
        // the planner full-scanned the PK with a table lookup per row: on a
        // week-old database that is millions of rows per refresh (measured
        // ~400 ms for 24 h). These mirror the raw tier's v5 covering index but
        // lead with `bucket` so a window reads only its own range; the bounded
        // ANALYZE gives the planner the statistics to pick between them and the
        // PK skip-scan (both beat the full scan; measured ~1.8x on 24 h and
        // ~4x on 6 h against a 445 MB production database).
        migrator.registerMigration("v9-aggregate-covering-indexes") { db in
            try db.execute(sql: Schema.v9)
            try db.execute(sql: "PRAGMA analysis_limit = 1000")
            try db.execute(sql: "ANALYZE")
        }
        // Network was added after the original raw consumer index, so reading
        // `net_total` forced a table lookup for every matching raw row. Rebuild
        // that index as genuinely covering, and index process last-seen time so
        // group membership and dimension pruning do not scan the whole catalog.
        migrator.registerMigration("v10-raw-network-and-process-age-indexes") { db in
            try db.execute(sql: Schema.v10)
            try db.execute(sql: "PRAGMA analysis_limit = 1000")
            try db.execute(sql: "ANALYZE")
        }
        // Physical block-device activity from IOKit. Read/write throughput and
        // IOPS are instantaneous system rates; minute/hour tiers retain each
        // direction's mean and peak like network throughput.
        migrator.registerMigration("v11-system-disk-activity") { db in
            try db.execute(sql: Schema.v11)
        }
        // Disk service latency, utilization, and boot volume free space for the
        // Disk page's history charts. Unlike v11 these columns are nullable on
        // purpose: a tick with zero IO has no latency (charting it as 0 ms
        // would paint an implausibly fast disk), and the boot volume figures
        // are absent until the first statfs succeeds. Free space rolls up as
        // avg plus MIN, not max: the alarming extremum for free space is the
        // low water mark.
        migrator.registerMigration("v12-disk-detail") { db in
            try db.execute(sql: Schema.v12)
        }
        // GPU: device utilisation and power plus Neural Engine power on the
        // system rows (nullable: a tick that did not read the GPU stores
        // nothing, not 0), and per-process GPU time and share on the process
        // rows, rolled up like CPU.
        migrator.registerMigration("v13-gpu") { db in
            try db.execute(sql: Schema.v13)
        }
        // Thermal: per-domain die temperatures (hottest sensor), the fastest
        // fan, and macOS's thermal pressure verdict on the system rows. All
        // nullable like the GPU columns: a tick that did not read the SMC
        // stores nothing, not 0. Rollups keep max as well as avg because the
        // spikes are the point of thermal history; a plain average would
        // erase exactly the moments users go looking for.
        migrator.registerMigration("v14-thermal") { db in
            try db.execute(sql: Schema.v14)
        }
        // Per-domain sensor temperatures: the rest of the sensor groups the
        // Hardware tab charts (P and E core die separately, airflow, skin,
        // wireless, voltage rails, and the unidentified tail). Without these
        // those charts could only ever show the current session, losing their
        // trend on every restart. Max rollups, like the other thermal columns.
        migrator.registerMigration("v15-sensor-domains") { db in
            try db.execute(sql: Schema.v15)
        }
        // The kernel's 1, 5 and 15 minute load averages. Until now the load
        // card drew them from a ring in memory, which emptied every time the
        // Processes tab was remounted and never reached the longer ranges.
        // The 1 minute figure keeps its bucket maximum for the band; the 5 and
        // 15 minute figures are already averages, so a mean is enough.
        migrator.registerMigration("v16-load-averages") { db in
            try db.execute(sql: Schema.v16)
        }
        // Keep full ranges, sensor-valid weights and the actual bucket width.
        // These columns deliberately have no defaults or backfill: a legacy
        // average cannot recover a discarded minimum or a sensor sample count.
        migrator.registerMigration("v17-system-history-statistics") { db in
            try db.execute(sql: Schema.v17)
        }
        migrator.registerMigration("v18-swap-activity") { db in
            for (column, type) in [
                ("swap_sample_valid", "INTEGER"), ("pressure_sample_valid", "INTEGER"),
                ("swap_in_rate", "REAL"), ("swap_out_rate", "REAL"),
                ("swap_in_pages_delta", "INTEGER"), ("swap_out_pages_delta", "INTEGER"),
                ("memory_page_size", "INTEGER"), ("memory_interval", "REAL"),
            ] {
                try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN \(column) \(type)")
            }
            for table in ["system_minute", "system_hour"] {
                for column in [
                    "swap_in_avg", "swap_out_avg", "swap_in_max", "swap_out_max",
                    "swap_activity_seconds",
                ] {
                    try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) REAL")
                }
            }
        }
        migrator.registerMigration("v19-battery-lifetime") { db in
            try db.execute(
                sql: """
                    CREATE TABLE battery_daily (
                        battery_id TEXT NOT NULL,
                        day REAL NOT NULL,
                        observed_at REAL NOT NULL,
                        health_percent REAL,
                        cycle_count INTEGER,
                        full_capacity_mah INTEGER,
                        design_capacity_mah INTEGER,
                        PRIMARY KEY (battery_id, day)
                    );
                    CREATE INDEX idx_battery_daily_day ON battery_daily(day);
                    """)
        }
        migrator.registerMigration("v20-energy-history") { db in
            for table in ["system_samples", "system_minute", "system_hour"] {
                for (column, type) in [
                    ("energy_battery_id", "TEXT"), ("energy_state", "TEXT"),
                    ("energy_estimate_source", "TEXT"), ("energy_observed_at", "REAL"),
                ] {
                    try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
                }
                for metric in [
                    "charge", "power", "flow", "temperature", "runtime", "full_runtime", "to_full",
                ] {
                    try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN energy_\(metric) REAL")
                    if table != "system_samples" {
                        for suffix in ["min", "max", "samples"] {
                            try db.execute(
                                sql:
                                    "ALTER TABLE \(table) ADD COLUMN energy_\(metric)_\(suffix) REAL"
                            )
                        }
                    }
                }
            }
        }
        migrator.registerMigration("v21-ane-accounting") { db in
            try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN ane_time REAL")
            try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN ane_partial INTEGER")
            for table in ["system_minute", "system_hour"] {
                for (column, type) in [
                    ("ane_time_avg", "REAL"), ("ane_time_min", "REAL"), ("ane_time_max", "REAL"),
                    ("ane_time_samples", "INTEGER"), ("ane_partial", "INTEGER"),
                ] {
                    try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
                }
            }
        }
        migrator.registerMigration("v22-ane-power-source") { db in
            try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN ane_power_observed_at REAL")
            try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN ane_power_interval REAL")
            for table in ["system_minute", "system_hour"] {
                try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN ane_power_min REAL")
                try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN ane_power_samples INTEGER")
            }
        }
        migrator.registerMigration("v23-gpu-memory-history") { db in
            try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN gpu_memory INTEGER")
            for table in ["system_minute", "system_hour"] {
                for (column, type) in [
                    ("gpu_memory_avg", "REAL"), ("gpu_memory_min", "REAL"),
                    ("gpu_memory_max", "REAL"), ("gpu_memory_samples", "INTEGER"),
                ] {
                    try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
                }
            }
        }
        migrator.registerMigration("v24-gpu-awake-history") { db in
            try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN gpu_active REAL")
            for table in ["system_minute", "system_hour"] {
                for (column, type) in [
                    ("gpu_active_avg", "REAL"), ("gpu_active_min", "REAL"),
                    ("gpu_active_max", "REAL"), ("gpu_active_samples", "INTEGER"),
                ] {
                    try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
                }
            }
        }
        migrator.registerMigration("v25-gpu-bandwidth-history") { db in
            for metric in ["gpu_bw_read", "gpu_bw_write", "gpu_bw_total"] {
                try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN \(metric) REAL")
                for table in ["system_minute", "system_hour"] {
                    for suffix in ["avg", "min", "max", "samples"] {
                        let type = suffix == "samples" ? "INTEGER" : "REAL"
                        try db.execute(
                            sql: "ALTER TABLE \(table) ADD COLUMN \(metric)_\(suffix) \(type)")
                    }
                }
            }
        }
        migrator.registerMigration("v26-gpu-clock-history") { db in
            try db.execute(sql: "ALTER TABLE system_samples ADD COLUMN gpu_clock REAL")
            for table in ["system_minute", "system_hour"] {
                for (column, type) in [
                    ("gpu_clock_avg", "REAL"), ("gpu_clock_min", "REAL"),
                    ("gpu_clock_max", "REAL"), ("gpu_clock_samples", "INTEGER"),
                ] {
                    try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
                }
            }
        }
        migrator.registerMigration("v27-process-command-label") { db in
            // The script an interpreter runs (`CommandLabel`), so history and
            // the agent views can tell one python3 from another. Only the
            // label is stored, never the full command line.
            try db.execute(sql: "ALTER TABLE processes ADD COLUMN command_label TEXT")
        }
        return migrator
    }
}

enum Schema {
    static let v1 = """
        CREATE TABLE system_samples (
            timestamp REAL PRIMARY KEY,
            total_ram INTEGER NOT NULL,
            free INTEGER NOT NULL,
            active INTEGER NOT NULL,
            inactive INTEGER NOT NULL,
            wired INTEGER NOT NULL,
            speculative INTEGER NOT NULL,
            compressed INTEGER NOT NULL,
            app_memory INTEGER NOT NULL,
            cached_files INTEGER NOT NULL,
            swap_total INTEGER NOT NULL,
            swap_used INTEGER NOT NULL,
            pressure_level INTEGER NOT NULL,
            pressure_percent REAL NOT NULL,
            page_ins INTEGER NOT NULL,
            page_outs INTEGER NOT NULL,
            compressions INTEGER NOT NULL,
            decompressions INTEGER NOT NULL,
            page_ins_delta INTEGER NOT NULL,
            page_outs_delta INTEGER NOT NULL,
            compressions_delta INTEGER NOT NULL,
            decompressions_delta INTEGER NOT NULL,
            cpu_load REAL NOT NULL
        );

        CREATE TABLE processes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            pid INTEGER NOT NULL,
            start_time REAL NOT NULL,
            name TEXT NOT NULL,
            executable_path TEXT,
            bundle_id TEXT,
            uid INTEGER NOT NULL,
            architecture TEXT NOT NULL,
            is_translated INTEGER NOT NULL,
            first_seen REAL NOT NULL,
            last_seen REAL NOT NULL,
            UNIQUE(pid, start_time)
        );

        CREATE TABLE process_samples (
            process_id INTEGER NOT NULL REFERENCES processes(id) ON DELETE CASCADE,
            timestamp REAL NOT NULL,
            phys_footprint INTEGER NOT NULL,
            resident_size INTEGER NOT NULL,
            virtual_size INTEGER NOT NULL,
            lifetime_max_footprint INTEGER NOT NULL,
            cpu_percent REAL NOT NULL,
            cpu_user INTEGER NOT NULL,
            cpu_system INTEGER NOT NULL,
            thread_count INTEGER NOT NULL,
            fd_total INTEGER NOT NULL,
            fd_vnode INTEGER NOT NULL,
            fd_socket INTEGER NOT NULL,
            fd_pipe INTEGER NOT NULL,
            fd_other INTEGER NOT NULL,
            disk_read INTEGER NOT NULL,
            disk_written INTEGER NOT NULL,
            data_source TEXT NOT NULL,
            footprint_readable INTEGER NOT NULL,
            PRIMARY KEY (process_id, timestamp)
        );
        CREATE INDEX idx_process_samples_ts ON process_samples(timestamp);

        CREATE TABLE process_minute (
            process_id INTEGER NOT NULL,
            bucket REAL NOT NULL,
            footprint_min INTEGER NOT NULL,
            footprint_avg INTEGER NOT NULL,
            footprint_max INTEGER NOT NULL,
            cpu_avg REAL NOT NULL,
            samples INTEGER NOT NULL,
            PRIMARY KEY (process_id, bucket)
        );
        CREATE INDEX idx_process_minute_bucket ON process_minute(bucket);

        CREATE TABLE process_hour (
            process_id INTEGER NOT NULL,
            bucket REAL NOT NULL,
            footprint_min INTEGER NOT NULL,
            footprint_avg INTEGER NOT NULL,
            footprint_max INTEGER NOT NULL,
            cpu_avg REAL NOT NULL,
            samples INTEGER NOT NULL,
            PRIMARY KEY (process_id, bucket)
        );
        CREATE INDEX idx_process_hour_bucket ON process_hour(bucket);

        CREATE TABLE system_minute (
            bucket REAL PRIMARY KEY,
            pressure_avg REAL NOT NULL,
            pressure_max REAL NOT NULL,
            app_avg INTEGER NOT NULL,
            wired_avg INTEGER NOT NULL,
            compressed_avg INTEGER NOT NULL,
            cached_avg INTEGER NOT NULL,
            swap_used_avg INTEGER NOT NULL,
            samples INTEGER NOT NULL
        );

        CREATE TABLE system_hour (
            bucket REAL PRIMARY KEY,
            pressure_avg REAL NOT NULL,
            pressure_max REAL NOT NULL,
            app_avg INTEGER NOT NULL,
            wired_avg INTEGER NOT NULL,
            compressed_avg INTEGER NOT NULL,
            cached_avg INTEGER NOT NULL,
            swap_used_avg INTEGER NOT NULL,
            samples INTEGER NOT NULL
        );

        CREATE TABLE meta (
            key TEXT PRIMARY KEY,
            value REAL NOT NULL
        );
        """

    /// Adds file-descriptor and disk-I/O aggregate columns to the minute and
    /// hour process tiers. `fd_max` is the peak descriptor count in the bucket;
    /// `disk_read_max`/`disk_written_max` are the maximum cumulative byte
    /// counters in the bucket (monotonic, so the maximum is the end-of-bucket
    /// total). Defaulting to zero keeps pre-existing aggregate rows valid.
    static let v2 = """
        ALTER TABLE process_minute ADD COLUMN fd_max INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE process_minute ADD COLUMN disk_read_max INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE process_minute ADD COLUMN disk_written_max INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN fd_max INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN disk_read_max INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN disk_written_max INTEGER NOT NULL DEFAULT 0;
        """

    /// Adds total-CPU aggregate columns to the system minute and hour tiers.
    /// `cpu_avg` is the bucket mean and `cpu_max` the bucket peak of the raw
    /// `system_samples.cpu_load` (a 0...1 fraction). Defaulting to zero keeps
    /// pre-existing aggregate rows valid.
    static let v3 = """
        ALTER TABLE system_minute ADD COLUMN cpu_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN cpu_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN cpu_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN cpu_max REAL NOT NULL DEFAULT 0;
        """

    /// Adds battery state to the system tiers and per-process energy to the
    /// process tiers. On `system_samples`: charge %, power (W), charging flag,
    /// health %, cycle count, temperature (°C), and a present flag (so history
    /// distinguishes a real reading from a battery-less Mac). The system
    /// minute/hour tiers carry the chartable means plus a cycle-count max. On
    /// `process_samples`: the cumulative energy counter and the per-tick
    /// energy-impact figure; the process minute/hour tiers carry its mean and
    /// peak. Defaulting to zero keeps pre-existing rows valid.
    static let v4 = """
        ALTER TABLE system_samples ADD COLUMN battery_present INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN battery_charge REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN battery_power REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN battery_charging INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN battery_health REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN battery_cycles INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN battery_temp REAL NOT NULL DEFAULT 0;

        ALTER TABLE system_minute ADD COLUMN battery_charge_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN battery_power_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN battery_health_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN battery_cycles_max INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN battery_temp_avg REAL NOT NULL DEFAULT 0;

        ALTER TABLE system_hour ADD COLUMN battery_charge_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN battery_power_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN battery_health_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN battery_cycles_max INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN battery_temp_avg REAL NOT NULL DEFAULT 0;

        ALTER TABLE process_samples ADD COLUMN energy INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE process_samples ADD COLUMN energy_impact REAL NOT NULL DEFAULT 0;

        ALTER TABLE process_minute ADD COLUMN energy_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_minute ADD COLUMN energy_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN energy_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN energy_max REAL NOT NULL DEFAULT 0;
        """

    /// Covering index for the windowed per-process aggregates over the raw tier
    /// (`HistoryQuery.rawConsumers`, `LeakBoard`'s raw fast path). Leading with
    /// `process_id` lets the GROUP BY drain in index order (no temp b-tree);
    /// `timestamp` next bounds each group's window; the trailing columns are
    /// every field those queries read, so the scan never touches the table.
    static let v5 = """
        CREATE INDEX idx_process_samples_consumer
            ON process_samples(process_id, timestamp, footprint_readable,
                               phys_footprint, cpu_percent, energy_impact);
        """

    /// Adds network throughput (bytes/second) to the system and process tiers.
    /// On `system_samples`: instantaneous download/upload rates. The system
    /// minute/hour tiers carry each direction's bucket mean and peak. On
    /// `process_samples`: the per-process total throughput; the process
    /// minute/hour tiers carry its mean and peak. Defaulting to zero keeps
    /// pre-existing rows valid (they read as no recorded traffic).
    static let v6 = """
        ALTER TABLE system_samples ADD COLUMN net_in REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN net_out REAL NOT NULL DEFAULT 0;

        ALTER TABLE system_minute ADD COLUMN net_in_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN net_in_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN net_out_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN net_out_max REAL NOT NULL DEFAULT 0;

        ALTER TABLE system_hour ADD COLUMN net_in_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN net_in_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN net_out_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN net_out_max REAL NOT NULL DEFAULT 0;

        ALTER TABLE process_samples ADD COLUMN net_total REAL NOT NULL DEFAULT 0;

        ALTER TABLE process_minute ADD COLUMN net_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_minute ADD COLUMN net_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN net_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN net_max REAL NOT NULL DEFAULT 0;
        """

    /// Adds the code-signing Team Identifier to the process identity row. Only
    /// the `processes` table needs it: group membership resolves to a set of
    /// `processes.id`, after which the sample/aggregate tiers are filtered by
    /// `process_id`. Nullable, so pre-existing rows (and unsigned binaries) read
    /// as "no team", and the upsert backfills it the next time a process is seen.
    static let v7 = """
        ALTER TABLE processes ADD COLUMN team_id TEXT;
        """

    /// Adds a per-process peak-CPU column to the minute and hour process tiers,
    /// mirroring `footprint_max` / `energy_max` / `net_max`. `cpu_max` is the
    /// bucket's highest raw `process_samples.cpu_percent` (percent of one core).
    /// Defaulting to zero keeps pre-existing aggregate rows valid; the group
    /// query coalesces a zero up to `cpu_avg`, so an old bucket never reads back
    /// as a zero peak.
    static let v8 = """
        ALTER TABLE process_minute ADD COLUMN cpu_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN cpu_max REAL NOT NULL DEFAULT 0;
        """

    /// Covering indexes for the windowed per-process aggregates over the
    /// minute/hour tiers (`HistoryQuery.aggregateConsumers`, the group boards).
    /// Leading with `bucket` bounds the scan to the requested window (the v5 raw
    /// index leads with `process_id` instead because the raw tier is only ever
    /// two hours deep — here the tiers span days to months, so the window range
    /// is what matters); the trailing columns are every field those queries
    /// read, so the scan never touches the table. Maintained on writes that
    /// happen once a minute/hour, so the write amplification is negligible.
    static let v9 = """
        CREATE INDEX idx_process_minute_consumer
            ON process_minute(bucket, process_id, samples, footprint_avg,
                              footprint_max, cpu_avg, energy_avg, net_avg);
        CREATE INDEX idx_process_hour_consumer
            ON process_hour(bucket, process_id, samples, footprint_avg,
                            footprint_max, cpu_avg, energy_avg, net_avg);
        """

    static let v10 = """
        DROP INDEX idx_process_samples_consumer;
        CREATE INDEX idx_process_samples_consumer
            ON process_samples(process_id, timestamp, footprint_readable,
                               phys_footprint, cpu_percent, energy_impact, net_total);
        CREATE INDEX idx_processes_last_seen ON processes(last_seen);
        """

    static let v11 = """
        ALTER TABLE system_samples ADD COLUMN disk_read REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN disk_write REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN disk_read_iops REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_samples ADD COLUMN disk_write_iops REAL NOT NULL DEFAULT 0;

        ALTER TABLE system_minute ADD COLUMN disk_read_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN disk_read_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN disk_write_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN disk_write_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN disk_read_iops_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN disk_read_iops_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN disk_write_iops_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_minute ADD COLUMN disk_write_iops_max REAL NOT NULL DEFAULT 0;

        ALTER TABLE system_hour ADD COLUMN disk_read_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN disk_read_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN disk_write_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN disk_write_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN disk_read_iops_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN disk_read_iops_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN disk_write_iops_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE system_hour ADD COLUMN disk_write_iops_max REAL NOT NULL DEFAULT 0;

        DROP INDEX idx_process_samples_consumer;
        CREATE INDEX idx_process_samples_consumer
            ON process_samples(process_id, timestamp, footprint_readable,
                               phys_footprint, cpu_percent, energy_impact, net_total,
                               disk_read, disk_written);
        DROP INDEX idx_process_minute_consumer;
        CREATE INDEX idx_process_minute_consumer
            ON process_minute(bucket, process_id, samples, footprint_avg,
                              footprint_max, cpu_avg, energy_avg, net_avg,
                              disk_read_max, disk_written_max);
        DROP INDEX idx_process_hour_consumer;
        CREATE INDEX idx_process_hour_consumer
            ON process_hour(bucket, process_id, samples, footprint_avg,
                            footprint_max, cpu_avg, energy_avg, net_avg,
                            disk_read_max, disk_written_max);
        """

    static let v12 = """
        ALTER TABLE system_samples ADD COLUMN disk_read_latency REAL;
        ALTER TABLE system_samples ADD COLUMN disk_write_latency REAL;
        ALTER TABLE system_samples ADD COLUMN disk_util REAL;
        ALTER TABLE system_samples ADD COLUMN boot_free INTEGER;
        ALTER TABLE system_samples ADD COLUMN boot_total INTEGER;

        ALTER TABLE system_minute ADD COLUMN disk_read_latency_avg REAL;
        ALTER TABLE system_minute ADD COLUMN disk_read_latency_max REAL;
        ALTER TABLE system_minute ADD COLUMN disk_write_latency_avg REAL;
        ALTER TABLE system_minute ADD COLUMN disk_write_latency_max REAL;
        ALTER TABLE system_minute ADD COLUMN disk_util_avg REAL;
        ALTER TABLE system_minute ADD COLUMN disk_util_max REAL;
        ALTER TABLE system_minute ADD COLUMN boot_free_avg INTEGER;
        ALTER TABLE system_minute ADD COLUMN boot_free_min INTEGER;
        ALTER TABLE system_minute ADD COLUMN boot_total INTEGER;

        ALTER TABLE system_hour ADD COLUMN disk_read_latency_avg REAL;
        ALTER TABLE system_hour ADD COLUMN disk_read_latency_max REAL;
        ALTER TABLE system_hour ADD COLUMN disk_write_latency_avg REAL;
        ALTER TABLE system_hour ADD COLUMN disk_write_latency_max REAL;
        ALTER TABLE system_hour ADD COLUMN disk_util_avg REAL;
        ALTER TABLE system_hour ADD COLUMN disk_util_max REAL;
        ALTER TABLE system_hour ADD COLUMN boot_free_avg INTEGER;
        ALTER TABLE system_hour ADD COLUMN boot_free_min INTEGER;
        ALTER TABLE system_hour ADD COLUMN boot_total INTEGER;
        """

    static let v13 = """
        ALTER TABLE system_samples ADD COLUMN gpu_util REAL;
        ALTER TABLE system_samples ADD COLUMN gpu_power REAL;
        ALTER TABLE system_samples ADD COLUMN ane_power REAL;

        ALTER TABLE system_minute ADD COLUMN gpu_util_avg REAL;
        ALTER TABLE system_minute ADD COLUMN gpu_util_max REAL;
        ALTER TABLE system_minute ADD COLUMN gpu_power_avg REAL;
        ALTER TABLE system_minute ADD COLUMN gpu_power_max REAL;
        ALTER TABLE system_minute ADD COLUMN ane_power_avg REAL;
        ALTER TABLE system_minute ADD COLUMN ane_power_max REAL;

        ALTER TABLE system_hour ADD COLUMN gpu_util_avg REAL;
        ALTER TABLE system_hour ADD COLUMN gpu_util_max REAL;
        ALTER TABLE system_hour ADD COLUMN gpu_power_avg REAL;
        ALTER TABLE system_hour ADD COLUMN gpu_power_max REAL;
        ALTER TABLE system_hour ADD COLUMN ane_power_avg REAL;
        ALTER TABLE system_hour ADD COLUMN ane_power_max REAL;

        ALTER TABLE process_samples ADD COLUMN gpu_time INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE process_samples ADD COLUMN gpu_percent REAL NOT NULL DEFAULT 0;

        ALTER TABLE process_minute ADD COLUMN gpu_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_minute ADD COLUMN gpu_max REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN gpu_avg REAL NOT NULL DEFAULT 0;
        ALTER TABLE process_hour ADD COLUMN gpu_max REAL NOT NULL DEFAULT 0;
        """

    static let v14 = """
        ALTER TABLE system_samples ADD COLUMN cpu_die REAL;
        ALTER TABLE system_samples ADD COLUMN gpu_die REAL;
        ALTER TABLE system_samples ADD COLUMN ssd_temp REAL;
        ALTER TABLE system_samples ADD COLUMN fan_rpm REAL;
        ALTER TABLE system_samples ADD COLUMN thermal_state INTEGER;

        ALTER TABLE system_minute ADD COLUMN cpu_die_avg REAL;
        ALTER TABLE system_minute ADD COLUMN cpu_die_max REAL;
        ALTER TABLE system_minute ADD COLUMN gpu_die_avg REAL;
        ALTER TABLE system_minute ADD COLUMN gpu_die_max REAL;
        ALTER TABLE system_minute ADD COLUMN ssd_temp_avg REAL;
        ALTER TABLE system_minute ADD COLUMN ssd_temp_max REAL;
        ALTER TABLE system_minute ADD COLUMN fan_rpm_avg REAL;
        ALTER TABLE system_minute ADD COLUMN fan_rpm_max REAL;
        ALTER TABLE system_minute ADD COLUMN thermal_state_max INTEGER;

        ALTER TABLE system_hour ADD COLUMN cpu_die_avg REAL;
        ALTER TABLE system_hour ADD COLUMN cpu_die_max REAL;
        ALTER TABLE system_hour ADD COLUMN gpu_die_avg REAL;
        ALTER TABLE system_hour ADD COLUMN gpu_die_max REAL;
        ALTER TABLE system_hour ADD COLUMN ssd_temp_avg REAL;
        ALTER TABLE system_hour ADD COLUMN ssd_temp_max REAL;
        ALTER TABLE system_hour ADD COLUMN fan_rpm_avg REAL;
        ALTER TABLE system_hour ADD COLUMN fan_rpm_max REAL;
        ALTER TABLE system_hour ADD COLUMN thermal_state_max INTEGER;
        """

    static let v15 = """
        ALTER TABLE system_samples ADD COLUMN cpu_p_die REAL;
        ALTER TABLE system_samples ADD COLUMN cpu_e_die REAL;
        ALTER TABLE system_samples ADD COLUMN airflow_temp REAL;
        ALTER TABLE system_samples ADD COLUMN skin_temp REAL;
        ALTER TABLE system_samples ADD COLUMN wireless_temp REAL;
        ALTER TABLE system_samples ADD COLUMN vrail_temp REAL;
        ALTER TABLE system_samples ADD COLUMN other_temp REAL;

        ALTER TABLE system_minute ADD COLUMN cpu_p_die_max REAL;
        ALTER TABLE system_minute ADD COLUMN cpu_e_die_max REAL;
        ALTER TABLE system_minute ADD COLUMN airflow_temp_max REAL;
        ALTER TABLE system_minute ADD COLUMN skin_temp_max REAL;
        ALTER TABLE system_minute ADD COLUMN wireless_temp_max REAL;
        ALTER TABLE system_minute ADD COLUMN vrail_temp_max REAL;
        ALTER TABLE system_minute ADD COLUMN other_temp_max REAL;

        ALTER TABLE system_hour ADD COLUMN cpu_p_die_max REAL;
        ALTER TABLE system_hour ADD COLUMN cpu_e_die_max REAL;
        ALTER TABLE system_hour ADD COLUMN airflow_temp_max REAL;
        ALTER TABLE system_hour ADD COLUMN skin_temp_max REAL;
        ALTER TABLE system_hour ADD COLUMN wireless_temp_max REAL;
        ALTER TABLE system_hour ADD COLUMN vrail_temp_max REAL;
        ALTER TABLE system_hour ADD COLUMN other_temp_max REAL;
        """

    static let v16 = """
        ALTER TABLE system_samples ADD COLUMN load_1 REAL;
        ALTER TABLE system_samples ADD COLUMN load_5 REAL;
        ALTER TABLE system_samples ADD COLUMN load_15 REAL;

        ALTER TABLE system_minute ADD COLUMN load_1_avg REAL;
        ALTER TABLE system_minute ADD COLUMN load_1_max REAL;
        ALTER TABLE system_minute ADD COLUMN load_5_avg REAL;
        ALTER TABLE system_minute ADD COLUMN load_15_avg REAL;

        ALTER TABLE system_hour ADD COLUMN load_1_avg REAL;
        ALTER TABLE system_hour ADD COLUMN load_1_max REAL;
        ALTER TABLE system_hour ADD COLUMN load_5_avg REAL;
        ALTER TABLE system_hour ADD COLUMN load_15_avg REAL;
        """

    static let v17 = """
        ALTER TABLE system_minute ADD COLUMN pressure_min REAL;
        ALTER TABLE system_minute ADD COLUMN cpu_min REAL;
        ALTER TABLE system_minute ADD COLUMN net_in_min REAL;
        ALTER TABLE system_minute ADD COLUMN net_out_min REAL;
        ALTER TABLE system_minute ADD COLUMN disk_read_min REAL;
        ALTER TABLE system_minute ADD COLUMN disk_write_min REAL;
        ALTER TABLE system_minute ADD COLUMN gpu_util_min REAL;
        ALTER TABLE system_minute ADD COLUMN load_1_min REAL;
        ALTER TABLE system_minute ADD COLUMN app_min INTEGER;
        ALTER TABLE system_minute ADD COLUMN wired_min INTEGER;
        ALTER TABLE system_minute ADD COLUMN compressed_min INTEGER;
        ALTER TABLE system_minute ADD COLUMN cached_min INTEGER;
        ALTER TABLE system_minute ADD COLUMN swap_used_min INTEGER;
        ALTER TABLE system_minute ADD COLUMN cpu_die_min REAL;
        ALTER TABLE system_minute ADD COLUMN gpu_die_min REAL;
        ALTER TABLE system_minute ADD COLUMN app_max INTEGER;
        ALTER TABLE system_minute ADD COLUMN wired_max INTEGER;
        ALTER TABLE system_minute ADD COLUMN compressed_max INTEGER;
        ALTER TABLE system_minute ADD COLUMN cached_max INTEGER;
        ALTER TABLE system_minute ADD COLUMN swap_used_max INTEGER;
        ALTER TABLE system_minute ADD COLUMN cpu_die_samples INTEGER;
        ALTER TABLE system_minute ADD COLUMN gpu_die_samples INTEGER;
        ALTER TABLE system_minute ADD COLUMN bucket_seconds REAL;

        ALTER TABLE system_hour ADD COLUMN pressure_min REAL;
        ALTER TABLE system_hour ADD COLUMN cpu_min REAL;
        ALTER TABLE system_hour ADD COLUMN net_in_min REAL;
        ALTER TABLE system_hour ADD COLUMN net_out_min REAL;
        ALTER TABLE system_hour ADD COLUMN disk_read_min REAL;
        ALTER TABLE system_hour ADD COLUMN disk_write_min REAL;
        ALTER TABLE system_hour ADD COLUMN gpu_util_min REAL;
        ALTER TABLE system_hour ADD COLUMN load_1_min REAL;
        ALTER TABLE system_hour ADD COLUMN app_min INTEGER;
        ALTER TABLE system_hour ADD COLUMN wired_min INTEGER;
        ALTER TABLE system_hour ADD COLUMN compressed_min INTEGER;
        ALTER TABLE system_hour ADD COLUMN cached_min INTEGER;
        ALTER TABLE system_hour ADD COLUMN swap_used_min INTEGER;
        ALTER TABLE system_hour ADD COLUMN cpu_die_min REAL;
        ALTER TABLE system_hour ADD COLUMN gpu_die_min REAL;
        ALTER TABLE system_hour ADD COLUMN app_max INTEGER;
        ALTER TABLE system_hour ADD COLUMN wired_max INTEGER;
        ALTER TABLE system_hour ADD COLUMN compressed_max INTEGER;
        ALTER TABLE system_hour ADD COLUMN cached_max INTEGER;
        ALTER TABLE system_hour ADD COLUMN swap_used_max INTEGER;
        ALTER TABLE system_hour ADD COLUMN cpu_die_samples INTEGER;
        ALTER TABLE system_hour ADD COLUMN gpu_die_samples INTEGER;
        ALTER TABLE system_hour ADD COLUMN bucket_seconds REAL;
        """
}

/// Small helpers for the lossless UInt64 <-> Int64 storage convention. Memory
/// figures are always well under Int64.max, so clamping never loses data.
enum SQLInt {
    static func store(_ value: UInt64) -> Int64 { Int64(clamping: value) }
    static func read(_ value: Int64) -> UInt64 { value < 0 ? 0 : UInt64(value) }
}
