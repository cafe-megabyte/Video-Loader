import AppKit
import SwiftUI
import VideoLoaderKit

struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @State private var urlText = ""
    @State private var clipboardHint = false
    @FocusState private var urlFocused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            if let warning = toolWarning {
                Text(warning)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.yellow.opacity(0.2))
            }
            JobList()
                .opacity(model.inputBlocked ? 0.45 : 1)
                .disabled(model.inputBlocked)
        }
        // Fill the window: with an empty list the stack would shrink to the placeholder and the footer, which is
        // attached to the stack, would float in the middle of the window.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 12) {
                Label(model.roleText, systemImage: model.isClient ? "link" : "desktopcomputer")
                if let server = model.serverText {
                    Label(server, systemImage: "server.rack").foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        }
        .frame(minWidth: 820, minHeight: 360)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    TextField(clipboardHint ? "URL in der Zwischenablage – ↩ zum Übernehmen" : "Video-URL",
                              text: $urlText)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 280, idealWidth: 520, maxWidth: 700)
                        .focused($urlFocused)
                        .onSubmit(submit)
                        .disabled(model.inputBlocked)
                    if model.analyzing { ProgressView().controlSize(.small) }
                    Button {
                        if let u = ClipboardURL.read() {
                            urlText = u
                            submit()
                        }
                    } label: {
                        Label("Aus Zwischenablage laden", systemImage: "doc.on.clipboard")
                    }
                    .help("URL aus der Zwischenablage übernehmen und analysieren")
                    .disabled(model.inputBlocked || model.analyzing)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.clear()
                } label: {
                    Label("Leeren", systemImage: "trash")
                }
                .help("Entfernt fertige, fehlgeschlagene und abgebrochene Einträge aus der Liste. Dateien bleiben unangetastet.")
                .disabled(model.inputBlocked || !model.visibleJobs.contains { $0.state.isDone })
            }
        }
        .navigationTitle("")
        .sheet(item: $model.sheet) { req in
            FormatSheet(request: req)
                .environment(model)
        }
        .alert(item: $model.alert) { a in
            Alert(title: Text(a.title), message: Text(a.message))
        }
        .sheet(item: Binding(get: { model.lanMaster.pending }, set: { if $0 == nil { model.lanMaster.cancelPairing() } })) { p in
            PairingCodeSheet(pending: p)
                .environment(model)
        }
        .onChange(of: model.focusURLField) { _, _ in
            urlFocused = true
        }
        .task {
            urlFocused = true
            await coldStartClipboard()
        }
    }

    private var toolWarning: String? {
        guard !model.isClient else { return nil }
        switch model.tools.activity {
        case .downloading(let v, let f): return "yt-dlp \(v) wird geladen … \(Int(f * 100)) %"
        case .installing(let v): return "yt-dlp \(v) wird geprüft und entpackt …"
        case .failed(let m) where !model.tools.isReady: return "yt-dlp konnte nicht geladen werden: \(m)"
        default: return model.tools.isReady ? nil : "yt-dlp wird beim ersten Start geladen. Analyse und Download sind bis dahin gesperrt."
        }
    }

    private func submit() {
        if urlText.trimmingCharacters(in: .whitespaces).isEmpty, clipboardHint, let u = ClipboardURL.read() {
            urlText = u
        }
        clipboardHint = false
        let url = urlText
        guard !url.isEmpty else { return }
        model.analyze(url)
        urlText = ""
    }

    /// Cold start: URL in the clipboard → selected in the field (if reading does not ask), otherwise a hint.
    private func coldStartClipboard() async {
        guard urlText.isEmpty, await ClipboardURL.containsURL() else { return }
        if ClipboardURL.mayReadWithoutAsking, let u = ClipboardURL.read() {
            urlText = u
            DispatchQueue.main.async {
                (NSApp.keyWindow?.firstResponder as? NSText)?.selectAll(nil)
            }
        } else {
            clipboardHint = true
        }
    }
}

