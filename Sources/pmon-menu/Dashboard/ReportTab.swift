import PmonCore
import SwiftUI

/// The report as a native page: what `pmon report` writes as HTML, section by section, with the
/// same queries and wording. Exported as PDF or HTML from the toolbar.
struct ReportTab: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        ScrollView {
            if let r = model.report {
                ReportPageView(report: r, actions: ReportActions(
                    app: { model.showApp(named: $0) }, episode: { model.showEpisode($0) }, finding: { model.showFinding($0) }))
                    .padding(16)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 300)
            }
        }
    }
}

/// Drill-down from the report into the other tabs; absent when the page is rendered to a file.
struct ReportActions {
    var app: (String) -> Void
    var episode: (Int64) -> Void
    var finding: (Int64) -> Void
}

/// The report's content, laid out for reading top to bottom. Used on screen and for the PDF.
struct ReportPageView: View {
    var report: ReportData
    var actions: ReportActions?

    private var grain: String {
        report.bucketMs == 60_000 ? "minute" : (report.bucketMs == 3_600_000 ? "hour" : "day")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            tiles
            sluggishness
            offenders
            slowdowns
            findings
            background
        }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("What slowed this Mac down").font(.title2.weight(.semibold))
            Text("\(report.host) · \(Fmt.day(report.from)) \(Fmt.clock(report.from)) to \(Fmt.day(report.to)) \(Fmt.clock(report.to)) · pmon \(PmonVersion.string)")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var tiles: some View {
        let t = report.totals, active = report.activeFindings
        return TileRow {
            StatTile(value: String(t.episodes), label: "slowdown\(t.episodes == 1 ? "" : "s") while you were at the Mac",
                     note: t.away > 0 ? "\(t.away) more while away" : nil)
            StatTile(value: Fmt.duration(t.sluggishMs), label: "spent slowed down",
                     note: t.presentMs > 0 ? "\(Fmt.num(Double(t.sluggishMs) * 100 / Double(t.presentMs), 1)) % of the time you were present" : nil)
            StatTile(value: Fmt.duration(t.observedMs), label: "observed awake", note: "\(Fmt.duration(t.presentMs)) with you present")
            StatTile(value: String(active), label: "active finding\(active == 1 ? "" : "s")", note: nil)
        }
    }

    private var sluggishness: some View {
        Card(title: "Sluggishness over time",
             subtitle: "Highest index in each \(grain). 0 is idle, 100 is a saturated resource; a slowdown is recorded when the index stays at 60 or above.") {
            if report.timeline.isEmpty {
                empty("No data in this period yet.")
            } else {
                TimeChart(series: [Series(name: "Highest", color: Palette.blue,
                                          points: report.timeline.compactMap { p in p.max.map { (date(p.ts), Double($0)) } })],
                          unit: "", yMax: 100, threshold: (60, "slowdown threshold"), area: true, height: 200)
                if actions != nil {
                    DisclosureGroup("Table view (periods at 40 or above)") { timelineTable }.font(.callout)
                }
            }
        }
    }

