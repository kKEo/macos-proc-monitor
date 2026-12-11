import Foundation

/// Schema migrations keyed on `PRAGMA user_version`. Append only: never edit a released step.
public enum Migrations {
    static let steps: [(version: Int, sql: String)] = [
        (1, Schema.v1),
        // 2: utility-QoS CPU as its own column (blame weights it differently from background),
        //    and the interval covered by process rows, which differs from the system interval.
        (2, """
            ALTER TABLE sample ADD COLUMN proc_dt_ms INTEGER;
            ALTER TABLE proc_sample ADD COLUMN cpu_util_ms INTEGER;
            ALTER TABLE app_sample ADD COLUMN cpu_util_ms INTEGER;
            ALTER TABLE app_rollup_1m ADD COLUMN cpu_util_ms INTEGER;
            ALTER TABLE app_rollup_1h ADD COLUMN cpu_util_ms INTEGER;
            ALTER TABLE app_rollup_1d ADD COLUMN cpu_util_ms INTEGER;
            """),
        // 3: processes of other users arrive from the top stream on their own, longer interval,
        //    and the residuals that make totals reconcile.
        (3, """
            ALTER TABLE sample ADD COLUMN foreign_dt_ms INTEGER;
            ALTER TABLE sys_sample ADD COLUMN foreign_cpu_ms INTEGER;
            ALTER TABLE sys_sample ADD COLUMN unknown_cpu_ms INTEGER;
            ALTER TABLE sys_sample ADD COLUMN unattributed_disk_bytes INTEGER;
            """),
        // 4: session context.
        (4, """
            ALTER TABLE sys_sample ADD COLUMN screen_locked INTEGER;
            """),
        // 5: the numbers behind each blame share, so explanations outlive the raw samples.
        (5, """
            ALTER TABLE episode_blame ADD COLUMN detail TEXT;
            """),
        // 6: small key-value state (rollup watermarks), and findings looked up by kind and app.
        (6, """
            CREATE TABLE state (key TEXT PRIMARY KEY, value INTEGER NOT NULL) WITHOUT ROWID;
            CREATE INDEX finding_open ON finding(status, kind, app_id);
            """),
        // 7: optional collectors: what a capture cost, and the disk latency probe.
        (7, """
            ALTER TABLE capture ADD COLUMN cost_ms INTEGER;
            ALTER TABLE sys_sample ADD COLUMN disk_probe_ms REAL;
            CREATE INDEX capture_episode ON capture(episode_id);
            """),
        // 8: disk space as a trend: free space counting purgeable data, and an hourly rollup per
        //    volume that outlives the raw samples. The rollup starts with what the raw samples still hold.
        (8, """
            ALTER TABLE volume_sample ADD COLUMN free_important INTEGER;
            CREATE TABLE volume_rollup_1h (
              bucket_ts INTEGER NOT NULL, mount TEXT NOT NULL, total INTEGER, free_min INTEGER, free_last INTEGER,
              free_important_last INTEGER,
              PRIMARY KEY (bucket_ts, mount)
            ) WITHOUT ROWID;
            INSERT INTO volume_rollup_1h (bucket_ts, mount, total, free_min)
              SELECT (s.ts / 3600000) * 3600000, v.mount, MAX(v.total), MIN(v.free)
              FROM volume_sample v JOIN sample s USING (sample_id) GROUP BY 1, 2;
            UPDATE volume_rollup_1h SET free_last = (
              SELECT v.free FROM volume_sample v JOIN sample s USING (sample_id)
              WHERE v.mount = volume_rollup_1h.mount AND s.ts >= bucket_ts AND s.ts < bucket_ts + 3600000
              ORDER BY s.ts DESC LIMIT 1);
            """),
    ]

    public static var latestVersion: Int { steps.last!.version }

    /// Apply every step newer than the database's current version. Returns the number applied.
    @discardableResult
    public static func migrate(_ db: Database) throws -> Int {
        let current = db.userVersion
        guard current <= latestVersion else {
            throw SQLiteError(code: 1, message: "database schema version \(current) is newer than this build supports (\(latestVersion))")
        }
        var applied = 0
        for step in steps where step.version > current {
            try db.transaction {
                try db.exec(step.sql)
                try db.exec("PRAGMA user_version = \(step.version)")
            }
            applied += 1
        }
        return applied
    }
}
