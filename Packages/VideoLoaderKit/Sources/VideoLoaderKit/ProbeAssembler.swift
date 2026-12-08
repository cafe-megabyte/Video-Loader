import Foundation

/// Combines the analysis calls into one `ProbeResult` (Plan.md, "Playlists"):
/// - plain video: `-J --no-playlist`
/// - `watch?v=…&list=…`: `-J --no-playlist` and `-J --flat-playlist` in parallel
/// - pure playlist URL (or yt-dlp says `_type: playlist`): `-J --flat-playlist` only
public enum ProbeAssembler {
    public enum Plan: Sendable, Equatable {
        case video
        case videoAndPlaylist
        case playlist
    }

    /// What to run first, from the URL alone.
    public static func plan(for url: String) -> Plan {
        if FormatParser.isVideoInPlaylist(url) { return .videoAndPlaylist }
        if FormatParser.mentionsPlaylist(url) { return .playlist }
        return .video
    }

    public static func assemble(url: String, video: FormatParser.VideoInfo?, playlist: PlaylistSummary?,
                                selector: FormatSelector, alt: Bool, ytdlpVersion: String?) -> ProbeResult? {
        if let video {
            let suggestion = selector.suggest(video.formats)
            let mp4 = selector.suggest(video.formats, mode: .bestMP4)
            // Display order for clients without the selector (web app): best first, per mode.
            let pictures = video.formats.filter { $0.kind != .audio }
            let sounds = video.formats.filter { $0.kind == .audio }
            let best = video.formats.first { $0.id == suggestion?.choice.videoID }
            let bestMP4 = video.formats.first { $0.id == mp4?.choice.videoID }
            let usefulPlaylist = playlist.flatMap { $0.count > 0 ? $0 : nil }
            return ProbeResult(
                kind: usefulPlaylist == nil ? .video : .videoInPlaylist,
                url: video.webpageURL ?? url,
                title: video.title,
                duration: video.duration,
                thumbnailURL: video.thumbnailURL,
                formats: video.formats,
                suggestion: suggestion?.choice,
                mp4Suggestion: mp4?.choice,
                videoOrder: selector.rankedVideos(pictures).map(\.id),
                audioOrder: selector.rankedAudios(sounds, video: best).map(\.id),
                mp4AudioOrder: selector.rankedAudios(sounds, video: bestMP4, mode: .bestMP4).map(\.id),
                suggestionReason: ProbeResult.reasonLine(videoID: best?.id, formats: video.formats, mode: .bestQuality),
                mp4SuggestionReason: ProbeResult.reasonLine(videoID: bestMP4?.id, formats: video.formats, mode: .bestMP4),
                formatURLs: video.formatURLs.isEmpty ? nil : video.formatURLs,
                autoStart: suggestion?.autoStart ?? false,
                playlist: usefulPlaylist,
                useAlternativeVersion: alt,
                ytdlpVersion: ytdlpVersion
            )
        }
        if let playlist {
            return ProbeResult(kind: .playlist, url: playlist.url.isEmpty ? url : playlist.url, title: playlist.title,
                               duration: nil, thumbnailURL: nil, formats: [], suggestion: nil, autoStart: false,
                               playlist: playlist, useAlternativeVersion: alt, ytdlpVersion: ytdlpVersion)
        }
        return nil
    }
}
