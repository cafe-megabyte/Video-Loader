import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VideoLoaderKit

/// Share-sheet target for URLs and web pages (Safari, YouTube app …): full-screen sheet with the analysis on the
/// Server-Mac, playlist question and format choice (Plan.md, "Share Extension").
final class ShareViewController: UIViewController {
    private let flow = AnalyzeFlow()

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = ShareRoot(flow: flow) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        modalPresentationStyle = .fullScreen

        guard DeviceStore.isSetUp else {
            flow.step = .failed("Video Loader ist noch nicht eingerichtet. Bitte die App öffnen und mit dem Code vom Server-Mac einrichten.")
            return
        }
        Task {
            await loadSnapshotInfo()
            if let url = await sharedURL() {
                flow.analyze(url)
            } else {
                flow.step = .failed("Keine URL gefunden.")
            }
        }
    }

    /// Alternative version and language order come from the Server-Mac's snapshot.
    private func loadSnapshotInfo() async {
        if let s = try? await DeviceStore.client.state(since: -1, wait: 0), let snap = s.snapshot {
            flow.hasAlternativeVersion = snap.hasAlternativeVersion
            flow.languageOrder = snap.settings.languageOrder
        }
    }

    private func sharedURL() async -> String? {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
                   let s = url.scheme?.lowercased(), s == "http" || s == "https" {
                    return url.absoluteString
                }
            }
            for provider in item.attachments ?? [] where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                if let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
                   let url = AnalyzeFlow.firstURL(in: text) {
                    return url
                }
            }
            if let text = item.attributedContentText?.string, let url = AnalyzeFlow.firstURL(in: text) { return url }
        }
        return nil
    }
}

private struct ShareRoot: View {
    @Bindable var flow: AnalyzeFlow
    var finish: () -> Void

    var body: some View {
        AnalyzeFlowView(flow: flow, onFinish: finish)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
    }
}
