import Darwin
import Foundation

/// One entry of a scanned folder tree. Sizes are allocated bytes, as `du` counts them.
public struct ScanNode: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case folder, file
        /// Everything in a folder that was too small to list on its own.
        case rest
        /// A folder macOS did not let the scan read; its size is unknown and counted as zero.
        case unreadable
    }
    public var name: String
    public var kind: Kind
    public var bytes: Int64
    /// Files in and below this entry (for `rest`: the entries folded into it).
    public var files: Int
    /// Newest change of any file in or below, seconds since 1970.
    public var modified: Int64
    /// When this entry itself was created, seconds since 1970.
    public var created: Int64
    /// Largest first.
    public var children: [ScanNode]

    public init(name: String, kind: Kind, bytes: Int64 = 0, files: Int = 0, modified: Int64 = 0, created: Int64 = 0, children: [ScanNode] = []) {
        self.name = name; self.kind = kind; self.bytes = bytes; self.files = files; self.modified = modified; self.created = created
        self.children = children
    }

    /// The entry at a path given as names below this node.
    public func find(_ components: [String]) -> ScanNode? {
        var node = self
        for c in components {
            guard let next = node.children.first(where: { $0.name == c && $0.kind != .rest }) else { return nil }
            node = next
        }
        return node
    }
}

public struct LargeFile: Codable, Sendable, Hashable {
    public var path: String
    public var bytes: Int64
    public var modified: Int64
}

/// What a scan found. Written to the scan cache; holds file and folder names, so it never goes
/// into the database or into an exported report.
public struct ScanResult: Codable, Sendable {
    public static let currentVersion = 1
    public var version = ScanResult.currentVersion
    /// Absolute path of the folder that was scanned.
    public var root: String
    public var startedMs: Int64
    public var durationMs: Int64
    public var entries: Int
    public var tree: ScanNode
    public var largestFiles: [LargeFile]
    /// Folders that could not be read (at most 200 are listed; `unreadableCount` has them all).
    public var unreadable: [String]
    public var unreadableCount: Int
    public var spots: [CleanupSpot]
    /// Bytes per storage category (`StorageCategory.rawValue`).
    public var categories: [String: Int64]
    /// The volume the root is on, at the end of the scan.
    public var volumeTotal: Int64, volumeFree: Int64
    /// Space the root's own volume holds; on APFS other volumes share the same container.
    public var volumeUsed: Int64

    public var bytes: Int64 { tree.bytes }
    public var files: Int { tree.files }
}

public struct ScanOptions: Sendable {
    /// Folded into "smaller items": entries under this share of the root …
    public var pruneShare = 1.0 / 5000
    /// … but never entries of this size or more.
    public var pruneFloor: Int64 = 1_000_000
    public var largestFiles = 200
    public var rules = CleanupRules.Options()
    public init() {}
}

public enum ScanError: Error, CustomStringConvertible {
    case cancelled
    case unreadableRoot(path: String, reason: String)

    /// What to do first, the raw reason last.
    public var description: String {
        switch self {
        case .cancelled: return "The scan was stopped."
        case .unreadableRoot(let path, let reason):
            return "Cannot read \(path). Check that the folder exists; if macOS protects it, allow the program that runs the scan "
                + "under System Settings › Privacy & Security › Full Disk Access, or scan another folder. (\(reason))"
        }
    }
}

/// Sizes a folder tree with `fts`, the way `du` does: allocated blocks, hard links counted once,
/// symbolic links not followed, other volumes not entered. One pass at about 40 000 entries a
/// second; meant to run on demand at utility priority, never in the daemon.
public final class DiskScanner: @unchecked Sendable {
    public struct Progress: Sendable {
        public var entries: Int
        public var bytes: Int64
        public var path: String
    }

    public let root: String
    private let options: ScanOptions
    private let lock = NSLock()
    private var cancelled = false

