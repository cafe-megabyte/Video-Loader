<?php
// Video Loader relay – basics: configuration, errors, JSON, request helpers.
declare(strict_types=1);

namespace VideoLoader;

final class ApiError extends \Exception
{
    public function __construct(public int $status, public string $errorCode, public array $extra = [])
    {
        parent::__construct($errorCode);
    }
}

final class App
{
    public static array $cfg = [];
    public static ?array $agent = null;
    public static ?array $device = null;
    /** Test switch: pretend curl has no HTTP/2 (APNs fallback test). */
    public static bool $forceNoHttp2 = false;
}

function load_config(): array
{
    if (App::$cfg) {
        return App::$cfg;
    }
    $raw = @file_get_contents(SERVER_DIR . '/config.json');
    if ($raw === false) {
        throw new \RuntimeException('config.json is missing');
    }
    App::$cfg = json_decode($raw, true, 32, JSON_THROW_ON_ERROR);
    return App::$cfg;
}

function cfg(string $key): mixed
{
    $c = load_config();
    if (!array_key_exists($key, $c)) {
        throw new \RuntimeException('missing configuration key: ' . $key);
    }
    return $c[$key];
}

function data_path(string $rel = ''): string
{
    return rtrim((string) cfg('dataPath'), '/') . ($rel === '' ? '' : '/' . $rel);
}

function now_ms(): int
{
    return (int) floor(microtime(true) * 1000);
}

function fail(int $status, string $code, array $extra = []): never
{
    throw new ApiError($status, $code, $extra);
}

function b64url(string $bin): string
{
    return rtrim(strtr(base64_encode($bin), '+/', '-_'), '=');
}

function random_token(): string
{
    return b64url(random_bytes(32));
}

function random_id(): string
{
    return bin2hex(random_bytes(16));
}

function client_ip(): string
{
    return (string) ($_SERVER['REMOTE_ADDR'] ?? '0.0.0.0');
}

function method(): string
{
    return strtoupper((string) ($_SERVER['REQUEST_METHOD'] ?? 'GET'));
}

function header_value(string $name): ?string
{
    $key = 'HTTP_' . strtoupper(str_replace('-', '_', $name));
    $v = $_SERVER[$key] ?? null;
    if (!is_string($v) && $key === 'HTTP_AUTHORIZATION') {
        // PHP as CGI/FastCGI does not get the Authorization header by itself: the .htaccess passes it on
        // as an environment variable, which appears as REDIRECT_HTTP_AUTHORIZATION after an internal rewrite.
        $v = $_SERVER['REDIRECT_HTTP_AUTHORIZATION'] ?? null;
        if (!is_string($v) && function_exists('getallheaders')) {
            foreach ((array) getallheaders() as $k => $h) {
                if (strcasecmp((string) $k, 'Authorization') === 0) {
                    $v = $h;
                }
            }
        }
    }
    return is_string($v) && $v !== '' ? $v : null;
}

function raw_body(): string
{
    static $raw = null;
    return $raw ??= (string) file_get_contents('php://input');
}

/** JSON body; checks the protocol version when the client sends one. */
function body(): array
{
    static $parsed = null;
    if ($parsed !== null) {
        return $parsed;
    }
    $raw = raw_body();
    if ($raw === '') {
        return $parsed = [];
    }
    try {
        $v = json_decode($raw, true, 128, JSON_THROW_ON_ERROR);
    } catch (\JsonException) {
        fail(400, 'bad_json');
    }
    if (!is_array($v)) {
        fail(400, 'bad_json');
    }
    if (isset($v['v']) && (int) $v['v'] !== PROTOCOL_VERSION) {
        fail(409, 'version_mismatch', ['server' => PROTOCOL_VERSION]);
    }
    return $parsed = $v;
}

function str_field(array $b, string $name, int $max = 2000, bool $required = true): ?string
{
    $v = $b[$name] ?? null;
    if ($v === null && !$required) {
        return null;
    }
    if (!is_string($v) || $v === '' || mb_strlen($v) > $max) {
        fail(400, 'bad_' . $name);
    }
    return $v;
}

function json_out(mixed $data, int $status = 200): never
{
    if (!headers_sent()) {
        http_response_code($status);
        header('Content-Type: application/json; charset=utf-8');
        header('X-Content-Type-Options: nosniff');
        header('Referrer-Policy: no-referrer');
        header('Cache-Control: no-store');
    }
    echo json_encode($data, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE);
    exit;
}

