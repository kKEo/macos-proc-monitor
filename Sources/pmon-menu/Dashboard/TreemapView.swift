import PmonCore
import SwiftUI

/// One block of the treemap or one row of the list next to it.
struct FolderItem: Identifiable {
    var node: ScanNode
    var path: String
    var category: StorageCategory
    /// True when a cleanup spot points at this entry.
    var isSpot: Bool
    var id: String { node.kind == .rest ? path + "/\u{0}rest" : path }
    var canOpen: Bool { node.kind == .folder && !node.children.isEmpty }
    var color: Color { node.kind == .rest || node.kind == .unreadable ? Color.secondary : category.color }
    var title: String { node.kind == .rest ? "Smaller items" : node.name }
}

/// The scanned tree, one folder at a time: a treemap of what is inside and the same entries as a list.
struct FolderExplorer: View {
    @ObservedObject var model: DashboardModel
    var scan: ScanResult
    @State private var hover: String?

    private var current: ScanNode { scan.tree.find(model.scanPath) ?? scan.tree }
    private var currentPath: String { ([scan.root] + model.scanPath).joined(separator: "/") }

    private var items: [FolderItem] {
        let base = currentPath
        let spots = Set(scan.spots.flatMap { $0.items.map(\.path) })
        return current.children.filter { $0.bytes > 0 || $0.kind == .unreadable }.map {
            let path = $0.kind == .rest ? base : base + "/" + $0.name
            return FolderItem(node: $0, path: path, category: StorageCategory.of(path: path), isSpot: $0.kind != .rest && spots.contains(path))
        }
    }

    var body: some View {
        let items = self.items
        VStack(alignment: .leading, spacing: 10) {
            breadcrumb
            if items.allSatisfy({ $0.node.bytes == 0 }) {
                Text("Nothing in this folder is large enough to show on its own.").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    TreemapView(items: items.filter { $0.node.bytes > 0 }, total: current.bytes, hover: $hover, open: open)
                        .frame(minWidth: 380, maxWidth: .infinity).frame(height: 400)
                    list(items).frame(width: 330)
                }
                legend(items)
            }
        }
    }

    private func open(_ item: FolderItem) {
        guard item.canOpen else { return }
        hover = nil
        model.scanPath.append(item.node.name)
    }

    /// The way back: every folder between the scan's root and the one shown.
    private var breadcrumb: some View {
        HStack(spacing: 4) {
            Button(shortPath(scan.root)) { model.scanPath = [] }.buttonStyle(.link).disabled(model.scanPath.isEmpty)
            ForEach(Array(model.scanPath.enumerated()), id: \.offset) { i, name in
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Button(name) { model.scanPath = Array(model.scanPath.prefix(i + 1)) }.buttonStyle(.link)
                    .disabled(i == model.scanPath.count - 1)
            }
            Spacer()
            Text("\(Fmt.bytes(current.bytes)) in \(current.files) files").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Button("Show in Finder") { showInFinder(currentPath) }.buttonStyle(.link)
        }
        .font(.callout)
        .lineLimit(1)
    }

    /// The same entries as rows: the way to read small ones, and to reach them without the pointer.
    private func list(_ items: [FolderItem]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(items) { item in
                    Button { open(item) } label: {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2).fill(item.color).frame(width: 10, height: 10)
                            Image(systemName: icon(item)).font(.caption).foregroundStyle(.secondary).frame(width: 14)
                            Text(item.title).lineLimit(1).truncationMode(.middle)
                            if item.isSpot { Image(systemName: "sparkles").font(.caption).foregroundStyle(.secondary).help("Listed under “Where to free space”") }
                            Spacer(minLength: 6)
                            Text(item.node.kind == .unreadable ? "not readable" : Fmt.bytes(item.node.bytes))
                                .monospacedDigit().foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).opacity(item.canOpen ? 1 : 0)
                        }
                        .font(.callout)
                        .padding(.vertical, 3).padding(.horizontal, 6)
                        .background(hover == item.id ? Color.secondary.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hover = $0 ? item.id : (hover == item.id ? nil : hover) }
                    .contextMenu { menu(item) }
                }
            }
        }
        .frame(height: 400)
    }

    private func icon(_ item: FolderItem) -> String {
        switch item.node.kind {
        case .folder: return "folder"
        case .file: return "doc"
        case .rest: return "square.grid.3x3"
        case .unreadable: return "lock"
        }
    }

    /// Only the categories on screen, in their fixed order.
    private func legend(_ items: [FolderItem]) -> some View {
        let shown = Set(items.filter { $0.node.kind == .folder || $0.node.kind == .file }.map(\.category))
        return HStack(spacing: 14) {
            ForEach(StorageCategory.allCases.filter(shown.contains), id: \.self) { c in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(c.color).frame(width: 10, height: 10)
                    Text(c.title).font(.caption).foregroundStyle(.secondary)
                }
            }
            if items.contains(where: { $0.node.kind == .rest }) {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.secondary).frame(width: 10, height: 10)
                    Text("Smaller items together").font(.caption).foregroundStyle(.secondary)
                }
            }
            if items.contains(where: \.isSpot) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles").font(.caption).foregroundStyle(.secondary)
                    Text("Cleanup spot").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

@ViewBuilder private func menu(_ item: FolderItem) -> some View {
    Button("Show in Finder") { showInFinder(item.path) }
    Button("Copy Path") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.path, forType: .string)
    }
}

