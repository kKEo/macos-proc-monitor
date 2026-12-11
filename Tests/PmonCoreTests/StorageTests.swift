import XCTest
@testable import PmonCore

final class DiskScannerTests: XCTestCase {
    func write(_ path: String, megabytes: Double) {
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 7, count: Int(megabytes * 1_000_000)))
    }

    /// A small tree with every case that makes sizes go wrong: a sparse file, a hard link, a symbolic
    /// link to a folder and a folder that cannot be read.
    func makeTree() throws -> String {
        let root = tempDir(self) + "/root"
        let fm = FileManager.default
        for d in ["a", "b", "locked"] { try fm.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true) }
        write(root + "/a/big.bin", megabytes: 3)
        write(root + "/a/small.txt", megabytes: 0.01)
        write(root + "/b/two.bin", megabytes: 2)
        // 100 MB long, nothing allocated.
        fm.createFile(atPath: root + "/b/sparse.img", contents: nil)
        XCTAssertEqual(truncate(root + "/b/sparse.img", 100_000_000), 0)
        try fm.linkItem(atPath: root + "/a/big.bin", toPath: root + "/b/big-again.bin")
        try fm.createSymbolicLink(atPath: root + "/b/loop", withDestinationPath: root + "/a")
        write(root + "/locked/secret.bin", megabytes: 2)
        chmod(root + "/locked", 0)
        addTeardownBlock { chmod(root + "/locked", 0o700) }
        return root
    }

    func testSizesAsDuDoes() throws {
        let root = try makeTree()
        let r = try DiskScanner(root: root).run()
        // 3 + 2 MB and a small file; not the sparse 100 MB, not the hard link twice, not the link's target, not the locked 2 MB.
        XCTAssertTrue((5_000_000...5_300_000).contains(r.bytes), "\(r.bytes)")
        XCTAssertEqual(r.files, 5, "big, small, two, sparse and the symbolic link; the second hard link is not a second file")
        XCTAssertEqual(r.unreadableCount, 1)
        XCTAssertEqual(r.unreadable, [root + "/locked"])
        XCTAssertEqual(r.tree.find(["locked"])?.kind, .unreadable)
        XCTAssertEqual(r.tree.find(["locked"])?.bytes, 0)
        XCTAssertEqual(r.largestFiles.map { ($0.path as NSString).lastPathComponent }, ["big.bin", "two.bin"])
        XCTAssertGreaterThan(r.volumeTotal, r.volumeFree)
        XCTAssertGreaterThan(r.volumeUsed, 0)
    }

    func testTreeAddsUpAfterPruning() throws {
        let root = try makeTree()
        let r = try DiskScanner(root: root).run()
        let a = try XCTUnwrap(r.tree.find(["a"]))
        XCTAssertEqual(a.children.map(\.name), ["big.bin", "smaller items"], "files under the floor are folded together")
        XCTAssertEqual(a.children.map(\.kind), [.file, .rest])
        func check(_ n: ScanNode) {
            if !n.children.isEmpty { XCTAssertEqual(n.children.reduce(0) { $0 + $1.bytes }, n.bytes, n.name) }
            XCTAssertEqual(n.children.map(\.bytes), n.children.map(\.bytes).sorted(by: >), "largest first")
            n.children.forEach(check)
        }
        check(r.tree)
        XCTAssertGreaterThan(a.modified, 0)
        XCTAssertGreaterThan(a.created, 0)
    }

    func testCacheRoundTripIsOwnerOnly() throws {
        let root = try makeTree()
        let r = try DiskScanner(root: root).run()
        let path = tempDir(self) + "/scan.json"
        try ScanCache.save(r, path: path)
        let back = try XCTUnwrap(ScanCache.load(path: path))
        XCTAssertEqual(back.tree, r.tree)
        XCTAssertEqual(back.largestFiles, r.largestFiles)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode, 0o600)
        XCTAssertNil(ScanCache.load(path: path + ".missing"))
    }

    func testCancelAndUnreadableRoot() throws {
        let root = try makeTree()
        let s = DiskScanner(root: root)
        s.cancel()
        XCTAssertThrowsError(try s.run()) { e in
            guard case ScanError.cancelled = e else { return XCTFail("\(e)") }
        }
        XCTAssertThrowsError(try DiskScanner(root: root + "/nowhere").run()) { e in
            guard case ScanError.unreadableRoot = e else { return XCTFail("\(e)") }
            XCTAssertTrue("\(e)".contains("Full Disk Access"), "says what to do")
            XCTAssertTrue("\(e)".contains("No such file"), "and keeps the raw reason")
        }
        XCTAssertThrowsError(try DiskScanner(root: root + "/locked").run()) { e in
            guard case ScanError.unreadableRoot = e else { return XCTFail("\(e)") }
        }
        XCTAssertEqual(DiskScanner(root: "/").root, "/System/Volumes/Data")
    }
}

