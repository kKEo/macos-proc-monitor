import Foundation

/// A place where space can probably be freed. pmon only points at it: it never deletes anything.
public struct CleanupSpot: Codable, Sendable, Hashable, Identifiable {
    public enum Group: String, Codable, Sendable, CaseIterable {
        /// Caches and build products: whatever needs them makes them again.
        case regenerated
        /// The user's own data that is probably no longer needed; look before deleting.
        case review

        public var title: String { self == .regenerated ? "Regenerated when needed" : "Review first" }
        public var note: String {
            self == .regenerated ? "Safe to delete: apps and tools create these again." : "Probably no longer needed, but only you can tell."
        }
    }
    public struct Item: Codable, Sendable, Hashable {
        public var path: String
        public var bytes: Int64
        /// Newest change, seconds since 1970 (0 when unknown).
        public var modified: Int64
    }

    /// The rule that found it, for example `user_caches`.
    public var id: String
    public var title: String
    public var group: Group
    /// What it is.
    public var what: String
    /// What happens when it is removed, and the tool's own way to remove it where there is one.
    public var effect: String
    public var bytes: Int64
    /// Largest first; at most 25, `itemCount` has them all.
    public var items: [Item]
    public var itemCount: Int
}

/// Storage categories for the capacity bar and for colour in the treemap.
public enum StorageCategory: String, CaseIterable, Sendable, Codable {
    case applications, documents, developer, caches, appData, system, other

    public var title: String {
        switch self {
        case .applications: return "Applications"
        case .documents: return "Documents and media"
        case .developer: return "Developer"
        case .caches: return "Caches, logs and Trash"
        case .appData: return "Application data"
        case .system: return "System"
        case .other: return "Other folders"
        }
    }

    /// Longest prefix wins. `~` is the home folder.
    static let prefixes: [(String, StorageCategory)] = [
        ("/Applications", .applications), ("~/Applications", .applications),
        ("~/Documents", .documents), ("~/Desktop", .documents), ("~/Downloads", .documents), ("~/Pictures", .documents),
        ("~/Movies", .documents), ("~/Music", .documents), ("~/Library/Mobile Documents", .documents), ("~/Library/CloudStorage", .documents),
        ("~/Library/Developer", .developer), ("~/Library/Containers/com.docker.docker", .developer), ("~/.npm", .developer),
        ("~/.cargo", .developer), ("~/.rustup", .developer), ("~/.gradle", .developer), ("~/.m2", .developer), ("~/.docker", .developer),
        ("~/.pyenv", .developer), ("~/.nvm", .developer), ("~/go", .developer), ("/opt/homebrew", .developer), ("/usr/local", .developer),
        ("/Library/Developer", .developer),
        ("~/Library/Caches", .caches), ("~/Library/Logs", .caches), ("~/.cache", .caches), ("~/.Trash", .caches), ("/Library/Caches", .caches),
        ("~/Library", .appData),
        ("/System", .system), ("/Library", .system), ("/private", .system), ("/usr", .system), ("/opt", .system), ("/Users/Shared", .other),
    ]

    /// The category of a path, whatever is below it.
    public static func of(path: String, home: String = NSHomeDirectory()) -> StorageCategory {
        let p = normal(path)
        var best: (Int, StorageCategory)?
        for (prefix, category) in prefixes {
            let full = prefix.hasPrefix("~") ? home + prefix.dropFirst() : prefix
            if p == full || p.hasPrefix(full + "/"), full.count > (best?.0 ?? -1) { best = (full.count, category) }
        }
        if let best { return best.1 }
        return p == home || p.hasPrefix(home + "/") ? .other : .system
    }

    /// The data volume shows the same folders under its own mount point.
    static func normal(_ path: String) -> String {
        let data = "/System/Volumes/Data"
        if path == data { return "/" }
        return path.hasPrefix(data + "/") ? String(path.dropFirst(data.count)) : path
    }

