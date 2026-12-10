import SwiftUI
import UIKit
import VideoLoaderKit

struct RootView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if model.isSetUp && !model.revoked {
                JobListView()
            } else {
                SetupView()
            }
        }
        .onChange(of: phase) { _, p in
            if p == .active { model.start() } else { model.stop() }
        }
        .task {
            if model.isSetUp { AppDelegate.registerForPush() }
            model.start()
        }
        .alert(webLoginTitle, isPresented: Binding(get: { model.webLogin != nil }, set: { if !$0 { model.webLogin = nil } }),
               presenting: model.webLogin) { prompt in
            switch prompt {
            case .ask(let code, _):
                Button("Ablehnen", role: .cancel) { model.answerWebLogin(code: code, approve: false) }
                Button("Anmelden") { model.answerWebLogin(code: code, approve: true) }
            case .message:
                Button("OK") { model.webLogin = nil }
            }
        } message: { prompt in
            switch prompt {
            case .ask(_, let login):
                Text("„\(login.name)“\nIP \(login.ip) · \(login.created.formatted(date: .omitted, time: .shortened))\n\nDieser Browser sieht danach die Downloads und kann neue starten.")
            case .message(let m):
                Text(m)
            }
        }
    }

    private var webLoginTitle: String {
        if case .ask? = model.webLogin { return "Browser anmelden?" }
        return "Browser-Anmeldung"
    }
}

/// Without a device token the app only shows "Einrichten": scan the QR code (opens the app) or type the code.
struct SetupView: View {
    @Environment(PhoneModel.self) private var model
    @State private var code = ""
    @State private var name = DeviceStore.deviceName
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if model.revoked {
                    Section { Text("Dieses iPhone wurde auf dem Server-Mac entfernt. Bitte neu einrichten.").foregroundStyle(.orange) }
                }
                Section {
                    Text("Auf dem Server-Mac: Einstellungen › Server › „iPhone hinzufügen …“. Den QR-Code mit der Kamera scannen oder den 6-stelligen Code hier eingeben.")
                        .font(.callout)
                }
                Section("Gerätename") {
                    TextField("Name dieses iPhones", text: $name)
                        .onChange(of: name) { _, n in DeviceStore.deviceName = n }
                }
                Section("Code") {
                    TextField("123456", text: $code)
                        .keyboardType(.numberPad)
                        .font(.system(.title2, design: .monospaced))
                    Button {
                        submit(code)
                    } label: {
                        if busy { ProgressView() } else { Text("Einrichten") }
                    }
                    .disabled(code.filter(\.isNumber).count != 6 || busy)
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("Einrichten")
        }
        .onChange(of: model.pendingCode) { _, c in if let c { code = c; submit(c) } }
        .onAppear { if let c = model.pendingCode { code = c; submit(c) } }
    }

    private func submit(_ c: String) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await model.setUp(code: c) } catch { self.error = AnalyzeFlow.message(error) }
        }
    }
}

struct JobListView: View {
    @Environment(PhoneModel.self) private var model
    @State private var url = ""
    @State private var flow = AnalyzeFlow()
    @State private var showFlow = false
    @State private var retrySheet: RetrySheet?
    @State private var showSettings = false