final class CleanupRulesTests: XCTestCase {
    typealias Node = DiskScanner.Builder
    let now: Int64 = 1_800_000_000
    let mb: Int64 = 1_000_000
    var old: Int64 { now - 200 * 86_400 }
    var veryOld: Int64 { now - 400 * 86_400 }

    func dir(_ name: String, _ children: [Node], modified: Int64? = nil) -> Node {
        let n = Node(name: name, kind: .folder)
        n.children = children
        n.bytes = children.reduce(0) { $0 + $1.bytes }; n.files = children.reduce(0) { $0 + $1.files }
        n.modified = modified ?? children.map(\.modified).max() ?? 0
        return n
    }
    func file(_ name: String, _ megabytes: Int64, modified: Int64? = nil) -> Node {
        let n = Node(name: name, kind: .file)
        n.bytes = megabytes * mb; n.files = 1; n.modified = modified ?? now; n.created = modified ?? now
        return n
    }

    func home() -> Node {
        dir("/h", [
            dir("Library", [
                dir("Caches", [dir("browser", [file("c1", 80)]), dir("other", [file("c2", 40)]),
                               // Not "build output of an idle project": it is already counted as a cache.
                               dir("tool", [dir("node_modules", [file("m", 150, modified: old)])])]),
                dir("Logs", [file("app.log", 30)]),
            ]),
            dir("Downloads", [file("old.dmg", 200, modified: old), file("new.zip", 300)]),
            dir("Work", [
                dir("idle", [dir("node_modules", [file("m", 150, modified: old)])]),
                dir("active", [dir("node_modules", [file("m", 400)])]),
                dir("rusty", [dir("target", [file("t", 200, modified: old)])]),
                dir("misc", [dir("target", [file("t", 500, modified: old)])]),
            ]),
            dir(".npm", [dir("_cacache", [file("p", 120)])]),
            dir("Movies", [file("holiday.mov", 2000, modified: veryOld)]),
        ])
    }

    func match(_ options: CleanupRules.Options = .init()) -> [CleanupSpot] {
        let largest = [LargeFile(path: "/h/Movies/holiday.mov", bytes: 2000 * mb, modified: veryOld),
                       LargeFile(path: "/h/Downloads/old.dmg", bytes: 200 * mb, modified: old)]
        return CleanupRules(options: options, home: "/h").match(root: "/h", tree: home(), largest: largest, now: now) { $0 == "/h/Work/rusty/Cargo.toml" }
    }

    func testCatalogue() {
        let spots = Dictionary(uniqueKeysWithValues: match().map { ($0.id, $0) })
        XCTAssertEqual(spots.keys.sorted(), ["large_old_files", "old_downloads", "package_caches", "stale_builds", "user_caches"])
        XCTAssertEqual(spots["user_caches"]?.bytes, 270 * mb)
        XCTAssertEqual(spots["user_caches"]?.items.map(\.path), ["/h/Library/Caches/tool", "/h/Library/Caches/browser", "/h/Library/Caches/other"])
        XCTAssertEqual(spots["user_caches"]?.group, .regenerated)
        XCTAssertEqual(spots["old_downloads"]?.items.map(\.path), ["/h/Downloads/old.dmg"], "the new download is not old")
        XCTAssertEqual(spots["old_downloads"]?.group, .review)
        XCTAssertEqual(spots["package_caches"]?.items.map(\.path), ["/h/.npm/_cacache"])
        // Idle node_modules and a Cargo target; not the active project, not a `target` without a project file,
        // and nothing below ~/Library.
        XCTAssertEqual(spots["stale_builds"]?.items.map(\.path), ["/h/Work/rusty/target", "/h/Work/idle/node_modules"])
        XCTAssertEqual(spots["large_old_files"]?.items.map(\.path), ["/h/Movies/holiday.mov"])
        XCTAssertNil(spots["logs"], "30 MB is under the floor")
        XCTAssertEqual(match().map(\.bytes), match().map(\.bytes).sorted(by: >))
    }

