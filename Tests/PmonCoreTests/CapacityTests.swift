import XCTest
@testable import PmonCore

final class CapacityTests: XCTestCase {
    let gb: Int64 = 1_000_000_000
    let now: Int64 = 1_800_000_000_000

    func db() throws -> Database {
        let db = try Database(path: tempDir(self) + "/c.db")
        try Migrations.migrate(db)
        try db.run("INSERT INTO boot (boot_id, session_uuid, boot_ts) VALUES (1, 'b', 0)")
        return db
    }

    /// One sample a minute for `hours`, free space falling by `perHour`, ending at `last` bytes free now.
    func fill(_ db: Database, hours: Int, perHour: Int64, last: Int64) throws {
        for m in 0...(hours * 60) {
            let ts = now - Int64(hours * 60 - m) * 60_000
            let free = last + perHour * Int64(hours * 60 - m) / 60
            try db.run("INSERT INTO sample (sample_id, ts, boot_id, dt_ms, tier) VALUES (?, ?, 1, 60000, 1)", [m + 1, ts])
            try db.run("INSERT INTO volume_sample (sample_id, mount, total, free, free_important) VALUES (?, '/', ?, ?, ?)",
                       [m + 1, 250 * gb, free, free + gb])
        }
    }

    func testForecast() {
        func points(days: Double, perDay: Int64, last: Int64) -> [CapacityPoint] {
            (0...Int(days * 24)).map { h in
                CapacityPoint(ts: now - Int64(days * 24 - Double(h)) * Capacity.hour, total: 250 * gb, free: last - perDay * Int64(Int(days * 24) - h) / 24 * -1)
            }
        }
        let falling = Capacity.forecast(points(days: 3, perDay: 2 * gb, last: 10 * gb))
        XCTAssertEqual(falling?.bytesPerDay ?? 0, -2e9, accuracy: 2e7)
        XCTAssertEqual(falling?.daysUntilFull ?? 0, 5, accuracy: 0.1)
        XCTAssertEqual(falling?.spanDays ?? 0, 3, accuracy: 0.01)
        XCTAssertTrue(Capacity.describe(falling).contains("full in about 5 days"), Capacity.describe(falling))
        XCTAssertNil(Capacity.forecast(points(days: 0.5, perDay: 2 * gb, last: 10 * gb)), "half a day is not a trend")
        let rising = Capacity.forecast(points(days: 3, perDay: -gb, last: 10 * gb))
        XCTAssertNotNil(rising)
        XCTAssertNil(rising?.daysUntilFull)
        XCTAssertTrue(Capacity.describe(nil).contains("needs a day"))
    }

    func testHourlyRollupAndSeries() throws {
        let db = try db()
        try fill(db, hours: 30, perHour: gb, last: 20 * gb)
        try Rollup(db: db).run(now: now)
        // The hour that ended most recently: lowest and last value are its final sample.
        let lastHour = ((now - 120_000) / Capacity.hour) * Capacity.hour - Capacity.hour
        var row: (Int64, Int64, Int64, Int64) = (0, 0, 0, 0)
        try db.query("SELECT total, free_min, free_last, free_important_last FROM volume_rollup_1h WHERE mount = '/' AND bucket_ts = ?", [lastHour]) {
            row = ($0.int(0), $0.int(1), $0.int(2), $0.int(3))
        }
        let expected = try XCTUnwrap(db.scalarInt("""
            SELECT v.free FROM volume_sample v JOIN sample s USING (sample_id) WHERE s.ts < ? ORDER BY s.ts DESC LIMIT 1
            """, [lastHour + Capacity.hour]))
        XCTAssertEqual(row.0, 250 * gb)
        XCTAssertEqual(row.1, expected, "free space only fell, so the minimum is the last sample")
        XCTAssertEqual(row.2, expected)
        XCTAssertEqual(row.3, expected + gb)

        let latest = try XCTUnwrap(Capacity.latest(db))
        XCTAssertEqual(latest.free, 20 * gb)
        XCTAssertEqual(latest.purgeable, gb)
        XCTAssertEqual(latest.freePct, 8, accuracy: 0.001)

        // A long window: hourly points first, then the raw tail, in time order and ending now.
        let long = try Capacity.series(db, since: now - 30 * Capacity.hour, now: now)
        XCTAssertEqual(long.map(\.ts), long.map(\.ts).sorted())
        XCTAssertEqual(long.last?.ts, now)
        XCTAssertEqual(long.last?.free, 20 * gb)
        XCTAssertTrue((30...60).contains(long.count), "\(long.count) points, not one per minute")
        // A short window: every sample.
        XCTAssertEqual(try Capacity.series(db, since: now - Capacity.hour, now: now).count, 60)
        let f = try XCTUnwrap(Capacity.forecast(long))
        XCTAssertEqual(f.bytesPerDay, -24e9, accuracy: 5e8)

        // Raw samples go after 48 hours; the rollup stays for the trend.
        _ = try Retention(db: db, policy: RetentionPolicy()).run(now: now + 72 * Capacity.hour, rolledUpTo: now + 1)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM volume_sample"), 0)
        XCTAssertGreaterThan(try db.scalarInt("SELECT COUNT(*) FROM volume_rollup_1h") ?? 0, 25)
        _ = try Retention(db: db, policy: RetentionPolicy()).run(now: now + 500 * Capacity.day, rolledUpTo: now)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM volume_rollup_1h"), 0)
    }