struct JobList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let jobs = model.visibleJobs
        if jobs.isEmpty {
            ContentUnavailableView("Keine Downloads", systemImage: "arrow.down.circle",
                                   description: Text("URL oben eingeben (⌘L) oder mit dem Zwischenablage-Knopf übernehmen."))
        } else {
            List {
                ForEach(jobs.reversed()) { job in
                    JobRow(job: job)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }
}

struct JobRow: View {
    @Environment(AppModel.self) private var model
    let job: Job

    var body: some View {
        // Buttons centred vertically: a running job (title, status line, progress bar) is much taller than they are.
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title ?? job.url)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(FormatText.state(job))
                        .foregroundStyle(stateColor)
                    if let line = FormatText.progressLine(job) {
                        Text(line).monospacedDigit()
                    }
                    Text("· \(job.origin.name)").foregroundStyle(.secondary)
                    if let p = job.playlist {
                        Text("· \(p.index)/\(p.count)").foregroundStyle(.secondary)
                    }
                    if job.useAlternativeVersion {
                        Text("· alternative yt-dlp-Version").foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                if job.state == .downloading || job.state == .analyzing {
                    ProgressView(value: job.state == .analyzing ? nil : (job.progress ?? 0))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
                if let err = job.errorMessage, job.state == .failed {
                    Text(err).font(.caption).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
                }
            }
            Spacer()
            HStack(spacing: 4) {
                if job.state.canRetry {
                    Button { model.retry(job) } label: { Image(systemName: "arrow.clockwise") }
                        .help("Wiederholen")
                }
                if job.file != nil {
                    Button { model.revealInFinder(job) } label: { Image(systemName: "magnifyingglass") }
                        .help(model.canReveal(job) ? "Im Finder zeigen" : "Keine Freigabe-URL des Download-Ordners eingerichtet (Einstellungen des Masters)")
                        .disabled(!model.canReveal(job))
                }
                if job.state.isActive {
                    Button { model.cancel(job) } label: { Image(systemName: "xmark.circle.fill") }
                        .help("Abbrechen")
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 3)
        .contextMenu {
            if job.state.canRetry {
                Button("Wiederholen") { model.retry(job) }
                if model.hasAlternativeVersion {
                    Button(job.useAlternativeVersion ? "Mit normaler Version wiederholen" : "Mit alternativer Version wiederholen") {
                        model.retry(job, alternative: !job.useAlternativeVersion)
                    }
                }
            }
            if job.state.isActive { Button("Abbrechen") { model.cancel(job) } }
            if model.canReveal(job) { Button("Im Finder zeigen") { model.revealInFinder(job) } }
            Button("URL kopieren") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(job.url, forType: .string)
            }
        }
    }

    private var stateColor: Color {
        switch job.state {
        case .finished: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        default: return .primary
        }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Text(model.roleText)
        if let server = model.serverText { Text(server) }
        let running = model.visibleJobs.filter { $0.state == .downloading || $0.state == .analyzing }.count
        let waiting = model.visibleJobs.filter { $0.state == .waiting }.count
        Text(running == 0 && waiting == 0 ? "Keine laufenden Downloads" : "\(running) laufend, \(waiting) wartend")
        Divider()
        ClipboardURLButton(model: model)
        Button("Fenster öffnen") {
            model.willShowWindow()
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Einstellungen …") {
            model.willShowWindow()
            openSettings()
            NSApp.activate()
        }
        Divider()
        Button("Beenden") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// Master side: "<Mac> möchte sich verbinden" with the 6-digit code.
struct PairingCodeSheet: View {
    @Environment(AppModel.self) private var model
    let pending: LANMaster.PendingPairing

    var body: some View {
        VStack(spacing: 16) {
            Text("„\(pending.name)“ möchte sich verbinden").font(.headline)
            Text("Gib diesen Code auf „\(pending.name)“ ein:")
            Text(pending.code.prefix(3) + " " + pending.code.suffix(3))
                .font(.system(size: 40, weight: .semibold, design: .monospaced))
                .textSelection(.enabled)
            if pending.failures > 0 {
                Text("Falscher Code (\(pending.failures) von 3 Versuchen).").foregroundStyle(.red).font(.caption)
            }
            Button("Ablehnen") { model.lanMaster.cancelPairing() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(minWidth: 360)
    }
}
