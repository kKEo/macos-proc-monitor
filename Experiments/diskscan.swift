// Storage phase 0 probe: how fast can a folder tree be sized, and by which API? Throwaway code.
//   swiftc -O -swift-version 5 diskscan.swift -o out/diskscan && out/diskscan <dir> [fts|bulk|fm|all]
import Foundation
import Darwin

struct Result { var entries = 0, files = 0, dirs = 0, bytes: Int64 = 0, unreadable = 0, hardlinkDupes = 0 }

func cpuSeconds() -> Double {
    var u = rusage(); getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
}

// 1. fts(3): what du uses. One lstat per entry.
func scanFts(_ root: String) -> Result {
    var r = Result()
    var seen = Set<UInt64>()
    let paths: [UnsafeMutablePointer<CChar>?] = [strdup(root), nil]
    guard let f = paths.withUnsafeBufferPointer({ fts_open($0.baseAddress!, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) }) else { return r }
    defer { fts_close(f) }
    while let e = fts_read(f) {
        switch Int32(e.pointee.fts_info) {
        case FTS_D: r.dirs += 1; r.entries += 1
        case FTS_DNR, FTS_ERR, FTS_NS: r.unreadable += 1
        case FTS_DP: break
        default:
            r.entries += 1; r.files += 1
            guard let st = e.pointee.fts_statp?.pointee else { continue }
            if st.st_nlink > 1, !seen.insert(st.st_ino).inserted { r.hardlinkDupes += 1; continue }
            r.bytes += Int64(st.st_blocks) * 512
        }
    }
    return r
}

// 2. getattrlistbulk(2): one call returns the attributes of many entries of a directory.
func scanBulk(_ root: String) -> Result {
    var r = Result()
    var seen = Set<UInt64>()
    var stack = [root]
    var attrs = attrlist()
    attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attrs.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_ERROR)
        | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_FILEID)
    attrs.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
    let size = 256 * 1024
    let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
    defer { buf.deallocate() }
    var rootDev: dev_t = 0
    var st = stat()
    if lstat(root, &st) == 0 { rootDev = st.st_dev }
    while let dir = stack.popLast() {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { r.unreadable += 1; continue }
        defer { close(fd) }
        if fstat(fd, &st) == 0, st.st_dev != rootDev { continue }
        while true {
            let n = getattrlistbulk(fd, &attrs, buf, size, 0)
            if n <= 0 { if n < 0 { r.unreadable += 1 }; break }
            var p = buf
            for _ in 0..<n {
                let length = Int(p.loadUnaligned(as: UInt32.self))
                var q = p + 4
                let returned = q.loadUnaligned(as: attribute_set_t.self); q += MemoryLayout<attribute_set_t>.size
                var err: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 { err = q.loadUnaligned(as: UInt32.self); q += 4 }
                var name = ""
                if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let ref = q.loadUnaligned(as: attrreference_t.self)
                    name = String(cString: (q + Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
                    q += MemoryLayout<attrreference_t>.size
                }
                var type: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 { type = q.loadUnaligned(as: UInt32.self); q += 4 }
                var fileid: UInt64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 { fileid = q.loadUnaligned(as: UInt64.self); q += 8 }
                var links: UInt32 = 1, alloc: Int64 = 0
                if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 { links = q.loadUnaligned(as: UInt32.self); q += 4 }
                if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 { alloc = q.loadUnaligned(as: Int64.self); q += 8 }
                p += length
                if err != 0 { r.unreadable += 1; continue }
                r.entries += 1
                if type == VDIR.rawValue {
                    r.dirs += 1
                    stack.append(dir + "/" + name)
                } else {
                    r.files += 1
                    if links > 1, !seen.insert(fileid).inserted { r.hardlinkDupes += 1; continue }
                    r.bytes += alloc
                }
            }
        }
    }
    r.dirs += 1; r.entries += 1   // the root itself, as fts counts it
    return r
}

// 3. FileManager enumerator with prefetched resource values.
func scanFm(_ root: String) -> Result {
    var r = Result()
    let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isDirectoryKey]
    guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys, options: [],
                                                 errorHandler: { _, _ in r.unreadable += 1; return true }) else { return r }
    for case let f as URL in e {
        r.entries += 1
        guard let v = try? f.resourceValues(forKeys: Set(keys)) else { continue }
        if v.isDirectory == true { r.dirs += 1 } else { r.files += 1; r.bytes += Int64(v.totalFileAllocatedSize ?? 0) }
    }
    return r
}

@main struct Main {
    static func main() {
        let args = CommandLine.arguments
        guard args.count >= 2 else { print("usage: diskscan <dir> [fts|bulk|fm|all]"); exit(2) }
        let which = args.count > 2 ? args[2] : "all"
        let methods: [(String, (String) -> Result)] = [("fts", scanFts), ("bulk", scanBulk), ("fm", scanFm)]
        print("method,entries,files,dirs,gb,unreadable,hardlink_dupes,wall_s,cpu_s,entries_per_s")
        // The scan runs at utility QoS, as the product would.
        let q = DispatchQueue(label: "scan", qos: .utility)
        for (name, fn) in methods where which == "all" || which == name {
            q.sync {
                let c0 = cpuSeconds(), t0 = Date()
                let r = fn(args[1])
                let wall = Date().timeIntervalSince(t0), cpu = cpuSeconds() - c0
                print("\(name),\(r.entries),\(r.files),\(r.dirs),\(String(format: "%.3f", Double(r.bytes) / 1e9)),\(r.unreadable),\(r.hardlinkDupes),"
                      + "\(String(format: "%.2f", wall)),\(String(format: "%.2f", cpu)),\(Int(Double(r.entries) / max(wall, 0.001)))")
            }
        }
    }
}