    /// True when folders below `path` belong to different categories, so it has to be split.
    static func isMixed(_ path: String, home: String) -> Bool {
        let p = normal(path)
        if p == "/" { return true }
        return (prefixes.map { $0.0.hasPrefix("~") ? home + $0.0.dropFirst() : $0.0 } + [home]).contains { $0.hasPrefix(p + "/") }
    }

    /// Add up a tree by category: a mixed folder is split among its children, its own files go to its own category.
    static func sum(_ node: DiskScanner.Builder, path: String, home: String, into out: inout [String: Int64]) {
        guard node.kind == .folder, isMixed(path, home: home) else {
            out[of(path: path, home: home).rawValue, default: 0] += node.bytes
            return
        }
        var below: Int64 = 0
        for c in node.children {
            below += c.bytes
            sum(c, path: path + "/" + c.name, home: home, into: &out)
        }
        out[of(path: path, home: home).rawValue, default: 0] += max(0, node.bytes - below)
    }
}

/// The catalogue of places that usually hold reclaimable space, matched against a finished scan.
public struct CleanupRules {
    public struct Options: Sendable, Codable, Equatable {
        /// Downloads, build output and large files count as stale when unchanged for this long.
        public var staleDays = 90.0
        /// A spot is reported when it holds at least this much.
        public var minSpotMB = 100.0
        /// "Large file" in the large-old-files rule.
        public var largeFileMB = 1000.0
        public init() {}
        public init(from decoder: Decoder) throws {
            self.init()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            staleDays = try c.decodeIfPresent(Double.self, forKey: .staleDays) ?? staleDays
            minSpotMB = try c.decodeIfPresent(Double.self, forKey: .minSpotMB) ?? minSpotMB
            largeFileMB = try c.decodeIfPresent(Double.self, forKey: .largeFileMB) ?? largeFileMB
        }
    }

    typealias Node = DiskScanner.Builder
    let options: Options
    let home: String

    /// A rule about fixed places.
    struct Place {
        var id: String, title: String, group: CleanupSpot.Group
        /// Paths with `~` for the home folder.
        var paths: [String]
        /// List what is inside the path (true) or the path itself (false).
        var listChildren: Bool
        var what: String, effect: String
    }