    /// `root` may start with `~`. `/` means the data volume, where everything that is not macOS itself lives.
    public init(root: String, options: ScanOptions = ScanOptions()) {
        var path = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL.path
        if path == "/" { path = "/System/Volumes/Data" }
        self.root = path
        self.options = options
    }

    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// The tree while it is being built: every folder, and files of a megabyte or more.
    final class Builder {
        let name: String
        var kind: ScanNode.Kind
        var bytes: Int64 = 0, files = 0, modified: Int64 = 0, created: Int64 = 0
        var children: [Builder] = []
        init(name: String, kind: ScanNode.Kind) { self.name = name; self.kind = kind }
    }

    public func run(progress: ((Progress) -> Void)? = nil) throws -> ScanResult {
        let started = Date()
        var st = stat()
        guard lstat(root, &st) == 0 else { throw ScanError.unreadableRoot(path: root, reason: String(cString: strerror(errno))) }
        guard access(root, R_OK | X_OK) == 0 else { throw ScanError.unreadableRoot(path: root, reason: String(cString: strerror(errno))) }

        let paths: [UnsafeMutablePointer<CChar>?] = [strdup(root), nil]
        defer { free(paths[0]) }
        guard let fts = paths.withUnsafeBufferPointer({ fts_open($0.baseAddress!, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) }) else {
            throw ScanError.unreadableRoot(path: root, reason: String(cString: strerror(errno)))
        }
        defer { fts_close(fts) }

        var stack: [Builder] = []
        var top: Builder?
        var hardLinks = Set<UInt64>()
        var largest: [LargeFile] = []
        var largestFloor: Int64 = 0
        var unreadable: [String] = [], unreadableCount = 0
        var entries = 0
        let fileNodeFloor = options.pruneFloor

        func name(_ e: UnsafeMutablePointer<FTSENT>) -> String {
            withUnsafePointer(to: &e.pointee.fts_name) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
        }
        func path(_ e: UnsafeMutablePointer<FTSENT>) -> String { String(cString: e.pointee.fts_path) }

        while let e = fts_read(fts) {
            let info = Int32(e.pointee.fts_info)
            if info == FTS_DP {
                // Leaving a folder: its totals go to its parent.
                guard let done = stack.popLast() else { continue }
                if let parent = stack.last {
                    parent.bytes += done.bytes; parent.files += done.files; parent.modified = max(parent.modified, done.modified)
                    parent.children.append(done)
                } else {
                    top = done
                }
                continue
            }
            entries += 1
            if entries & 1023 == 0, isCancelled { throw ScanError.cancelled }
            if entries % 20_000 == 0 { progress?(Progress(entries: entries, bytes: stack.first?.bytes ?? 0, path: path(e))) }

            switch info {
            case FTS_D:
                let node = Builder(name: stack.isEmpty ? root : name(e), kind: .folder)
                if let s = e.pointee.fts_statp?.pointee {
                    node.created = Int64(s.st_birthtimespec.tv_sec)
                    // A folder that exists only in iCloud: listing it would download it. fts still
                    // reports leaving it, so it is pushed like any other folder.
                    if s.st_flags & UInt32(SF_DATALESS) != 0, !stack.isEmpty { fts_set(fts, e, FTS_SKIP) }
                }
                stack.append(node)
            case FTS_DNR, FTS_ERR, FTS_NS:
                unreadableCount += 1
                if unreadable.count < 200 { unreadable.append(path(e)) }
                if info == FTS_DNR {
                    // fts reports the folder a second time instead of leaving it; close it here.
                    if let node = stack.last, stack.count == 1 || node.name == name(e) {
                        stack.removeLast()
                        node.kind = .unreadable
                        if let parent = stack.last { parent.children.append(node) } else { top = node }
                    }
                } else if !stack.isEmpty {
                    stack.last?.children.append(Builder(name: name(e), kind: .unreadable))
                }
            case FTS_DC, FTS_DOT:
                break
            default:
                guard let s = e.pointee.fts_statp?.pointee, let dir = stack.last else { continue }
                if s.st_nlink > 1, !hardLinks.insert(UInt64(s.st_ino)).inserted { continue }
                let size = Int64(s.st_blocks) * 512, mtime = Int64(s.st_mtimespec.tv_sec)
                dir.bytes += size; dir.files += 1; dir.modified = max(dir.modified, mtime)
                if size >= fileNodeFloor {
                    let f = Builder(name: name(e), kind: .file)
                    f.bytes = size; f.files = 1; f.modified = mtime; f.created = Int64(s.st_birthtimespec.tv_sec)
                    dir.children.append(f)
                    if size > largestFloor {
                        largest.append(LargeFile(path: path(e), bytes: size, modified: mtime))
                        if largest.count >= options.largestFiles * 2 {
                            largest.sort { $0.bytes > $1.bytes }
                            largest.removeLast(largest.count - options.largestFiles)
                            largestFloor = largest.last?.bytes ?? 0
                        }
                    }
                }
            }
        }
        if isCancelled { throw ScanError.cancelled }
        // A root that could not be listed at all never reaches the "leaving" step.
        guard let full = top ?? stack.first else { throw ScanError.unreadableRoot(path: root, reason: "nothing could be read") }
        if full.kind == .unreadable { throw ScanError.unreadableRoot(path: root, reason: String(cString: strerror(EPERM))) }

        largest.sort { $0.bytes > $1.bytes }
        if largest.count > options.largestFiles { largest.removeLast(largest.count - options.largestFiles) }

        // Rules and categories look at the whole tree; only then is it cut down for the cache.
        let home = NSHomeDirectory()
        let spots = CleanupRules(options: options.rules, home: home).match(root: root, tree: full, largest: largest, now: Int64(started.timeIntervalSince1970))
        var categories: [String: Int64] = [:]
        StorageCategory.sum(full, path: root, home: home, into: &categories)

        let floor = max(options.pruneFloor, Int64(Double(full.bytes) * options.pruneShare))
        var vfs = statfs()
        statfs(root, &vfs)
        let block = Int64(vfs.f_bsize)
        return ScanResult(root: root, startedMs: Int64(started.timeIntervalSince1970 * 1000),
                          durationMs: Int64(Date().timeIntervalSince(started) * 1000), entries: entries,
                          tree: Self.prune(full, floor: floor), largestFiles: largest, unreadable: unreadable, unreadableCount: unreadableCount,
                          spots: spots, categories: categories,
                          volumeTotal: Int64(vfs.f_blocks) * block, volumeFree: Int64(vfs.f_bavail) * block,
                          volumeUsed: (Int64(vfs.f_blocks) - Int64(vfs.f_bfree)) * block)
    }

