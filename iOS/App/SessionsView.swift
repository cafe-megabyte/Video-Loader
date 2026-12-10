import SwiftUI
import UIKit
import VideoLoaderKit

/// "Sitzungen" – the same overview as in the web app: all active iPhones and browsers (each can be ended),
/// the open magic links (each can be withdrawn) and a new magic link to pass on.
struct SessionsView: View {
    @Environment(PhoneModel.self) private var model
    @State private var data: RelayClient.Sessions?
    @State private var error: String?
    @State private var newLink: RelayClient.NewMagicLink?
    @State private var creating = false
    @State private var confirmEnd: RelayClient.Session?
    @State private var confirmRevoke: RelayClient.MagicLink?

    var body: some View {
        List {
            Section("Aktive Sitzungen") {
                if let error { Text(error).foregroundStyle(.red) }
                if let data {
                    ForEach(data.sessions) { s in
                        SessionRow(session: s)
                            .swipeActions(edge: .trailing) {
                                Button("Beenden", role: .destructive) { confirmEnd = s }
                            }
                            .contextMenu {
                                Button("Beenden", systemImage: "xmark.circle", role: .destructive) { confirmEnd = s }
                            }
                    }
                } else if error == nil {
                    HStack { ProgressView(); Text("Lade …").foregroundStyle(.secondary) }
                }
            }
            Section {
                if let newLink {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(newLink.url.absoluteString)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(3)
                        HStack {
                            Button("Kopieren", systemImage: "doc.on.doc") { UIPasteboard.general.url = newLink.url }
                            Spacer()
                            ShareLink(item: newLink.url) { Label("Teilen …", systemImage: "square.and.arrow.up") }
                        }
                        .buttonStyle(.borderless)
                        Text("Gültig bis \(newLink.expiresAt.formatted(date: .abbreviated, time: .shortened)), nur einmal verwendbar. Der Link wird nur jetzt angezeigt.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button {
                    createLink()
                } label: {
                    if creating { ProgressView() } else { Text("Magic-Link erzeugen") }
                }
                .disabled(creating)
                ForEach(data?.links ?? []) { l in
                    LinkRow(link: l)
                        .swipeActions(edge: .trailing) {
                            Button("Widerrufen", role: .destructive) { confirmRevoke = l }
                        }
                        .contextMenu {
                            Button("Widerrufen", systemImage: "xmark.circle", role: .destructive) { confirmRevoke = l }
                        }
                }
            } header: {
                Text("Magic-Link")
            } footer: {
                Text("Ein Link zum Weitergeben: Wer ihn öffnet, ist in seinem Browser angemeldet. Er gilt nur einmal und läuft ab.")
            }
        }
        .navigationTitle("Sitzungen")
        .refreshable { await load() }
        .task { await load() }
        .confirmationDialog(endTitle, isPresented: Binding(get: { confirmEnd != nil }, set: { if !$0 { confirmEnd = nil } }),
                            titleVisibility: .visible, presenting: confirmEnd) { s in
            Button("Beenden", role: .destructive) { end(s) }
        } message: { s in
            Text(s.current ? "Das ist dieses iPhone: Es wird abgemeldet und braucht danach einen neuen Code vom Server-Mac."
                 : s.isBrowser ? "Dieser Browser muss sich danach neu anmelden."
                 : "Das iPhone braucht danach einen neuen Code vom Server-Mac.")
        }
        .confirmationDialog("Magic-Link widerrufen?", isPresented: Binding(get: { confirmRevoke != nil }, set: { if !$0 { confirmRevoke = nil } }),
                            titleVisibility: .visible, presenting: confirmRevoke) { l in
            Button("Widerrufen", role: .destructive) { revoke(l) }
        } message: { _ in
            Text("Der Link funktioniert danach nicht mehr.")
        }
    }

    private var endTitle: String { "„\(confirmEnd?.name ?? "")“ beenden?" }

    private func load() async {
        do {
            data = try await DeviceStore.client.sessions()
            error = nil
        } catch RelayClient.RelayError.deviceRevoked {
            model.revoked = true
        } catch {
            self.error = AnalyzeFlow.message(error)
        }
    }

    private func end(_ s: RelayClient.Session) {
        if s.current {
            Task { await model.logout() }
            return
        }
        Task {
            do { try await DeviceStore.client.revoke(sessionID: s.id) } catch { self.error = AnalyzeFlow.message(error) }
            await load()
        }
    }

    private func revoke(_ l: RelayClient.MagicLink) {
        Task {
            do { try await DeviceStore.client.revokeMagicLink(id: l.id) } catch { self.error = AnalyzeFlow.message(error) }
            if newLink?.id == l.id { newLink = nil }
            await load()
        }
    }

    private func createLink() {
        creating = true
        Task {
            defer { creating = false }
            do {
                newLink = try await DeviceStore.client.createMagicLink()
                await load()
            } catch {
                self.error = AnalyzeFlow.message(error)
            }
        }
    }
}

private struct SessionRow: View {
    let session: RelayClient.Session

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: session.isBrowser ? "globe" : "iphone")
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(session.name)\(Text(session.current ? " · dieses Gerät" : "").foregroundStyle(.secondary))")
                Text(session.originText).font(.caption).foregroundStyle(.secondary)
                Text("zuletzt aktiv \(FormatText.relative(session.lastSeen))" + (session.ip.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct LinkRow: View {
    let link: RelayClient.MagicLink

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "link").foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text("Offener Magic-Link")
                Text("erstellt \(link.created.formatted(date: .abbreviated, time: .shortened))" + (link.createdBy.map { " von \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
                Text("gültig bis \(link.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