    struct RetrySheet: Identifiable {
        let id = UUID()
        let job: Job
        let probe: ProbeResult
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Video-URL", text: $url)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit(analyze)
                        // UIPasteControl: no "allow paste" question from iOS.
                        PasteButton(payloadType: String.self) { strings in
                            if let s = strings.first, let u = AnalyzeFlow.firstURL(in: s) ?? Optional(s) {
                                url = u
                                analyze()
                            }
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                    }
                    .disabled(!model.macOnline)
                } footer: {
                    Text(model.statusText)
                }
                Section {
                    if model.jobs.isEmpty {
                        Text("Keine Downloads").foregroundStyle(.secondary)
                    }
                    ForEach(model.jobs.reversed()) { job in
                        PhoneJobRow(job: job)
                            .swipeActions(edge: .trailing) {
                                if job.state.isActive {
                                    Button("Abbrechen", role: .destructive) { model.cancel(job) }
                                }
                                if job.state.canRetry {
                                    Button("Wiederholen") { retry(job, alternative: nil) }.tint(.blue)
                                }
                            }
                            .contextMenu {
                                if job.state.canRetry {
                                    Button("Wiederholen") { retry(job, alternative: nil) }
                                    if model.snapshot?.hasAlternativeVersion == true {
                                        Button(job.useAlternativeVersion ? "Mit normaler Version wiederholen" : "Mit alternativer Version wiederholen") {
                                            retry(job, alternative: !job.useAlternativeVersion)
                                        }
                                    }
                                }
                                if job.state.isActive { Button("Abbrechen", role: .destructive) { model.cancel(job) } }
                                Button("URL kopieren") { UIPasteboard.general.string = job.url }
                            }
                    }
                }
            }
            .refreshable { await model.refresh() }
            .navigationTitle("Downloads")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Leeren") { model.clear() }
                        .disabled(!model.jobs.contains { $0.state.isDone } || !model.macOnline)
                }
            }
        }
        .fullScreenCover(isPresented: $showFlow) {
            AnalyzeFlowView(flow: flow) { showFlow = false }
        }
        .sheet(item: $retrySheet) { r in
            FormatSheetView(probe: r.probe, languageOrder: model.snapshot?.settings.languageOrder ?? AudioLanguage.defaultOrder,
                            hasAlternativeVersion: false, onReload: { _ in }, onSend: { _ in }, onCancel: { retrySheet = nil },
                            retryHandler: { choice, formats in
                                Task {
                                    try? await DeviceStore.client.retry(jobID: r.job.id, alt: r.probe.useAlternativeVersion, choice: choice, formats: formats)
                                }
                                retrySheet = nil
                            })
        }
        .sheet(isPresented: $showSettings) { PhoneSettingsView() }
        .alert("Hinweis", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
        } message: {
            Text(model.alert ?? "")
        }
    }

    private func analyze() {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        guard model.macOnline else {
            model.alert = "\(model.agent?.name ?? "Mac") nicht erreichbar."
            return
        }
        flow.hasAlternativeVersion = model.snapshot?.hasAlternativeVersion ?? false
        flow.languageOrder = model.snapshot?.settings.languageOrder ?? AudioLanguage.defaultOrder
        flow.analyze(u)
        showFlow = true
        url = ""
    }

    private func retry(_ job: Job, alternative: Bool?) {
        model.retry(job, alternative: alternative) { p in retrySheet = RetrySheet(job: job, probe: p) }
    }
}

struct PhoneJobRow: View {
    let job: Job

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.title ?? job.url).font(.headline).lineLimit(2)
            HStack {
                Text(FormatText.state(job)).foregroundStyle(color)
                if let line = FormatText.progressLine(job) { Text(line).monospacedDigit() }
            }
            .font(.caption)
            Text(job.origin.name + (job.playlist.map { " · \($0.index)/\($0.count)" } ?? ""))
                .font(.caption2).foregroundStyle(.secondary)
            if job.state == .downloading || job.state == .analyzing {
                ProgressView(value: job.state == .analyzing ? nil : (job.progress ?? 0))
            }
            if job.state == .failed, let e = job.errorMessage {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(3)
            }
        }
    }

    private var color: Color {
        switch job.state {
        case .finished: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        default: return .primary
        }
    }
}

struct PhoneSettingsView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = DeviceStore.deviceName
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Gerätename") {
                    TextField("Name", text: $name)
                        .onSubmit { model.rename(name) }
                    Text("Erscheint als Herkunft der Downloads und in der Geräteliste des Server-Macs.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Server") {
                    LabeledContent("Adresse", value: DeviceStore.baseURL.host() ?? DeviceStore.baseURL.absoluteString)
                    LabeledContent("Server-Mac", value: model.agent?.name ?? "–")
                    NavigationLink {
                        SessionsView()
                    } label: {
                        Label("Sitzungen", systemImage: "person.2")
                    }
                    Button("Abmelden", role: .destructive) { confirmReset = true }
                }
                Section {
                    LabeledContent("Version", value: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")
                                   + " (" + (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?") + ")")
                } footer: {
                    Text(AppCopyright.text)
                }
            }
            .navigationTitle("Einstellungen")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") {
                        if name != DeviceStore.deviceName { model.rename(name) }
                        dismiss()
                    }
                }
            }
            .confirmationDialog("Abmelden? Die Sitzung dieses iPhones wird beendet; danach braucht es einen neuen Code vom Server-Mac.",
                                isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Abmelden", role: .destructive) {
                    dismiss()
                    Task { await model.logout() }
                }
            }
        }
    }
}
