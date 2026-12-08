<?php
// Video Loader relay – admin password (pairing only), throttling per IP (/64), agent and device tokens.
declare(strict_types=1);

namespace VideoLoader;

/** IPv4 per address, IPv6 per /64. */
function ip_key(string $ip, string $prefix = ''): string
{
    if (str_contains($ip, ':')) {
        $bin = @inet_pton($ip);
        if ($bin !== false && strlen($bin) === 16) {
            return $prefix . 'v6:' . bin2hex(substr($bin, 0, 8));
        }
    }
    return $prefix . 'v4:' . $ip;
}

function verify_password(string $password): bool
{
    $parts = explode('$', (string) cfg('adminPasswordHash'));
    if (count($parts) !== 4 || $parts[0] !== 'pbkdf2-sha256') {
        return false;
    }
    $iter = (int) $parts[1];
    $salt = base64_decode($parts[2], true);
    $hash = base64_decode($parts[3], true);
    if ($iter < 1 || $salt === false || $hash === false) {
        return false;
    }
    // One check at a time (a queue instead of a global lockout).
    $lock = @fopen(data_path('login.lock'), 'c');
    if ($lock) {
        flock($lock, LOCK_EX);
    }
    try {
        // Same Unicode form as hash-password.swift (NFC), if the intl extension is there.
        $pw = function_exists('normalizer_normalize') ? ((string) normalizer_normalize($password, \Normalizer::FORM_C) ?: $password) : $password;
        $got = hash_pbkdf2('sha256', $pw, $salt, $iter, 32, true);
    } finally {
        if ($lock) {
            flock($lock, LOCK_UN);
            fclose($lock);
        }
    }
    return hash_equals($hash, $got);
}

/** Throttle: after loginMaxAttempts failures a wait of loginBackoffSeconds, doubling up to loginBackoffMaxSeconds. */
function throttle_check(string $key): void
{
    $row = q1('SELECT * FROM login_attempts WHERE ip_key = ?', [$key]);
    $now = now_ms();
    if ($row && (int) $row['next_ms'] > $now) {
        fail(429, 'login_wait', ['retry_after' => (int) ceil(((int) $row['next_ms'] - $now) / 1000)]);
    }
}

function throttle_fail(string $key): int
{
    $row = q1('SELECT * FROM login_attempts WHERE ip_key = ?', [$key]);
    $failures = ($row ? (int) $row['failures'] : 0) + 1;
    $max = (int) cfg('loginMaxAttempts');
    $wait = 0;
    if ($failures >= $max) {
        $wait = min((int) cfg('loginBackoffMaxSeconds'), (int) cfg('loginBackoffSeconds') * (2 ** min(20, $failures - $max)));
    }
    $now = now_ms();
    tx(fn () => q('INSERT INTO login_attempts(ip_key, failures, next_ms, last_ms) VALUES (?, ?, ?, ?)
            ON CONFLICT(ip_key) DO UPDATE SET failures = excluded.failures, next_ms = excluded.next_ms, last_ms = excluded.last_ms',
        [$key, $failures, $now + $wait * 1000, $now]));
    return $wait;
}

function throttle_clear(string $key): void
{
    q('DELETE FROM login_attempts WHERE ip_key = ?', [$key]);
}

function bearer(): ?string
{
    $auth = header_value('Authorization');
    if ($auth !== null && preg_match('/^Bearer ([A-Za-z0-9_-]{20,128})$/', $auth, $m)) {
        return $m[1];
    }
    return null;
}

function token_hash(string $token): string
{
    return hash('sha256', $token);
}

/**
 * The agent token of the active Server-Mac. A token that was replaced answers 401 agent_replaced with the successor,
 * an unpaired one 401 agent_unpaired. Every agent call sets "last seen".
 */
function require_agent(): array
{
    if (App::$agent) {
        return App::$agent;
    }
    $t = bearer();
    if ($t === null) {
        fail(401, 'unauthorized');
    }
    $a = q1('SELECT * FROM agents WHERE token_hash = ?', [token_hash($t)]);
    if (!$a) {
        fail(401, 'agent_unpaired');
    }
    if ($a['status'] === 'replaced') {
        fail(401, 'agent_replaced', ['by' => ['name' => $a['successor_name'], 'at' => (int) $a['successor_ms']]]);
    }
    if ($a['status'] !== 'active') {
        fail(401, 'agent_unpaired');
    }
    $now = now_ms();
    if ($now - (int) $a['last_seen_ms'] > 1000) {
        tx(fn () => q('UPDATE agents SET last_seen_ms = ? WHERE id = ?', [$now, (int) $a['id']]));
        $a['last_seen_ms'] = $now;
    }
    return App::$agent = $a;
}

function active_agent(): ?array
{
    return q1("SELECT * FROM agents WHERE status = 'active'");
}