    @ViewBuilder private var timelineTable: some View {
        let notable = report.timeline.filter { ($0.max ?? 0) >= 40 }.suffix(60)
        if notable.isEmpty {
            empty("The index stayed below 40 throughout.")
        } else {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                headerRow(["Period", "Highest", "Average", "In a slowdown"])
                ForEach(Array(notable), id: \.ts) { p in
                    GridRow {
                        Text(report.bucketMs >= 86_400_000 ? Fmt.day(p.ts) : "\(Fmt.day(p.ts)) \(Fmt.clock(p.ts))")
                        Text(String(p.max ?? 0)).monospacedDigit().gridColumnAlignment(.trailing)
                        Text(Fmt.num(p.avg ?? 0)).monospacedDigit().gridColumnAlignment(.trailing)
                        Text(Fmt.duration(p.sluggishMs)).monospacedDigit().gridColumnAlignment(.trailing)
                    }
                    .font(.callout)
                }
            }
            .padding(.top, 6)
        }
    }

    private var offenders: some View {
        Card(title: "Applications that caused slowdowns",
             subtitle: "Slowdown caused, in minutes: each application's share of the blame multiplied by the length of the slowdown, summed.") {
            if (report.offenders.map(\.minutes).max() ?? 0) <= 0 {
                empty("No application caused a measurable slowdown in this period.")
            } else {
                BarList(rows: report.offenders.map {
                    .init(id: $0.app, label: $0.app, value: $0.minutes,
                          text: Fmt.num($0.minutes, 1) + " min", color: Palette.dimension[$0.via] ?? Palette.blue)
                }, onTap: actions.map { a in { a.app($0.id) } })
                HStack(spacing: 12) {
                    Text("Colour: main bottleneck").font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(Set(report.offenders.map(\.via))).sorted(), id: \.self) { DimensionTag(dim: $0) }
                }
            }
        }
    }

    private var slowdowns: some View {
        Card(title: "Slowdowns", subtitle: "Each recorded episode, with its bottleneck and main cause" + (report.episodes.count >= 100 ? "; the newest 100." : ".")) {
            if report.episodes.isEmpty {
                empty("No slowdowns were recorded in this period.")
            } else {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                    headerRow(["When", "Length", "Peak", "Bottleneck", "Main cause", "Context"])
                    ForEach(report.episodes) { line in
                        let e = line.episode
                        GridRow(alignment: .firstTextBaseline) {
                            link(when(e), actions.map { a in { a.episode(e.id) } }).monospacedDigit().fixedSize()
                            Text(e.end == nil ? "ongoing" : Fmt.duration((e.end ?? report.to) - e.start)).monospacedDigit().fixedSize()
                                .gridColumnAlignment(.trailing)
                            Text(String(e.peak)).monospacedDigit().gridColumnAlignment(.trailing)
                            DimensionTag(dim: e.dominant).fixedSize()
                            Text(line.cause + (line.victim.map { "; affected: \($0)" } ?? ""))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 240, maxWidth: .infinity, alignment: .leading)
                            Text(line.context.joined(separator: ", ")).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: 210, alignment: .leading)
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    private var findings: some View {
        Card(title: "Findings", subtitle: "Chronic problems that do not show up as a single slowdown.") {
            if report.findings.isEmpty {
                empty("Nothing found in this period.")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(report.findings) { f in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            SeverityTag(severity: f.severity, open: f.status == "open").frame(width: 80, alignment: .leading)
                            link(Queries.sentence(f), actions.map { a in { a.finding(f.id) } })
                                .fixedSize(horizontal: false, vertical: true)
                            Text("since \(Fmt.day(f.first)) \(Fmt.clock(f.first))").foregroundStyle(.secondary).fixedSize()
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    private var background: some View {
        Card(title: "Background cost", subtitle: "What applications used while in focus less than 5 % of the time.") {
            if report.background.isEmpty {
                empty("No background activity worth listing.")
            } else {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    headerRow(["Application", "CPU, core-minutes", "Peak memory", "Energy, mWh", "Written"])
                    ForEach(report.background, id: \.app) { b in
                        GridRow {
                            link(b.app, actions.map { a in { a.app(b.app) } })
                            Text(Fmt.num(b.cpuCoreMinutes, 1)).monospacedDigit().gridColumnAlignment(.trailing)
                            Text(Fmt.size(mb: b.peakMb)).monospacedDigit().gridColumnAlignment(.trailing)
                            Text(b.energyMwh.map { Fmt.num($0, 1) } ?? "–").monospacedDigit().gridColumnAlignment(.trailing)
                            Text(Fmt.size(mb: b.writtenMb)).monospacedDigit().gridColumnAlignment(.trailing)
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    // MARK: Bits

    private func empty(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
    }

    private func headerRow(_ titles: [String]) -> some View {
        GridRow { ForEach(titles, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) } }
    }

    /// A link to another tab on screen, plain text in a file.
    @ViewBuilder private func link(_ text: String, _ action: (() -> Void)?) -> some View {
        if let action {
            Button(action: action) { Text(text).multilineTextAlignment(.leading) }.buttonStyle(.link)
        } else {
            Text(text)
        }
    }
}
