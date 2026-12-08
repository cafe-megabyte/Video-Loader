import SwiftUI

/// "Video Loader › Lizenzen …": the MIT license of Video Loader and the licenses of the bundled tools. The texts are
/// copied into Contents/Resources/Licenses at build time (Vendor/Build/licenses.sh), straight from the original
/// archives in Vendor/.
struct LicensesView: View {
    private struct Entry: Identifiable {
        let id: String
        let title: String
        let text: String
    }

    private static let entries: [Entry] = {
        let folder = Bundle.main.resourceURL?.appendingPathComponent("Licenses", isDirectory: true)
        func text(_ name: String) -> String {
            folder.flatMap { try? String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) }
                ?? "(Lizenztext fehlt im App-Bundle.)"
        }
        return [
            Entry(id: "app", title: "Video Loader – MIT-Lizenz", text: text("VideoLoader.txt")),
            Entry(id: "ffmpeg", title: "ffmpeg und ffprobe – LGPL 2.1 oder neuer", text: text("ffmpeg.txt")),
            Entry(id: "qjs", title: "QuickJS-ng – MIT-Lizenz", text: text("quickjs-ng.txt")),
            Entry(id: "ytdlp", title: "yt-dlp – nicht in der App enthalten", text: """
                Video Loader lädt beim ersten Start das offizielle Programm yt-dlp_macos von \
                https://github.com/yt-dlp/yt-dlp und hält es aktuell. yt-dlp selbst steht unter der Unlicense; \
                das macOS-Programm enthält Python und weitere Bestandteile mit eigenen Lizenzen, insgesamt GPLv3 \
                oder neuer. Video Loader verbreitet yt-dlp nicht weiter.
                """),
        ]
    }()

    @State private var selection = "app"

    var body: some View {
        NavigationSplitView {
            List(Self.entries, selection: $selection) { e in
                Text(e.title).tag(e.id)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            if let e = Self.entries.first(where: { $0.id == selection }) {
                ScrollView {
                    Text(e.text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle(e.title)
            }
        }
        .frame(minWidth: 760, minHeight: 460)
    }
}

/// Menu item in the app menu, right after "Über Video Loader".
struct LicensesMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Lizenzen …") {
            openWindow(id: "licenses")
            NSApp.activate()
        }
    }
}