function agent_online(?array $a): bool
{
    return $a !== null && now_ms() - (int) $a['last_seen_ms'] <= (int) cfg('agentOfflineAfterSeconds') * 1000;
}

/**
 * The calling device: an iPhone (bearer token) or a browser (session cookie, kind 'web').
 * Browsers must also send the header X-VideoLoader: 1 and, if they send an Origin, our own (CSRF); their session
 * is extended on use. A revoked or expired device answers 401 device_revoked.
 */
function require_device(): array
{
    if (App::$device) {
        return App::$device;
    }
    $t = bearer();
    $viaCookie = false;
    if ($t === null) {
        $t = $_COOKIE[WEB_COOKIE] ?? null;
        if (!is_string($t) || !preg_match('/^[A-Za-z0-9_-]{20,128}$/', $t)) {
            fail(401, 'unauthorized');
        }
        $viaCookie = true;
        check_web_request();
    }
    $d = q1('SELECT * FROM devices WHERE token_hash = ?', [token_hash($t)]);
    $now = now_ms();
    if (!$d || $d['revoked_ms'] !== null || ($d['kind'] === 'web') !== $viaCookie
        || ($d['expires_ms'] !== null && (int) $d['expires_ms'] < $now)) {
        if ($viaCookie) {
            clear_web_cookie();
        }
        fail(401, 'device_revoked');
    }
    if ($now - (int) $d['last_seen_ms'] > 5000) {
        $expires = $viaCookie ? $now + (int) cfg('webSessionDays') * 86400000 : null;
        tx(fn () => q('UPDATE devices SET last_seen_ms = ?, ip = ?, expires_ms = COALESCE(?, expires_ms) WHERE id = ?',
            [$now, client_ip(), $expires, $d['id']]));
        if ($viaCookie && $now - (int) $d['last_seen_ms'] > 3600000) {
            set_web_cookie($t, $expires); // at most hourly a fresh cookie with the new expiry
        }
    }
    return App::$device = $d;
}

// MARK: - Pairing the Server-Mac with the admin password

function api_pair_claim(): never
{
    $b = body();
    $password = str_field($b, 'password', 1024);
    $macId = str_field($b, 'macId', 100);
    $macName = mb_substr((string) str_field($b, 'macName', 200), 0, 80);
    $key = ip_key(client_ip());
    throttle_check($key);
    if (!verify_password($password)) {
        $wait = throttle_fail($key);
        fail(401, 'wrong_password', $wait > 0 ? ['retry_after' => $wait] : []);
    }
    $token = random_token();
    $now = now_ms();
    $replaced = tx(function () use ($key, $token, $macId, $macName, $now) {
        throttle_clear($key);
        $old = active_agent();
        if ($old) {
            // The token of the previous Server-Mac ends in the same step.
            q("UPDATE agents SET status = 'replaced', successor_name = ?, successor_ms = ? WHERE id = ?", [$macName, $now, (int) $old['id']]);
        }
        q("INSERT INTO agents(token_hash, mac_id, mac_name, paired_ms, last_seen_ms, status) VALUES (?, ?, ?, ?, ?, 'active')",
            [token_hash($token), $macId, $macName, $now, $now]);
        $id = (int) db()->lastInsertId();
        // Open commands are dropped ("Server-Mac gewechselt"), the snapshot is emptied until the new Mac sends one.
        q("UPDATE commands SET status = 'dropped', result = ?, done_ms = ? WHERE status IN ('queued', 'picked')",
            [json_encode(['ok' => false, 'error' => 'Server-Mac gewechselt']), $now]);
        q('UPDATE state SET agent_id = ?, version = 0, snapshot = NULL, updated_ms = ? WHERE id = 1', [$id, $now]);
        return $old;
    });
    $apns = cfg('apns');
    $p8 = @file_get_contents(data_path((string) $apns['keyFile']));
    json_out([
        'v' => PROTOCOL_VERSION,
        'token' => $token,
        'pairedAt' => $now,
        'replaced' => $replaced ? ['name' => $replaced['mac_name'], 'at' => (int) $replaced['paired_ms']] : null,
        'apns' => $p8 === false ? null : [
            'key' => $p8, 'keyID' => $apns['keyID'], 'teamID' => $apns['teamID'], 'topic' => $apns['topic'],
        ],
    ]);
}

function api_agent_unpair(): never
{
    $a = require_agent();
    $now = now_ms();
    tx(function () use ($a, $now) {
        q("UPDATE agents SET status = 'unpaired' WHERE id = ?", [(int) $a['id']]);
        q("UPDATE commands SET status = 'dropped', done_ms = ? WHERE status IN ('queued', 'picked')", [$now]);
        q('UPDATE state SET agent_id = NULL, version = 0, snapshot = NULL, updated_ms = ? WHERE id = 1', [$now]);
    });
    json_out(['ok' => true]);
}
