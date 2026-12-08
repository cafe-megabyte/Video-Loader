<?php
// Video Loader relay – web app sessions: a browser is a device with kind 'web' whose token
// lives in an HttpOnly cookie. It gets in by a QR login that a device approves (Ja/Nein in the app) or by a
// single-use magic link. Any device can list and end sessions; logging out also clears the browser.
declare(strict_types=1);

namespace VideoLoader;

const WEB_COOKIE = 'vl_session';
/** QR logins per IP within 10 minutes (the endpoint needs no login). */
const WEB_LOGIN_MAX_PER_IP = 30;

function base_origin(): string
{
    $u = parse_url((string) cfg('baseURL'));
    $port = isset($u['port']) ? ':' . $u['port'] : '';
    return strtolower(($u['scheme'] ?? 'https') . '://' . ($u['host'] ?? '')) . $port;
}

/** CSRF protection for every browser call: our own header, and our own origin when the browser sends one. */
function check_web_request(): void
{
    if (header_value('X-VideoLoader') !== '1') {
        fail(403, 'missing_header');
    }
    $origin = header_value('Origin');
    if ($origin !== null && strtolower(rtrim($origin, '/')) !== base_origin()) {
        fail(403, 'bad_origin');
    }
}

function set_web_cookie(string $token, int $expiresMs): void
{
    setcookie(WEB_COOKIE, $token, [
        'expires' => (int) floor($expiresMs / 1000),
        'path' => '/',
        'secure' => str_starts_with((string) cfg('baseURL'), 'https://'),
        'httponly' => true,
        'samesite' => 'Strict',
    ]);
}

function clear_web_cookie(): void
{
    setcookie(WEB_COOKIE, '', ['expires' => 1, 'path' => '/', 'secure' => str_starts_with((string) cfg('baseURL'), 'https://'),
        'httponly' => true, 'samesite' => 'Strict']);
}

/**
 * Logging out empties this origin in the browser: cache and storage by header. Not "cookies": that directive
 * covers the whole registrable domain (the parent domain with all its subdomains) and would log out of other sites;
 * our cookie goes by name, other cookies of this host are deleted by the web app.
 */
function clear_site(): void
{
    clear_web_cookie();
    header('Clear-Site-Data: "cache", "storage"');
}

function client_name(array $b): string
{
    $name = trim((string) ($b['name'] ?? ''));
    $name = preg_replace('/[\x00-\x1F\x7F]/u', '', $name) ?? '';
    return mb_substr($name === '' ? 'Browser' : $name, 0, 80);
}

/** A new browser session (inside the caller's transaction); sets the cookie. */
function create_web_device(string $name, string $via, ?string $approvedBy): string
{
    $token = random_token();
    $id = random_id();
    $now = now_ms();
    $expires = $now + (int) cfg('webSessionDays') * 86400000;
    q("INSERT INTO devices(id, token_hash, device_id, name, created_ms, last_seen_ms, kind, via, approved_by, ip, expires_ms)
        VALUES (?, ?, ?, ?, ?, ?, 'web', ?, ?, ?, ?)",
        [$id, token_hash($token), 'web-' . $id, $name, $now, $now, $via, $approvedBy, client_ip(), $expires]);
    set_web_cookie($token, $expires);
    return $id;
}

// MARK: - QR login (browser side, no session yet)

/** POST /api/web/login {name} → {code, secret, expiresAt, link}. The QR code carries only `link`. */
function api_web_login_start(): never
{
    check_web_request();
    $b = body();
    $now = now_ms();
    $ip = client_ip();
    $recent = (int) qval('SELECT COUNT(*) FROM web_logins WHERE ip = ? AND created_ms > ?', [$ip, $now - 600000]);
    if ($recent >= WEB_LOGIN_MAX_PER_IP) {
        fail(429, 'login_wait', ['retry_after' => 60]);
    }
    $code = b64url(random_bytes(16));
    $secret = random_token();
    $expires = $now + (int) cfg('webLoginSeconds') * 1000;
    $ua = mb_substr((string) (header_value('User-Agent') ?? ''), 0, 300);
    tx(fn () => q("INSERT INTO web_logins(id, secret_hash, name, ip, user_agent, created_ms, expires_ms, status) VALUES (?, ?, ?, ?, ?, ?, ?, 'pending')",
        [$code, token_hash($secret), client_name($b), $ip, $ua, $now, $expires]));
    json_out(['code' => $code, 'secret' => $secret, 'expiresAt' => $expires, 'link' => 'videoloader://web-login?c=' . $code]);
}

