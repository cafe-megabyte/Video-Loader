<?php
// Video Loader relay – SQLite: connection (WAL, busy_timeout 5 s), schema, migrations, transactions.
declare(strict_types=1);

namespace VideoLoader;

function db_file(): string
{
    return data_path('relay.sqlite');
}

function db(): \PDO
{
    static $pdo = null;
    if ($pdo instanceof \PDO) {
        return $pdo;
    }
    if (!is_file(db_file())) {
        fail(503, 'not_installed');
    }
    $pdo = new \PDO('sqlite:' . db_file(), null, null, [
        \PDO::ATTR_ERRMODE => \PDO::ERRMODE_EXCEPTION,
        \PDO::ATTR_DEFAULT_FETCH_MODE => \PDO::FETCH_ASSOC,
        \PDO::ATTR_TIMEOUT => 5,
        \PDO::ATTR_STRINGIFY_FETCHES => false,
    ]);
    $pdo->exec('PRAGMA journal_mode=WAL');
    $pdo->exec('PRAGMA synchronous=NORMAL');
    $pdo->exec('PRAGMA busy_timeout=5000');
    $pdo->exec('PRAGMA foreign_keys=ON');
    return $pdo;
}

function q(string $sql, array $args = []): \PDOStatement
{
    $st = db()->prepare($sql);
    foreach ($args as $k => $v) {
        $name = is_int($k) ? $k + 1 : $k;
        if (is_int($v)) {
            $st->bindValue($name, $v, \PDO::PARAM_INT);
        } elseif (is_bool($v)) {
            $st->bindValue($name, $v ? 1 : 0, \PDO::PARAM_INT);
        } elseif ($v === null) {
            $st->bindValue($name, null, \PDO::PARAM_NULL);
        } else {
            $st->bindValue($name, (string) $v, \PDO::PARAM_STR);
        }
    }
    $st->execute();
    return $st;
}

function q1(string $sql, array $args = []): ?array
{
    $r = q($sql, $args)->fetch();
    return $r === false ? null : $r;
}

function qall(string $sql, array $args = []): array
{
    return q($sql, $args)->fetchAll();
}

function qval(string $sql, array $args = []): mixed
{
    $v = q($sql, $args)->fetchColumn();
    return $v === false ? null : $v;
}

/** Short write transaction. */
function tx(callable $fn): mixed
{
    $pdo = db();
    if ($pdo->inTransaction()) {
        return $fn();
    }
    $pdo->exec('BEGIN IMMEDIATE');
    try {
        $r = $fn();
        $pdo->exec('COMMIT');
        return $r;
    } catch (\Throwable $e) {
        $pdo->exec('ROLLBACK');
        throw $e;
    }
}

function meta(string $k): ?string
{
    $v = qval('SELECT v FROM meta WHERE k = ?', [$k]);
    return $v === null ? null : (string) $v;
}

function set_meta(string $k, string $v): void
{
    q('INSERT INTO meta(k, v) VALUES(?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v', [$k, $v]);
}

