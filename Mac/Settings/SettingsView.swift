import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import VideoLoaderKit

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("Allgemein", systemImage: "gearshape") }
            DownloadSettings().tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
            ToolSettings().tabItem { Label("Werkzeuge", systemImage: "wrench.and.screwdriver") }
            ServerSettings().tabItem { Label("Server", systemImage: "server.rack") }
            LANSettings().tabItem { Label("LAN", systemImage: "network") }
        }
        .frame(width: 620, height: 460)
    }
}

// MARK: - Allgemein

struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Toggle("Symbol in der Menüleiste", isOn: $settings.showMenuBarIcon)
                .disabled(settings.showMenuBarIcon && !settings.showDockIcon)
            Toggle("Symbol im Dock", isOn: $settings.showDockIcon)
                .disabled(settings.showDockIcon && !settings.showMenuBarIcon)
                .onChange(of: settings.showDockIcon) { _, _ in model.applyDockIcon() }
            Text("Mindestens eines der beiden Symbole bleibt sichtbar.").font(.caption).foregroundStyle(.secondary)
            Toggle("Bei Anmeldung starten", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
            LabeledContent("Version", value: AppInfo.versionString)
            Text(AppCopyright.text).font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

// MARK: - Downloads

struct DownloadSettings: View {
    @Environment(AppModel.self) private var model
    @State private var limitText = ""
    @State private var newLanguage = ""

    var body: some View {
        @Bindable var settings = model.settings
        let readOnly = model.isClient
        let shown = model.masterSettings
        Form {
            if readOnly {
                Text("Diese Einstellungen gehören dem Master „\(model.lanClient.pairing?.masterName ?? "")“ und werden hier nur angezeigt.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent("Basisordner") {
                HStack {
                    Text(shown.baseFolder).lineLimit(1).truncationMode(.middle)
                    if !readOnly { Button("Wählen …") { chooseFolder() } }
                }
            }
            TextField("Freigabe-URL für Clients", text: readOnly ? .constant(shown.shareURL ?? "") : $settings.shareURL,
                      prompt: Text("smb://mac-mini.local/yt-dlp"))
                .disabled(readOnly)
            TextField("Max. gleichzeitige Downloads (0 oder leer = unbegrenzt)",
                      text: readOnly ? .constant(String(shown.maxConcurrent)) : $limitText)
                .disabled(readOnly)
                .onSubmit(applyLimit)
                .onChange(of: limitText) { _, _ in applyLimit() }
            Stepper("Socket-Timeout: \(shown.socketTimeout) s", value: $settings.socketTimeout, in: 5...600, step: 5)
                .disabled(readOnly)
            Section("Sprachreihenfolge Audio") {
                List {
                    ForEach(readOnly ? shown.languageOrder : settings.languageOrder) { l in
                        Text(l.displayName)
                    }
                    .onMove { from, to in settings.languageOrder.move(fromOffsets: from, toOffset: to); model.masterSettingsChanged() }
                    .onDelete { idx in settings.languageOrder.remove(atOffsets: idx); model.masterSettingsChanged() }
                }
                .frame(minHeight: 90)
                .disabled(readOnly)
                if !readOnly {
                    HStack {
                        TextField("Sprachcode hinzufügen (z. B. fr)", text: $newLanguage)
                        Button("Hinzufügen") {
                            let code = newLanguage.trimmingCharacters(in: .whitespaces).lowercased()
                            guard !code.isEmpty, !settings.languageOrder.contains(.language(code)) else { return }
                            settings.languageOrder.append(.language(code))
                            newLanguage = ""
                            model.masterSettingsChanged()
                        }
                        if !settings.languageOrder.contains(.original) {
                            Button("„Original“ hinzufügen") { settings.languageOrder.append(.original); model.masterSettingsChanged() }
                        }
                    }
                    Text("Ziehen zum Sortieren, ⌫ zum Entfernen. Dahinter folgen alle übrigen Spuren, dann automatisch synchronisierte.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { limitText = model.settings.maxConcurrent == 0 ? "" : String(model.settings.maxConcurrent) }
    }

    private func applyLimit() {
        let digits = limitText.filter(\.isNumber)
        if digits != limitText { limitText = digits }
        let n = Int(digits) ?? 0
        if model.settings.maxConcurrent != n {
            model.settings.maxConcurrent = n
            model.masterSettingsChanged()
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: model.settings.baseFolder)
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.baseFolder = url.path
            model.masterSettingsChanged()
        }
    }
}

// MARK: - Werkzeuge

struct ToolSettings: View {
    @Environment(AppModel.self) private var model
    @State private var alternative: String = ""

    var body: some View {
        let v = model.toolVersions
        Form {
            if model.isClient {
                Text("Werkzeuge laufen auf dem Master und werden hier nur angezeigt. yt-dlp wird auf diesem Mac nicht vorgehalten; nach dem Trennen wird die aktuelle Version geladen.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent("yt-dlp", value: v.ytdlp ?? "nicht geladen")
            LabeledContent("ffmpeg", value: v.ffmpeg ?? "–")
            LabeledContent("QuickJS-ng", value: v.quickjs ?? "–")
            if !model.isClient {
                HStack {
                    Button("Jetzt prüfen") { model.tools.checkNow() }
                    switch model.tools.activity {
                    case .checking: ProgressView().controlSize(.small); Text("Prüfe …")
                    case .downloading(let ver, let f): ProgressView(value: f).frame(width: 120); Text("Lade \(ver)")
                    case .installing(let ver): ProgressView().controlSize(.small); Text("Entpacke \(ver)")
                    case .failed(let m): Text(m).foregroundStyle(.red).font(.caption)
                    case .idle: if let d = model.tools.state.lastCheck { Text("Zuletzt geprüft: \(d.formatted())").font(.caption) }
                    }
                }
                Section("Alternative yt-dlp-Version") {
                    Picker("Festgehaltene Version", selection: $alternative) {
                        Text("Keine").tag("")
                        ForEach(model.tools.availableReleases, id: \.self) { Text($0).tag($0) }
                        if !alternative.isEmpty && !model.tools.availableReleases.contains(alternative) {
                            Text(alternative).tag(alternative)
                        }
                    }
                    .onChange(of: alternative) { _, new in
                        guard new != (model.tools.state.alternative ?? "") else { return }
                        Task {
                            await model.tools.setAlternative(new.isEmpty ? nil : new)
                            model.masterSettingsChanged()
                        }
                    }
                    Text("Wird nie automatisch aktualisiert. Sichtbar als Schalter im Formatauswahl-Sheet auf allen Geräten.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                LabeledContent("Alternative Version", value: v.alternative ?? "keine")
            }
        }
        .formStyle(.grouped)
        .task {
            alternative = model.tools.state.alternative ?? ""
            if !model.isClient { await model.tools.loadReleaseList() }
        }
    }
}

// MARK: - Server

struct ServerSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showPair = false
    @State private var showAddDevice = false
    @State private var confirmEnd: AgentAPI.Device?
    @State private var confirmRevoke: AgentAPI.MagicLink?

    var body: some View {
        let relay = model.relay
        Form {
            ServerURLField()
            LabeledContent("Status") {
                switch relay.status {
                case .paired(let since): Text("Server-Mac seit \(since.formatted(date: .abbreviated, time: .shortened))"
                                              + (relay.baseURL == nil ? " – Server-URL fehlt" : relay.online ? "" : " – Server nicht erreichbar"))
                case .unpaired: Text(relay.baseURL == nil ? "Kein Server eingetragen" : "Nicht gekoppelt")
                case let .replaced(by, at): Text("Abgelöst durch \(by) am \(at.formatted(date: .abbreviated, time: .shortened))")
                }
            }
            if let e = relay.lastError { Text(e).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("Als Server-Mac koppeln …") { showPair = true }
                    .disabled(model.isClient || relay.baseURL == nil)
                    .help(model.isClient ? "Ein LAN-Client kann nicht Server-Mac sein."
                          : relay.baseURL == nil ? "Zuerst die Server-URL eintragen." : "")
                Button("Entkoppeln") { Task { await relay.unpair(); model.updateActivity() } }
                    .disabled(!relay.isPaired)
            }
            if relay.isPaired, let baseURL = relay.baseURL {
                Section {
                    if relay.devices.isEmpty { Text("Noch kein iPhone eingerichtet.").foregroundStyle(.secondary) }
                    ForEach(relay.devices) { d in
                        HStack {
                            Image(systemName: d.isBrowser ? "globe" : "iphone")
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name)
                                Text(d.originText).font(.caption).foregroundStyle(.secondary)
                                Text("zuletzt aktiv \(FormatText.relative(d.lastSeen ?? d.createdAt))"
                                     + " · seit \(d.createdAt.formatted(date: .abbreviated, time: .omitted))"
                                     + (d.ip.map { " · \($0)" } ?? ""))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Beenden") { confirmEnd = d }
                        }
                    }
                    HStack {
                        Button("iPhone hinzufügen …") { showAddDevice = true }
                        Button("Aktualisieren") { Task { await relay.refreshDevices() } }
                        Spacer()
                        Link("Web-App öffnen", destination: baseURL)
                    }
                } header: {
                    Text("Sitzungen")
                } footer: {
                    Text("Browser melden sich in der Web-App an: per QR-Code, den ein eingerichtetes iPhone bestätigt, oder per Magic-Link.")
                }
                if !relay.magicLinks.isEmpty {
                    Section {
                        ForEach(relay.magicLinks) { l in
                            HStack {
                                Image(systemName: "link").foregroundStyle(.secondary).frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Offener Magic-Link")
                                    Text("erstellt \(l.created.formatted(date: .abbreviated, time: .shortened))"
                                         + (l.createdBy.map { " von \($0)" } ?? ""))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text("gültig bis \(l.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Widerrufen") { confirmRevoke = l }
                            }
                        }
                    } header: {
                        Text("Magic-Links")
                    } footer: {
                        Text("Magic-Links werden auf einem iPhone oder in der Web-App unter „Sitzungen“ erzeugt.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showPair) { ServerPairSheet().environment(model) }
        .sheet(isPresented: $showAddDevice) { AddDeviceSheet().environment(model) }
        .task { await relay.refreshDevices() }
        .confirmationDialog("„\(confirmEnd?.name ?? "")“ beenden?",
                            isPresented: Binding(get: { confirmEnd != nil }, set: { if !$0 { confirmEnd = nil } }),
                            presenting: confirmEnd) { d in
            Button("Beenden", role: .destructive) { Task { await relay.revoke(d) } }
        } message: { d in
            Text(d.isBrowser ? "Dieser Browser muss sich danach neu anmelden." : "Das iPhone braucht danach einen neuen Code von diesem Mac.")
        }
        .confirmationDialog("Magic-Link widerrufen?",
                            isPresented: Binding(get: { confirmRevoke != nil }, set: { if !$0 { confirmRevoke = nil } }),
                            presenting: confirmRevoke) { l in
            Button("Widerrufen", role: .destructive) { Task { await relay.revoke(l) } }
        } message: { _ in
            Text("Der Link funktioniert danach nicht mehr.")
        }
    }
}

/// The relay URL is typed in by hand; empty means no server (the app works on its own). While paired it can only be
/// changed after "Entkoppeln" – unless it is missing, e.g. after updating from a build that had it compiled in.
struct ServerURLField: View {
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        let relay = model.relay
        let locked = relay.isPaired && relay.baseURL != nil
        let invalid = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && AppSettings.relayURL(from: text) == nil
        VStack(alignment: .leading, spacing: 4) {
            TextField("Server-URL", text: $text, prompt: Text(verbatim: "https://videoloader.example.com"))
                .autocorrectionDisabled()
                .disabled(locked || model.isClient)
                .focused($focused)
                .onSubmit(apply)
                .onChange(of: focused) { _, isFocused in if !isFocused { apply() } }
            if invalid {
                Text(verbatim: "Erwartet wird eine https-Adresse ohne Pfad, z. B. https://videoloader.example.com.")
                    .font(.caption).foregroundStyle(.red)
            } else if locked {
                Text("Zum Ändern zuerst entkoppeln.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { text = model.settings.serverURL }
    }

    private func apply() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = AppSettings.relayURL(from: trimmed)
        guard trimmed.isEmpty || url != nil else { return }
        let value = url?.absoluteString ?? ""
        text = value
        guard value != model.settings.serverURL else { return }
        model.settings.serverURL = value
        model.relay.start() // a pairing that only lacked the URL resumes
        model.updateActivity()
    }
}

struct ServerPairSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Als Server-Mac koppeln").font(.headline)
            Text("Ein bisher gekoppelter Server-Mac wird abgelöst. Downloads, die dort laufen, laufen lokal zu Ende.")
                .font(.callout)
            SecureField("Admin-Passwort", text: $password)
                .onSubmit(pair)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            if let result { Text(result).font(.callout) }
            HStack {
                Spacer()
                Button(result == nil ? "Abbrechen" : "Fertig") { dismiss() }.keyboardShortcut(.cancelAction)
                if result == nil {
                    Button("Koppeln", action: pair).keyboardShortcut(.defaultAction).disabled(password.isEmpty || busy)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func pair() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                if let old = try await model.relay.pair(password: password) {
                    result = "Gekoppelt. Abgelöst: \(old.name) (seit \(old.at.formatted(date: .abbreviated, time: .shortened)))."
                } else {
                    result = "Gekoppelt. Dieser Mac ist jetzt der Server-Mac."
                }
                password = ""
                model.updateActivity()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct AddDeviceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            Text("iPhone hinzufügen").font(.headline)
            if let c = model.relay.deviceCode {
                if let img = QRCode.image(for: "videoloader://pair?c=\(c.code)") {
                    Image(nsImage: img).interpolation(.none).resizable().frame(width: 200, height: 200)
                }
                Text(c.code.prefix(3) + " " + c.code.suffix(3))
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                Text("Mit der Kamera des iPhones scannen oder den Code in der App eingeben. Gültig bis \(c.expires.formatted(date: .omitted, time: .shortened)), einmal.")
                    .font(.caption).multilineTextAlignment(.center)
            } else if let e = model.relay.lastError {
                Text(e).foregroundStyle(.red)
            } else {
                ProgressView()
            }
            Button("Fertig") {
                model.relay.clearDeviceCode()
                Task { await model.relay.refreshDevices() }
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 360)
        .task { await model.relay.createDeviceCode() }
    }
}

enum QRCode {
    static func image(for text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

// MARK: - LAN

struct LANSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showConnect = false

    var body: some View {
        Form {
            LabeledContent("Rolle", value: model.roleText)
            if model.isClient {
                Button("Trennen") { model.disconnectFromMaster() }
                Text("Nach dem Trennen ist dieser Mac wieder Master (aber nicht automatisch Server-Mac) und lädt die aktuelle yt-dlp-Version.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Mit Mac verbinden …") { showConnect = true }
                Section("Gekoppelte Macs") {
                    if model.lanMaster.clients.isEmpty { Text("Keine").foregroundStyle(.secondary) }
                    ForEach(model.lanMaster.clients) { c in
                        HStack {
                            Text(c.name)
                            if model.lanMaster.connectedClientIDs.contains(c.id) {
                                Text("verbunden").font(.caption).foregroundStyle(.green)
                            }
                            Spacer()
                            Button("Trennen") { model.lanMaster.removeClient(c.id) }
                        }
                    }
                }
                if let e = model.lanMaster.lastError { Text(e).font(.caption).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showConnect) { ConnectToMacSheet().environment(model) }
    }
}

struct ConnectToMacSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmTarget: LANClient.DiscoveredMac?
    @State private var code = ""
    @State private var preparedForClient = false

    var body: some View {
        let client = model.lanClient
        VStack(alignment: .leading, spacing: 12) {
            Text("Mit Mac verbinden").font(.headline)
            switch client.pairingStep {
            case .idle, .failed:
                if case .failed(let m) = client.pairingStep { Text(m).foregroundStyle(.red).font(.caption) }
                if client.discovered.isEmpty {
                    HStack { ProgressView().controlSize(.small); Text("Suche Macs im lokalen Netz …") }
                }
                ForEach(client.discovered) { mac in
                    Button(mac.name) { choose(mac) }
                }
            case .requesting(let name):
                HStack { ProgressView().controlSize(.small); Text("Frage \(name) an …") }
            case .waitingForCode, .verifying:
                Text("„\(client.pairingName ?? "Mac")“ zeigt jetzt einen 6-stelligen Code. Bitte hier eingeben:")
                TextField("Code", text: $code)
                    .font(.system(.title2, design: .monospaced))
                    .onSubmit(submit)
                if client.lastCodeWrong { Text("Der Code war falsch.").foregroundStyle(.red).font(.caption) }
                if client.pairingStep == .verifying { ProgressView().controlSize(.small) }
            }
            HStack {
                Spacer()
                Button("Abbrechen") {
                    client.cancelPairingAttempt()
                    if preparedForClient && !client.isPaired { model.becameMaster() }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if case .waitingForCode = client.pairingStep {
                    Button("Verbinden", action: submit).keyboardShortcut(.defaultAction).disabled(code.filter(\.isNumber).count != 6)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .onChange(of: client.isPaired) { _, paired in if paired { dismiss() } }
        .confirmationDialog(confirmText, isPresented: Binding(get: { confirmTarget != nil }, set: { if !$0 { confirmTarget = nil } })) {
            Button("Verbinden", role: .destructive) {
                if let t = confirmTarget {
                    Task {
                        preparedForClient = true
                        await model.prepareForClientRole()
                        model.lanClient.requestPairing(with: t)
                    }
                }
                confirmTarget = nil
            }
            Button("Abbrechen", role: .cancel) { confirmTarget = nil }
        }
    }

    private var confirmText: String {
        var parts: [String] = []
        let n = model.activeJobCount
        if n > 0 { parts.append(n == 1 ? "1 Job wird abgebrochen." : "\(n) Jobs werden abgebrochen.") }
        if model.relay.isPaired { parts.append("Dieser Mac wird vom Server abgekoppelt.") }
        parts.append("Die eigene Liste bleibt gespeichert und ist nach dem Trennen wieder da.")
        return parts.joined(separator: " ")
    }

    private func choose(_ mac: LANClient.DiscoveredMac) {
        code = ""
        if model.activeJobCount > 0 || model.relay.isPaired {
            confirmTarget = mac
        } else {
            Task {
                preparedForClient = true
                await model.prepareForClientRole()
                model.lanClient.requestPairing(with: mac)
            }
        }
    }

    private func submit() {
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { return }
        model.lanClient.submitCode(digits)
    }
}