    static let places: [Place] = [
        Place(id: "user_caches", title: "Application caches", group: .regenerated, paths: ["~/Library/Caches", "~/.cache"], listChildren: true,
              what: "Files that apps keep to start and load faster: browser caches, downloaded updates, thumbnails.",
              effect: "Apps build them again; the first start afterwards can be slower. Quit the app before deleting its cache."),
        Place(id: "xcode_derived", title: "Xcode build data", group: .regenerated,
              paths: ["~/Library/Developer/Xcode/DerivedData", "~/Library/Developer/Xcode/iOS DeviceSupport",
                      "~/Library/Developer/Xcode/watchOS DeviceSupport", "~/Library/Developer/Xcode/tvOS DeviceSupport",
                      "~/Library/Developer/CoreSimulator/Caches"], listChildren: true,
              what: "Build products, indexes and device symbols that Xcode keeps for every project and device it has seen.",
              effect: "Xcode builds them again; the next build of each project is a full one."),
        Place(id: "package_caches", title: "Package manager caches", group: .regenerated,
              paths: ["~/.npm/_cacache", "~/.gradle/caches", "~/.cargo/registry", "~/.cargo/git", "~/.m2/repository", "~/Library/pnpm/store",
                      "~/.bun/install/cache", "~/go/pkg/mod", "~/.nuget/packages", "~/.cocoapods/repos"], listChildren: false,
              what: "Packages that npm, Gradle, Cargo, Maven and similar tools downloaded once and keep for the next build.",
              effect: "They are downloaded again when a build needs them. The tools have their own commands, for example `npm cache clean --force`."),
        Place(id: "logs", title: "Logs", group: .regenerated, paths: ["~/Library/Logs"], listChildren: true,
              what: "Log files and crash reports written by apps.",
              effect: "Nothing depends on old logs; you lose the history for troubleshooting."),
        Place(id: "trash", title: "Trash", group: .review, paths: ["~/.Trash"], listChildren: true,
              what: "Files you already deleted. They take space until the Trash is emptied.",
              effect: "Emptying the Trash in Finder removes them for good."),
        Place(id: "xcode_archives", title: "Xcode archives", group: .review, paths: ["~/Library/Developer/Xcode/Archives"], listChildren: true,
              what: "App archives made for distribution, with their debug symbols.",
              effect: "Crash logs of a released version can no longer be symbolicated once its archive is gone."),
        Place(id: "simulators", title: "Simulator devices", group: .review, paths: ["~/Library/Developer/CoreSimulator/Devices"], listChildren: true,
              what: "Simulated iPhones, iPads and watches with the apps and data installed on them.",
              effect: "Deleted devices lose their apps and data. `xcrun simctl delete unavailable` removes those no installed Xcode can run."),
        Place(id: "ios_backups", title: "iPhone and iPad backups", group: .review, paths: ["~/Library/Application Support/MobileSync/Backup"], listChildren: true,
              what: "Local backups made when a device was connected to this Mac.",
              effect: "A deleted backup cannot be restored. Manage them in Finder: select the device, then Manage Backups."),
        Place(id: "docker", title: "Container virtual disks", group: .review,
              paths: ["~/Library/Containers/com.docker.docker/Data/vms", "~/.local/share/containers/podman/machine", "~/.colima", "~/.orbstack/data", "~/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data"],
              listChildren: false,
              what: "The virtual disks of Docker, Podman and similar tools: each holds every image, container and volume of that tool.",
              effect: "Do not delete the files: `docker system prune` or `podman system prune` frees space inside, and the tool's settings can shrink the disk."),
    ]

    /// Folders of build output, recognised by name and by the project file next to (or inside) them.
    static let buildFolders: [(name: String, sibling: [String], inside: [String])] = [
        ("node_modules", [], []), ("target", ["Cargo.toml", "pom.xml"], []), (".build", ["Package.swift"], []),
        ("Pods", ["Podfile"], []), (".venv", [], ["pyvenv.cfg"]), ("venv", [], ["pyvenv.cfg"]), (".gradle", ["build.gradle", "build.gradle.kts"], []),
        ("DerivedData", [], ["info.plist"]), (".next", ["package.json"], []), (".tox", ["tox.ini"], []),
    ]

    public init(options: Options = Options(), home: String = NSHomeDirectory()) {
        self.options = options; self.home = home
    }

    private func expand(_ p: String) -> String { p.hasPrefix("~") ? home + p.dropFirst() : p }

    /// The node at an absolute path, when the scan covered it.
    private func node(at path: String, root: String, tree: Node) -> Node? {
        guard path == root || path.hasPrefix(root == "/" ? "/" : root + "/") else { return nil }
        var n = tree
        for c in path.dropFirst(root.count).split(separator: "/") {
            guard let next = n.children.first(where: { $0.name == c }) else { return nil }
            n = next
        }
        return n
    }