/** Schema migrations; index = target version. */
function migrations(): array
{
    return [
        1 => <<<'SQL'
            CREATE TABLE meta (k TEXT PRIMARY KEY, v TEXT NOT NULL);
            -- Every Server-Mac ever paired (old token hashes stay, so a replaced Mac learns who replaced it).
            CREATE TABLE agents (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              token_hash TEXT NOT NULL UNIQUE,
              mac_id TEXT NOT NULL,
              mac_name TEXT NOT NULL,
              paired_ms INTEGER NOT NULL,
              last_seen_ms INTEGER NOT NULL,
              status TEXT NOT NULL CHECK (status IN ('active', 'replaced', 'unpaired')),
              successor_name TEXT,
              successor_ms INTEGER
            );
            CREATE UNIQUE INDEX agents_one_active ON agents(status) WHERE status = 'active';
            CREATE TABLE devices (
              id TEXT PRIMARY KEY,
              token_hash TEXT NOT NULL UNIQUE,
              device_id TEXT NOT NULL,
              name TEXT NOT NULL,
              apns_token TEXT,
              apns_env TEXT CHECK (apns_env IN ('sandbox', 'production')),
              created_ms INTEGER NOT NULL,
              last_seen_ms INTEGER NOT NULL,
              revoked_ms INTEGER
            );
            CREATE TABLE device_codes (
              code_hash TEXT PRIMARY KEY,
              created_ms INTEGER NOT NULL,
              expires_ms INTEGER NOT NULL,
              failures INTEGER NOT NULL DEFAULT 0,
              used_ms INTEGER
            );
            CREATE TABLE login_attempts (
              ip_key TEXT PRIMARY KEY,
              failures INTEGER NOT NULL,
              next_ms INTEGER NOT NULL,
              last_ms INTEGER NOT NULL
            );
            CREATE TABLE commands (
              id TEXT PRIMARY KEY,
              kind TEXT NOT NULL CHECK (kind IN ('probe', 'start', 'cancel', 'retry', 'clear')),
              payload TEXT NOT NULL,
              status TEXT NOT NULL CHECK (status IN ('queued', 'picked', 'done', 'error', 'dropped')),
              agent_id INTEGER,
              device_id TEXT,
              created_ms INTEGER NOT NULL,
              picked_ms INTEGER,
              done_ms INTEGER,
              result TEXT
            );
            CREATE INDEX commands_status ON commands(status, created_ms);
            CREATE TABLE state (
              id INTEGER PRIMARY KEY CHECK (id = 1),
              agent_id INTEGER,
              version INTEGER NOT NULL,
              snapshot TEXT,
              updated_ms INTEGER NOT NULL
            );
            INSERT INTO state(id, agent_id, version, snapshot, updated_ms) VALUES (1, NULL, 0, NULL, 0);
            SQL,
        // Web app: browsers are devices with kind 'web' and a cookie instead of a bearer token.
        2 => <<<'SQL'
            ALTER TABLE devices ADD COLUMN kind TEXT NOT NULL DEFAULT 'app';
            -- How the device got in: 'code' (6 digits from the Mac), 'qr' (approved in the app), 'magic' (magic link).
            ALTER TABLE devices ADD COLUMN via TEXT NOT NULL DEFAULT 'code';
            -- Device that approved the QR login or created the magic link.
            ALTER TABLE devices ADD COLUMN approved_by TEXT;
            ALTER TABLE devices ADD COLUMN ip TEXT;
            -- Web sessions only: extended on use (webSessionDays).
            ALTER TABLE devices ADD COLUMN expires_ms INTEGER;
            -- QR login: the browser shows `id` as QR code and alone knows the secret to collect the session.
            CREATE TABLE web_logins (
              id TEXT PRIMARY KEY,
              secret_hash TEXT NOT NULL,
              name TEXT NOT NULL,
              ip TEXT NOT NULL,
              user_agent TEXT,
              created_ms INTEGER NOT NULL,
              expires_ms INTEGER NOT NULL,
              status TEXT NOT NULL CHECK (status IN ('pending', 'approved', 'denied', 'claimed')),
              answered_by TEXT,
              answered_ms INTEGER
            );
            CREATE INDEX web_logins_ip ON web_logins(ip, created_ms);
            -- Magic links: single use, magicLinkHours.
            CREATE TABLE magic_links (
              id TEXT PRIMARY KEY,
              token_hash TEXT NOT NULL UNIQUE,
              created_by TEXT NOT NULL,
              created_ms INTEGER NOT NULL,
              expires_ms INTEGER NOT NULL,
              used_ms INTEGER,
              used_by TEXT,
              revoked_ms INTEGER
            );
            SQL,
    ];
}

/** Creates or migrates the database. Only install.php calls this. */
function db_install(): array
{
    $created = !is_file(db_file());
    $pdo = new \PDO('sqlite:' . db_file(), null, null, [\PDO::ATTR_ERRMODE => \PDO::ERRMODE_EXCEPTION]);
    $pdo->exec('PRAGMA journal_mode=WAL');
    $from = (int) $pdo->query('PRAGMA user_version')->fetchColumn();
    $all = migrations();
    $to = max(array_keys($all));
    if ($from > $to) {
        throw new \RuntimeException("database has schema $from, this package only knows up to $to – install a newer package");
    }
    for ($v = $from + 1; $v <= $to; $v++) {
        $pdo->exec('BEGIN IMMEDIATE');
        try {
            $pdo->exec($all[$v]);
            $pdo->exec('PRAGMA user_version = ' . $v);
            $pdo->exec('COMMIT');
        } catch (\Throwable $e) {
            $pdo->exec('ROLLBACK');
            throw $e;
        }
    }
    $has = $pdo->query("SELECT v FROM meta WHERE k = 'instance_id'")->fetchColumn();
    if ($has === false) {
        $st = $pdo->prepare("INSERT INTO meta(k, v) VALUES ('instance_id', ?), ('created_ms', ?)");
        $st->execute([random_id(), (string) now_ms()]);
    }
    @chmod(db_file(), 0640);
    return ['created' => $created, 'from' => $from, 'to' => $to];
}
