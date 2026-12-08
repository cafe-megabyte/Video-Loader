<?php
// Video Loader relay – APNs: JWT ES256 with the .p8 from dataPath, curl with HTTP/2.
// Fallback when curl has no HTTP/2: /api/agent/event answers push: "mac" and the Server-Mac sends itself.
declare(strict_types=1);

namespace VideoLoader;

function curl_has_http2(): bool
{
    if (App::$forceNoHttp2 || !function_exists('curl_version') || !defined('CURL_HTTP_VERSION_2_0')) {
        return false;
    }
    $v = curl_version();
    return is_array($v) && (($v['features'] ?? 0) & (defined('CURL_VERSION_HTTP2') ? CURL_VERSION_HTTP2 : 65536)) !== 0;
}

/** ECDSA signature DER → JOSE (r ‖ s, 32 bytes each). */
function der_to_jose(string $der): string
{
    $o = 2;
    if (ord($der[1]) & 0x80) {
        $o += ord($der[1]) & 0x7f;
    }
    $out = '';
    for ($i = 0; $i < 2; $i++) {
        $o++; // INTEGER tag
        $len = ord($der[$o++]);
        $v = substr($der, $o, $len);
        $o += $len;
        $v = ltrim($v, "\0");
        $out .= str_pad($v, 32, "\0", STR_PAD_LEFT);
    }
    return $out;
}

function apns_jwt(): ?string
{
    static $cache = null;
    if ($cache && $cache[1] > time() - 1800) {
        return $cache[0];
    }
    $apns = cfg('apns');
    $pem = @file_get_contents(data_path((string) $apns['keyFile']));
    $key = $pem === false ? false : openssl_pkey_get_private($pem);
    if ($key === false) {
        return null;
    }
    $h = b64url(json_encode(['alg' => 'ES256', 'kid' => $apns['keyID']]));
    $c = b64url(json_encode(['iss' => $apns['teamID'], 'iat' => time()]));
    if (!openssl_sign("$h.$c", $der, $key, OPENSSL_ALGO_SHA256)) {
        return null;
    }
    $jwt = "$h.$c." . b64url(der_to_jose($der));
    $cache = [$jwt, time()];
    return $jwt;
}

/** Sends to all devices with an APNs token; 410 / BadDeviceToken removes the token. Returns the count sent. */
function apns_send_all(array $event): int
{
    $jwt = apns_jwt();
    if ($jwt === null) {
        return 0;
    }
    $topic = (string) cfg('apns')['topic'];
    $title = ($event['state'] ?? '') === 'finished' ? 'Download fertig' : 'Download fehlgeschlagen';
    $body = (string) ($event['title'] ?? '');
    if (($event['state'] ?? '') !== 'finished' && !empty($event['message'])) {
        $body .= "\n" . $event['message'];
    }
    $payload = json_encode(['aps' => ['alert' => ['title' => $title, 'body' => $body], 'sound' => 'default'],
        'jobId' => $event['jobID'] ?? null], JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    $sent = 0;
    $gone = [];
    foreach (qall('SELECT id, apns_token, apns_env FROM devices WHERE revoked_ms IS NULL AND apns_token IS NOT NULL') as $d) {
        $host = $d['apns_env'] === 'production' ? 'api.push.apple.com' : 'api.sandbox.push.apple.com';
        $ch = curl_init("https://$host/3/device/" . $d['apns_token']);
        curl_setopt_array($ch, [
            CURLOPT_POST => true,
            CURLOPT_POSTFIELDS => $payload,
            CURLOPT_HTTP_VERSION => CURL_HTTP_VERSION_2_0,
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_TIMEOUT => 10,
            CURLOPT_HTTPHEADER => [
                'authorization: bearer ' . $jwt,
                'apns-topic: ' . $topic,
                'apns-push-type: alert',
                'apns-priority: 10',
                'content-type: application/json',
            ],
        ]);
        $resp = curl_exec($ch);
        $code = (int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
        $reason = is_string($resp) ? (json_decode($resp, true)['reason'] ?? '') : '';
        if ($code === 200) {
            $sent++;
        } elseif ($code === 410 || $reason === 'BadDeviceToken' || $reason === 'Unregistered') {
            $gone[] = $d['id'];
        } else {
            error_log("[VideoLoader] APNs $code $reason");
        }
    }
    if ($gone) {
        tx(function () use ($gone) {
            foreach ($gone as $id) {
                q('UPDATE devices SET apns_token = NULL WHERE id = ?', [$id]);
            }
        });
    }
    return $sent;
}

/** POST /api/agent/event {event}: a job finished or failed → push to the iPhones. */
function api_agent_event(): never
{
    require_agent();
    $event = body()['event'] ?? null;
    if (!is_array($event)) {
        fail(400, 'bad_event');
    }
    if (!curl_has_http2()) {
        json_out(['push' => 'mac', 'sent' => 0]);
    }
    json_out(['push' => 'server', 'sent' => apns_send_all($event)]);
}
