import SwiftUI
import VideoLoaderKit

/// One format list of the sheet as a table:
/// - one column per value, columns without any value are hidden, "Hinweise" takes the remaining width,
/// - columns can be resized, a click on a header sorts ascending/descending,
/// - "#" is the selector's rank (★ = suggestion); sorting by it restores the suggested order,
/// - the "Kein Video"/"Kein Audio" row always stays on top,
/// - the last column copies the format's direct URL and shows it selectable (only when the master sent URLs).
struct FormatTable: View {
    enum Kind { case video, audio }

    let kind: Kind
    /// Ranked by FormatSelector, best first.
    let formats: [Format]
    let suggestedID: String?
    let noneID: String
    /// Direct URL per format ID (ProbeResult.formatURLs).
    var urls: [String: String] = [:]
    @Binding var selection: String?

    @State private var sortOrder = [KeyPathComparator(\Row.rank)]
    /// The row whose URL popover is open.
    @State private var shownURL: String?

    nonisolated struct Row: Identifiable, Sendable {
        let id: String
        /// 0 = the "Kein …" row.
        let rank: Int
        let cells: FormatCells
        let suggested: Bool

        var title: String { cells.title }
        var pixels: Double { cells.pixelsKey }
        var fps: Double { cells.fpsKey }
        var codec: String { cells.codec }
        var bitrate: Double { cells.bitrateKey }
        var size: Double { cells.sizeKey }
        var hints: String { cells.hintsText }
    }

    private var formatRows: [Row] {
        formats.enumerated().map { i, f in
            Row(id: f.id, rank: i + 1, cells: kind == .video ? FormatText.videoCells(f) : FormatText.audioCells(f),
                suggested: f.id == suggestedID)
        }
    }

    private var noneRow: Row {
        Row(id: noneID, rank: 0,
            cells: .placeholder(kind == .video ? "Kein Video" : "Kein Audio"),
            suggested: false)
    }

    var body: some View {
        let rows = formatRows
        let has = (fps: rows.contains { $0.cells.fpsKey >= 0 }, // "?" alone does not earn the column
                   codec: rows.contains { !$0.cells.codec.isEmpty },
                   bitrate: rows.contains { !$0.cells.bitrate.isEmpty },
                   size: rows.contains { !$0.cells.size.isEmpty },
                   hints: rows.contains { !$0.cells.hints.isEmpty })
        Table(of: Row.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("#", value: \.rank) { row in
                Text(row.rank == 0 ? "" : (row.suggested ? "★ \(row.rank)" : "\(row.rank)"))
                    .monospacedDigit()
                    .foregroundStyle(row.suggested ? .primary : .secondary)
            }
            .width(min: 26, ideal: 30, max: 60)
            if kind == .video {
                TableColumn("Auflösung", value: \.pixels) { row in Text(row.title) }
                    .width(min: 60, ideal: 76, max: 220)
            } else {
                TableColumn("Sprache", value: \.title) { row in Text(row.title) }
                    .width(min: 60, ideal: 100, max: 280)
            }
            if has.fps {
                TableColumn("fps", value: \.fps) { row in Text(row.cells.fps).monospacedDigit() }
                    .width(min: 20, ideal: 22, max: 80)
            }
            if has.codec {
                TableColumn("Codec", value: \.codec) { row in
                    // Guessed from the file extension ("H.264?"): grey like the iOS and web badge.
                    Text(row.cells.codec)
                        .foregroundStyle(row.cells.codecCompatible && !row.cells.codecGuessed ? Color.green : Color.secondary)
                        .help((row.cells.codecCompatible ? "QuickTime-kompatibel (MP4)" : "nicht QuickTime-kompatibel (MKV)")
                              + (row.cells.codecGuessed ? " · Codec aus der Dateiendung geschlossen" : ""))
                }
                .width(min: 36, ideal: 44, max: 140)
            }
            if has.bitrate {
                TableColumn("Bitrate", value: \.bitrate) { row in Text(row.cells.bitrate.isEmpty ? "–" : row.cells.bitrate).monospacedDigit() }
                    .width(min: 50, ideal: 68, max: 160)
            }
            if has.size {
                TableColumn("Größe", value: \.size) { row in Text(row.cells.size.isEmpty ? "–" : row.cells.size).monospacedDigit() }
                    .width(min: 40, ideal: 58, max: 160)
            }
            if has.hints {
                TableColumn("Hinweise", value: \.hints) { row in Text(row.cells.hintsText).foregroundStyle(.secondary) }
                    .width(min: 40, ideal: 60)
            }
            if !urls.isEmpty {
                TableColumn("URL") { row in
                    if let url = urls[row.id] {
                        Button {
                            copy(url)
                            shownURL = row.id
                        } label: {
                            Image(systemName: "link")
                        }
                        .buttonStyle(.borderless)
                        .help("Direkte URL dieses Formats kopieren")
                        .popover(isPresented: Binding(get: { shownURL == row.id }, set: { if !$0 { shownURL = nil } }),
                                 arrowEdge: .trailing) {
                            DirectURLView(url: url, title: row.cells.title)
                        }
                    }
                }
                .width(min: 30, ideal: 30, max: 30)
            }
        } rows: {
            TableRow(noneRow)
            ForEach(rows.sorted(using: sortOrder)) { TableRow($0) }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        // The sheet is wide enough for all columns; a column the user widens never adds a horizontal scroller.
        .scrollIndicators(.never, axes: .horizontal)
    }
}

private func copy(_ url: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url, forType: .string)
}

/// The copied URL, selectable, with the note that it is short-lived and may be bound to the Server-Mac's IP.
struct DirectURLView: View {
    let url: String
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Direkte URL – \(title)", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .labelStyle(.titleAndIcon)
            ScrollView {
                Text(url)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
            .padding(6)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            Text(FormatText.directURLNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Nochmals kopieren") { copy(url) }
            }
        }
        .padding(14)
        .frame(width: 440)
    }
}

/// Widens the window a sheet is attached to: macOS cuts off a sheet that is wider than its window.
/// The window only grows (centred, kept on screen), it never shrinks.
struct ParentWindowMinWidth: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> NSView { Probe(width: width) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        let width: CGFloat

        init(width: CGFloat) {
            self.width = width
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let parent = self.window?.sheetParent, parent.frame.width < self.width else { return }
                var f = parent.frame
                let screen = parent.screen?.visibleFrame ?? f
                let grow = min(self.width, screen.width) - f.width
                guard grow > 0 else { return }
                f.size.width += grow
                f.origin.x = max(screen.minX, min(f.origin.x - grow / 2, screen.maxX - f.width))
                parent.setFrame(f, display: true, animate: true)
            }
        }
    }
}
