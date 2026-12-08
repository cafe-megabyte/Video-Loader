import SwiftUI
import UIKit
import VideoLoaderKit

/// iOS format selection: playlist question, suggestion mode (best quality / best MP4), target display (computed
/// here with CompatibilityTable), one list at a time behind a Video | Audio segment ("Kein Video"/"Kein Audio"),
/// alternative version switch.
struct FormatSheetView: View {
    let probe: ProbeResult
    var languageOrder: [AudioLanguage]
    var hasAlternativeVersion: Bool
    var onReload: (Bool) -> Void
    var onSend: (StartRequest) -> Void
    var onCancel: () -> Void
    var retryHandler: ((FormatChoice, [Format]) -> Void)?

    @State private var videoID: String
    @State private var audioID: String
    @State private var wholePlaylist: Bool
    @State private var useAlternative: Bool
    @State private var list: TrackList = .video
    /// A copied direct URL, shown selectable.
    @State private var shownURL: DirectURL?

    struct DirectURL: Identifiable {
        let url: String
        let title: String
        var id: String { url }
    }
    /// Last mode used, shared by the app and the Share Extension (app group).
    @AppStorage(SelectionMode.defaultsKey, store: DeviceStore.defaults) private var mode: SelectionMode = .bestQuality

    private enum TrackList: Hashable { case video, audio }

    private static let none = "__none"

    init(probe: ProbeResult, languageOrder: [AudioLanguage], hasAlternativeVersion: Bool, onReload: @escaping (Bool) -> Void,
         onSend: @escaping (StartRequest) -> Void, onCancel: @escaping () -> Void, retryHandler: ((FormatChoice, [Format]) -> Void)? = nil) {
        self.probe = probe
        self.languageOrder = languageOrder
        self.hasAlternativeVersion = hasAlternativeVersion
        self.onReload = onReload
        self.onSend = onSend
        self.onCancel = onCancel
        self.retryHandler = retryHandler
        let s = probe.suggestion(for: SelectionMode.stored(in: DeviceStore.defaults))
        _videoID = State(initialValue: s?.videoID ?? Self.none)
        _audioID = State(initialValue: s?.isCombined == true ? Self.none : (s?.audioID ?? Self.none))
        _wholePlaylist = State(initialValue: probe.kind == .playlist)
        _useAlternative = State(initialValue: probe.useAlternativeVersion)
    }

    private var selector: FormatSelector { FormatSelector(languageOrder: languageOrder) }
    private var video: Format? { probe.format(videoID == Self.none ? nil : videoID) }
    private var audio: Format? { probe.format(audioID == Self.none ? nil : audioID) }
    private var combined: Bool { video?.kind == .combined }

    private var choice: FormatChoice? {
        if let v = video { return v.kind == .combined ? .combined(v.id) : FormatChoice(videoID: v.id, audioID: audio?.id) }
        if let a = audio { return FormatChoice(videoID: nil, audioID: a.id) }
        return nil
    }

    private var isPlaylist: Bool { wholePlaylist || probe.kind == .playlist }
    private var videos: [Format] { selector.rankedVideos(probe.formats.filter { $0.kind != .audio }) }
    private var audios: [Format] { selector.rankedAudios(probe.formats.filter { $0.kind == .audio }, video: video, mode: mode) }
    /// The current mode's suggestion (marked ★).
    private var suggestion: FormatChoice? { probe.suggestion(for: mode) }

