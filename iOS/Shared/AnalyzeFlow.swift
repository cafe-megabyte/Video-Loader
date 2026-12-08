import Foundation
import Observation
import VideoLoaderKit

/// URL → analysis on the Server-Mac → playlist question / format sheet → send. Shared by the app and the
/// Share Extension (Plan.md, "Share Extension"). "Mac nicht erreichbar" at once, nothing is parked.
@Observable
final class AnalyzeFlow {
    enum Step: Equatable {
        case idle
        case analyzing(String)
        case choose(ProbeResult)
        case sending
        case done(String)
        case failed(String)
    }

    var step: Step = .idle
    /// Shown in the sheet when the Mac offers it.
    var hasAlternativeVersion = false
    /// The Server-Mac's language order (from the snapshot) for ordering the lists.
    var languageOrder: [AudioLanguage] = AudioLanguage.defaultOrder

    private var task: Task<Void, Never>?

    var origin: Origin { Origin(kind: .device, name: DeviceStore.deviceName) }

    func analyze(_ raw: String, alt: Bool = false) {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        task?.cancel()
        step = .analyzing(url)
        task = Task {
            do {
                let p = try await DeviceStore.client.probe(url: url, alt: alt)
                if Task.isCancelled { return }
                if p.autoStart && p.kind == .video, let c = p.suggestion {
                    await send(StartRequest.from(probe: p, choice: c, wholePlaylist: false, origin: origin))
                } else {
                    step = .choose(p)
                }
            } catch {
                if !Task.isCancelled { step = .failed(Self.message(error)) }
            }
        }
    }

    func send(_ request: StartRequest) async {
        step = .sending
        do {
            try await DeviceStore.client.start(request)
            step = .done(request.wholePlaylist ? "Playlist gesendet." : "Download gesendet.")
        } catch {
            step = .failed(Self.message(error))
        }
    }

    func reset() {
        task?.cancel()
        step = .idle
    }

    static func message(_ error: Error) -> String {
        if case RelayClient.RelayError.agentOffline(let name)? = error as? RelayClient.RelayError {
            return "\(name ?? "Mac") nicht erreichbar."
        }
        return error.localizedDescription
    }

    /// First http(s) URL in a text (YouTube app shares "Titel https://youtu.be/…").
    static func firstURL(in text: String) -> String? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        for m in detector?.matches(in: text, range: range) ?? [] {
            if let u = m.url, let s = u.scheme?.lowercased(), s == "http" || s == "https" { return u.absoluteString }
        }
        return nil
    }
}