/**
 * POST /api/web/login/poll?wait=<s> {code, secret} → {status: pending | ok | denied | expired}.
 * "ok" sets the session cookie; only the browser that started the login knows the secret.
 */
function api_web_login_poll(): never
{
    check_web_request();
    $b = body();
    $code = str_field($b, 'code', 64);
    $secret = str_field($b, 'secret', 200);
    $wait = max(0, min((int) ($_GET['wait'] ?? 0), (int) cfg('longPollSeconds')));
    $row = q1('SELECT * FROM web_logins WHERE id = ?', [$code]);
    if (!$row || !hash_equals((string) $row['secret_hash'], token_hash($secret))) {
        fail(404, 'unknown_login');
    }
    $status = long_poll($wait, function () use ($code) {
        $r = q1('SELECT status, expires_ms FROM web_logins WHERE id = ?', [$code]);
        if (!$r) {
            return 'expired';
        }
        if ($r['status'] === 'pending') {
            return (int) $r['expires_ms'] < now_ms() ? 'expired' : null;
        }
        return $r['status'];
    }) ?? 'pending';
    if ($status === 'approved') {
        $id = tx(function () use ($code, $row) {
            if (q("UPDATE web_logins SET status = 'claimed' WHERE id = ? AND status = 'approved'", [$code])->rowCount() !== 1) {
                return null;
            }
            $by = (string) qval('SELECT answered_by FROM web_logins WHERE id = ?', [$code]);
            return create_web_device((string) $row['name'], 'qr', $by === '' ? null : $by);
        });
        json_out($id === null ? ['status' => 'expired'] : ['status' => 'ok']);
    }
    json_out(['status' => $status === 'claimed' ? 'expired' : $status]);
}

// MARK: - QR login (approving device)

function open_login(string $code): array
{
    $r = q1('SELECT * FROM web_logins WHERE id = ?', [$code]);
    if (!$r) {
        fail(404, 'unknown_login');
    }
    if ($r['status'] !== 'pending') {
        fail(409, 'login_answered');
    }
    if ((int) $r['expires_ms'] < now_ms()) {
        fail(410, 'login_expired');
    }
    return $r;
}

/** GET /api/web/login/<code>: what the app shows in its Ja/Nein question. */
function api_web_login_info(string $code): never
{
    require_device();
    $r = open_login($code);
    json_out(['name' => $r['name'], 'ip' => $r['ip'], 'userAgent' => $r['user_agent'], 'created' => (int) $r['created_ms'],
        'expiresAt' => (int) $r['expires_ms']]);
}

/** POST /api/web/login/<code>/answer {approve} */
function api_web_login_answer(string $code): never
{
    $d = require_device();
    $approve = (bool) (body()['approve'] ?? false);
    tx(function () use ($code, $approve, $d) {
        open_login($code);
        q("UPDATE web_logins SET status = ?, answered_by = ?, answered_ms = ? WHERE id = ? AND status = 'pending'",
            [$approve ? 'approved' : 'denied', $d['id'], now_ms(), $code]);
    });
    json_out(['ok' => true]);
}

// MARK: - Magic links

/** POST /api/web/magic → {id, url, expiresAt}: a single-use login link to send to someone. */
function api_web_magic_create(): never
{
    $d = require_device();
    $token = random_token();
    $id = random_id();
    $now = now_ms();
    $expires = $now + (int) cfg('magicLinkHours') * 3600000;
    tx(fn () => q('INSERT INTO magic_links(id, token_hash, created_by, created_ms, expires_ms) VALUES (?, ?, ?, ?, ?)',
        [$id, token_hash($token), $d['id'], $now, $expires]));
    // In the fragment: never sent to the server or logged; link previews (messengers) do not run the app's script,
    // so they cannot use up the link.
    json_out(['id' => $id, 'url' => rtrim((string) cfg('baseURL'), '/') . '/#magic=' . $token, 'expiresAt' => $expires]);
}

