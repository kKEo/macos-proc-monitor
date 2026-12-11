import AppKit
import PmonCore
import SwiftUI

/// Colour and name of a storage category: the same slot in the capacity bar, the treemap and the lists.
extension StorageCategory {
    var color: Color {
        switch self {
        case .applications: return Palette.blue
        case .documents: return Palette.orange
        case .developer: return Palette.aqua
        case .caches: return Palette.yellow
        case .appData: return Palette.magenta
        case .system: return Palette.green
        case .other: return Palette.violet
        }
    }
}

/// A path with the home folder written as `~`, and without the data volume's mount point.
func shortPath(_ path: String) -> String {
    var p = path
    if p.hasPrefix("/System/Volumes/Data/") { p = String(p.dropFirst("/System/Volumes/Data".count)) }
    let home = NSHomeDirectory()
    return p == home || p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
}

func showInFinder(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
}

private func dayText(_ seconds: Int64) -> String {
    guard seconds > 0 else { return "–" }
    let f = DateFormatter(); f.dateFormat = "d MMM yyyy"
    return f.string(from: Date(timeIntervalSince1970: Double(seconds)))
}

/// Disk space: how much is free and where it is heading, what takes the space, and where some can be freed.
struct StorageTab: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let c = model.capacity {
                    tiles(c)
                    if let latest = c.latest { CapacityCard(latest: latest, scan: model.scan) }
                }
                scanStatus
                if let scan = model.scan {
                    Card(title: "What takes the space",
                         subtitle: "Area is size. Click a folder to look inside; right-click to show it in Finder.") {
                        FolderExplorer(model: model, scan: scan)
                    }
                    SpotsCard(scan: scan)
                }
                if let c = model.capacity {
                    Card(title: "Free space", subtitle: Capacity.describe(c.forecast)) {
                        // The warning level is drawn only while free space is near it; far below, it would flatten the line.
                        let level = Double(c.latest?.total ?? 0) / 1e10, top = c.series.map { Double($0.free) / 1e9 }.max() ?? 0
                        TimeChart(series: [Series(name: "Free", color: Palette.aqua, points: c.series.map { (date($0.ts), Double($0.free) / 1e9) })],
                                  unit: "GB", digits: 1, threshold: level > 0 && top >= level / 2 ? (level, "10 % free") : nil, area: true)
                    }
                }
                if let scan = model.scan {
                    LargestFilesCard(scan: scan)
                }
            }
            .padding(16)
        }
    }

    private func tiles(_ c: StorageCapacity) -> some View {
        TileRow {
            if let l = c.latest {
                StatTile(value: Fmt.bytes(l.free), label: "free of \(Fmt.bytes(l.total))",
                         note: Fmt.num(l.freePct, 1) + " % free" + (l.freePct < 10 ? ": nearly full" : ""))
                StatTile(value: Fmt.bytes(l.purgeable), label: "purgeable",
                         note: "Caches and snapshots macOS removes by itself when space is needed")
            }
            if let f = c.forecast {
                let rate = (f.bytesPerDay < 0 ? "−" : "+") + Fmt.bytes(Int64(abs(f.bytesPerDay)))
                StatTile(value: rate, label: "free space per day",
                         note: f.daysUntilFull.map { "Full in about \($0 >= 2 ? Fmt.num($0) + " days" : Fmt.num($0 * 24) + " hours") at this rate" }
                             ?? "Over the last \(Fmt.num(f.spanDays, 1)) days")
            } else {
                StatTile(value: "–", label: "free space per day", note: "The trend needs a day of samples")
            }
            if let s = model.scan {
                let reclaim = s.spots.reduce(0) { $0 + $1.bytes }
                StatTile(value: Fmt.bytes(reclaim), label: "in \(s.spots.count) cleanup spot\(s.spots.count == 1 ? "" : "s")",
                         note: "Scanned \(Fmt.duration(max(0, msNow() - s.startedMs))) ago")
            } else {
                StatTile(value: "–", label: "cleanup spots", note: "No scan yet")
            }
        }
    }

    /// The scan in progress, its failure, or the invitation to run the first one.
    @ViewBuilder private var scanStatus: some View {
        switch model.scanState {
        case .running(let entries, let bytes):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Scanning: \(entries) entries, \(Fmt.bytes(bytes)) so far").font(.callout).monospacedDigit()
                Spacer()
                Button("Stop") { model.stopScan() }
            }
            .padding(12)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        case .failed(let message):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Palette.critical)
                Text(message).font(.callout).textSelection(.enabled)
                Spacer()
                Button("Scan again") { model.startScan() }
            }
            .padding(12)
            .background(Palette.critical.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        case .idle:
            if model.scan == nil {
                Card(title: "What takes the space", subtitle: nil) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("pmon has not looked at your files yet. A scan measures every folder in your home folder and takes about a minute. It only reads sizes and dates: nothing is opened, changed or deleted, and the result stays on this Mac.")
                        Text("macOS may ask whether pmon may access Desktop, Documents and Downloads; without it those folders count as zero. Mail, Messages and Safari data are protected and show as “not readable”. To include them, run `pmon disk --scan` in a terminal that has Full Disk Access: this tab shows the same result.")
                            .foregroundStyle(.secondary)
                        Button("Scan now") { model.startScan() }.keyboardShortcut(.defaultAction)
                    }
                    .font(.callout)
                }
            } else if let s = model.scan, s.unreadableCount > 0 {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                    Text("\(s.unreadableCount) folder\(s.unreadableCount == 1 ? "" : "s") could not be read and count as zero, for example \(s.unreadable.prefix(2).map(shortPath).joined(separator: " and ")). To include them, run `pmon disk --scan` in a terminal that has Full Disk Access (System Settings › Privacy & Security).")
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                }
                .padding(12)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

