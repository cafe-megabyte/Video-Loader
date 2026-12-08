// Video Loader web app – format logic, a port of VideoLoaderKit's CompatibilityTable (codecs, target container),
// FormatText (labels, cells, grouping) and FormatSelector.primaryLanguage / mp4Shortfall. The ranking itself comes
// from the Server-Mac (ProbeResult.videoOrder / audioOrder / mp4AudioOrder), so there is no selector port.
// Keep in step with the Swift sources; MacTests/WebFormatsTests.swift compares both via JavaScriptCore.
'use strict';

globalThis.VLFormats = (() => {
  // MARK: CompatibilityTable

  const compatibleVideo = new Set(['h264', 'hevc', 'av1', 'prores']);
  const compatibleAudio = new Set(['aac', 'ac3', 'eac3', 'alac', 'mp3']);

  function parseVideo(s) {
    const raw = (s ?? '').toLowerCase().trim();
    if (raw === '' || raw === 'none') return null;
    const c = raw.replaceAll('.', '').replaceAll('-', '');
    if (c.startsWith('avc') || c.startsWith('h264')) return 'h264';
    if (c.startsWith('hvc1') || c.startsWith('hev1') || c.startsWith('hevc') || c.startsWith('h265')) return 'hevc';
    if (c.startsWith('av01') || c.startsWith('av1')) return 'av1';
    if (c.startsWith('vp09') || c.startsWith('vp9')) return 'vp9';
    if (c.startsWith('vp08') || c.startsWith('vp8')) return 'vp8';
    if (c.startsWith('apc') || c.startsWith('ap4') || c.startsWith('prores')) return 'prores';
    return 'other';
  }

  function parseAudio(s) {
    const c = (s ?? '').toLowerCase().trim();
    if (c === '' || c === 'none') return null;
    if (c === 'mp4a.6b' || c === 'mp4a.69' || c.startsWith('mp3') || c === 'mp4a.40.34') return 'mp3';
    if (c.startsWith('mp4a') || c.startsWith('aac')) return 'aac';
    if (c.startsWith('ec-3') || c.startsWith('eac3') || c.startsWith('ec3')) return 'eac3';
    if (c.startsWith('ac-3') || c.startsWith('ac3')) return 'ac3';
    if (c.startsWith('alac')) return 'alac';
    if (c.startsWith('opus')) return 'opus';
    if (c.startsWith('vorbis')) return 'vorbis';
    if (c.startsWith('flac')) return 'flac';
    return 'other';
  }

  function videoCodec(s, ext) {
    const c = parseVideo(s);
    if (c) return { codec: c, known: true };
    switch ((ext ?? '').toLowerCase()) {
      case 'mp4': case 'm4v': case 'mov': case '3gp': return { codec: 'h264', known: false };
      case 'webm': return { codec: 'vp9', known: false };
      default: return { codec: 'other', known: false };
    }
  }

  function audioCodec(s, ext) {
    const c = parseAudio(s);
    if (c) return { codec: c, known: true };
    switch ((ext ?? '').toLowerCase()) {
      case 'm4a': case 'mp4': case 'aac': case 'm4v': case 'mov': case '3gp': return { codec: 'aac', known: false };
      case 'mp3': return { codec: 'mp3', known: false };
      case 'webm': case 'opus': return { codec: 'opus', known: false };
      case 'ogg': case 'oga': return { codec: 'vorbis', known: false };
      case 'flac': return { codec: 'flac', known: false };
      default: return { codec: 'other', known: false };
    }
  }

  const isVideoCompatible = (f) => compatibleVideo.has(videoCodec(f.vcodec, f.ext).codec);
  const isAudioCompatible = (f) => compatibleAudio.has(audioCodec(f.acodec, f.ext).codec);
  function isCompatible(f) {
    if (f.kind === 'video') return isVideoCompatible(f);
    if (f.kind === 'audio') return isAudioCompatible(f);
    return isVideoCompatible(f) && isAudioCompatible(f);
  }
  const isHEVC = (f) => videoCodec(f.vcodec, f.ext).codec === 'hevc';
  const isH264 = (f) => videoCodec(f.vcodec, f.ext).codec === 'h264';
  const isAAC = (f) => audioCodec(f.acodec, f.ext).codec === 'aac';

  const VIDEO_NAMES = { h264: 'H.264', hevc: 'HEVC', av1: 'AV1', prores: 'ProRes', vp9: 'VP9', vp8: 'VP8' };
  const AUDIO_NAMES = { aac: 'AAC', ac3: 'AC-3', eac3: 'E-AC-3', alac: 'ALAC', mp3: 'MP3', opus: 'Opus', vorbis: 'Vorbis', flac: 'FLAC' };
  const videoName = (f) => VIDEO_NAMES[videoCodec(f.vcodec, f.ext).codec] ?? f.vcodec ?? f.ext;
  const audioName = (f) => AUDIO_NAMES[audioCodec(f.acodec, f.ext).codec] ?? f.acodec ?? f.ext;

  /** What ends up on disk: {ext, compatible, audioOnly, incompatibleCodecs} or null (nothing chosen). */
  function target(video, audio) {
    const t = (ext, compatible, audioOnly, bad) => ({ ext, compatible, audioOnly, incompatibleCodecs: bad });
    if (video && audio && video.kind === 'video' && audio.kind === 'audio') {
      const vc = isVideoCompatible(video), ac = isAudioCompatible(audio);
      const bad = [];
      if (!vc) bad.push(videoName(video));
      if (!ac) bad.push(audioName(audio));
      return t(vc && ac ? 'mp4' : 'mkv', vc && ac, false, bad);
    }
    if (video && !audio && video.kind === 'combined') {
      if (isCompatible(video)) return t('mp4', true, false, []);
      const bad = [];
      if (!isVideoCompatible(video)) bad.push(videoName(video));
      if (!isAudioCompatible(video)) bad.push(audioName(video));
      return t('mkv', false, false, bad);
    }
    if (video && !audio && video.kind === 'video') {
      if (isVideoCompatible(video)) return t('mp4', true, false, []);
      return t(video.ext.toLowerCase(), false, false, [videoName(video)]);
    }
    if (!video && audio && audio.kind === 'audio') {
      const ok = isAudioCompatible(audio);
      return t(audio.ext.toLowerCase(), ok, true, ok ? [] : [audioName(audio)]);
    }
    return null;
  }

  function describe(t) {
    const name = t.ext.toUpperCase();
    const why = t.incompatibleCodecs.join('/');
    if (t.audioOnly) return t.compatible ? `Nur Audio – ${name}` : `Nur Audio – ${name}, nicht QuickTime-kompatibel, weil ${why}`;
    if (t.compatible) return `${name} – QuickTime-kompatibel`;
    return `${name} – nicht QuickTime-kompatibel, weil ${why}`;
  }

  // MARK: FormatSelector (languages, MP4 hint)

  const ISO639_2 = {
    deu: 'de', ger: 'de', eng: 'en', fra: 'fr', fre: 'fr', spa: 'es', ita: 'it', nld: 'nl', dut: 'nl',
    por: 'pt', rus: 'ru', jpn: 'ja', zho: 'zh', chi: 'zh', kor: 'ko', pol: 'pl', tur: 'tr', ara: 'ar',
    hin: 'hi', swe: 'sv', dan: 'da', nor: 'no', nob: 'nb', fin: 'fi', ces: 'cs', cze: 'cs', ell: 'el',
    gre: 'el', hun: 'hu', ukr: 'uk', ron: 'ro', rum: 'ro', heb: 'he', ind: 'id', vie: 'vi', tha: 'th',
  };

  function primaryLanguage(code) {
    if (!code) return null;
    const lower = code.toLowerCase();
    const base = lower.split(/[-_]/).find((p) => p !== '') ?? lower;
    return ISO639_2[base] ?? base;
  }

  function mp4Shortfall(choice, formats) {
    if (!choice) return null;
    const video = formats.find((f) => f.id === choice.videoID);
    const audio = video?.kind === 'combined' ? video : formats.find((f) => f.id === choice.audioID);
    const noVideo = video ? !isH264(video) : false;
    const noAudio = audio ? !isAAC(audio) : false;
    if (noVideo && noAudio) return 'Dieses Video gibt es nicht als H.264 mit AAC – vorgeschlagen ist die beste Alternative.';
    if (noVideo) return 'Dieses Video gibt es nicht als H.264 – vorgeschlagen ist das beste andere Bild.';
    if (noAudio) return 'In dieser Sprache gibt es kein AAC – vorgeschlagen ist die beste andere Tonspur.';
    return null;
  }

  // MARK: FormatText

  let languageNames = null, regionNames = null;
  function displayNames() {
    if (!languageNames && typeof Intl !== 'undefined' && Intl.DisplayNames) {
      languageNames = new Intl.DisplayNames(['de-DE'], { type: 'language', fallback: 'none' });
      regionNames = new Intl.DisplayNames(['de-DE'], { type: 'region', fallback: 'none' });
    }
  }

  function languageName(code) {
    const primary = primaryLanguage(code);
    if (!primary) return null;
    displayNames();
    let name = code;
    try { name = languageNames?.of(primary) ?? code; } catch { name = code; }
    const region = code.split(/[-_]/).filter((p) => p !== '')[1];
    if (region && region.length === 2) {
      let r;
      try { r = regionNames?.of(region.toUpperCase()); } catch { r = undefined; }
      if (r) return `${name} (${r})`;
    }
    return name;
  }

  const comma = (s) => s.replace('.', ',');
  const bitrate = (kbps) => kbps >= 1000 ? `${comma((kbps / 1000).toFixed(1))} Mbit/s` : `${Math.round(kbps)} kbit/s`;

  function shortSize(bytes) {
    const units = ['Byte', 'KB', 'MB', 'GB', 'TB'];
    let v = bytes, i = 0;
    while (v >= 1000 && i < units.length - 1) { v /= 1000; i++; }
    const n = i === 0 || v >= 100 ? v.toFixed(0) : comma(v.toFixed(1));
    return `${n} ${units[i]}`;
  }

  /** Like ByteCountFormatter (.file): KB without, MB with one, GB and up with two decimals. */
  function size(bytes) {
    if (bytes < 1000) return `${bytes} Byte`;
    const units = ['KB', 'MB', 'GB', 'TB'];
    let v = bytes / 1000, i = 0;
    while (v >= 1000 && i < units.length - 1) { v /= 1000; i++; }
    return `${comma(v.toFixed(Math.min(i, 2)))} ${units[i]}`;
  }

  const speed = (bps) => `${size(Math.floor(bps))}/s`;
  const pad2 = (n) => String(n).padStart(2, '0');
  function eta(seconds) {
    const h = Math.floor(seconds / 3600), m = Math.floor((seconds % 3600) / 60), s = seconds % 60;
    return h > 0 ? `${h}:${pad2(m)}:${pad2(s)}` : `${m}:${pad2(s)}`;
  }

  const PHASES = { video: 'Lädt · Video', audio: 'Lädt · Audio', merging: 'Lädt · Zusammenführen', postprocessing: 'Lädt · Nachbearbeitung' };
  function state(job) {
    switch (job.state) {
      case 'waiting': return 'Wartet';
      case 'analyzing': return 'Analysiert';
      case 'downloading': return PHASES[job.phase] ?? 'Lädt';
      case 'finished': return 'Fertig';
      case 'failed': return 'Fehlgeschlagen';
      case 'cancelled': return 'Abgebrochen';
      default: return job.state;
    }
  }

  function progressLine(job) {
    if (job.state !== 'downloading') return null;
    const parts = [];
    if (job.progress != null) parts.push(`${Math.round(job.progress * 100)} %`);
    if (job.speed != null && job.speed > 0) parts.push(speed(job.speed));
    if (job.eta != null) parts.push(`noch ${eta(job.eta)}`);
    return parts.length ? parts.join(' · ') : null;
  }

  const isActive = (s) => s === 'waiting' || s === 'analyzing' || s === 'downloading';
  const canRetry = (s) => s === 'failed' || s === 'cancelled';

  function pixels(f) {
    if (f.height == null) return 0;
    return (f.width ?? Math.trunc(f.height * 16 / 9)) * f.height;
  }

  /** Format.bitrateEstimated: no codecs from yt-dlp, so the bitrate is nominal (e.g. "4000k" from a file name). */
  const bitrateEstimated = (f) => (f.kind === 'audio' ? f.acodec == null : f.vcodec == null);
  /** FormatText.sizeText / bitrateText: "≈ " in front of estimates. */
  const sizeText = (f, text) => (f.sizeEstimated === true ? `≈ ${text}` : text);
  const bitrateText = (f, kbps) => (bitrateEstimated(f) ? `≈ ${bitrate(kbps)}` : bitrate(kbps));

  /**
   * FormatCells: group, title, fps, codec, codecCompatible, codecGuessed, bitrate, size, hints, detailHints, tags,
   * headline, detailLine. Line 2 holds numbers only ("bitrate · size", "–" where missing); hints become tags.
   */
  function finish(c) {
    c.codecGuessed = c.codecGuessed ?? false;
    c.isPlaceholder = c.isPlaceholder ?? false;
    c.hintsText = c.hints.join(' · ');
    c.tags = c.detailHints;
    c.headline = c.isVideo
      ? [c.title, c.fps === '' ? '' : `${c.fps} fps`].filter((s) => s !== '').join(' · ')
      : (c.bitrate === '' ? '? kbit/s' : c.bitrate);
    const size = c.size === '' ? '–' : c.size;
    c.detailLine = c.isPlaceholder ? '' : (c.isVideo ? `${c.bitrate === '' ? '–' : c.bitrate} · ${size}` : size);
    return c;
  }

  function videoCells(f) {
    let title = '';
    if (f.width != null && f.height != null) title = `${f.width}×${f.height}`;
    else if (f.height != null) title = `${f.height}p`;
    const sides = [f.width, f.height].filter((v) => v != null);
    const group = sides.length ? `${Math.min(...sides)}p` : 'Auflösung ?';
    const hints = [];
    if (f.dynamicRange && f.dynamicRange !== 'SDR') hints.push(f.dynamicRange);
    if (f.kind === 'combined') hints.push('mit Ton');
    if (f.isSignLanguage) hints.push('Gebärdensprache');
    if (f.kind === 'combined' && f.isDescriptive) hints.push('Audiodeskription');
    if (f.proto && f.proto.startsWith('m3u8')) hints.push('HLS');
    const rate = f.vbr ?? f.tbr;
    const guessed = !videoCodec(f.vcodec, f.ext).known;
    return finish({
      group, title: title === '' ? '?' : title, fps: f.fps != null ? String(Math.round(f.fps)) : '?',
      codec: videoName(f) + (guessed ? '?' : ''), codecCompatible: isCompatible(f), codecGuessed: guessed,
      bitrate: rate != null ? bitrateText(f, rate) : '', size: f.filesize != null ? sizeText(f, shortSize(f.filesize)) : '',
      hints, detailHints: hints, isVideo: true,
      pixelsKey: f.width == null && f.height == null ? -1 : pixels(f), fpsKey: f.fps ?? -1,
      bitrateKey: rate ?? -1, sizeKey: f.filesize ?? -1,
    });
  }

  function audioCells(f) {
    const name = languageName(f.language) ?? 'Sprache ?';
    let group = name;
    let hints = [];
    if (f.isOriginal) { group += ' (Original)'; hints.push('Original'); }
    if (f.isAutoDub) { group += ' (automatisch synchronisiert)'; hints.push('Auto-Synchronisation'); }
    if (f.isDescriptive) { group += ' (Audiodeskription)'; hints.push('Audiodeskription'); }
    const technical = [];
    if (f.isDRC) technical.push('DRC');
    if (f.proto && f.proto.startsWith('m3u8')) technical.push('HLS');
    hints = hints.concat(technical);
    const rate = f.abr ?? f.tbr;
    const guessed = !audioCodec(f.acodec, f.ext).known;
    return finish({
      group, title: name, fps: '', codec: audioName(f) + (guessed ? '?' : ''), codecCompatible: isAudioCompatible(f),
      codecGuessed: guessed,
      bitrate: rate != null ? bitrateText(f, rate) : '', size: f.filesize != null ? sizeText(f, shortSize(f.filesize)) : '',
      hints, detailHints: technical, isVideo: false,
      pixelsKey: -1, fpsKey: -1, bitrateKey: rate ?? -1, sizeKey: f.filesize ?? -1,
    });
  }

  /** Consecutive groups in the order of `formats` (already ranked): [{group, formats}]. */
  function grouped(formats, cells) {
    const order = [];
    const members = new Map();
    for (const f of formats) {
      const g = cells(f).group;
      if (!members.has(g)) { order.push(g); members.set(g, []); }
      members.get(g).push(f);
    }
    return order.map((g) => ({ group: g, formats: members.get(g) }));
  }

  /**
   * The formats in the Server-Mac's order (best first). Formats the order does not name follow in reverse list
   * order (yt-dlp lists worst first) – that is also the whole fallback for masters without an order.
   */
  function ranked(formats, order) {
    const pos = new Map((order ?? []).map((id, i) => [id, i]));
    const known = formats.filter((f) => pos.has(f.id)).sort((a, b) => pos.get(a.id) - pos.get(b.id));
    const rest = formats.filter((f) => !pos.has(f.id)).reverse();
    return known.concat(rest);
  }

  /** ProbeResult.suggestion(for:) */
  const suggestion = (probe, mode) => (mode === 'bestMP4' ? (probe.mp4Suggestion ?? probe.suggestion) : probe.suggestion) ?? null;

  /** ProbeResult.suggestionReason(for:) – the Server-Mac's "★ Bei gleicher Auflösung entscheidet: …" line. */
  function suggestionReason(probe, mode) {
    const r = mode === 'bestMP4'
      ? (probe.mp4SuggestionReason ?? (probe.mp4Suggestion == null ? probe.suggestionReason : null))
      : probe.suggestionReason;
    return r ?? null;
  }

  /** StartRequest.from(probe:choice:wholePlaylist:origin:mode:) – the relay replaces the origin. */
  function startRequest(probe, choice, wholePlaylist, mode) {
    const ids = [choice?.videoID, choice?.audioID].filter((x) => x != null);
    const req = {
      url: wholePlaylist ? (probe.playlist?.url ?? probe.url) : probe.url,
      formats: wholePlaylist ? [] : probe.formats.filter((f) => ids.includes(f.id)),
      wholePlaylist,
      useAlternativeVersion: !!probe.useAlternativeVersion,
      origin: { kind: 'device', name: 'Browser' },
      mode,
    };
    const title = wholePlaylist ? probe.playlist?.title : probe.title;
    if (title != null) req.title = title;
    if (!wholePlaylist && choice) req.choice = choice;
    if (wholePlaylist && probe.playlist) req.playlist = probe.playlist;
    return req;
  }

  /** FormatChoice as the Swift side encodes it (isCombined always present). */
  function choice(videoID, audioID, isCombined = false) {
    const c = { isCombined: isCombined && videoID != null };
    if (videoID != null) c.videoID = videoID;
    if (!c.isCombined && audioID != null) c.audioID = audioID;
    return c;
  }

  /** FormatText.directURLNote */
  const directURLNote = 'In die Zwischenablage kopiert. Die URL gilt nur befristet, und manche Seiten (z. B. YouTube) liefern sie nur an die IP-Adresse des Server-Macs aus.';

  /** ProbeResult.directURL(id): the format's direct media URL (the Mac only sends http(s) URLs; checked again here). */
  function directURL(p, id) {
    const u = id == null ? null : p?.formatURLs?.[id];
    return typeof u === 'string' && /^https?:\/\//i.test(u) ? u : null;
  }

  return {
    directURLNote, directURL, videoCodec, audioCodec, isVideoCompatible, isAudioCompatible, isCompatible, isH264, isAAC, videoName, audioName,
    target, describe, primaryLanguage, mp4Shortfall, languageName, bitrate, shortSize, size, speed, eta, state,
    progressLine, isActive, canRetry, videoCells, audioCells, grouped, ranked, suggestion, suggestionReason, startRequest, choice,
  };
})();
