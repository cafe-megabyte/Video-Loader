<?php
// Video Loader relay – the Server-Mac's snapshot (always complete, with a version) and the iPhone's long poll on it.
declare(strict_types=1);

namespace VideoLoader;

function api_agent_state(): never
{
    $a = require_agent();
    $b = body();
    $version = $b['version'] ?? null;
    // Decoded as objects so that empty JSON objects stay {} when passed through (PHP arrays would become []).
    $snapshot = json_decode(raw_body(), false)->snapshot ?? null;
    if (!is_int($version) || !is_object($snapshot)) {
        fail(400, 'bad_state');
    }
    $json = json_encode($snapshot, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    if ($json === false || strlen($json) > 8 * MAX_PAYLOAD) {
        fail(413, 'payload_too_large');
    }
    tx(fn () => q('UPDATE state SET agent_id = ?, version = ?, snapshot = ?, updated_ms = ? WHERE id = 1',
        [(int) $a['id'], $version, $json, now_ms()]));
    json_out(['ok' => true]);
}

/**
 * GET /api/state?since=<version>&wait=<s>: answers as soon as the version differs from `since`
 * (or after the wait with snapshot null). Always includes the Server-Mac's name and online state.
 */
function api_state(): never
{
    $d = require_device();
    $since = isset($_GET['since']) ? (int) $_GET['since'] : -1;
    $wait = max(0, min((int) ($_GET['wait'] ?? 0), (int) cfg('longPollSeconds')));
    $startOnline = agent_online(active_agent());
    $r = long_poll($wait, function () use ($since, $startOnline, $d) {
        // A session ended elsewhere (session list, Server-Mac) answers at once, not after the wait.
        if (qval('SELECT revoked_ms FROM devices WHERE id = ?', [$d['id']]) !== null) {
            if ($d['kind'] === 'web') {
                clear_web_cookie();
            }
            fail(401, 'device_revoked');
        }
        $s = q1('SELECT * FROM state WHERE id = 1');
        $a = active_agent();
        $version = (int) ($s['version'] ?? 0);
        $sameAgent = $a !== null && (int) ($s['agent_id'] ?? 0) === (int) $a['id'];
        if ($version !== $since || agent_online($a) !== $startOnline) {
            return [
                'v' => PROTOCOL_VERSION,
                'version' => $version,
                'snapshot' => $sameAgent && $s['snapshot'] !== null ? json_decode((string) $s['snapshot'], false) : null,
                'agent' => agent_info($a),
            ];
        }
        return null;
    });
    if ($r === null) {
        $a = active_agent();
        $r = ['v' => PROTOCOL_VERSION, 'version' => $since, 'snapshot' => null, 'unchanged' => true, 'agent' => agent_info($a)];
    }
    json_out($r);
}