/** POST /api/web/magic/redeem {token, name}: logs this browser in, once. Throttled like the codes. */
function api_web_magic_redeem(): never
{
    check_web_request();
    $b = body();
    $token = str_field($b, 'token', 200);
    $key = ip_key(client_ip(), 'magic:');
    throttle_check($key);
    $now = now_ms();
    $ok = tx(function () use ($token, $now, $b, $key) {
        $link = q1('SELECT * FROM magic_links WHERE token_hash = ? AND used_ms IS NULL AND revoked_ms IS NULL AND expires_ms > ?',
            [token_hash($token), $now]);
        if (!$link) {
            return false;
        }
        $id = create_web_device(client_name($b), 'magic', (string) $link['created_by']);
        q('UPDATE magic_links SET used_ms = ?, used_by = ? WHERE id = ?', [$now, $id, $link['id']]);
        throttle_clear($key);
        return true;
    });
    if (!$ok) {
        $wait = throttle_fail($key);
        fail(401, 'link_invalid', $wait > 0 ? ['retry_after' => $wait] : []);
    }
    json_out(['ok' => true]);
}

function api_web_magic_revoke(string $id): never
{
    require_device();
    tx(fn () => q('UPDATE magic_links SET revoked_ms = ? WHERE id = ? AND used_ms IS NULL AND revoked_ms IS NULL', [now_ms(), $id]));
    json_out(['ok' => true]);
}

// MARK: - Sessions

/** GET /api/web/me: who am I (the web app's start check). */
function api_web_me(): never
{
    $d = require_device();
    json_out(['id' => $d['id'], 'name' => $d['name'], 'kind' => $d['kind'], 'via' => $d['via']]);
}

/** GET /api/web/sessions: all active devices (iPhones and browsers) and the open magic links. */
function api_web_sessions(): never
{
    $me = require_device();
    $now = now_ms();
    $rows = qall('SELECT * FROM devices WHERE revoked_ms IS NULL AND (expires_ms IS NULL OR expires_ms > ?) ORDER BY last_seen_ms DESC', [$now]);
    $names = [];
    foreach (qall('SELECT id, name FROM devices') as $r) {
        $names[$r['id']] = $r['name'];
    }
    $links = qall('SELECT * FROM magic_links WHERE used_ms IS NULL AND revoked_ms IS NULL AND expires_ms > ? ORDER BY created_ms DESC', [$now]);
    json_out([
        'sessions' => array_map(fn ($d) => [
            'id' => $d['id'], 'kind' => $d['kind'], 'name' => $d['name'], 'via' => $d['via'], 'ip' => $d['ip'],
            'created' => (int) $d['created_ms'], 'lastSeen' => (int) $d['last_seen_ms'],
            'approvedBy' => $d['approved_by'] !== null ? ($names[$d['approved_by']] ?? null) : null,
            'current' => $d['id'] === $me['id'],
        ], $rows),
        'links' => array_map(fn ($l) => [
            'id' => $l['id'], 'created' => (int) $l['created_ms'], 'expiresAt' => (int) $l['expires_ms'],
            'createdBy' => $names[$l['created_by']] ?? null,
        ], $links),
    ]);
}

/** POST /api/devices/<id>/revoke: ends any session (iPhone or browser). Ending one's own browser session logs out. */
function api_device_revoke(string $id): never
{
    $me = require_device();
    tx(fn () => q('UPDATE devices SET revoked_ms = ? WHERE id = ? AND revoked_ms IS NULL', [now_ms(), $id]));
    $self = $id === $me['id'];
    if ($self && $me['kind'] === 'web') {
        clear_site();
    }
    json_out(['ok' => true, 'self' => $self]);
}

/** POST /api/web/logout: ends this browser's session and empties the browser (cache, storage, our cookie). */
function api_web_logout(): never
{
    check_web_request();
    $t = $_COOKIE[WEB_COOKIE] ?? null;
    if (is_string($t) && $t !== '') {
        tx(fn () => q("UPDATE devices SET revoked_ms = ? WHERE token_hash = ? AND kind = 'web' AND revoked_ms IS NULL",
            [now_ms(), token_hash($t)]));
    }
    clear_site();
    json_out(['ok' => true]);
}