    /// A selectable row with a checkmark – like an inline picker, but the rows can sit in several sections.
    /// `url`: the format's direct URL – a link button at the end copies it and shows it.
    private func choiceRow(_ id: String, selection: Binding<String>, url: String? = nil, title: String = "",
                           @ViewBuilder label: () -> some View) -> some View {
        HStack(spacing: 12) {
            Button { selection.wrappedValue = id } label: {
                HStack {
                    label()
                    if selection.wrappedValue == id {
                        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection.wrappedValue == id ? .isSelected : [])
            if let url {
                Button {
                    UIPasteboard.general.string = url
                    shownURL = DirectURL(url: url, title: title)
                } label: {
                    Image(systemName: "link")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Direkte URL kopieren")
            }
        }
    }

    private func apply(_ c: FormatChoice?) {
        videoID = c?.videoID ?? Self.none
        audioID = c?.isCombined == true ? Self.none : (c?.audioID ?? Self.none)
    }

    /// Only while the MP4 suggestion is selected and it is not H.264 + AAC.
    private var mp4Hint: String? {
        guard mode == .bestMP4, !isPlaylist, let s = probe.suggestion(for: .bestMP4), s == choice else { return nil }
        return FormatSelector.mp4Shortfall(s, in: probe.formats)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(probe.title ?? probe.url).font(.headline)
                    if probe.kind == .videoInPlaylist, let p = probe.playlist {
                        Picker("Umfang", selection: $wholePlaylist) {
                            Text("Nur dieses Video").tag(false)
                            Text("Ganze Playlist (\(p.count))").tag(true)
                        }
                        .pickerStyle(.segmented)
                    } else if probe.kind == .playlist, let p = probe.playlist {
                        Text("Ganze Playlist mit \(p.count) Videos laden? Jedes Video wählt seine Formate automatisch.")
                    }
                }
                Section {
                    Picker("Vorschlag", selection: $mode) {
                        Text("Beste Qualität").tag(SelectionMode.bestQuality)
                        Text("Bestes MP4").tag(SelectionMode.bestMP4)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: mode) { _, m in apply(probe.suggestion(for: m)) }
                    if !isPlaylist {
                        if let t = CompatibilityTable.target(video: video, audio: combined ? nil : audio) {
                            Text(CompatibilityTable.describe(t))
                        } else {
                            Text("„Kein Video“ und „Kein Audio“ zugleich geht nicht.").foregroundStyle(.red)
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let hint = mp4Hint {
                            Text(hint)
                        } else if isPlaylist {
                            Text("Gilt für jedes Video der Playlist.")
                        }
                        if !isPlaylist, let reason = probe.suggestionReason(for: mode) {
                            Text(reason)
                        }
                    }
                }
                if !isPlaylist {
                    Section {
                        Picker("Liste", selection: $list) {
                            Text("Video").tag(TrackList.video)
                            Text("Audio").tag(TrackList.audio)
                        }
                        .pickerStyle(.segmented)
                    } footer: {
                        if list == .audio && combined {
                            Text("Das gewählte Video enthält den Ton schon.")
                        }
                    }
                    // One section per resolution (video) or language (audio), in the order of the best entry.
                    switch list {
                    case .video:
                        Section { choiceRow(Self.none, selection: $videoID) { Text("Kein Video") } }
                        ForEach(FormatText.grouped(videos, by: FormatText.videoCells), id: \.group) { g in
                            Section(g.group) {
                                ForEach(g.formats) { f in
                                    choiceRow(f.id, selection: $videoID, url: probe.directURL(f.id), title: FormatText.videoCells(f).headline) {
                                        FormatCellView(cells: FormatText.videoCells(f), suggested: f.id == suggestion?.videoID)
                                    }
                                }
                            }
                        }
                    case .audio:
                        Group {
                            Section { choiceRow(Self.none, selection: $audioID) { Text("Kein Audio") } }
                            ForEach(FormatText.grouped(audios, by: FormatText.audioCells), id: \.group) { g in
                                Section(g.group) {
                                    ForEach(g.formats) { f in
                                        choiceRow(f.id, selection: $audioID, url: probe.directURL(f.id),
                                                  title: "\(FormatText.audioCells(f).group) · \(FormatText.audioCells(f).headline)") {
                                            FormatCellView(cells: FormatText.audioCells(f),
                                                           suggested: suggestion?.isCombined != true && f.id == suggestion?.audioID)
                                        }
                                    }
                                }
                            }
                        }
                        .disabled(combined)
                    }
                }
                if hasAlternativeVersion {
                    Toggle("Alternative yt-dlp-Version", isOn: $useAlternative)
                        .onChange(of: useAlternative) { _, alt in onReload(alt) }
                }
            }
            .navigationTitle("Formate")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $shownURL) { DirectURLSheet(item: $0) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(retryHandler == nil ? "Senden" : "Wiederholen") {
                        if let retryHandler, let c = choice {
                            let ids = [c.videoID, c.audioID].compactMap { $0 }
                            retryHandler(c, probe.formats.filter { ids.contains($0.id) })
                        } else {
                            onSend(StartRequest.from(probe: probe, choice: isPlaylist ? nil : choice, wholePlaylist: isPlaylist,
                                                     origin: Origin(kind: .device, name: DeviceStore.deviceName), mode: mode))
                        }
                    }
                    .disabled(!isPlaylist && choice == nil)
                }
            }
        }
    }
}