    /// Keep entries of `floor` bytes or more (and unreadable folders, whatever their size); the rest of
    /// each folder becomes one "smaller items" entry, so sizes still add up.
    static func prune(_ b: Builder, floor: Int64) -> ScanNode {
        var kept: [ScanNode] = []
        var keptBytes: Int64 = 0
        for c in b.children {
            if c.bytes >= floor || c.kind == .unreadable {
                kept.append(prune(c, floor: floor)); keptBytes += c.bytes
            }
        }
        kept.sort { $0.bytes > $1.bytes }
        // What is left: small children plus this folder's own small files. A folder with nothing
        // worth listing stays a leaf.
        let rest = b.bytes - keptBytes
        if rest > 0, !kept.isEmpty {
            let keptFiles = kept.reduce(0) { $0 + $1.files }
            kept.append(ScanNode(name: "smaller items", kind: .rest, bytes: rest, files: max(0, b.files - keptFiles)))
            kept.sort { $0.bytes > $1.bytes }
        }
        return ScanNode(name: b.name, kind: b.kind, bytes: b.bytes, files: b.files, modified: b.modified, created: b.created, children: kept)
    }
}

/// The last scan, kept next to the database so the dashboard and the CLI share it.
public enum ScanCache {
    public static var path: String { PmonPaths.supportDir + "/disk-scan.json" }

    public static func load(path: String = ScanCache.path) -> ScanResult? {
        guard let data = FileManager.default.contents(atPath: path),
              let r = try? JSONDecoder().decode(ScanResult.self, from: data), r.version == ScanResult.currentVersion else { return nil }
        return r
    }

    /// Written in one step and readable by the owner only: it lists file names.
    public static func save(_ result: ScanResult, path: String = ScanCache.path) throws {
        let data = try JSONEncoder().encode(result)
        let tmp = path + ".tmp"
        guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp])
        }
        if rename(tmp, path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
