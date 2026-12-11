import Foundation

/// Free space of one volume at one moment.
public struct CapacityPoint: Sendable, Hashable, Codable {
    public var ts: Int64
    public var total: Int64, free: Int64
    /// Free space counting what macOS can purge on demand; nil when the volume does not report it.
    public var freeImportant: Int64?
    public init(ts: Int64, total: Int64, free: Int64, freeImportant: Int64? = nil) {
        self.ts = ts; self.total = total; self.free = free; self.freeImportant = freeImportant
    }
    public var freePct: Double { Double(free) / Double(max(total, 1)) * 100 }
    /// Space macOS would free by itself when it is needed.
    public var purgeable: Int64 { max(0, (freeImportant ?? free) - free) }
}

/// Disk space over time, read from the daemon's volume samples and their hourly rollup.
public enum Capacity {
    public static let hour: Int64 = 3_600_000, day: Int64 = 86_400_000

    /// The newest reading for a volume.
    public static func latest(_ db: Database, mount: String = "/") throws -> CapacityPoint? {
        var p: CapacityPoint?
        try db.query("""
            SELECT s.ts, v.total, v.free, v.free_important FROM volume_sample v JOIN sample s USING (sample_id)
            WHERE v.mount = ? ORDER BY v.sample_id DESC LIMIT 1
            """, [mount]) { p = CapacityPoint(ts: $0.int(0), total: $0.int(1), free: $0.int(2), freeImportant: $0.optInt(3)) }
        return p
    }

    /// Free space from `since` to `now`: every sample for a short window, otherwise hourly values
    /// from the rollup followed by the raw samples it does not cover yet (one per ten minutes).
    public static func series(_ db: Database, mount: String = "/", since: Int64, now: Int64) throws -> [CapacityPoint] {
        var out: [CapacityPoint] = []
        var rawFrom = since
        if now - since > 6 * hour {
            try db.query("""
                SELECT bucket_ts + 3600000, total, COALESCE(free_last, free_min), free_important_last FROM volume_rollup_1h
                WHERE mount = ? AND bucket_ts >= ? AND bucket_ts + 3600000 <= ? ORDER BY bucket_ts
                """, [mount, (since / hour) * hour, now]) {
                out.append(CapacityPoint(ts: $0.int(0), total: $0.int(1), free: $0.int(2), freeImportant: $0.optInt(3)))
            }
            rawFrom = out.last?.ts ?? since
        }
        let step: Int64 = now - since > 6 * hour ? 600_000 : 1
        // With a single MAX, SQLite takes the other columns from the row that holds it: the last sample of each step.
        try db.query("""
            SELECT MAX(s.ts), v.total, v.free, v.free_important FROM volume_sample v JOIN sample s USING (sample_id)
            WHERE v.mount = ? AND s.ts > ? AND s.ts <= ? GROUP BY s.ts / ? ORDER BY 1
            """, [mount, rawFrom, now, step]) {
            out.append(CapacityPoint(ts: $0.int(0), total: $0.int(1), free: $0.int(2), freeImportant: $0.optInt(3)))
        }
        return out
    }

    public struct Forecast: Sendable, Hashable {
        /// Change of free space per day; negative while the disk fills.
        public var bytesPerDay: Double
        /// Days until no space is left at this rate; nil while free space is steady or growing.
        public var daysUntilFull: Double?
        /// How much history the trend rests on.
        public var spanDays: Double
    }

    /// A straight line through the points (least squares). Nil with less than `minSpanMs` of history:
    /// a trend over a few hours says more about one download than about the disk.
    public static func forecast(_ points: [CapacityPoint], minSpanMs: Int64 = day) -> Forecast? {
        guard let first = points.first, let last = points.last, points.count >= 3, last.ts - first.ts >= minSpanMs else { return nil }
        let xs = points.map { Double($0.ts - first.ts) / Double(day) }, ys = points.map { Double($0.free) }
        let n = Double(points.count), mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        var sxy = 0.0, sxx = 0.0
        for (x, y) in zip(xs, ys) { sxy += (x - mx) * (y - my); sxx += (x - mx) * (x - mx) }
        guard sxx > 0 else { return nil }
        let slope = sxy / sxx
        // Under 10 MB a day is noise, not a trend.
        let days = slope < -10_000_000 ? Double(last.free) / -slope : nil
        return Forecast(bytesPerDay: slope, daysUntilFull: days, spanDays: Double(last.ts - first.ts) / Double(day))
    }

    /// The forecast in words, for the CLI and the dashboard.
    public static func describe(_ f: Forecast?) -> String {
        guard let f else { return "No trend yet: it needs a day of samples." }
        let rate = Fmt.bytes(Int64(abs(f.bytesPerDay))) + " a day over the last \(Fmt.num(f.spanDays, 1)) days"
        guard let days = f.daysUntilFull else {
            return f.bytesPerDay > 10_000_000 ? "Free space is growing by \(rate)." : "Free space is steady (the last \(Fmt.num(f.spanDays, 1)) days)."
        }
        let left = days >= 60 ? "about \(Fmt.num(days / 30)) months" : (days >= 2 ? "about \(Fmt.num(days)) days" : "about \(Fmt.num(days * 24)) hours")
        return "Free space is falling by \(rate); at this rate the disk is full in \(left)."
    }
}
