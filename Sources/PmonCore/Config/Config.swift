import Foundation

public enum PmonVersion {
    public static let string = "0.2.8"
}

/// Well-known locations. Everything lives in the user's home directory; nothing needs root.
public enum PmonPaths {
    public static let label = "dev.pmon.daemon"

    public static var supportDir: String {
        NSHomeDirectory() + "/Library/Application Support/pmon"
    }
    public static var database: String { supportDir + "/pmon.db" }
    public static var config: String { supportDir + "/config.json" }
    public static var lock: String { lock(forDatabase: database) }
    /// The single-instance lock sits next to the database it protects.
    public static func lock(forDatabase db: String) -> String { db + ".lock" }
    public static var log: String { supportDir + "/pmond.log" }
    /// Capture files live next to the database they belong to.
    public static func captures(forDatabase db: String) -> String { (db as NSString).deletingLastPathComponent + "/captures" }
    public static var binDir: String { supportDir + "/bin" }
    public static var installedDaemon: String { binDir + "/pmond" }
    public static let menuLabel = "dev.pmon.menu"
    public static var menuAgentPlist: String { NSHomeDirectory() + "/Library/LaunchAgents/\(menuLabel).plist" }
    public static var launchAgentPlist: String { NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist" }

    /// Create the support directory, readable by the owner only.
    public static func ensureSupportDir() throws {
        try FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
}

/// Settings of the on-demand disk-space scan (`pmon disk --scan`, the dashboard's Storage tab).
public struct StorageConfig: Codable, Equatable, Sendable {
    /// Folder to scan. `~` is the home folder; `/` scans the whole data volume.
    public var scanRoot = "~"
    /// Downloads and build output unchanged for this many days count as stale; large files after twice as long.
    public var staleDays = 90.0
    /// A cleanup spot is reported when it holds at least this much.
    public var minSpotMB = 100.0

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scanRoot = try c.decodeIfPresent(String.self, forKey: .scanRoot) ?? scanRoot
        staleDays = try c.decodeIfPresent(Double.self, forKey: .staleDays) ?? staleDays
        minSpotMB = try c.decodeIfPresent(Double.self, forKey: .minSpotMB) ?? minSpotMB
    }

    public var scanOptions: ScanOptions {
        var o = ScanOptions()
        o.rules.staleDays = staleDays; o.rules.minSpotMB = minSpotMB
        return o
    }
}

/// User-tunable settings. Every field has a default, so a missing or partial file is fine.
public struct Config: Codable, Equatable, Sendable {
    public var systemIntervalSeconds: Double = 5
    public var processIntervalSeconds: Double = 10
    public var slowIntervalSeconds: Double = 60
    public var recordingCapMB: Int = 256
    /// Interval of the `top` stream that covers other users' processes.
    public var foreignIntervalSeconds: Double = 30
    /// Set false to cover other users' processes with `ps` only.
    public var topStreamEnabled = true
    /// Sample less often when the user is away, the display is off, or in Low Power Mode on battery.
    public var relaxWhenIdle = true
    /// Tunable numbers of the sluggishness model; any subset may be given.
    public var thresholds = Thresholds()
    /// How long raw samples and rollups are kept.
    public var retention = RetentionPolicy()
    /// Optional collectors: modes and the capture budget.
    public var collectors = CollectorConfig()
    /// Socket of the optional root helper. Used when present; never required.
    public var helperSocket = HelperPaths.socket
    public var notifications = NotifyConfig()
    /// Checks for newer releases on GitHub.
    public var updates = UpdateConfig()
    /// Disk-space scans: what is scanned and what counts as a cleanup spot.
    public var storage = StorageConfig()

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        systemIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .systemIntervalSeconds) ?? d.systemIntervalSeconds
        processIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .processIntervalSeconds) ?? d.processIntervalSeconds
        slowIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .slowIntervalSeconds) ?? d.slowIntervalSeconds
        recordingCapMB = try c.decodeIfPresent(Int.self, forKey: .recordingCapMB) ?? d.recordingCapMB
        foreignIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .foreignIntervalSeconds) ?? d.foreignIntervalSeconds
        topStreamEnabled = try c.decodeIfPresent(Bool.self, forKey: .topStreamEnabled) ?? d.topStreamEnabled
        relaxWhenIdle = try c.decodeIfPresent(Bool.self, forKey: .relaxWhenIdle) ?? d.relaxWhenIdle
        thresholds = try c.decodeIfPresent(Thresholds.self, forKey: .thresholds) ?? d.thresholds
        retention = try c.decodeIfPresent(RetentionPolicy.self, forKey: .retention) ?? d.retention
        collectors = try c.decodeIfPresent(CollectorConfig.self, forKey: .collectors) ?? d.collectors
        helperSocket = try c.decodeIfPresent(String.self, forKey: .helperSocket) ?? d.helperSocket
        notifications = try c.decodeIfPresent(NotifyConfig.self, forKey: .notifications) ?? d.notifications
        updates = try c.decodeIfPresent(UpdateConfig.self, forKey: .updates) ?? d.updates
        storage = try c.decodeIfPresent(StorageConfig.self, forKey: .storage) ?? d.storage
    }

    /// Load from `path`; a missing file yields the defaults, a malformed one is an error.
    public static func load(path: String = PmonPaths.config) throws -> Config {
        guard let data = FileManager.default.contents(atPath: path) else { return Config() }
        return try JSONDecoder().decode(Config.self, from: data)
    }
}

/// Minimal timestamped logging to stderr (launchd redirects it to the log file).
public enum Log {
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let lock = NSLock()

    public static func info(_ message: String) { write("INFO", message) }
    public static func error(_ message: String) { write("ERROR", message) }

    private static func write(_ level: String, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        FileHandle.standardError.write(Data("\(formatter.string(from: Date())) \(level) \(message)\n".utf8))
    }
}
