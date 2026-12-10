<?php
// Video Loader relay – diagnostics (<baseURL>/api/diag): no login, only "ok/missing", no values or paths.
declare(strict_types=1);

namespace VideoLoader;

const DIAG_AUTH_PROBE = 'Bearer videoloader-diag-probe-0123456789abcdef';

function diag_self_request(string $query, array $headers = [], int $timeout = 10): array
{
    if (!function_exists('curl_init')) {
        return [0, ''];
    }
    $ch = curl_init(rtrim((string) cfg('baseURL'), '/') . '/api/diag?' . $query);
    curl_setopt_array($ch, [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_HTTPHEADER => $headers,
        CURLOPT_CONNECTTIMEOUT => 5,
        CURLOPT_TIMEOUT => $timeout,
        CURLOPT_FOLLOWLOCATION => false,
    ]);
    $body = curl_exec($ch);
    return [(int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE), is_string($body) ? $body : ''];
}

/** "128M" → bytes; -1 stays -1. Plain numbers stay as they are. */
function diag_ini_bytes(string $v): int
{
    $v = trim($v);
    if ($v === '' || !preg_match('/^(-?\d+)\s*([kmg]?)$/i', $v, $m)) {
        return PHP_INT_MIN;
    }
    $n = (int) $m[1];
    return match (strtolower($m[2])) {
        'g' => $n * 1073741824,
        'm' => $n * 1048576,
        'k' => $n * 1024,
        default => $n,
    };
}

/** Every value from web.phpIni is in effect for the web PHP. The file cache path is not compared. */
function diag_php_ini_applied(): bool
{
    foreach ((array) cfg('phpIni') as $k => $v) {
        if ($k === 'opcache.file_cache') {
            continue;
        }
        $cur = ini_get((string) $k);
        if ($cur === false) {
            continue; // unknown to this PHP (e.g. opcache.fast_shutdown)
        }
        $cur = match (strtolower((string) $cur)) { // booleans read back as "", "1", "On" …
            '', 'off', 'false', 'no' => '0',
            'on', 'true', 'yes' => '1',
            default => (string) $cur,
        };
        $a = diag_ini_bytes($cur);
        if ((string) $cur !== (string) $v && ($a === PHP_INT_MIN || $a !== diag_ini_bytes((string) $v))) {
            return false;
        }
    }
    return true;
}

