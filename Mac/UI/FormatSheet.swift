import SwiftUI
import VideoLoaderKit

/// Format selection (Plan.md, "Format sheet"): playlist question, suggestion mode (best quality / best MP4), two lists with
/// all formats, target display, optional switch to the alternative yt-dlp version.
struct FormatSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: AppModel.SheetRequest

    @State private var probe: ProbeResult
    @State private var videoID: String?
    @State private var audioID: String?
    @State private var wholePlaylist = false
    @State private var useAlternative: Bool
    @State private var reloading = false
    @State private var errorText: String?
    /// Last mode used, remembered per instance.
    @AppStorage(SelectionMode.defaultsKey, store: Instance.current.defaults) private var mode: SelectionMode = .bestQuality

    private static let noVideo = "__none_video"
    /// Both tables with all columns at their ideal width, without a horizontal scroller.
    private static let width: CGFloat = 1100
    private static let noAudio = "__none_audio"

    init(request: AppModel.SheetRequest) {
        self.request = request
        _probe = State(initialValue: request.probe)
        _useAlternative = State(initialValue: request.probe.useAlternativeVersion)
        _wholePlaylist = State(initialValue: request.probe.kind == .playlist)
        let s = request.probe.suggestion(for: SelectionMode.stored(in: Instance.current.defaults))
        _videoID = State(initialValue: s?.videoID ?? Self.noVideo)
        _audioID = State(initialValue: s?.isCombined == true ? Self.noAudio : (s?.audioID ?? Self.noAudio))
    }

    private var selector: FormatSelector { FormatSelector(languageOrder: model.masterSettings.languageOrder) }
    private var videos: [Format] { selector.rankedVideos(probe.formats.filter { $0.kind != .audio }) }
    private var audios: [Format] {
        selector.rankedAudios(probe.formats.filter { $0.kind == .audio }, video: selectedVideo, mode: mode)
    }
    private var selectedVideo: Format? { probe.format(videoID == Self.noVideo ? nil : videoID) }
    private var selectedAudio: Format? { probe.format(audioID == Self.noAudio ? nil : audioID) }
    private var combinedSelected: Bool { selectedVideo?.kind == .combined }

    /// The current mode's suggestion (marked ★ in the tables).
    private var suggestion: FormatChoice? { probe.suggestion(for: mode) }

    private var choice: FormatChoice? {
        if let v = selectedVideo {
            if v.kind == .combined { return .combined(v.id) }
            return FormatChoice(videoID: v.id, audioID: selectedAudio?.id)
        }
        if let a = selectedAudio { return FormatChoice(videoID: nil, audioID: a.id) }
        return nil
    }

    private var target: CompatibilityTable.Target? {
        CompatibilityTable.target(video: selectedVideo, audio: combinedSelected ? nil : selectedAudio)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(probe.title ?? probe.url).font(.headline).lineLimit(2)
            if probe.kind == .videoInPlaylist, let p = probe.playlist {
                Picker("", selection: $wholePlaylist) {
                    Text("Nur dieses Video").tag(false)
                    Text("Ganze Playlist (\(p.count) Videos)").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } else if probe.kind == .playlist, let p = probe.playlist {
                Text("Ganze Playlist „\(p.title ?? "Playlist")“ mit \(p.count) Videos laden? Jedes Video wählt seine Formate automatisch.")
            }

            HStack {
                Picker("Vorschlag", selection: $mode) {
                    Text("Beste Qualität").tag(SelectionMode.bestQuality)
                    Text("Bestes MP4").tag(SelectionMode.bestMP4)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .onChange(of: mode) { _, m in apply(probe.suggestion(for: m)) }
                if let hint = mp4Hint {
                    Text(hint).font(.callout).foregroundStyle(.secondary)
                } else if wholePlaylist || probe.kind == .playlist {
                    Text("Gilt für jedes Video der Playlist.").font(.callout).foregroundStyle(.secondary)
                }
            }

            if !wholePlaylist && probe.kind != .playlist {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading) {
                        Text("Video").font(.subheadline.bold())
                        FormatTable(kind: .video, formats: videos, suggestedID: suggestion?.videoID,
                                    noneID: Self.noVideo, urls: probe.formatURLs ?? [:], selection: $videoID)
                            .frame(minHeight: 220)
                    }
                    VStack(alignment: .leading) {
                        Text("Audio").font(.subheadline.bold())
                        FormatTable(kind: .audio, formats: audios,
                                    suggestedID: suggestion?.isCombined == true ? nil : suggestion?.audioID,
                                    noneID: Self.noAudio, urls: probe.formatURLs ?? [:], selection: $audioID)
                            .frame(minHeight: 220)
                        .disabled(combinedSelected)
                        .opacity(combinedSelected ? 0.5 : 1)
                    }
                }
                if let reason = probe.suggestionReason(for: mode) {
                    Text(reason).font(.callout).foregroundStyle(.secondary)
                }
                Group {
                    if let t = target {
                        Text(CompatibilityTable.describe(t))
                    } else {
                        Text("„Kein Video“ und „Kein Audio“ zugleich geht nicht.").foregroundStyle(.red)
                    }
                }
                .font(.callout)
            }

            if let e = errorText { Text(e).foregroundStyle(.red).font(.caption) }

            HStack {
                if model.hasAlternativeVersion {
                    Toggle("Alternative yt-dlp-Version", isOn: $useAlternative)
                        .onChange(of: useAlternative) { _, alt in reload(alt: alt) }
                        .disabled(reloading)
                }
                if reloading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Abbrechen") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.retryJobID == nil ? "Laden" : "Wiederholen") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(reloading || (!wholePlaylist && probe.kind != .playlist && choice == nil))
            }
        }
        .padding(20)
        .frame(minWidth: Self.width, minHeight: probe.kind == .playlist ? 160 : 460)
        .background(ParentWindowMinWidth(width: Self.width))
    }

    private func reload(alt: Bool) {
        reloading = true
        errorText = nil
        Task {
            defer { reloading = false }
            do {
                let p = try await model.probe(probe.url, alt: alt)
                let keep = selector.revalidate(choice, against: p.formats, mode: mode)
                probe = p
                apply(keep)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func apply(_ c: FormatChoice?) {
        videoID = c?.videoID ?? Self.noVideo
        audioID = c?.isCombined == true ? Self.noAudio : (c?.audioID ?? Self.noAudio)
    }

    /// Only while the MP4 suggestion is selected and it is not H.264 + AAC.
    private var mp4Hint: String? {
        guard mode == .bestMP4, !wholePlaylist, probe.kind != .playlist,
              let s = probe.suggestion(for: .bestMP4), s == choice else { return nil }
        return FormatSelector.mp4Shortfall(s, in: probe.formats)
    }

    private func submit() {
        let whole = wholePlaylist || probe.kind == .playlist
        if let jobID = request.retryJobID, let c = choice {
            let ids = [c.videoID, c.audioID].compactMap { $0 }
            Task { _ = await model.execute(.retry(jobID, alt: useAlternative, choice: c, formats: probe.formats.filter { ids.contains($0.id) })) }
        } else {
            let r = StartRequest.from(probe: probe, choice: whole ? nil : choice, wholePlaylist: whole, origin: model.origin,
                                      mode: mode)
            Task { await model.start(r) }
        }
        dismiss()
    }
}
