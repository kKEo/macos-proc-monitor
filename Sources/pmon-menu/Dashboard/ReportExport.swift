import AppKit
import PmonCore
import SwiftUI
import UniformTypeIdentifiers

/// The `pmon` command-line tool: in the installation's stable directory (Homebrew's versioned Cellar
/// directory disappears on upgrade), else next to this executable.
func pmonToolPath() -> String {
    let stable = Installation.current.toolsDir + "/pmon"
    if FileManager.default.isExecutableFile(atPath: stable) { return stable }
    return URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        .resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("pmon").path
}

extension TimeRange {
    /// The same period as a `--since` value for the command-line tool.
    var since: String {
        switch self {
        case .hour: return "1h"
        case .day: return "24h"
        case .week: return "7d"
        case .month: return "30d"
        }
    }
}

/// Saving the report tab to a file.
@MainActor
enum ReportExport {
    /// The page as one tall PDF page, in light appearance, without the drill-down links.
    static func pdf(_ report: ReportData) {
        guard let url = choose(.pdf, name: "pmon-report-\(stamp(report.to)).pdf") else { return }
        if write(report, pdf: url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { fail("Could not write the PDF to \(url.path).") }
    }

    /// Render the page into `url`; false if the file could not be created.
    static func write(_ report: ReportData, pdf url: URL) -> Bool {
        let page = ReportPageView(report: report, actions: nil)
            .padding(28)
            .frame(width: 960)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: page)
        // Without a proposal the page is measured at one height and drawn at another, and is clipped.
        renderer.proposedSize = ProposedViewSize(width: 960, height: nil)
        var written = false
        // The palette's colours follow the drawing appearance, not only the SwiftUI colour scheme.
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            renderer.render { size, draw in
                var box = CGRect(origin: .zero, size: size)
                guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
                pdf.beginPDFPage(nil)
                draw(pdf)
                pdf.endPDFPage()
                pdf.closePDF()
                written = true
            }
        }
        return written
    }

    /// The self-contained HTML page of `pmon report`, for the same period.
    static func html(range: TimeRange, dbPath: String) {
        let tool = pmonToolPath()
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            fail("The pmon command-line tool was not found at \(tool), so the HTML report cannot be written.")
            return
        }
        guard let url = choose(.html, name: "pmon-report-\(stamp(msNow())).html") else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["report", "--since", range.since, "--output", url.path, "--db", dbPath]
        let errors = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errors
        p.terminationHandler = { p in
            let status = p.terminationStatus
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            Task { @MainActor in
                if status == 0 { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                else { fail("pmon report failed (exit \(status)).\n\(message)") }
            }
        }
        do { try p.run() } catch { fail("Could not run \(tool): \(error.localizedDescription)") }
    }

    private static func choose(_ type: UTType, name: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func stamp(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date(ms))
    }

    private static func fail(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Export failed"
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.runModal()
    }
}
