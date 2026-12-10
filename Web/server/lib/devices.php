<?php
// Video Loader relay – iPhones: 6-digit codes from the Server-Mac, device tokens, APNs tokens, revocation.
// Device tokens belong to the relay, not to a Mac: a new Server-Mac leaves them valid.
declare(strict_types=1);

namespace VideoLoader;

const CODE_MAX_FAILURES = 5;

function code_hash(string $code): string
{
    return hash_hmac('sha256', $code, (string) meta('instance_id'));
}

/** POST /api/agent/device-codes: a new code, valid deviceCodeMinutes, once, at most 5 failures. */
function api_agent_device_code(): never
{
    require_agent();
    $now = now_ms();
    $code = sprintf('%06d', random_int(0, 999999));
    $expires = $now + (int) cfg('deviceCodeMinutes') * 60000;
    tx(function () use ($code, $now, $expires) {
        // Only the newest code is valid.
        q('UPDATE device_codes SET used_ms = ? WHERE used_ms IS NULL', [$now]);
        q('INSERT INTO device_codes(code_hash, created_ms, expires_ms) VALUES (?, ?, ?)', [code_hash($code), $now, $expires]);
    });
    json_out(['code' => $code, 'expiresAt' => $expires]);
}

/** POST /api/devices/claim {code, deviceId, name} → device token. */
function api_device_claim(): never
{
    $b = body();
    $code = str_field($b, 'code', 20);
    $deviceId = str_field($b, 'deviceId', 100);
    $name = mb_substr(trim((string) str_field($b, 'name', 200)), 0, 80);
    $key = ip_key(client_ip(), 'code:');
    throttle_check($key);
    $now = now_ms();
    $digits = preg_replace('/\D/', '', $code) ?? '';
    $row = strlen($digits) === 6 ? q1('SELECT * FROM device_codes WHERE code_hash = ?', [code_hash($digits)]) : null;
    $valid = $row && $row['used_ms'] === null && (int) $row['expires_ms'] > $now && (int) $row['failures'] < CODE_MAX_FAILURES;
    if (!$valid) {
        tx(function () use ($now) {
            // A wrong attempt counts against the open code (max. 5, then it is void).
            q('UPDATE device_codes SET failures = failures + 1 WHERE used_ms IS NULL AND expires_ms > ?', [$now]);
            q('UPDATE device_codes SET used_ms = ? WHERE used_ms IS NULL AND failures >= ?', [$now, CODE_MAX_FAILURES]);
        });
        $wait = throttle_fail($key);
        $expired = $row && ((int) $row['expires_ms'] <= $now || $row['used_ms'] !== null);
        fail(401, $expired ? 'code_expired' : 'wrong_code', $wait > 0 ? ['retry_after' => $wait] : []);
    }
    $token = random_token();
    $id = random_id();
    tx(function () use ($row, $now, $token, $id, $deviceId, $name, $key) {
        q('UPDATE device_codes SET used_ms = ? WHERE code_hash = ?', [$now, $row['code_hash']]);
        // Setting up the same iPhone again replaces its old entry.
        q('UPDATE devices SET revoked_ms = ? WHERE device_id = ? AND revoked_ms IS NULL', [$now, $deviceId]);
        q("INSERT INTO devices(id, token_hash, device_id, name, created_ms, last_seen_ms, kind, via, ip) VALUES (?, ?, ?, ?, ?, ?, 'app', 'code', ?)",
            [$id, token_hash($token), $deviceId, $name === '' ? 'iPhone' : $name, $now, $now, client_ip()]);
        throttle_clear($key);
    });
    $a = active_agent();
    json_out(['token' => $token, 'serverMac' => $a ? $a['mac_name'] : null]);
}

/** POST /api/devices/apns {token, env}: APNs token and environment (sandbox / production). */
function api_device_apns(): never
{
    $d = require_device();
    $b = body();
    $token = str_field($b, 'token', 400);
    $env = str_field($b, 'env', 20);
    if (!preg_match('/^[0-9a-fA-F]{32,200}$/', $token) || !in_array($env, ['sandbox', 'production'], true)) {
        fail(400, 'bad_apns');
    }
    tx(fn () => q('UPDATE devices SET apns_token = ?, apns_env = ? WHERE id = ?', [strtolower($token), $env, $d['id']]));
    json_out(['ok' => true]);
}

/** POST /api/devices/me {name}: the device name from the iOS settings. */
function api_device_rename(): never
{
    $d = require_device();
    $name = mb_substr(trim((string) str_field(body(), 'name', 200)), 0, 80);
    if ($name !== '') {
        tx(fn () => q('UPDATE devices SET name = ? WHERE id = ?', [$name, $d['id']]));
    }
    json_out(['ok' => true]);
}

/**
 * GET /api/agent/devices: list with APNs token and environment (also for the Mac's push fallback).
 * kind: app (iPhone) | web (browser); via: code | qr | magic.
 */
function api_agent_devices(): never
{
    require_agent();
    $now = now_ms();
    $rows = qall('SELECT * FROM devices WHERE revoked_ms IS NULL AND (expires_ms IS NULL OR expires_ms > ?) ORDER BY created_ms', [$now]);
    $names = [];
    foreach (qall('SELECT id, name FROM devices') as $r) {
        $names[$r['id']] = $r['name'];
    }
    $links = qall('SELECT * FROM magic_links WHERE used_ms IS NULL AND revoked_ms IS NULL AND expires_ms > ? ORDER BY created_ms DESC', [$now]);
    json_out([
        'devices' => array_map(fn ($d) => [
            'id' => $d['id'], 'name' => $d['name'], 'createdAt' => (int) $d['created_ms'], 'lastSeen' => (int) $d['last_seen_ms'],
            'apnsToken' => $d['apns_token'], 'apnsEnv' => $d['apns_env'], 'kind' => $d['kind'], 'via' => $d['via'], 'ip' => $d['ip'],
            'approvedBy' => $d['approved_by'] !== null ? ($names[$d['approved_by']] ?? null) : null,
        ], $rows),
        // Open magic links, as in the web app's session overview.
        'links' => array_map(fn ($l) => [
            'id' => $l['id'], 'created' => (int) $l['created_ms'], 'expiresAt' => (int) $l['expires_ms'],
            'createdBy' => $names[$l['created_by']] ?? null,
        ], $links),
    ]);
}

function api_agent_device_revoke(string $id): never
{
    require_agent();
    tx(fn () => q('UPDATE devices SET revoked_ms = ? WHERE id = ? AND revoked_ms IS NULL', [now_ms(), $id]));
    json_out(['ok' => true]);
}

/** POST /api/agent/magic/<id>/revoke: the Server-Mac withdraws an open magic link. */
function api_agent_magic_revoke(string $id): never
{
    require_agent();
    tx(fn () => q('UPDATE magic_links SET revoked_ms = ? WHERE id = ? AND used_ms IS NULL AND revoked_ms IS NULL', [now_ms(), $id]));
    json_out(['ok' => true]);
}
