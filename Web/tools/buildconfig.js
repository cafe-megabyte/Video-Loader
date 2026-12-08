// Video Loader – validates Config/Config.json and writes the per-target configuration.
// Runs with system tools only:  osascript -l JavaScript buildconfig.js <mode> …
//
//   check <Config.json> <section…>        validate shared + the named sections
//   plist <Config.json> <mac|ios> <out>   write the plist of an app bundle (nothing secret): mac → the mac section
//                                         only (defaults without Config.json), ios → shared + ios
//   web   <Config.json> <package> <build number>   write server/config.json (shared + web + buildNumber)
//   keyfile <Config.json>                 print web.apns.keyFile
//
// Errors go to stderr as "<file>: error: …" (Xcode shows them as build errors) and end with exit 1.
ObjC.import('Foundation');
ObjC.import('stdlib');

function readText(path) {
  const s = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null);
  if (s.isNil()) return null;
  return s.js;
}
function writeText(path, text) {
  const dir = $(path).stringByDeletingLastPathComponent;
  $.NSFileManager.defaultManager.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(dir, true, $(), null);
  const ok = $(text).writeToFileAtomicallyEncodingError(path, true, $.NSUTF8StringEncoding, null);
  if (!ok) fail(path, 'cannot write file');
}
function stderr(line) {
  $.NSFileHandle.fileHandleWithStandardError.writeData($(line + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
}
function fail(file, msg) {
  stderr(file + ': error: ' + msg);
  $.exit(1);
}

const errors = [];
function err(msg) { errors.push(msg); }

const isObj = (v) => typeof v === 'object' && v !== null && !Array.isArray(v);
const isInt = (v, min) => typeof v === 'number' && Number.isInteger(v) && v >= min;
const placeholder = (v) => typeof v === 'string' && /PLACEHOLDER|…/.test(v);

function checkURL(key, v) {
  if (typeof v !== 'string') return err('"' + key + '" must be a URL');
  // https only; plain http is accepted for local tests on 127.0.0.1 / localhost.
  if (!/^https:\/\/[A-Za-z0-9.-]+(:\d+)?$/.test(v) && !/^http:\/\/(127\.0\.0\.1|localhost|\[::1\])(:\d+)?$/.test(v)) {
    err('"' + key + '" must be an https origin without path or trailing slash (currently: ' + JSON.stringify(v) + ')');
  }
}
function checkPath(key, v) {
  if (typeof v !== 'string' || !v.startsWith('/') || placeholder(v) || /[\x00-\x1f]/.test(v)) err('"' + key + '" must be an absolute path (currently: ' + JSON.stringify(v) + ')');
  else if (v.length > 1 && v.endsWith('/')) err('"' + key + '" must not end with a slash');
}
/** Background of the web app: "" (none), a file of the web app ("/app/…") or an https URL. It ends up in CSS url("…"). */
function checkBackground(key, v) {
  const ok = typeof v === 'string' && !placeholder(v)
    && (v === '' || /^\/app\/[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)*$/.test(v) && !/(^|\/)\.\.?(\/|$)/.test(v)
      || /^https:\/\/[A-Za-z0-9.-]+(:\d+)?\/[A-Za-z0-9._~%!$&*+,;=:@\/?-]*$/.test(v));
  if (!ok) err('"' + key + '" must be "", a file of the web app ("/app/background.jpg") or an https URL without quotes, spaces or brackets (currently: ' + JSON.stringify(v) + ')');
}
function checkInt(key, v, min) {
  if (!isInt(v, min)) err('"' + key + '" must be an integer ≥ ' + min);
}

const SECTIONS = {
  shared(s) {
    checkURL('shared.baseURL', s.baseURL);
    checkInt('shared.longPollSeconds', s.longPollSeconds, 1);
  },
  mac(s) {
    checkInt('mac.toolUpdateCheckHours', s.toolUpdateCheckHours, 1);
  },
  ios(s) {},
  web(s, cfg) {
    checkPath('web.docRoot', s.docRoot);
    checkPath('web.dataPath', s.dataPath);
    if (typeof s.adminPasswordHash !== 'string' || !/^pbkdf2-sha256\$600000\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=$/.test(s.adminPasswordHash)) {
      err('"web.adminPasswordHash" must be the output of "swift Web/tools/hash-password.swift"');
    }
    for (const k of ['agentOfflineAfterSeconds', 'deviceCodeMinutes', 'probePickupSeconds', 'probeResultSeconds',
                     'loginMaxAttempts', 'loginBackoffSeconds', 'loginBackoffMaxSeconds',
                     'webSessionDays', 'webLoginSeconds', 'magicLinkHours']) checkInt('web.' + k, s[k], 1);
    if (isInt(s.agentOfflineAfterSeconds, 1) && cfg.shared && isInt(cfg.shared.longPollSeconds, 1)
        && s.agentOfflineAfterSeconds < cfg.shared.longPollSeconds + 5) {
      err('"web.agentOfflineAfterSeconds" must be ≥ shared.longPollSeconds + 5 (' + (cfg.shared.longPollSeconds + 5) + ')');
    }
    if (isInt(s.loginBackoffMaxSeconds, 1) && isInt(s.loginBackoffSeconds, 1) && s.loginBackoffMaxSeconds < s.loginBackoffSeconds) {
      err('"web.loginBackoffMaxSeconds" must be ≥ "web.loginBackoffSeconds"');
    }
    if (s.docRoot && s.dataPath && (s.docRoot === s.dataPath || s.dataPath.startsWith(s.docRoot + '/') || s.docRoot.startsWith(s.dataPath + '/'))) {
      err('"web.docRoot" and "web.dataPath" must not be inside each other');
    }
    if (s.backgroundImage !== undefined) checkBackground('web.backgroundImage', s.backgroundImage);
    const e = s.errorPages;
    if (!isObj(e)) err('"web.errorPages" must be an object with "path" and "page"');
    else {
      for (const k of Object.keys(e)) if (k !== 'path' && k !== 'page') err('unknown key "web.errorPages.' + k + '"');
      checkPath('web.errorPages.path', e.path);
      if (typeof e.path === 'string' && !/\/[A-Za-z0-9._-]+$/.test(e.path)) {
        err('"web.errorPages.path" must end in a plain folder name (it becomes the link name in the docroot)');
      }
      if (typeof e.page !== 'string' || placeholder(e.page) || !/^[A-Za-z0-9_-]+(\/[A-Za-z0-9_-]+)*$/.test(e.page)) {
        err('"web.errorPages.page" must be a sub path of web.errorPages.path without leading or trailing slash (e.g. "out-of-service")');
      }
    }
    const a = s.apns;
    if (!isObj(a)) err('"web.apns" must be an object');
    else {
      if (typeof a.teamID !== 'string' || !/^[A-Z0-9]{10}$/.test(a.teamID)) err('"web.apns.teamID" must be the 10-character Team ID');
      if (typeof a.keyID !== 'string' || !/^[A-Z0-9]{10}$/.test(a.keyID)) err('"web.apns.keyID" must be the 10-character Key ID');
      if (typeof a.topic !== 'string' || !/^[A-Za-z0-9.-]+$/.test(a.topic)) err('"web.apns.topic" must be the bundle id of the iOS app');
      if (typeof a.keyFile !== 'string' || !/^[A-Za-z0-9_.-]+\.p8$/.test(a.keyFile) || placeholder(a.keyFile)) err('"web.apns.keyFile" must be the file name of the .p8 key in Config/');
    }
    if (!isObj(s.phpIni)) err('"web.phpIni" must be an object');
    else {
      for (const [k, v] of Object.entries(s.phpIni)) {
        if (!/^[A-Za-z0-9_.]+$/.test(k)) err('web.phpIni: invalid name "' + k + '"');
        if (typeof v !== 'string' || /[\r\n"]/.test(v)) err('web.phpIni: the value of "' + k + '" must be one line of text without "');
      }
      const met = Number(s.phpIni.max_execution_time);
      if (s.phpIni.max_execution_time !== undefined && met > 0 && cfg.shared && met <= cfg.shared.longPollSeconds + 5) {
        err('web.phpIni: "max_execution_time" must be well above shared.longPollSeconds');
      }
    }
  },
};
const KNOWN = { shared: ['baseURL', 'longPollSeconds'], mac: ['toolUpdateCheckHours'], ios: [],
  web: ['docRoot', 'dataPath', 'adminPasswordHash', 'agentOfflineAfterSeconds', 'deviceCodeMinutes', 'probePickupSeconds',
        'probeResultSeconds', 'loginMaxAttempts', 'loginBackoffSeconds', 'loginBackoffMaxSeconds', 'webSessionDays', 'webLoginSeconds',
        'magicLinkHours', 'backgroundImage', 'errorPages', 'apns', 'phpIni'],
  test: ['php'] };

function load(file, sections, withShared = true) {
  const text = readText(file);
  if (text === null) fail(file, 'missing – copy Config/Config.sample.json to Config/Config.json and fill it in');
  let cfg;
  try { cfg = JSON.parse(text); } catch (e) { fail(file, 'not valid JSON: ' + e.message); }
  if (!isObj(cfg)) fail(file, 'the top level must be a JSON object');
  for (const k of Object.keys(cfg)) if (!(k in KNOWN)) err('unknown section "' + k + '"');
  for (const sec of (withShared ? ['shared'] : []).concat(sections)) {
    if (!isObj(cfg[sec])) { err('section "' + sec + '" is missing'); continue; }
    for (const k of Object.keys(cfg[sec])) if (!KNOWN[sec].includes(k)) err('unknown key "' + sec + '.' + k + '"');
    SECTIONS[sec](cfg[sec], cfg);
  }
  if (errors.length) {
    for (const e of errors) stderr(file + ': error: ' + e);
    $.exit(1);
  }
  return cfg;
}

function run(argv) {
  const mode = argv[0];
  const file = argv[1];
  if (mode === 'check') {
    load(file, argv.slice(2));
    return '';
  }
  if (mode === 'plist') {
    const target = argv[2], out = argv[3];
    if (target !== 'mac' && target !== 'ios') fail(file, 'plist target must be mac or ios');
    let values;
    if (target === 'mac') {
      // The Mac app needs no server values (the relay URL is a setting), so it also builds without Config.json.
      values = readText(file) === null ? { toolUpdateCheckHours: 24 } : load(file, ['mac'], false).mac;
    } else {
      const cfg = load(file, [target]);
      values = Object.assign({}, cfg.shared, cfg[target]);
    }
    const dict = $.NSMutableDictionary.dictionary;
    for (const [k, v] of Object.entries(values)) dict.setObjectForKey($(v), $(k));
    const dir = $(out).stringByDeletingLastPathComponent;
    $.NSFileManager.defaultManager.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(dir, true, $(), null);
    if (!dict.writeToFileAtomically(out, true)) fail(out, 'cannot write file');
    return '';
  }
  if (mode === 'web') {
    const pkg = argv[2], buildNumber = argv[3];
    const cfg = load(file, ['web']);
    const server = Object.assign({}, cfg.shared, cfg.web);
    server.buildNumber = buildNumber;
    writeText(pkg + '/server/config.json', JSON.stringify(server, null, 2) + '\n');
    // The background goes into a small style sheet of its own (CSP: no inline styles).
    const bg = cfg.web.backgroundImage || '';
    writeText(pkg + '/app/theme.css', '/* Video Loader – generated by build.sh from web.backgroundImage in Config.json */\n'
      + (bg ? ':root { --bg-image: url("' + bg + '"); }\n' : ''));
    return '';
  }
  if (mode === 'background') {
    const cfg = load(file, ['web']);
    return cfg.web.backgroundImage || '';
  }
  if (mode === 'keyfile') {
    const cfg = load(file, ['web']);
    return cfg.web.apns.keyFile;
  }
  if (mode === 'testphp') {
    const text = readText(file);
    try { const c = JSON.parse(text); return (c.test && c.test.php) || ''; } catch (e) { return ''; }
  }
  fail(file, 'unknown mode ' + mode);
}