/// Squarified treemap of one folder's entries. Fills are tinted so that labels stay in the text
/// colour in light and dark mode; a 2-point gap in the surface colour separates the blocks.
struct TreemapView: View {
    var items: [FolderItem]
    var total: Int64
    @Binding var hover: String?
    var open: (FolderItem) -> Void

    var body: some View {
        GeometryReader { g in
            let rects = Treemap.layout(items.map { Double($0.node.bytes) }, in: CGRect(origin: .zero, size: g.size))
            ZStack(alignment: .topLeading) {
                ForEach(Array(zip(items, rects)), id: \.0.id) { item, r in
                    if r.width >= 3, r.height >= 3 {
                        block(item, r)
                    }
                }
                if let h = hover, let i = items.firstIndex(where: { $0.id == h }) {
                    tooltip(items[i]).position(tooltipPoint(rects[i], in: g.size))
                }
            }
        }
    }

    private func block(_ item: FolderItem, _ r: CGRect) -> some View {
        let hovered = hover == item.id
        let w = r.width - 2, h = r.height - 2
        // A block with room shows what is inside it, one level down, so the big folders explain themselves.
        let nested = item.canOpen && w >= 150 && h >= 100
        return RoundedRectangle(cornerRadius: 3)
            .fill(item.color.opacity(nested ? (hovered ? 0.28 : 0.14) : (hovered ? 0.55 : (item.node.kind == .rest ? 0.18 : 0.34))))
            .overlay(alignment: .topLeading) {
                if nested { inside(item, CGRect(x: 4, y: 22, width: w - 8, height: h - 26)) }
            }
            .overlay(alignment: .topLeading) {
                // A label only where it fits; the list beside the map and the tooltip carry the rest.
                if w >= 48, h >= 20 {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 3) {
                            Text(item.title).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            if item.isSpot { Image(systemName: "sparkles").font(.caption2) }
                            if nested { Text(Fmt.bytes(item.node.bytes)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                        }
                        if h >= 36, !nested { Text(Fmt.bytes(item.node.bytes)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                    }
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .frame(width: w, alignment: .leading)
                }
            }
            .frame(width: max(1, w), height: max(1, h))
            .contentShape(Rectangle())
            .onHover { hover = $0 ? item.id : (hover == item.id ? nil : hover) }
            .onTapGesture { open(item) }
            .contextMenu { menu(item) }
            .accessibilityElement()
            .accessibilityLabel("\(item.title), \(Fmt.bytes(item.node.bytes))")
            .offset(x: r.minX + 1, y: r.minY + 1)
    }

    /// The entries of a folder drawn inside its block. Not clickable on their own: a click opens the folder.
    private func inside(_ item: FolderItem, _ area: CGRect) -> some View {
        let children = item.node.children.filter { $0.bytes > 0 }
        let rects = Treemap.layout(children.map { Double($0.bytes) }, in: area)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(zip(children, rects).enumerated()), id: \.offset) { _, pair in
                let (c, r) = pair
                if r.width >= 4, r.height >= 4 {
                    let color = c.kind == .rest || c.kind == .unreadable ? Color.secondary : StorageCategory.of(path: item.path + "/" + c.name).color
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color.opacity(c.kind == .rest ? 0.18 : 0.34))
                        .overlay(alignment: .topLeading) {
                            if r.width >= 60, r.height >= 18 {
                                Text(c.kind == .rest ? "Smaller items" : c.name).font(.caption2).lineLimit(1).truncationMode(.middle)
                                    .padding(.horizontal, 4).padding(.vertical, 2)
                                    .frame(width: r.width - 2, alignment: .leading)
                            }
                        }
                        .frame(width: r.width - 2, height: r.height - 2)
                        .offset(x: r.minX + 1, y: r.minY + 1)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func tooltip(_ item: FolderItem) -> some View {
        let share = Double(item.node.bytes) / Double(max(total, 1)) * 100
        return VStack(alignment: .leading, spacing: 3) {
            Text(item.title).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            Text("\(Fmt.bytes(item.node.bytes)) · \(Fmt.num(share, share < 10 ? 1 : 0)) % of this folder").font(.callout.monospacedDigit())
            if item.node.kind == .rest {
                Text("\(item.node.files) files, each too small to show alone").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("\(item.node.files) file\(item.node.files == 1 ? "" : "s") · \(item.category.title)").font(.caption).foregroundStyle(.secondary)
                if item.node.modified > 0 {
                    Text("Last changed \(Fmt.day(item.node.modified * 1000))").font(.caption).foregroundStyle(.secondary)
                }
                if item.isSpot { Text("Listed under “Where to free space”").font(.caption).foregroundStyle(.secondary) }
                if item.canOpen { Text("Click to look inside").font(.caption).foregroundStyle(.tertiary) }
            }
        }
        .padding(8)
        .frame(width: 250, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
        .allowsHitTesting(false)
    }

    /// Beside the block, on whichever side has room, kept inside the map.
    private func tooltipPoint(_ r: CGRect, in size: CGSize) -> CGPoint {
        let w: CGFloat = 250, h: CGFloat = 110
        var x = r.maxX + 8 + w / 2
        if x + w / 2 > size.width { x = r.minX - 8 - w / 2 }
        if x - w / 2 < 0 { x = min(max(r.midX, w / 2), size.width - w / 2) }
        let y = min(max(r.minY + h / 2, h / 2), size.height - h / 2)
        return CGPoint(x: x, y: y)
    }
}
