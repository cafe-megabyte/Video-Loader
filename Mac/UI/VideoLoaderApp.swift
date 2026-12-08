import AppKit
import SwiftUI
import VideoLoaderKit

@main
struct VideoLoaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        Window("Video Loader", id: "main") {
            MainWindow()
                .environment(delegate.model)
        }
        .defaultSize(width: 980, height: 560)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Adresse eingeben") { delegate.model.focusURLField += 1 }
                    .keyboardShortcut("l", modifiers: .command)
                ClipboardURLButton(model: delegate.model)
                    .keyboardShortcut("v", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appInfo) {
                Button("Über Video Loader") { AppInfo.showAbout() }
                LicensesMenuItem()
            }
        }

        Window("Lizenzen", id: "licenses") {
            LicensesView()
        }
        .defaultSize(width: 900, height: 600)
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(delegate.model)
        }

        MenuBarExtra(isInserted: Binding(get: { delegate.model.settings.showMenuBarIcon },
                                         set: { delegate.model.settings.showMenuBarIcon = $0 })) {
            MenuBarContent()
                .environment(delegate.model)
        } label: {
            MenuBarLabel(model: delegate.model)
        }
    }
}

/// Menu bar icon: outline when idle, filled while jobs are active, plus the overall percentage while downloading.
/// Uses the visible jobs, so a client shows the master's downloads too.
struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let active = model.visibleJobs.filter { $0.state.isActive }
        let downloading = active.filter { $0.state == .downloading }
        HStack(spacing: 3) {
            Image(systemName: active.isEmpty ? "arrow.down.circle" : "arrow.down.circle.fill")
            if !downloading.isEmpty {
                let p = downloading.map { $0.progress ?? 0 }.reduce(0, +) / Double(downloading.count)
                Text("\(Int((p * 100).rounded())) %").monospacedDigit()
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.launch()
        // Dock icon follows the windows (see AppModel.applyDockIcon). Windows opened by SwiftUI (Settings, the
        // window at launch) are caught when they become key; closing is checked after the window is gone.
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [model] _ in
            MainActor.assumeIsolated { model.applyDockIcon() }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [model] _ in
            DispatchQueue.main.async { model.applyDockIcon() }
        }
        // SwiftUI puts the launch window on screen after this method returns.
        DispatchQueue.main.async { [model] in model.applyDockIcon() }
    }

    /// The app keeps running when the last window closes (menu bar, server, downloads).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// ⌘Q with running downloads asks first; then the groups get SIGINT and the jobs continue at the next start.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateLater }
        if model.hasRunningDownloads {
            let n = model.jobs.runningCount
            let alert = NSAlert()
            alert.messageText = "Video Loader beenden?"
            alert.informativeText = n == 1 ? "Ein Download läuft. Er wird angehalten und beim nächsten Start fortgesetzt."
                : "\(n) Downloads laufen. Sie werden angehalten und beim nächsten Start fortgesetzt."
            alert.addButton(withTitle: "Beenden")
            alert.addButton(withTitle: "Abbrechen")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        quitting = true
        Task {
            await model.prepareForQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

enum AppInfo {
    static var versionString: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = info["CFBundleShortVersionString"] as? String ?? "?"
        let b = info["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    static func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: versionString, .version: ""])
        NSApp.activate()
    }
}

/// Reading the clipboard. Since macOS 15.4 programmatic reads of the general pasteboard ask the user
/// (NSPasteboard.AccessBehavior: "The default behavior … is to ask upon programmatic access"). So a cold start
/// only *detects* a URL; it is read when the user presses Return or the clipboard button.
enum ClipboardURL {
    static func read() -> String? {
        let pb = NSPasteboard.general
        if let s = pb.string(forType: .URL) ?? pb.string(forType: .string) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let u = URL(string: t), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" { return t }
        }
        return nil
    }

    static var mayReadWithoutAsking: Bool {
        NSPasteboard.general.accessBehavior == .alwaysAllow
    }

    static func containsURL() async -> Bool {
        let key: PartialKeyPath<NSPasteboard.DetectedValues> = \.probableWebURL
        let found = try? await NSPasteboard.general.detectedPatterns(for: [key])
        return found?.contains(key) ?? false
    }

    /// Brings the main window to the front first: the format sheet and alerts live there, so without a visible
    /// window (menu-bar-only mode, window closed) the analysis would run unseen.
    static func loadFromClipboard(_ model: AppModel, openWindow: OpenWindowAction) {
        model.willShowWindow()
        openWindow(id: "main")
        NSApp.activate()
        if let url = read() {
            model.analyze(url)
        } else {
            model.alert = AppModel.AlertMessage(title: "Keine URL in der Zwischenablage",
                                       message: "Die Zwischenablage enthält keine http- oder https-Adresse.")
        }
    }
}

/// "URL aus Zwischenablage laden" for the app menu and the menu bar extra.
struct ClipboardURLButton: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("URL aus Zwischenablage laden") { ClipboardURL.loadFromClipboard(model, openWindow: openWindow) }
            .disabled(model.inputBlocked)
    }
}