/** Long-poll helper: calls $check every 0.5 s until it returns non-null or $seconds passed. */
function long_poll(int $seconds, callable $check): mixed
{
    $seconds = max(0, min($seconds, (int) cfg('longPollSeconds')));
    @set_time_limit($seconds + 30);
    ignore_user_abort(true);
    $deadline = microtime(true) + $seconds;
    while (true) {
        $r = $check();
        if ($r !== null) {
            return $r;
        }
        if (microtime(true) >= $deadline || connection_aborted()) {
            return null;
        }
        usleep(500000);
    }
}

/** Content-Security-Policy of the web app (the same as in templates/htaccess). */
const APP_CSP = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data: https:; connect-src 'self'; "
    . "manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'";

/** Only for `php -S` (tests, local checks): the web app's files from <package>/app. */
function serve_app_file(string $path): void
{
    $rel = ($path === '/' || $path === '' || $path === '/app/') ? 'index.html' : substr($path, strlen('/app/'));
    $dir = realpath(SERVER_DIR . '/../app');
    $file = $dir !== false ? realpath($dir . '/' . $rel) : false;
    if ($file === false || !str_starts_with($file, $dir . '/') || !is_file($file)) {
        http_response_code(404);
        return;
    }
    $types = ['html' => 'text/html; charset=utf-8', 'css' => 'text/css; charset=utf-8', 'js' => 'text/javascript; charset=utf-8',
        'svg' => 'image/svg+xml', 'webmanifest' => 'application/manifest+json', 'png' => 'image/png', 'jpg' => 'image/jpeg',
        'jpeg' => 'image/jpeg', 'webp' => 'image/webp', 'avif' => 'image/avif'];
    header('Content-Type: ' . ($types[pathinfo($file, PATHINFO_EXTENSION)] ?? 'application/octet-stream'));
    header('Content-Security-Policy: ' . APP_CSP);
    header('Cache-Control: no-cache');
    header('X-Content-Type-Options: nosniff');
    header('Referrer-Policy: no-referrer');
    readfile($file);
}

/**
 * The web app manifest (on Apache too: templates/htaccess sends it here). Safari on the Mac bakes the manifest icon into
 * the web app as a fixed picture, and a transparent icon ends up on a white tile in dark mode as well. It prefers a
 * "maskable" icon, so it gets the opaque dark one (Web/tools/web-icons.swift). Nobody else: Chrome would prefer it as
 * well and lose its tile that follows light/dark mode, iOS takes apple-touch-icon.
 */
function serve_manifest(): void
{
    $manifest = json_decode((string) @file_get_contents(SERVER_DIR . '/../app/manifest.webmanifest'), true);
    if (!is_array($manifest)) {
        http_response_code(404);
        return;
    }
    if (is_mac_safari((string) ($_SERVER['HTTP_USER_AGENT'] ?? ''))) {
        $manifest['icons'][] = ['src' => '/app/icon-maskable.png', 'sizes' => '1024x1024', 'type' => 'image/png', 'purpose' => 'maskable'];
    }
    header('Content-Type: application/manifest+json');
    header('Vary: User-Agent');
    header('Cache-Control: no-cache');
    header('X-Content-Type-Options: nosniff');
    echo json_encode($manifest, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE), "\n";
}

/** Safari on macOS: "Version/… Safari/" without "Mobile/" (iPhone) and without another browser's token. */
function is_mac_safari(string $ua): bool
{
    return str_contains($ua, 'Macintosh') && preg_match('#Version/[\d.]+ Safari/#', $ua) === 1
        && preg_match('#Chrome|Chromium|CriOS|FxiOS|Firefox|Edg|OPR/#', $ua) !== 1;
}

function main(): void
{
    try {
        load_config();
    } catch (\Throwable $e) {
        http_response_code(500);
        header('Content-Type: text/plain; charset=utf-8');
        echo "Video Loader: configuration missing.\n";
        return;
    }
    $path = (string) parse_url((string) ($_SERVER['REQUEST_URI'] ?? '/'), PHP_URL_PATH);
    if ($path === '/app/manifest.webmanifest') {
        serve_manifest();
        return;
    }
    if (PHP_SAPI === 'cli-server' && ($path === '/' || $path === '' || str_starts_with($path, '/app/'))) {
        serve_app_file($path); // on Apache the .htaccess serves the web app
        return;
    }
    if ($path === '/api/diag') {
        diag_page();
        return;
    }
    try {
        dispatch(method(), $path);
    } catch (ApiError $e) {
        json_out(['error' => $e->errorCode] + $e->extra, $e->status);
    } catch (\Throwable $e) {
        error_log('[VideoLoader] ' . get_class($e) . ': ' . $e->getMessage() . ' @ ' . $e->getFile() . ':' . $e->getLine());
        json_out(['error' => 'server_error'], 500);
    }
}