// MARK: - Capacity bar

/// The whole disk as one thin bar split by category, above a list that gives each part's name and size.
struct CapacityCard: View {
    var latest: CapacityPoint
    var scan: ScanResult?

    struct Part: Identifiable { var id: String; var name: String; var bytes: Int64; var color: Color }

    private var parts: [Part] {
        var out: [Part] = []
        var scanned: Int64 = 0
        if let scan {
            for c in StorageCategory.allCases {
                let b = scan.categories[c.rawValue] ?? 0
                if b > 0 { out.append(Part(id: c.rawValue, name: c.title, bytes: b, color: c.color)); scanned += b }
            }
        }
        let used = latest.total - latest.free
        let rest = max(0, used - scanned)
        out.append(Part(id: "rest", name: scan == nil ? "Used" : "Outside the scan", bytes: rest, color: Color.secondary.opacity(0.55)))
        return out
    }

    var body: some View {
        let parts = self.parts
        Card(title: "Disk", subtitle: scan.map { "Used space by kind, from the scan of \(shortPath($0.root)). The empty part of the bar is free." }
                ?? "Scan to see the used space by kind. The empty part of the bar is free.") {
            GeometryReader { g in
                // A 2-point gap in the surface colour separates the segments; free space is the empty track.
                HStack(spacing: 2) {
                    ForEach(parts) { p in
                        let w = g.size.width * CGFloat(Double(p.bytes) / Double(max(latest.total, 1))) - 2
                        if w >= 1 {
                            Rectangle().fill(p.color).frame(width: w)
                                .help("\(p.name): \(Fmt.bytes(p.bytes))")
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 14)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 14)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 18, alignment: .leading)], alignment: .leading, spacing: 5) {
                ForEach(parts) { p in
                    legend(p.name, Fmt.bytes(p.bytes), p.color)
                        .help(p.id == "rest" && scan != nil ? "macOS itself, other users, snapshots, and folders the scan could not read" : "")
                }
                legend("Free", Fmt.bytes(latest.free), Color.secondary.opacity(0.12))
            }
        }
    }

    private func legend(_ name: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(name).font(.callout).lineLimit(1)
            Spacer(minLength: 6)
            Text(value).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Cleanup spots

struct SpotsCard: View {
    var scan: ScanResult
    @State private var open: Set<String> = []

    var body: some View {
        let total = scan.spots.reduce(0) { $0 + $1.bytes }
        Card(title: scan.spots.isEmpty ? "Where to free space" : "Where to free space: about \(Fmt.bytes(total))",
             subtitle: "The usual places that hold space you can get back. pmon only shows them: open one in Finder and decide yourself.") {
            if scan.spots.isEmpty {
                Text("Nothing large was found in the usual places.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(CleanupSpot.Group.allCases, id: \.self) { group in
                let spots = scan.spots.filter { $0.group == group }
                if !spots.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: group == .regenerated ? "arrow.triangle.2.circlepath" : "eye").foregroundStyle(.secondary)
                            Text(group.title).font(.subheadline.weight(.semibold))
                            Text(group.note).font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(spots) { spot in row(spot, of: total) }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    private func row(_ s: CleanupSpot, of total: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if open.contains(s.id) { open.remove(s.id) } else { open.insert(s.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: open.contains(s.id) ? "chevron.down" : "chevron.right").font(.caption).foregroundStyle(.secondary).frame(width: 10)
                    Text(s.title).font(.callout).frame(width: 250, alignment: .leading)
                    GeometryReader { g in
                        UnevenRoundedRectangle(cornerRadii: .init(topLeading: 0, bottomLeading: 0, bottomTrailing: 4, topTrailing: 4))
                            .fill(Palette.blue)
                            .frame(width: max(2, g.size.width * CGFloat(Double(s.bytes) / Double(max(scan.spots.first?.bytes ?? 1, 1)))))
                    }
                    .frame(height: 12)
                    Text(Fmt.bytes(s.bytes)).font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show what is in “\(s.title)”")
            if open.contains(s.id) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(.init(s.what)).font(.callout)
                    Text(.init(s.effect)).font(.callout).foregroundStyle(.secondary)
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                        ForEach(s.items, id: \.path) { i in
                            GridRow {
                                Text(Fmt.bytes(i.bytes)).monospacedDigit().gridColumnAlignment(.trailing)
                                Text(shortPath(i.path)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                Text(dayText(i.modified)).foregroundStyle(.secondary)
                                Button("Show in Finder") { showInFinder(i.path) }.buttonStyle(.link)
                            }
                            .font(.callout)
                        }
                    }
                    if s.itemCount > s.items.count {
                        Text("and \(s.itemCount - s.items.count) smaller ones").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 18).padding(.bottom, 6)
            }
        }
    }
}

struct LargestFilesCard: View {
    var scan: ScanResult
    @State private var all = false

    var body: some View {
        Card(title: "Largest files", subtitle: "Single files, wherever they are") {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    Text("Size").gridColumnAlignment(.trailing); Text("File"); Text("Last changed"); Text("")
                }
                .font(.caption).foregroundStyle(.secondary)
                ForEach(scan.largestFiles.prefix(all ? 100 : 12), id: \.path) { f in
                    GridRow {
                        Text(Fmt.bytes(f.bytes)).monospacedDigit()
                        Text(shortPath(f.path)).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(f.path)
                        Text(dayText(f.modified)).foregroundStyle(.secondary)
                        Button("Show in Finder") { showInFinder(f.path) }.buttonStyle(.link)
                    }
                    .font(.callout)
                }
            }
            if scan.largestFiles.count > 12 {
                Button(all ? "Show fewer" : "Show more") { all.toggle() }.buttonStyle(.link).font(.callout)
            }
        }
    }
}
