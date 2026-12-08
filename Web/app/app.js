// Video Loader web app: the iPhone app's functions in the browser.
// Login by QR code (approved with Ja/Nein in the app) or by a magic link; then the job list (long poll on
// /api/state), URL analysis with the format sheet, cancel/retry/clear, the session overview with magic links,
// and logging out (ends the session and empties this site's browser data).
'use strict';

(() => {
  const F = globalThis.VLFormats;
  const QR = globalThis.VLQR;
  const PROTOCOL = 1;
  const LONG_POLL = 25;
  const MODE_KEY = 'selectionMode';
  const NONE = '__none';
  const UPDATE_MESSAGE = 'Bitte alle Apps aktualisieren (Protokollversion passt nicht).';

  const $ = (id) => document.getElementById(id);
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  function el(tag, attrs = {}, ...children) {
    const e = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs)) {
      if (v == null || v === false) continue;
      if (k === 'class') e.className = v;
      else if (k === 'text') e.textContent = v;
      else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
      else e.setAttribute(k, v === true ? '' : v);
    }
    for (const c of children.flat()) if (c != null) e.append(c);
    return e;
  }

  // MARK: - API

  class ApiError extends Error {
    constructor(status, code, data) {
      super(code);
      this.status = status;
      this.code = code;
      this.data = data;
    }
  }

  async function api(method, path, body, signal) {
    const headers = { 'X-VideoLoader': '1' };
    if (body !== undefined) headers['Content-Type'] = 'application/json';
    let res;
    try {
      res = await fetch('/api/' + path, {
        method, headers, signal, credentials: 'same-origin', cache: 'no-store',
        body: body !== undefined ? JSON.stringify(body) : undefined,
      });
    } catch (e) {
      if (e.name === 'AbortError') throw e;
      throw new ApiError(0, 'network', {});
    }
    let data = {};
    try { data = await res.json(); } catch { data = {}; }
    if (!res.ok) throw new ApiError(res.status, data.error ?? `http_${res.status}`, data);
    return data;
  }

  function message(e) {
    if (!(e instanceof ApiError)) return e?.message ?? String(e);
    switch (e.code) {
      case 'network': return 'Server nicht erreichbar.';
      case 'agent_offline': return `${e.data.agent?.name ?? 'Mac'} nicht erreichbar.`;
      case 'probe_timeout': return 'Die Analyse dauert zu lange.';
      case 'login_wait': return `Zu viele Versuche. Bitte ${e.data.retry_after ?? 60} s warten.`;
      case 'version_mismatch': return UPDATE_MESSAGE;
      case 'device_revoked': case 'unauthorized': return 'Diese Sitzung wurde beendet.';
      case 'link_invalid': return 'Dieser Magic-Link ist ungültig, abgelaufen oder wurde schon benutzt.';
      default: return `Server: ${e.code} (HTTP ${e.status})`;
    }
  }

  const isAuthError = (e) => e instanceof ApiError && e.status === 401;

  // MARK: - Small UI helpers

  let toastTimer = null;
  function toast(text) {
    const t = $('toast');
    t.textContent = text;
    t.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { t.hidden = true; }, 2600);
  }

  /** Yes/no question; resolves true for the OK button. */
  function ask(title, text, okLabel, destructive = false) {
    const d = $('ask');
    $('ask-title').textContent = title;
    $('ask-text').textContent = text;
    const ok = $('ask-ok');
    ok.textContent = okLabel;
    ok.classList.toggle('danger', destructive);
    ok.classList.toggle('primary', !destructive);
    d.returnValue = 'no';
    return new Promise((resolve) => {
      d.addEventListener('close', () => resolve(d.returnValue === 'yes'), { once: true });
      d.showModal();
    });
  }

  function alertBox(text) {
    return ask('Hinweis', text, 'OK').then(() => undefined);
  }

  const dateFormat = new Intl.DateTimeFormat('de-DE', { dateStyle: 'medium', timeStyle: 'short' });
  const formatDate = (ms) => dateFormat.format(new Date(ms));
  function relative(ms) {
    const s = Math.round((Date.now() - ms) / 1000);
    if (s < 60) return 'gerade eben';
    if (s < 3600) return `vor ${Math.floor(s / 60)} Min.`;
    if (s < 86400) return `vor ${Math.floor(s / 3600)} Std.`;
    return formatDate(ms);
  }

  /** "Safari auf Mac" – the name the Server-Mac and the session list show for this browser. */
  function deviceName() {
    const ua = navigator.userAgent;
    const browser = /Edg\//.test(ua) ? 'Edge' : /OPR\//.test(ua) ? 'Opera' : /Firefox\/|FxiOS/.test(ua) ? 'Firefox'
      : /Chrome\/|CriOS/.test(ua) ? 'Chrome' : /Safari\//.test(ua) ? 'Safari' : 'Browser';
    const platform = /iPhone/.test(ua) ? 'iPhone' : /iPad/.test(ua) ? 'iPad'
      : /Macintosh/.test(ua) ? (navigator.maxTouchPoints > 1 ? 'iPad' : 'Mac')
        : /Android/.test(ua) ? 'Android' : /Windows/.test(ua) ? 'Windows' : /Linux/.test(ua) ? 'Linux' : null;
    return platform ? `${browser} auf ${platform}` : browser;
  }

  /** Everything this site keeps in the browser (the server's Clear-Site-Data covers cache and storage too). */
  async function wipeLocal() {
    try { localStorage.clear(); } catch { /* not available */ }
    try { sessionStorage.clear(); } catch { /* not available */ }
    const paths = ['/', location.pathname, '/app/', '/api/'];
    for (const c of document.cookie.split(';')) {
      const name = c.split('=')[0].trim();
      if (!name) continue;
      for (const p of paths) document.cookie = `${name}=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=${p}`;
    }
    try {
      if (globalThis.caches) for (const k of await caches.keys()) await caches.delete(k);
    } catch { /* not available */ }
    try {
      if (indexedDB.databases) for (const db of await indexedDB.databases()) if (db.name) indexedDB.deleteDatabase(db.name);
    } catch { /* not available */ }
  }

  // MARK: - Login (QR code + "… oder per App autorisieren")

  let loginGen = 0;
  let loginTimer = null;
  let loginNeedsRenew = false;

  function showLogin(notice) {
    stopApp();
    for (const d of document.querySelectorAll('dialog[open]')) d.close();
    $('app').hidden = true;
    $('magic').hidden = true;
    $('login').hidden = false;
    startLogin(notice);
  }

  function setLoginStatus(text) { $('login-status').textContent = text; }

  async function startLogin(notice) {
    const gen = ++loginGen;
    clearInterval(loginTimer);
    loginNeedsRenew = false;
    $('login-renew').hidden = true;
    $('login-qr').classList.remove('expired');
    setLoginStatus(notice ?? 'Code wird erzeugt …');
    let r;
    try {
      r = await api('POST', 'web/login', { name: deviceName() });
    } catch (e) {
      if (gen !== loginGen) return;
      setLoginStatus(message(e));
      $('login-renew').hidden = false;
      return;
    }
    if (gen !== loginGen) return;
    const box = $('login-qr');
    box.replaceChildren(QR.svg(r.link, document));
    $('login-link').href = r.link;
    const tick = () => {
      const left = Math.max(0, Math.round((r.expiresAt - Date.now()) / 1000));
      const prefix = notice ? `${notice} ` : '';
      setLoginStatus(`${prefix}Code gültig noch ${F.eta(left)}.`);
    };
    tick();
    loginTimer = setInterval(tick, 1000);
    pollLogin(r, gen);
  }

  async function pollLogin(r, gen) {
    while (gen === loginGen) {
      let a;
      try {
        a = await api('POST', `web/login/poll?wait=${LONG_POLL}`, { code: r.code, secret: r.secret });
      } catch (e) {
        if (gen !== loginGen) return;
        if (e instanceof ApiError && e.code === 'unknown_login') { startLogin(); return; }
        setLoginStatus(message(e));
        await sleep(3000);
        continue;
      }
      if (gen !== loginGen) return;
      if (a.status === 'ok') {
        clearInterval(loginTimer);
        loginGen++;
        await enterApp();
        return;
      }
      if (a.status === 'denied' || a.status === 'expired') {
        clearInterval(loginTimer);
        $('login-qr').classList.add('expired');
        if (a.status === 'expired' && document.visibilityState === 'visible') { startLogin(); return; }
        setLoginStatus(a.status === 'denied' ? 'Die Anmeldung wurde in der App abgelehnt.' : 'Der Code ist abgelaufen.');
        $('login-renew').hidden = false;
        loginNeedsRenew = a.status === 'expired';
        return;
      }
    }
  }

  // MARK: - Main view: state long poll and job list

  let me = null;
  let snapshot = null;
  let agent = null;
  let version = -1;
  let connectionError = null;
  let pollGen = 0;
  let pollAbort = null;
  const rows = new Map();

  const macOnline = () => agent?.online === true;
  const hasAlternative = () => snapshot?.tools?.alternative != null;

  /** `notice`: toast after signing in; `loginNotice`: shown on the login page when there is no session. */
  async function enterApp(notice, loginNotice) {
    try {
      me = await api('GET', 'web/me');
    } catch (e) {
      showLogin(isAuthError(e) ? loginNotice : message(e));
      return;
    }
    loginGen++; // ends a running QR login
    clearInterval(loginTimer);
    $('login').hidden = true;
    $('magic').hidden = true;
    $('app').hidden = false;
    if (notice) toast(notice);
    version = -1;
    startPolling();
  }

  function stopApp() {
    pollGen++;
    pollAbort?.abort();
    pollAbort = null;
    flowGen++;
    snapshot = null;
    agent = null;
    rows.clear();
    $('jobs').replaceChildren();
  }

  function startPolling() {
    pollGen++;
    pollAbort?.abort();
    poll(pollGen);
  }

  async function poll(gen) {
    let backoff = 1;
    while (gen === pollGen) {
      pollAbort = new AbortController();
      try {
        const s = await api('GET', `state?since=${version}&wait=${LONG_POLL}`, undefined, pollAbort.signal);
        if (gen !== pollGen) return;
        agent = s.agent ?? null;
        connectionError = null;
        if (!s.unchanged) {
          version = s.version;
          if (s.snapshot && s.snapshot.v !== PROTOCOL) connectionError = UPDATE_MESSAGE;
          else snapshot = s.snapshot ?? null;
        }
        backoff = 1;
        render();
      } catch (e) {
        if (gen !== pollGen) return;
        if (isAuthError(e)) { await sessionEnded(); return; }
        if (e.name !== 'AbortError') {
          connectionError = message(e);
          render();
        }
        await sleep(backoff * 1000);
        backoff = Math.min(30, backoff * 2);
      }
    }
  }

  async function sessionEnded() {
    await wipeLocal();
    showLogin('Diese Sitzung wurde beendet.');
  }

  function statusText() {
    if (connectionError) return connectionError;
    if (!agent) return 'Kein Server-Mac gekoppelt';
    if (agent.online) return `${agent.name} online`;
    return `${agent.name} offline – zuletzt gesehen ${formatDate(agent.lastSeen)}`;
  }

  function render() {
    $('status').textContent = statusText();
    $('status').classList.toggle('st-failed', !!connectionError || (agent != null && !agent.online));
    const jobs = (snapshot?.jobs ?? []).slice().reverse();
    $('jobs-empty').hidden = jobs.length > 0;
    $('btn-clear').disabled = !macOnline() || !jobs.some((j) => !F.isActive(j.state));
    const list = $('jobs');
    const seen = new Set();
    jobs.forEach((job, i) => {
      seen.add(job.id);
      let row = rows.get(job.id);
      if (!row) {
        row = makeRow();
        rows.set(job.id, row);
      }
      updateRow(row, job);
      if (list.children[i] !== row.li) list.insertBefore(row.li, list.children[i] ?? null);
    });
    for (const [id, row] of rows) if (!seen.has(id)) { row.li.remove(); rows.delete(id); }
  }

  function makeRow() {
    const r = {
      title: el('div', { class: 'job-title' }),
      state: el('span'),
      progressText: el('span', { class: 'muted' }),
      origin: el('div', { class: 'job-origin' }),
      bar: el('progress', { max: '1' }),
      error: el('div', { class: 'job-error' }),
      actions: el('div', { class: 'job-actions' }),
      actionsKey: null,
    };
    r.li = el('li', { class: 'job' }, r.title, el('div', { class: 'job-line' }, r.state, r.progressText), r.origin, r.bar, r.error, r.actions);
    return r;
  }

  function updateRow(r, job) {
    r.title.textContent = job.title ?? job.url;
    r.title.title = job.url;
    r.state.textContent = F.state(job);
    r.state.className = `st-${job.state}`;
    r.progressText.textContent = F.progressLine(job) ?? '';
    r.origin.textContent = job.origin.name + (job.playlist ? ` · ${job.playlist.index}/${job.playlist.count}` : '');
    const running = job.state === 'downloading' || job.state === 'analyzing';
    r.bar.hidden = !running;
    if (job.state === 'downloading') r.bar.value = job.progress ?? 0;
    else r.bar.removeAttribute('value'); // indeterminate while analysing
    r.error.hidden = !(job.state === 'failed' && job.errorMessage);
    r.error.textContent = job.state === 'failed' ? (job.errorMessage ?? '') : '';
    // Rebuild the buttons only when they change, so a progress update never swallows a click.
    const key = [job.state, job.useAlternativeVersion, hasAlternative(), macOnline()].join('|');
    if (key !== r.actionsKey) {
      r.actionsKey = key;
      const offline = !macOnline();
      const buttons = [];
      if (F.isActive(job.state)) buttons.push(el('button', { type: 'button', class: 'danger', disabled: offline, onclick: () => cancel(job.id) }, 'Abbrechen'));
      if (F.canRetry(job.state)) {
        buttons.push(el('button', { type: 'button', disabled: offline, onclick: () => retry(job.id, null) }, 'Wiederholen'));
        if (hasAlternative()) {
          buttons.push(el('button', { type: 'button', disabled: offline, onclick: () => retry(job.id, !job.useAlternativeVersion) },
            job.useAlternativeVersion ? 'Mit normaler Version wiederholen' : 'Mit alternativer Version wiederholen'));
        }
      }
      buttons.push(el('button', { type: 'button', onclick: () => copy(job.url, 'URL kopiert.') }, 'URL kopieren'));
      r.actions.replaceChildren(...buttons);
    }
  }

  const jobByID = (id) => snapshot?.jobs?.find((j) => j.id === id);

  async function command(op) {
    try { await op(); } catch (e) {
      if (isAuthError(e)) { await sessionEnded(); return; }
      await alertBox(message(e));
    }
  }

  const cancel = (id) => command(() => api('POST', `jobs/${id}/cancel`, { v: PROTOCOL, kind: 'cancel', jobID: id }));
  const sendRetry = (id, alt, choice, formats) => api('POST', `jobs/${id}/retry`,
    { v: PROTOCOL, kind: 'retry', jobID: id, alt, ...(choice ? { choice, formats } : {}) });
  const sendStart = (r) => api('POST', 'jobs', { v: PROTOCOL, kind: 'start', url: r.url, alt: r.useAlternativeVersion, start: r });

  async function copy(text, done) {
    try {
      await navigator.clipboard.writeText(text);
      toast(done);
    } catch {
      await alertBox(text);
    }
  }

  /** Same version: retry at once. Other version: if the stored formats are missing there, the sheet asks. */
  async function retry(id, alternative) {
    const job = jobByID(id);
    if (!job) return;
    const alt = alternative ?? job.useAlternativeVersion;
    if (alt === job.useAlternativeVersion || !job.choice) {
      await command(() => sendRetry(id, alt));
      return;
    }
    const gen = beginFlow(job.url, 'Analyse mit der anderen yt-dlp-Version …');
    try {
      const p = await probe(job.url, alt, gen);
      const ids = new Set(p.formats.map((f) => f.id));
      if ([job.choice.videoID, job.choice.audioID].filter((x) => x != null).every((x) => ids.has(x))) {
        await sendRetry(id, alt);
        closeSheet();
      } else if (p.autoStart && p.suggestion) {
        const s = p.suggestion;
        await sendRetry(id, alt, s, p.formats.filter((f) => f.id === s.videoID || f.id === s.audioID));
        closeSheet();
      } else {
        showChoice(p, job);
      }
    } catch (e) {
      flowFailed(e, gen);
    }
  }

  // MARK: - Analysis and format sheet

  let flowGen = 0;
  let sheet = null; // {probe, videoID, audioID, wholePlaylist, list, mode, retryJob}

  function storedMode() {
    try { return localStorage.getItem(MODE_KEY) === 'bestMP4' ? 'bestMP4' : 'bestQuality'; } catch { return 'bestQuality'; }
  }

  function beginFlow(url, text) {
    const gen = ++flowGen;
    sheet = null;
    $('sheet-busy-text').textContent = text;
    $('sheet-busy-url').textContent = url;
    $('sheet-busy').hidden = false;
    $('sheet-form').hidden = true;
    const d = $('sheet');
    if (!d.open) d.showModal();
    return gen;
  }

  function closeSheet() {
    flowGen++;
    sheet = null;
    if ($('sheet').open) $('sheet').close();
  }

  async function flowFailed(e, gen) {
    if (gen !== flowGen || e?.name === 'AbortError') return;
    closeSheet();
    if (isAuthError(e)) { await sessionEnded(); return; }
    await alertBox(message(e));
  }

  async function probe(url, alt, gen) {
    const { id } = await api('POST', 'probe', { v: PROTOCOL, kind: 'probe', url, alt });
    for (;;) {
      if (gen !== flowGen) throw Object.assign(new Error('cancelled'), { name: 'AbortError' });
      const a = await api('GET', `probe/${id}?wait=20`);
      if (a.status === 'done') {
        const r = a.result;
        if (r?.ok && r.probe) return r.probe;
        throw new Error(r?.error ?? 'Analyse fehlgeschlagen.');
      }
    }
  }

  async function analyze(raw, alt = false) {
    const url = (raw.match(/https?:\/\/\S+/i)?.[0] ?? raw).trim();
    if (!url) return;
    if (!macOnline()) { await alertBox(`${agent?.name ?? 'Mac'} nicht erreichbar.`); return; }
    const gen = beginFlow(url, 'Analyse auf dem Mac …');
    try {
      const p = await probe(url, alt, gen);
      if (gen !== flowGen) return;
      if (p.autoStart && p.kind === 'video' && p.suggestion) {
        await send(F.startRequest(p, p.suggestion, false, storedMode()));
      } else {
        showChoice(p, null);
      }
    } catch (e) {
      flowFailed(e, gen);
    }
  }

  async function send(request) {
    $('sheet-busy-text').textContent = 'Senden …';
    $('sheet-busy').hidden = false;
    $('sheet-form').hidden = true;
    try {
      await sendStart(request);
      closeSheet();
      toast(request.wholePlaylist ? 'Playlist gesendet.' : 'Download gesendet.');
    } catch (e) {
      flowFailed(e, flowGen);
    }
  }

  function showChoice(probeResult, retryJob) {
    const mode = storedMode();
    const s = F.suggestion(probeResult, mode);
    sheet = {
      probe: probeResult, retryJob, mode, list: 'video',
      videoID: s?.videoID ?? NONE,
      audioID: s?.isCombined ? NONE : (s?.audioID ?? NONE),
      wholePlaylist: probeResult.kind === 'playlist',
    };
    $('sheet-busy').hidden = true;
    $('sheet-form').hidden = false;
    const p = probeResult;
    $('probe-title').textContent = p.title ?? p.url;
    $('probe-meta').textContent = [p.duration ? F.eta(Math.round(p.duration)) : null, p.ytdlpVersion ? `yt-dlp ${p.ytdlpVersion}` : null]
      .filter(Boolean).join(' · ');
    const thumb = $('probe-thumb');
    thumb.hidden = !p.thumbnailURL || !/^https:\/\//i.test(p.thumbnailURL);
    if (!thumb.hidden) thumb.src = p.thumbnailURL; else thumb.removeAttribute('src');
    $('alt').checked = !!p.useAlternativeVersion;
    $('alt-row').hidden = !(hasAlternative() && !retryJob);
    $('sheet-send').textContent = retryJob ? 'Wiederholen' : 'Senden';
    renderSheet();
    $('sheet-form').querySelector('.sheet-body').scrollTop = 0;
  }

  const fmt = (id) => (id === NONE ? null : sheet.probe.formats.find((f) => f.id === id) ?? null);

  function currentChoice() {
    const v = fmt(sheet.videoID), a = fmt(sheet.audioID);
    if (v) return v.kind === 'combined' ? F.choice(v.id, null, true) : F.choice(v.id, a?.id ?? null);
    if (a) return F.choice(null, a.id);
    return null;
  }

  const isPlaylist = () => sheet.wholePlaylist || sheet.probe.kind === 'playlist';

  function setChecked(container, attr, value) {
    for (const b of container.querySelectorAll(`[${attr}]`)) b.setAttribute('aria-checked', String(b.getAttribute(attr) === value));
  }

  function renderSheet() {
    const p = sheet.probe;
    const video = fmt(sheet.videoID);
    const combined = video?.kind === 'combined';
    const audio = combined ? null : fmt(sheet.audioID);
    const playlist = isPlaylist();

    const scope = $('playlist-scope');
    scope.hidden = !(p.kind === 'videoInPlaylist' && p.playlist);
    if (!scope.hidden) {
      scope.querySelector('[data-scope=all]').textContent = `Ganze Playlist (${p.playlist.count})`;
      setChecked(scope, 'data-scope', sheet.wholePlaylist ? 'all' : 'one');
    }
    const note = $('playlist-note');
    note.hidden = !(p.kind === 'playlist' && p.playlist);
    if (!note.hidden) note.textContent = `Ganze Playlist mit ${p.playlist.count} Videos laden? Jedes Video wählt seine Formate automatisch.`;

    setChecked($('sheet-form'), 'data-mode', sheet.mode);
    const target = $('target');
    target.hidden = playlist;
    if (!playlist) {
      const t = F.target(video, audio);
      target.textContent = t ? F.describe(t) : '„Kein Video“ und „Kein Audio“ zugleich geht nicht.';
      target.classList.toggle('bad', !t);
    }
    const s = F.suggestion(p, 'bestMP4');
    const choice = currentChoice();
    const mp4Hint = sheet.mode === 'bestMP4' && !playlist && s && sameChoice(s, choice) ? F.mp4Shortfall(s, p.formats) : null;
    const hint = mp4Hint ?? (playlist ? 'Gilt für jedes Video der Playlist.' : null);
    $('mode-hint').hidden = !hint;
    $('mode-hint').textContent = hint ?? '';
    const reason = playlist ? null : F.suggestionReason(p, sheet.mode);
    $('reason').hidden = !reason;
    $('reason').textContent = reason ?? '';

    $('tracks').hidden = playlist;
    if (!playlist) {
      setChecked($('tracks'), 'data-list', sheet.list);
      const listHint = $('list-hint');
      listHint.hidden = !(sheet.list === 'audio' && combined);
      listHint.textContent = 'Das gewählte Video enthält den Ton schon.';
      renderFormats(combined);
    }
    $('sheet-send').disabled = !playlist && !choice;
  }

  const sameChoice = (a, b) => !!a && !!b && (a.videoID ?? null) === (b.videoID ?? null)
    && (a.isCombined ? null : a.audioID ?? null) === (b.isCombined ? null : b.audioID ?? null) && !!a.isCombined === !!b.isCombined;

  function renderFormats(combined) {
    const p = sheet.probe;
    const box = $('format-list');
    const suggestion = F.suggestion(p, sheet.mode);
    let groups, cells, key, suggestedID;
    if (sheet.list === 'video') {
      const videos = F.ranked(p.formats.filter((f) => f.kind !== 'audio'), p.videoOrder);
      cells = F.videoCells;
      groups = F.grouped(videos, cells);
      key = 'videoID';
      suggestedID = suggestion?.videoID;
    } else {
      const order = sheet.mode === 'bestMP4' ? (p.mp4AudioOrder ?? p.audioOrder) : p.audioOrder;
      const audios = F.ranked(p.formats.filter((f) => f.kind === 'audio'), order);
      cells = F.audioCells;
      groups = F.grouped(audios, cells);
      key = 'audioID';
      suggestedID = suggestion?.isCombined ? null : suggestion?.audioID;
    }
    const selected = sheet[key];
    // A row is the selection button plus, when the Mac reported one, a separate button for the format's direct URL
    // (buttons cannot be nested).
    const row = (id, main, url, title) => el('div', { class: 'choice-row' },
      el('button', {
        type: 'button', class: 'choice', role: 'radio', 'aria-checked': String(selected === id),
        onclick: () => { sheet[key] = id; renderSheet(); },
      }, main, el('span', { class: 'check', 'aria-hidden': 'true' }, '✓')),
      url ? el('button', {
        type: 'button', class: 'url-btn', title: 'Direkte URL kopieren', 'aria-label': `Direkte URL kopieren: ${title}`,
        onclick: () => showDirectURL(url, title),
      }, linkIcon()) : null);
    const none = sheet.list === 'video' ? 'Kein Video' : 'Kein Audio';
    const parts = [el('div', { class: 'group' }, row(NONE, el('span', { class: 'choice-main' }, none)))];
    for (const g of groups) {
      parts.push(el('div', { class: 'group-title' }, g.group));
      parts.push(el('div', { class: 'group', role: 'radiogroup', 'aria-label': g.group }, g.formats.map((f) => {
        const c = cells(f);
        const badgeTitle = (c.codecCompatible ? 'QuickTime-kompatibel (MP4)' : 'nicht QuickTime-kompatibel (MKV)')
          + (c.codecGuessed ? ' · Codec aus der Dateiendung geschlossen' : '');
        const head = el('div', { class: 'choice-head' },
          el('span', {}, (f.id === suggestedID ? '★ ' : '') + c.headline),
          ...c.tags.map((t) => el('span', { class: 'tag' }, t)),
          el('span', { class: c.codecGuessed ? 'badge guess' : (c.codecCompatible ? 'badge ok' : 'badge'), title: badgeTitle }, c.codec));
        const main = el('span', { class: 'choice-main' }, head, c.detailLine ? el('span', { class: 'choice-detail' }, c.detailLine) : null);
        return row(f.id, main, F.directURL(p, f.id), c.isVideo ? c.headline : `${g.group} · ${c.headline}`);
      })));
    }
    box.replaceChildren(...parts);
    box.classList.toggle('disabled', sheet.list === 'audio' && combined);
  }

  function linkIcon() {
    const NS = 'http://www.w3.org/2000/svg';
    const svg = document.createElementNS(NS, 'svg');
    svg.setAttribute('viewBox', '0 0 24 24');
    svg.setAttribute('aria-hidden', 'true');
    for (const d of ['M10 13a5 5 0 0 0 7.07 0l3-3a5 5 0 0 0-7.07-7.07l-1.5 1.5',
      'M14 11a5 5 0 0 0-7.07 0l-3 3a5 5 0 0 0 7.07 7.07l1.5-1.5']) {
      const path = document.createElementNS(NS, 'path');
      path.setAttribute('d', d);
      svg.appendChild(path);
    }
    return svg;
  }

  /** Copies the URL right away and shows it selectable, with the hint that it is short-lived and bound to the Mac. */
  async function showDirectURL(url, title) {
    const d = $('url-dialog');
    $('url-title').textContent = title;
    const text = $('url-text');
    text.value = url;
    $('url-share').hidden = !navigator.share;
    let copied = true;
    try { await navigator.clipboard.writeText(url); } catch { copied = false; }
    $('url-note').textContent = copied ? F.directURLNote : F.directURLNote.replace(/^In die Zwischenablage kopiert\. /, '');
    d.showModal();
    text.focus();
    text.select();
    text.scrollTop = 0;
  }

  function submitSheet() {
    if (!sheet) return;
    const playlist = isPlaylist();
    const choice = currentChoice();
    if (!playlist && !choice) return;
    if (sheet.retryJob) {
      const ids = [choice.videoID, choice.audioID].filter((x) => x != null);
      const job = sheet.retryJob, p = sheet.probe;
      closeSheet();
      command(() => sendRetry(job.id, !!p.useAlternativeVersion, choice, p.formats.filter((f) => ids.includes(f.id))));
      return;
    }
    send(F.startRequest(sheet.probe, playlist ? null : choice, playlist, sheet.mode));
  }

  // MARK: - Sessions and magic links

  const ICONS = {
    app: 'M8 2h8a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2zm0 2v16h8V4H8zm3 13h2v1h-2z',
    web: 'M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20zm6.9 6h-2.95a15.7 15.7 0 0 0-1.38-3.56A8.03 8.03 0 0 1 18.9 8zM12 4.04c.83 1.2 1.48 2.53 1.91 3.96h-3.82c.43-1.43 1.08-2.76 1.91-3.96zM4.26 14a8.2 8.2 0 0 1 0-4h3.38a16.5 16.5 0 0 0 0 4H4.26zm.84 2h2.95c.32 1.25.78 2.45 1.38 3.56A7.99 7.99 0 0 1 5.1 16zm2.95-8H5.1a7.99 7.99 0 0 1 4.33-3.56A15.7 15.7 0 0 0 8.05 8zM12 19.96A14.1 14.1 0 0 1 10.09 16h3.82A14.1 14.1 0 0 1 12 19.96zM14.34 14H9.66a14.7 14.7 0 0 1 0-4h4.68a14.7 14.7 0 0 1 0 4zm.25 5.56c.6-1.11 1.06-2.31 1.38-3.56h2.95a8.03 8.03 0 0 1-4.33 3.56zM16.36 14a16.5 16.5 0 0 0 0-4h3.38a8.2 8.2 0 0 1 0 4h-3.38z',
    link: 'M10.6 13.4a1 1 0 0 1 0-1.4l3.5-3.5a1 1 0 1 1 1.4 1.4L12 13.4a1 1 0 0 1-1.4 0zM7 17a3 3 0 0 1-2.1-5.1l2.8-2.8a1 1 0 0 1 1.4 1.4l-2.8 2.8A1 1 0 0 0 7.7 14.7l2.8-2.8a1 1 0 1 1 1.4 1.4l-2.8 2.8A3 3 0 0 1 7 17zm6.3-3.1a1 1 0 0 1 0-1.4l2.8-2.8a1 1 0 0 0-1.4-1.4l-2.8 2.8a1 1 0 0 1-1.4-1.4l2.8-2.8a3 3 0 1 1 4.2 4.2l-2.8 2.8a1 1 0 0 1-1.4 0z',
  };

  function icon(kind) {
    const NS = 'http://www.w3.org/2000/svg';
    const svg = document.createElementNS(NS, 'svg');
    svg.setAttribute('viewBox', '0 0 24 24');
    svg.setAttribute('class', 'icon');
    svg.setAttribute('aria-hidden', 'true');
    const path = document.createElementNS(NS, 'path');
    path.setAttribute('d', ICONS[kind] ?? ICONS.web);
    path.setAttribute('fill', 'currentColor');
    svg.append(path);
    return svg;
  }

  function viaText(s) {
    const by = s.approvedBy ? ` von ${s.approvedBy}` : '';
    switch (s.via) {
      case 'qr': return `Browser · per QR-Code bestätigt${by}`;
      case 'magic': return `Browser · per Magic-Link${by}`;
      default: return s.kind === 'web' ? 'Browser' : 'App · eingerichtet per Code';
    }
  }

  async function openSessions() {
    $('magic-new').hidden = true;
    $('magic-qr').hidden = true;
    $('session-list').replaceChildren();
    $('link-list').replaceChildren();
    $('sessions').showModal();
    await loadSessions();
  }

  async function loadSessions() {
    let r;
    try { r = await api('GET', 'web/sessions'); } catch (e) {
      if (isAuthError(e)) { await sessionEnded(); return; }
      $('session-list').replaceChildren(el('li', {}, el('span', { class: 'sub' }, message(e))));
      return;
    }
    $('session-list').replaceChildren(...r.sessions.map((s) => el('li', {},
      icon(s.kind === 'app' ? 'app' : 'web'),
      el('div', { class: 'main' },
        el('span', { class: 'name' }, s.name, s.current ? el('span', { class: 'me' }, ' · dieses Gerät') : null),
        el('span', { class: 'sub' }, viaText(s)),
        el('span', { class: 'sub' }, `zuletzt aktiv ${relative(s.lastSeen)}${s.ip ? ` · ${s.ip}` : ''}`)),
      el('button', { type: 'button', class: 'danger', onclick: () => endSession(s) }, 'Beenden'))));
    $('link-list').replaceChildren(...r.links.map((l) => el('li', {},
      icon('link'),
      el('div', { class: 'main' },
        el('span', { class: 'name' }, 'Offener Magic-Link'),
        el('span', { class: 'sub' }, `erstellt ${formatDate(l.created)}${l.createdBy ? ` von ${l.createdBy}` : ''}`),
        el('span', { class: 'sub' }, `gültig bis ${formatDate(l.expiresAt)}`)),
      el('button', { type: 'button', class: 'danger', onclick: () => revokeLink(l) }, 'Widerrufen'))));
  }

  async function endSession(s) {
    const text = s.current
      ? 'Das ist dieser Browser: Du wirst abgemeldet, und die Daten dieser Seite im Browser werden gelöscht.'
      : s.kind === 'app'
        ? 'Das iPhone braucht danach einen neuen Code vom Server-Mac.'
        : 'Dieser Browser muss sich danach neu anmelden.';
    if (!await ask(`„${s.name}“ beenden?`, text, 'Beenden', true)) return;
    try {
      const r = await api('POST', `devices/${s.id}/revoke`, {});
      if (r.self) { await wipeLocal(); showLogin('Abgemeldet.'); return; }
    } catch (e) {
      if (isAuthError(e)) { await sessionEnded(); return; }
      await alertBox(message(e));
    }
    await loadSessions();
  }

  async function revokeLink(l) {
    if (!await ask('Magic-Link widerrufen?', 'Der Link funktioniert danach nicht mehr.', 'Widerrufen', true)) return;
    try { await api('POST', `web/magic/${l.id}/revoke`, {}); } catch (e) { await alertBox(message(e)); }
    $('magic-new').hidden = true;
    await loadSessions();
  }

  async function createMagicLink() {
    let r;
    try { r = await api('POST', 'web/magic', {}); } catch (e) {
      if (isAuthError(e)) { await sessionEnded(); return; }
      await alertBox(message(e));
      return;
    }
    $('magic-url').value = r.url;
    $('magic-expiry').textContent = `Gültig bis ${formatDate(r.expiresAt)}, nur einmal verwendbar. Der Link wird nur jetzt angezeigt.`;
    $('magic-share').hidden = !navigator.share;
    $('magic-qr').replaceChildren(QR.svg(r.url, document));
    $('magic-qr').hidden = true;
    $('magic-new').hidden = false;
    $('magic-url').select();
    await loadSessions();
  }

  // MARK: - Logout

  async function logout() {
    const ok = await ask('Abmelden?', 'Die Sitzung dieses Browsers wird beendet, und alle Daten dieser Seite im Browser werden gelöscht (Speicher, Cache, Cookies).', 'Abmelden', true);
    if (!ok) return;
    stopApp();
    try { await api('POST', 'web/logout', {}); } catch { /* signed out locally anyway */ }
    await wipeLocal();
    showLogin('Abgemeldet.');
  }

  // MARK: - Wiring

  function wire() {
    $('url-form').addEventListener('submit', (e) => {
      e.preventDefault();
      const v = $('url').value;
      $('url').value = '';
      analyze(v);
    });
    $('btn-clear').addEventListener('click', () => command(() => api('POST', 'clear', { v: PROTOCOL, kind: 'clear' })));
    $('btn-sessions').addEventListener('click', openSessions);
    $('btn-logout').addEventListener('click', logout);
    $('login-renew').addEventListener('click', () => startLogin());

    for (const b of document.querySelectorAll('[data-close]')) b.addEventListener('click', () => b.closest('dialog').close());
    $('sheet').addEventListener('close', () => { flowGen++; sheet = null; });
    $('sheet-form').addEventListener('submit', (e) => { e.preventDefault(); submitSheet(); });
    $('sheet-form').addEventListener('click', (e) => {
      const b = e.target.closest('button');
      if (!b || !sheet) return;
      if (b.dataset.mode) {
        sheet.mode = b.dataset.mode;
        try { localStorage.setItem(MODE_KEY, sheet.mode); } catch { /* private mode */ }
        const s = F.suggestion(sheet.probe, sheet.mode);
        sheet.videoID = s?.videoID ?? NONE;
        sheet.audioID = s?.isCombined ? NONE : (s?.audioID ?? NONE);
        renderSheet();
      } else if (b.dataset.list) {
        sheet.list = b.dataset.list;
        renderSheet();
      } else if (b.dataset.scope) {
        sheet.wholePlaylist = b.dataset.scope === 'all';
        renderSheet();
      }
    });
    $('alt').addEventListener('change', () => {
      if (!sheet) return;
      const url = sheet.probe.url;
      const alt = $('alt').checked;
      const gen = beginFlow(url, 'Analyse auf dem Mac …');
      probe(url, alt, gen).then((p) => { if (gen === flowGen) showChoice(p, null); }).catch((e) => flowFailed(e, gen));
    });

    $('url-copy').addEventListener('click', () => copy($('url-text').value, 'URL kopiert.'));
    $('url-share').addEventListener('click', () => {
      navigator.share({ title: $('url-title').textContent, url: $('url-text').value }).catch(() => {});
    });
    $('url-text').addEventListener('focus', (e) => e.target.select());

    $('magic-ok').addEventListener('click', () => answerMagic(true));
    $('magic-cancel').addEventListener('click', () => answerMagic(false));

    $('magic-create').addEventListener('click', createMagicLink);
    $('magic-copy').addEventListener('click', () => copy($('magic-url').value, 'Link kopiert.'));
    $('magic-share').addEventListener('click', () => {
      navigator.share({ title: 'Video Loader', text: 'Anmeldung bei Video Loader', url: $('magic-url').value }).catch(() => {});
    });
    $('magic-qr-btn').addEventListener('click', () => { $('magic-qr').hidden = !$('magic-qr').hidden; });

    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState !== 'visible') return;
      if (!$('app').hidden) startPolling(); // a backgrounded tab may have dropped its long poll
      else if (!$('login').hidden && loginNeedsRenew) startLogin();
    });
  }

  /**
   * Asks before a magic link is used: true for „Anmelden“, false for „Abbrechen“, null when a newer magic link
   * replaced this question. Nothing is sent before the click.
   */
  let magicAnswer = null;
  function confirmMagic() {
    stopApp();
    loginGen++; // ends a running QR login
    clearInterval(loginTimer);
    for (const d of document.querySelectorAll('dialog[open]')) d.close();
    answerMagic(null);
    $('app').hidden = true;
    $('login').hidden = true;
    $('magic').hidden = false;
    $('magic-device').textContent = deviceName();
    $('magic-ok').disabled = false;
    $('magic-ok').focus();
    return new Promise((resolve) => { magicAnswer = resolve; });
  }

  function answerMagic(ok) {
    const resolve = magicAnswer;
    magicAnswer = null;
    resolve?.(ok);
  }

  /**
   * Signs in with a magic link in the URL fragment (#magic=…), then removes it from the address bar.
   * The link is redeemed only after the click on „Anmelden“: link previews (iMessage, Slack …) and mail scanners
   * that render the page with JavaScript must not use it up (or get the session).
   * Returns {done} when the app is shown, else {notice} for the login page.
   */
  async function redeemMagic() {
    const magic = location.hash.match(/^#magic=([A-Za-z0-9_-]{20,128})$/);
    if (location.hash) history.replaceState(null, '', location.pathname + location.search);
    if (!magic) return { done: false };
    try {
      await api('GET', 'web/me');
      await enterApp('Schon angemeldet – der Magic-Link wurde nicht verwendet.');
      return { done: true };
    } catch { /* not signed in: ask, then use the link */ }
    const ok = await confirmMagic();
    if (ok === null) return { done: true }; // the newer link's call shows its own question
    if (!ok) {
      $('magic').hidden = true;
      return { done: false, notice: 'Magic-Link nicht verwendet.' };
    }
    $('magic-ok').disabled = true;
    try {
      await api('POST', 'web/magic/redeem', { token: magic[1], name: deviceName() });
    } catch (e) {
      $('magic').hidden = true;
      return { done: false, notice: message(e) };
    }
    $('magic').hidden = true;
    await enterApp('Angemeldet.');
    return { done: true };
  }

  async function boot() {
    wire();
    // A magic link opened in a tab that already shows the app only changes the fragment.
    window.addEventListener('hashchange', async () => {
      if (!location.hash.startsWith('#magic=')) return;
      const r = await redeemMagic();
      if (!r.done) showLogin(r.notice);
    });
    const r = await redeemMagic();
    if (!r.done) await enterApp(undefined, r.notice);
  }

  boot();
})();