function diag_checks(): array
{
    $c = [];
    $c[] = ['PHP 8.2 oder neuer', PHP_VERSION_ID >= 80200, true];
    foreach (['pdo_sqlite', 'openssl', 'curl', 'mbstring'] as $ext) {
        $c[] = ["Erweiterung $ext", extension_loaded($ext), true];
    }
    $c[] = ['Erweiterung intl (Unicode-Normalisierung des Passworts, empfohlen)', extension_loaded('intl'), false];
    $dataOk = is_dir(data_path()) && is_writable(data_path());
    $c[] = ['Datenordner vorhanden und beschreibbar', $dataOk, true];
    $c[] = ['Datenbank angelegt (install.php lief)', is_file(data_path('relay.sqlite')), true];
    $wal = false;
    try {
        $wal = strtolower((string) db()->query('PRAGMA journal_mode')->fetchColumn()) === 'wal';
    } catch (\Throwable) {
    }
    $c[] = ['SQLite im WAL-Modus', $wal, true];
    $c[] = ['APNs-Schlüssel (.p8) im Datenordner', is_file(data_path((string) cfg('apns')['keyFile'])), true];
    $c[] = ['APNs-Schlüssel lesbar (JWT ES256)', apns_jwt() !== null, true];
    $c[] = ['curl mit HTTP/2 (sonst pusht der Server-Mac selbst)', curl_has_http2(), false];
    $c[] = ['Datenordner gegen Webzugriff gesperrt (.htaccess)', is_file(data_path('.htaccess')), true];
    $doc = realpath((string) cfg('docRoot'));
    $data = realpath(data_path());
    $c[] = ['Datenordner liegt außerhalb des Docroots', $doc !== false && $data !== false && !str_starts_with($data . '/', $doc . '/'), true];
    $met = (int) ini_get('max_execution_time');
    $c[] = ['max_execution_time reicht für den Long-Poll', $met === 0 || $met > (int) cfg('longPollSeconds') + 5, true];
    $c[] = ['php.ini aus dem Paket wirkt (web.phpIni)', diag_php_ini_applied(), true];
    $ep = (array) cfg('errorPages');
    $link = rtrim((string) cfg('docRoot'), '/') . '/' . basename(rtrim((string) ($ep['path'] ?? ''), '/'));
    $c[] = ['Fehlerseiten verlinkt (web.errorPages)', is_link($link) && is_file($link . '/' . trim((string) ($ep['page'] ?? ''), '/') . '/index.html'), true];
    $app = rtrim((string) cfg('docRoot'), '/') . '/app/';
    $c[] = ['Web-App installiert und aktuell (docRoot/app = Paket)', is_file($app . 'app.js')
        && @md5_file($app . 'app.js') === @md5_file(SERVER_DIR . '/../app/app.js'), true];
    $c[] = ['OPcache aktiv', function_exists('opcache_get_status') && (bool) ini_get('opcache.enable'), false];
    [$code, $body] = diag_self_request('auth', ['Authorization: ' . DIAG_AUTH_PROBE]);
    $c[] = ['Authorization-Header erreicht PHP (Tokens von Mac und iPhone)', trim($body) === 'auth: ok', true];
    $t0 = microtime(true);
    [$code, $body] = diag_self_request('longpoll', [], 45);
    $c[] = ['Long-Poll über 25 s hält', trim($body) === 'longpoll: ok' && microtime(true) - $t0 >= 25, true];
    $c[] = ['HTTPS', ($_SERVER['HTTPS'] ?? '') === 'on' || ($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '') === 'https' || (int) ($_SERVER['SERVER_PORT'] ?? 0) === 443, true];
    return $c;
}

function diag_page(): void
{
    $mode = $_GET['diag'] ?? ($_SERVER['QUERY_STRING'] ?? '');
    header('Cache-Control: no-store');
    if ($mode === 'auth') {
        header('Content-Type: text/plain; charset=utf-8');
        echo header_value('Authorization') === DIAG_AUTH_PROBE ? "auth: ok\n" : "auth: missing\n";
        return;
    }
    if ($mode === 'longpoll') {
        @set_time_limit(60);
        sleep(26);
        header('Content-Type: text/plain; charset=utf-8');
        echo "longpoll: ok\n";
        return;
    }
    header('Content-Type: text/html; charset=utf-8');
    header('X-Content-Type-Options: nosniff');
    try {
        $checks = diag_checks();
    } catch (\Throwable $e) {
        $checks = [['Konfiguration lesbar', false, true]];
    }
    $rows = '';
    $bad = 0;
    foreach ($checks as [$label, $ok, $required]) {
        if (!$ok && $required) {
            $bad++;
        }
        $state = $ok ? 'ok' : ($required ? 'Fehler' : 'fehlt (optional)');
        $rows .= '<tr><td>' . htmlspecialchars($label, ENT_QUOTES, 'UTF-8') . '</td><td>' . $state . "</td></tr>\n";
    }
    $build = htmlspecialchars((string) (load_config()['buildNumber'] ?? '?'), ENT_QUOTES, 'UTF-8');
    $summary = $bad === 0 ? 'Alles in Ordnung.' : "$bad Fehler.";
    echo "<!doctype html><html lang=\"de\"><head><meta charset=\"utf-8\"><meta name=\"robots\" content=\"noindex\">"
        . "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>Video Loader – Diagnose</title></head><body>"
        . "<h1>Video Loader – Diagnose</h1><p>Build $build. $summary</p><table>\n$rows</table>"
        . '<p>Hinweis: Die Kommandozeile (php install.php) kann ein anderes PHP mit anderen Einstellungen nutzen als der Webserver; maßgeblich ist diese Seite.</p>'
        . '<p>© 2026 Café MegaByte · MIT-Lizenz</p>'
        . '</body></html>';
}
