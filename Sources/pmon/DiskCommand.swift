import ArgumentParser
import Foundation
import PmonCore

struct DiskCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disk",
        abstract: "Disk space: how much is free, how fast it shrinks, what takes the space and where some can be freed.",
        discussion: """
            Free space and its trend come from the daemon's samples. What takes the space comes from a scan, \
            which runs only when asked for (`--scan`, about a minute for a home folder) and is kept for later calls \
            and for the dashboard's Storage tab. A scan of another folder (`--path`) is shown once and not kept. pmon only shows where the space went; it never deletes anything.
            """)

    @Flag(help: "Scan now instead of showing the last scan.") var scan = false
    @Option(help: "Folder to scan (default: storage.scanRoot from the configuration, normally the home folder; / is the whole data volume).")
    var path: String?
    @Option(help: "How many folders, files and items per cleanup spot to list.") var top = 10
    @Flag(help: "Output JSON.") var json = false
    @Option(help: "Database file.") var db: String = PmonPaths.database
    @Option(help: "Configuration file.") var config: String = PmonPaths.config

    func run() throws {
        let settings = (try? Config.load(path: config)) ?? Config()
        var result = ScanCache.load()
        if scan || path != nil {
            // Only a scan of the configured folder is kept: a look at one subfolder must not replace it.
            let root = path ?? settings.storage.scanRoot
            result = try runScan(root: root, options: settings.storage.scanOptions,
                                 keep: DiskScanner(root: root).root == DiskScanner(root: settings.storage.scanRoot).root)
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let capacity = Self.capacity(dbPath: db, now: now)

        if json {
            var out: [String: Any] = [:]
            if let c = capacity.latest {
                out["volume"] = ["mount": "/", "total_bytes": c.total, "free_bytes": c.free, "free_pct": c.freePct, "purgeable_bytes": c.purgeable,
                                 "sampled_ms": c.ts] as [String: Any]
            }
            if let f = capacity.forecast {
                out["trend"] = ["bytes_per_day": f.bytesPerDay, "days_until_full": f.daysUntilFull ?? NSNull(), "over_days": f.spanDays] as [String: Any]
            }
            if let r = result, let data = try? JSONEncoder().encode(r), let obj = try? JSONSerialization.jsonObject(with: data) { out["scan"] = obj }
            printJSON(out)
            return
        }

        // Free space and trend.
        if let c = capacity.latest {
            print("Disk         \(Fmt.bytes(c.total)), \(Fmt.bytes(c.free)) free (\(Fmt.num(c.freePct, 1)) %)"
                  + (c.purgeable > 100_000_000 ? "; macOS can free \(Fmt.bytes(c.purgeable)) more by itself when needed" : ""))
            print("Trend        \(Capacity.describe(capacity.forecast))")
        } else {
            print("Disk         No samples yet. Start the daemon with `pmon install`; free space is recorded once a minute.")
        }

        guard let r = result else {
            print("Last scan    None yet. Run `pmon disk --scan` to see what takes the space (about a minute for a home folder).")
            return
        }
        let age = now - r.startedMs
        print("Last scan    \(r.root), \(age < 60_000 ? "just now" : Fmt.duration(age) + " ago"): \(Fmt.bytes(r.bytes)) in \(r.files) files"
              + " (took \(Fmt.duration(r.durationMs)))")
        if r.unreadableCount > 0 {
            print("             \(r.unreadableCount) folder\(r.unreadableCount == 1 ? "" : "s") could not be read and count as zero. To include them, allow your terminal")
            print("             under System Settings › Privacy & Security › Full Disk Access and scan again. First ones: "
                  + r.unreadable.prefix(3).map(Self.short).joined(separator: ", "))
        }
        if age > 7 * 86_400_000 { print("             The scan is over a week old; `pmon disk --scan` refreshes it.") }

        print("\nLargest folders in \(Self.short(r.root))")
        for c in r.tree.children.prefix(top) {
            let share = Double(c.bytes) / Double(max(r.bytes, 1)) * 100
            let mark = c.kind == .unreadable ? "  (not readable)" : ""
            print("  \(pad(Fmt.bytes(c.bytes), 9))  \(pad(Fmt.num(share) + " %", 5))  \(c.name)\(c.kind == .folder ? "/" : "")\(mark)")
        }

        let reclaim = r.spots.reduce(0) { $0 + $1.bytes }
        if r.spots.isEmpty {
            print("\nWhere to free space: nothing of \(Int(settings.storage.minSpotMB)) MB or more was found in the usual places.")
        } else {
            print("\nWhere to free space (\(Fmt.bytes(reclaim)) in \(r.spots.count) place\(r.spots.count == 1 ? "" : "s"); pmon deletes nothing)")
            for group in CleanupSpot.Group.allCases {
                let spots = r.spots.filter { $0.group == group }
                guard !spots.isEmpty else { continue }
                print("\n \(group.title). \(group.note)")
                for s in spots {
                    print("  \(pad(Fmt.bytes(s.bytes), 9))  \(s.title)")
                    print("             \(s.what)")
                    print("             \(s.effect)")
                    for i in s.items.prefix(min(top, 5)) { print("             \(pad(Fmt.bytes(i.bytes), 9))  \(Self.short(i.path))") }
                    if s.itemCount > min(top, 5) { print("             … and \(s.itemCount - min(top, 5)) more") }
                }
            }
        }

        if !r.largestFiles.isEmpty {
            print("\nLargest files")
            let f = DateFormatter(); f.dateFormat = "d MMM yyyy"
            for file in r.largestFiles.prefix(top) {
                print("  \(pad(Fmt.bytes(file.bytes), 9))  changed \(pad(f.string(from: Date(timeIntervalSince1970: Double(file.modified))), 11))  \(Self.short(file.path))")
            }
        }
        if let c = capacity.latest {
            // What the scan does not explain: other volumes of the disk, other users, unreadable folders.
            let rest = c.total - c.free - r.bytes
            if rest > 1_000_000_000 {
                print("\n\(Fmt.bytes(rest)) of the used space is outside this scan: macOS itself, other users, snapshots and folders that could not be read.")
            }
        }
    }

    private func pad(_ s: String, _ n: Int) -> String { String(repeating: " ", count: max(0, n - s.count)) + s }

    /// A path with the home folder written as `~`.
    static func short(_ path: String) -> String {
        var p = path
        if p.hasPrefix("/System/Volumes/Data/") { p = String(p.dropFirst("/System/Volumes/Data".count)) }
        let home = NSHomeDirectory()
        return p == home || p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
    }

    /// Free space and trend from the database; empty when there is no database yet.
    static func capacity(dbPath: String, now: Int64) -> (latest: CapacityPoint?, forecast: Capacity.Forecast?) {
        guard FileManager.default.fileExists(atPath: dbPath), let database = try? Database(path: dbPath, readOnly: true) else { return (nil, nil) }
        // A database from before the upgrade has no rollup table until the daemon restarts.
        let latest = try? Capacity.latest(database)
        let series = (try? Capacity.series(database, since: now - 7 * Capacity.day, now: now)) ?? []
        return (latest ?? Self.liveCapacity(now: now), Capacity.forecast(series))
    }

    /// The system volume read directly, for when the daemon has not sampled it (yet).
    static func liveCapacity(now: Int64) -> CapacityPoint? {
        SlowCollector().collect().volumes.first { $0.mount == "/" }
            .map { CapacityPoint(ts: now, total: Int64($0.total), free: Int64($0.free), freeImportant: $0.freeImportant.map(Int64.init)) }
    }

    private func runScan(root: String, options: ScanOptions, keep: Bool) throws -> ScanResult {
        let scanner = DiskScanner(root: root, options: options)
        let tty = isatty(STDERR_FILENO) != 0 && !json
        // Ctrl-C stops the scan cleanly; the previous result stays in place.
        signal(SIGINT, SIG_IGN)
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.global())
        sigint.setEventHandler { scanner.cancel() }
        sigint.resume()
        defer { sigint.cancel(); signal(SIGINT, SIG_DFL) }
        if tty { FileHandle.standardError.write(Data("Scanning \(scanner.root) …\n".utf8)) }
        do {
            var result: Result<ScanResult, Error>!
            // Utility priority: the scan should not compete with what the user is doing.
            DispatchQueue.global(qos: .utility).sync {
                result = Result { try scanner.run { p in
                    guard tty else { return }
                    FileHandle.standardError.write(Data("\r\u{1B}[K  \(p.entries) entries, \(Fmt.bytes(p.bytes))".utf8))
                } }
            }
            if tty { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
            let r = try result.get()
            guard keep else { return r }
            do {
                try PmonPaths.ensureSupportDir()
                try ScanCache.save(r)
            } catch {
                FileHandle.standardError.write(Data("warning: the scan could not be saved for later (\(ScanCache.path)): check that the folder is writable. (\(error.localizedDescription))\n".utf8))
            }
            return r
        } catch let e as ScanError {
            if tty { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
            if case .cancelled = e { throw CleanExit.message("Scan stopped; the previous result was kept.") }
            throw ValidationError(e.description)
        }
    }
}
