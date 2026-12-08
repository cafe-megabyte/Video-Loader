<?php
// Video Loader relay – commands from the iPhone to the Server-Mac (probe/start/cancel/retry/clear) and the
// Server-Mac's long poll for them.
declare(strict_types=1);

namespace VideoLoader;

const MAX_PAYLOAD = 1048576;

/** Probe, jobs and retry answer 503 agent_offline at once when no Server-Mac is paired or it was not seen lately. */
function require_agent_online(): array
{
    $a = active_agent();
    if (!agent_online($a)) {
        fail(503, 'agent_offline', ['agent' => agent_info($a)]);
    }
    return $a;
}

function agent_info(?array $a): ?array
{
    if (!$a) {
        return null;
    }
    return ['name' => $a['mac_name'], 'online' => agent_online($a), 'lastSeen' => (int) $a['last_seen_ms']];
}

/** Stores a command for the active Server-Mac; returns its id. */
function enqueue(string $kind, array $payload, array $device): string
{
    $a = require_agent_online();
    $payload['v'] = PROTOCOL_VERSION;
    $payload['kind'] = $kind;
    $json = json_encode($payload, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    if ($json === false || strlen($json) > MAX_PAYLOAD) {
        fail(413, 'payload_too_large');
    }
    $id = random_id();
    tx(fn () => q("INSERT INTO commands(id, kind, payload, status, agent_id, device_id, created_ms) VALUES (?, ?, ?, 'queued', ?, ?, ?)",
        [$id, $kind, $json, (int) $a['id'], $device['id'], now_ms()]));
    return $id;
}

/** The command as sent by the app; nested values stay objects so that {} survives the pass-through. */
function command_payload(string $kind): array
{
    $b = body(); // validates JSON and the protocol version
    if (($b['kind'] ?? $kind) !== $kind) {
        fail(400, 'bad_kind');
    }
    $obj = json_decode(raw_body(), false);
    $p = is_object($obj) ? get_object_vars($obj) : [];
    unset($p['v']);
    return $p;
}

// MARK: - App (iPhone)

function api_probe_create(): never
{
    $d = require_device();
    $p = command_payload('probe');
    $url = is_string($p['url'] ?? null) && strlen($p['url']) <= 4000 ? $p['url'] : fail(400, 'bad_url');
    if (!preg_match('#^https?://#i', $url)) {
        fail(400, 'bad_url');
    }
    $id = enqueue('probe', ['url' => $url, 'alt' => (bool) ($p['alt'] ?? false)], $d);
    json_out(['id' => $id]);
}

/** Long poll for the probe result. Pickup deadline probePickupSeconds, result deadline probeResultSeconds. */
function api_probe_get(string $id): never
{
    $d = require_device();
    $wait = max(0, min((int) ($_GET['wait'] ?? 0), (int) cfg('longPollSeconds')));
    $pickup = (int) cfg('probePickupSeconds') * 1000;
    $deadline = (int) cfg('probeResultSeconds') * 1000;
    $r = long_poll($wait, function () use ($id, $d, $pickup, $deadline) {
        $c = q1("SELECT * FROM commands WHERE id = ? AND kind = 'probe'", [$id]);
        if (!$c || $c['device_id'] !== $d['id']) {
            fail(404, 'unknown_probe');
        }
        $age = now_ms() - (int) $c['created_ms'];
        switch ($c['status']) {
            case 'done':
            case 'error':
                return ['status' => 'done', 'result' => json_decode((string) $c['result'], false)];
            case 'dropped':
                fail(503, 'agent_offline', ['agent' => agent_info(active_agent())]);
            case 'queued':
                if ($age > $pickup) {
                    tx(fn () => q("UPDATE commands SET status = 'dropped', done_ms = ? WHERE id = ? AND status = 'queued'", [now_ms(), $id]));
                    fail(503, 'agent_offline', ['agent' => agent_info(active_agent())]);
                }
                return null;
            case 'picked':
                if ($age > $deadline) {
                    tx(fn () => q("UPDATE commands SET status = 'dropped', done_ms = ? WHERE id = ?", [now_ms(), $id]));
                    fail(504, 'probe_timeout');
                }
                return null;
        }
        return null;
    });
    json_out($r ?? ['status' => 'pending']);
}

function api_jobs_create(): never
{
    $d = require_device();
    $p = command_payload('start');
    $start = $p['start'] ?? null;
    if (!is_object($start) || !is_string($start->url ?? null)) {
        fail(400, 'bad_start');
    }
    // The origin is the device name the relay knows.
    $start->origin = (object) ['kind' => 'device', 'name' => $d['name']];
    $id = enqueue('start', ['url' => $start->url, 'alt' => (bool) ($start->useAlternativeVersion ?? false), 'start' => $start], $d);
    json_out(['ok' => true, 'id' => $id]);
}

function job_id_valid(string $id): string
{
    if (!preg_match('/^[0-9A-Fa-f-]{36}$/', $id)) {
        fail(400, 'bad_job');
    }
    return strtoupper($id);
}

function api_job_cancel(string $jobId): never
{
    $d = require_device();
    enqueue('cancel', ['jobID' => job_id_valid($jobId)], $d);
    json_out(['ok' => true]);
}

function api_job_retry(string $jobId): never
{
    $d = require_device();
    $p = command_payload('retry');
    $payload = ['jobID' => job_id_valid($jobId), 'alt' => (bool) ($p['alt'] ?? false)];
    if (isset($p['choice']) && is_object($p['choice']) && isset($p['formats']) && is_array($p['formats'])) {
        $payload['choice'] = $p['choice'];
        $payload['formats'] = $p['formats'];
    }
    enqueue('retry', $payload, $d);
    json_out(['ok' => true]);
}

function api_clear(): never
{
    $d = require_device();
    enqueue('clear', [], $d);
    json_out(['ok' => true]);
}

// MARK: - Agent (Server-Mac)

function api_agent_commands(): never
{
    $a = require_agent();
    $wait = max(0, min((int) ($_GET['wait'] ?? 0), (int) cfg('longPollSeconds')));
    housekeeping();
    $list = long_poll($wait, function () use ($a) {
        // "Last seen" is set only when the request arrives (require_agent): a Mac that vanished mid-poll must not
        // look alive (agentOfflineAfterSeconds ≥ longPollSeconds + 5 covers the poll itself).
        $status = qval('SELECT status FROM agents WHERE id = ?', [(int) $a['id']]);
        if ($status !== 'active') {
            App::$agent = null;
            require_agent(); // answers 401 agent_replaced / agent_unpaired
        }
        $rows = qall("SELECT id, kind, payload, created_ms FROM commands WHERE status = 'queued' AND agent_id = ? ORDER BY created_ms LIMIT 50",
            [(int) $a['id']]);
        if (!$rows) {
            return null;
        }
        $now = now_ms();
        tx(function () use ($rows, $now) {
            foreach ($rows as $r) {
                q("UPDATE commands SET status = 'picked', picked_ms = ? WHERE id = ? AND status = 'queued'", [$now, $r['id']]);
            }
        });
        return array_map(fn ($r) => [
            'id' => $r['id'], 'kind' => $r['kind'], 'payload' => json_decode((string) $r['payload'], false), 'created' => (int) $r['created_ms'],
        ], $rows);
    });
    json_out(['v' => PROTOCOL_VERSION, 'commands' => $list ?? []]);
}

function api_agent_probe_result(string $id): never
{
    $a = require_agent();
    $b = body();
    $ok = (bool) ($b['ok'] ?? false);
    $raw = raw_body();
    if (strlen($raw) > 8 * MAX_PAYLOAD) {
        fail(413, 'payload_too_large');
    }
    tx(fn () => q("UPDATE commands SET status = ?, result = ?, done_ms = ? WHERE id = ? AND agent_id = ? AND kind = 'probe' AND status IN ('queued', 'picked')",
        [$ok ? 'done' : 'error', $raw, now_ms(), $id, (int) $a['id']]));
    json_out(['ok' => true]);
}

/** Old commands and expired codes go away. */
function housekeeping(): void
{
    $now = now_ms();
    if (random_int(0, 9) !== 0) {
        return;
    }
    tx(function () use ($now) {
        q("DELETE FROM commands WHERE status IN ('done', 'error', 'dropped') AND created_ms < ?", [$now - 3600000]);
        q("UPDATE commands SET status = 'dropped', done_ms = ? WHERE status = 'queued' AND created_ms < ?", [$now, $now - 600000]);
        q('DELETE FROM device_codes WHERE expires_ms < ?', [$now - 86400000]);
        q('DELETE FROM login_attempts WHERE next_ms < ? AND last_ms < ?', [$now, $now - 86400000]);
        q('DELETE FROM web_logins WHERE expires_ms < ?', [$now - 3600000]);
        q('DELETE FROM magic_links WHERE expires_ms < ?', [$now - 86400000]);
    });
}