    func testDiskFillingFinding() throws {
        let db = try db()
        try db.run("INSERT INTO app (app_id, key, name, kind) VALUES (9, 'pmon.machine', 'This Mac', 'system')")
        // Five days of hourly values, 3 GB less each day, 60 GB (24 %) left: not nearly full, but full in 20 days.
        func rollup(perDay: Int64, last: Int64) throws {
            try db.run("DELETE FROM volume_rollup_1h")
            for h in 0..<120 {
                let free = last + perDay * Int64(119 - h) / 24
                try db.run("INSERT INTO volume_rollup_1h (bucket_ts, mount, total, free_min, free_last) VALUES (?, '/', ?, ?, ?)",
                           [(now / Capacity.hour) * Capacity.hour - Int64(120 - h) * Capacity.hour, 250 * gb, free, free])
            }
        }
        func kinds() throws -> [String] {
            var out: [String] = []
            try db.query("SELECT kind FROM finding WHERE status = 'open' ORDER BY kind") { out.append($0.text(0)) }
            return out
        }
        try rollup(perDay: 3 * gb, last: 60 * gb)
        try Findings(db: db).run(now: now, machineApp: 9)
        XCTAssertEqual(try kinds(), [], "20 days away is not urgent")

        try rollup(perDay: 12 * gb, last: 60 * gb)
        try Findings(db: db).run(now: now, machineApp: 9)
        XCTAssertEqual(try kinds(), ["disk_filling"])
        let f = try XCTUnwrap(Queries.findings(db, includeClosed: false).first)
        XCTAssertEqual((f.evidence["days_left"] as? NSNumber)?.doubleValue ?? 0, 5, accuracy: 0.2)
        XCTAssertEqual((f.evidence["gb_per_day"] as? NSNumber)?.doubleValue ?? 0, 12, accuracy: 0.3)
        let sentence = Queries.sentence(f)
        XCTAssertTrue(sentence.contains("12.0 GB a day") && sentence.contains("`pmon disk`"), sentence)
    }

    /// A database from before the storage work gets its rollup filled from the raw samples it still has.
    func testMigrationBackfillsTheRollup() throws {
        let path = tempDir(self) + "/old.db"
        let old = try Database(path: path)
        for step in Migrations.steps where step.version <= 7 {
            try old.exec(step.sql)
            try old.exec("PRAGMA user_version = \(step.version)")
        }
        try old.run("INSERT INTO boot (boot_id, session_uuid, boot_ts) VALUES (1, 'b', 0)")
        let hour = (now / Capacity.hour) * Capacity.hour
        for (i, free) in [30 * gb, 28 * gb, 29 * gb].enumerated() {
            try old.run("INSERT INTO sample (sample_id, ts, boot_id, dt_ms, tier) VALUES (?, ?, 1, 60000, 1)", [i + 1, hour + Int64(i) * 60_000])
            try old.run("INSERT INTO volume_sample (sample_id, mount, total, free) VALUES (?, '/', ?, ?)", [i + 1, 250 * gb, free])
        }
        XCTAssertEqual(try Migrations.migrate(old), Migrations.latestVersion - 7)
        var row: (Int64, Int64) = (0, 0)
        try old.query("SELECT free_min, free_last FROM volume_rollup_1h WHERE bucket_ts = ?", [hour]) { row = ($0.int(0), $0.int(1)) }
        XCTAssertEqual(row.0, 28 * gb)
        XCTAssertEqual(row.1, 29 * gb)
        XCTAssertEqual(try Capacity.latest(old)?.freeImportant, nil)
    }
}