/// The analysis flow as a full-screen view (Share Extension and "Neuer Download" in the app).
struct AnalyzeFlowView: View {
    @Bindable var flow: AnalyzeFlow
    var onFinish: () -> Void

    var body: some View {
        switch flow.step {
        case .idle:
            Color.clear
        case .analyzing(let url):
            VStack(spacing: 16) {
                ProgressView()
                Text("Analyse auf dem Mac …").font(.headline)
                Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Button("Abbrechen") { flow.reset(); onFinish() }
            }
            .padding()
        case .choose(let p):
            FormatSheetView(probe: p, languageOrder: flow.languageOrder, hasAlternativeVersion: flow.hasAlternativeVersion,
                            onReload: { alt in flow.analyze(p.url, alt: alt) },
                            onSend: { r in Task { await flow.send(r) } },
                            onCancel: { flow.reset(); onFinish() })
        case .sending:
            ProgressView("Senden …")
        case .done(let m):
            VStack(spacing: 16) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
                Text(m).font(.headline)
                Button("Fertig") { flow.reset(); onFinish() }.buttonStyle(.borderedProminent)
            }
            .padding()
            .task {
                try? await Task.sleep(for: .seconds(1.2))
                if case .done = flow.step { flow.reset(); onFinish() }
            }
        case .failed(let m):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 48)).foregroundStyle(.orange)
                Text(m).multilineTextAlignment(.center)
                Button("Schließen") { flow.reset(); onFinish() }.buttonStyle(.borderedProminent)
            }
            .padding()
        }
    }
}

/// The copied direct URL, selectable, with "Teilen" and the note on expiry / IP binding.
struct DirectURLSheet: View {
    let item: FormatSheetView.DirectURL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(item.url)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                } header: {
                    Text(item.title)
                } footer: {
                    Text(FormatText.directURLNote)
                }
                Section {
                    Button("Nochmals kopieren", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.url }
                    if let u = URL(string: item.url) {
                        ShareLink("Teilen …", item: u)
                    }
                }
            }
            .navigationTitle("Direkte URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Two-line format row: headline (★ for the suggestion), hint tags ("mit Ton", "HLS" …) and codec badge, then the
/// numbers "bitrate · size" ("≈" for estimates, "–" where missing). Green badge: QuickTime plays the codec (MP4),
/// grey: MKV, grey outlined: codec only guessed from the file extension ("H.264?").
struct FormatCellView: View {
    let cells: FormatCells
    let suggested: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(suggested ? "★ " + cells.headline : cells.headline)
                Spacer(minLength: 4)
                ForEach(cells.tags, id: \.self) { tag in
                    Text(tag)
                        .font(.caption2)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .foregroundStyle(.secondary)
                        .background(Color.gray.opacity(0.14), in: .rect(cornerRadius: 5))
                }
                if cells.codecGuessed {
                    Text(cells.codec)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(.secondary)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1))
                        .accessibilityLabel("\(cells.codec), Codec aus der Dateiendung geschlossen")
                } else {
                    Text(cells.codec)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(cells.codecCompatible ? Color.green : Color.secondary)
                        .background((cells.codecCompatible ? Color.green : Color.gray).opacity(0.18), in: .rect(cornerRadius: 5))
                }
            }
            if !cells.detailLine.isEmpty {
                Text(cells.detailLine).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