    func match(root: String, tree: Node, largest: [LargeFile], now: Int64,
               exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [CleanupSpot] {
        // The scan of the data volume sees the home folder under the volume's own mount point.
        let data = "/System/Volumes/Data"
        let base = root == data || root.hasPrefix(data + "/") ? data : ""
        let staleBefore = now - Int64(options.staleDays * 86_400)
        var spots: [CleanupSpot] = []

        func spot(_ id: String, _ title: String, _ group: CleanupSpot.Group, _ what: String, _ effect: String, _ items: [CleanupSpot.Item]) {
            let total = items.reduce(0) { $0 + $1.bytes }
            guard Double(total) >= options.minSpotMB * 1e6 else { return }
            let sorted = items.sorted { $0.bytes > $1.bytes }
            spots.append(CleanupSpot(id: id, title: title, group: group, what: what, effect: effect, bytes: total,
                                     items: Array(sorted.prefix(25)), itemCount: sorted.count))
        }
        func item(_ path: String, _ n: Node) -> CleanupSpot.Item { .init(path: path, bytes: n.bytes, modified: n.modified) }

        for place in Self.places {
            var items: [CleanupSpot.Item] = []
            for p in place.paths {
                let path = base + expand(p)
                guard let n = node(at: path, root: root, tree: tree), n.kind == .folder, n.bytes > 0 else { continue }
                if place.listChildren, n.children.contains(where: { $0.bytes > 0 }) {
                    let listed = n.children.filter { $0.bytes > 0 }
                    items += listed.map { item(path + "/" + $0.name, $0) }
                    // Small files directly in the folder, which have no entry of their own.
                    let rest = n.bytes - listed.reduce(0) { $0 + $1.bytes }
                    if rest > 0 { items.append(.init(path: path, bytes: rest, modified: n.modified)) }
                } else {
                    items.append(item(path, n))
                }
            }
            spot(place.id, place.title, place.group, place.what, place.effect, items)
        }

        // Downloads nobody touched for a long time.
        let downloads = base + home + "/Downloads"
        if let n = node(at: downloads, root: root, tree: tree) {
            let old = n.children.filter { $0.kind != .unreadable && $0.bytes > 0 && max($0.modified, $0.created) < staleBefore }
            spot("old_downloads", "Old downloads", .review,
                 "Files in Downloads that have not changed for \(Int(options.staleDays)) days or more: installers, archives, things opened once.",
                 "They are your files: check before deleting. Installers and disk images can be downloaded again.",
                 old.map { item(downloads + "/" + $0.name, $0) })
        }

        // Build output of projects nobody built for a long time. Not below ~/Library: that is app data.
        var builds: [CleanupSpot.Item] = []
        let library = base + home + "/Library"
        func walk(_ n: Node, _ path: String, depth: Int) {
            guard depth < 12, path != library, !path.hasPrefix(library + "/") else { return }
            for c in n.children where c.kind == .folder {
                let p = path + "/" + c.name
                if let rule = Self.buildFolders.first(where: { $0.name == c.name }),
                   rule.sibling.isEmpty || rule.sibling.contains(where: { exists(path + "/" + $0) }),
                   rule.inside.isEmpty || rule.inside.contains(where: { exists(p + "/" + $0) }) {
                    if c.modified < staleBefore, c.bytes > 0 { builds.append(item(p, c)) }
                    continue
                }
                // Dot folders at the top of the home folder are tools' own stores, covered by other rules.
                if path == base + home, c.name.hasPrefix(".") { continue }
                walk(c, p, depth: depth + 1)
            }
        }
        walk(tree, root, depth: 0)
        spot("stale_builds", "Build output of idle projects", .regenerated,
             "Dependencies and build products (`node_modules`, `target`, `.build`, virtual environments) in projects not built for \(Int(options.staleDays)) days or more.",
             "The next build or install creates them again from the project's own files.", builds)

        // Large files that have not changed for twice as long.
        let largeBefore = now - Int64(options.staleDays * 2 * 86_400)
        let inSpots = spots.flatMap { $0.items.map(\.path) }
        let large = largest.filter { f in
            Double(f.bytes) >= options.largeFileMB * 1e6 && f.modified < largeBefore && !inSpots.contains { f.path == $0 || f.path.hasPrefix($0 + "/") }
        }
        spot("large_old_files", "Large files not changed for a long time", .review,
             "Files of \(Fmt.bytes(Int64(options.largeFileMB * 1e6))) or more that have not changed for \(Int(options.staleDays * 2)) days: old disk images, videos, exports, virtual machines.",
             "They are your files: check what each one is. Consider moving them to an external disk.",
             large.map { .init(path: $0.path, bytes: $0.bytes, modified: $0.modified) })

        return spots.sorted { $0.bytes > $1.bytes }
    }
}