    func testFloorAndAge() {
        var o = CleanupRules.Options()
        o.minSpotMB = 10
        XCTAssertTrue(match(o).contains { $0.id == "logs" })
        o.staleDays = 365
        XCTAssertFalse(match(o).contains { $0.id == "stale_builds" || $0.id == "old_downloads" })
    }

    func testScanOfTheDataVolumeFindsTheHomeFolder() {
        let data = "/System/Volumes/Data"
        let tree = dir(data, [dir("h", home().children)])
        let spots = CleanupRules(home: "/h").match(root: data, tree: tree, largest: [], now: now) { _ in false }
        XCTAssertEqual(spots.first { $0.id == "user_caches" }?.items.first?.path, data + "/h/Library/Caches/tool")
    }

    func testCategories() {
        XCTAssertEqual(StorageCategory.of(path: "/h/Library/Caches/x", home: "/h"), .caches)
        XCTAssertEqual(StorageCategory.of(path: "/h/Library/Preferences", home: "/h"), .appData)
        XCTAssertEqual(StorageCategory.of(path: "/h/Library/Developer/Xcode", home: "/h"), .developer)
        XCTAssertEqual(StorageCategory.of(path: "/h/Work", home: "/h"), .other)
        XCTAssertEqual(StorageCategory.of(path: "/System/Volumes/Data/Applications/A.app", home: "/h"), .applications)
        XCTAssertEqual(StorageCategory.of(path: "/private/var", home: "/h"), .system)
        var sums: [String: Int64] = [:]
        let tree = home()
        StorageCategory.sum(tree, path: "/h", home: "/h", into: &sums)
        XCTAssertEqual(sums.values.reduce(0, +), tree.bytes, "every byte lands in exactly one category")
        XCTAssertEqual(sums["caches"], 300 * mb)
        XCTAssertEqual(sums["documents"], 2500 * mb)
        XCTAssertEqual(sums["developer"], 120 * mb)
        XCTAssertEqual(sums["other"], 1250 * mb)
    }
}

final class TreemapTests: XCTestCase {
    func testAreasAreProportionalAndFillTheRectangle() {
        let values: [Double] = [6, 6, 4, 3, 2, 2, 1]
        let bounds = CGRect(x: 10, y: 20, width: 600, height: 400)
        let rects = Treemap.layout(values, in: bounds)
        XCTAssertEqual(rects.count, values.count)
        let unit = Double(bounds.width * bounds.height) / values.reduce(0, +)
        for (v, r) in zip(values, rects) {
            XCTAssertEqual(Double(r.width * r.height), v * unit, accuracy: 0.01)
            XCTAssertTrue(bounds.insetBy(dx: -0.001, dy: -0.001).contains(r), "\(r)")
        }
        for i in rects.indices { for j in rects.indices where j > i {
            XCTAssertTrue(rects[i].insetBy(dx: 0.001, dy: 0.001).intersection(rects[j]).isEmpty, "\(i) overlaps \(j)")
        } }
        // The point of squarifying: no slivers.
        XCTAssertLessThan(rects.map { Double(max($0.width / $0.height, $0.height / $0.width)) }.max()!, 3)
    }

    func testDegenerateInput() {
        XCTAssertEqual(Treemap.layout([], in: CGRect(x: 0, y: 0, width: 10, height: 10)), [])
        XCTAssertEqual(Treemap.layout([5, 0], in: CGRect(x: 0, y: 0, width: 10, height: 10)), [CGRect(x: 0, y: 0, width: 10, height: 10), .zero])
        XCTAssertEqual(Treemap.layout([1, 1], in: .zero), [.zero, .zero])
    }
}
