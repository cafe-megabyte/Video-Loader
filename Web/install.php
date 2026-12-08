<?php
// Video Loader relay – installer. Runs on the server via SSH inside the uploaded package directory:
//   /usr/bin/php8.5-cli install.php
// No parameters; all paths come from server/config.json. Steps:
//   1. create dataPath (+ .htaccess "Require all denied", likewise in the install directory), copy the .p8 there
//   2. create the SQLite database or migrate its schema
//   3. write .htaccess, php.ini and index.php into the docroot (index.php reaches the package via current/)
//   4. LAST: switch current to this package atomically
// Foreign files in the docroot abort. An installation never touches data.
declare(strict_types=1);

namespace VideoLoader;

if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}

require __DIR__ . '/server/bootstrap.php';

const DENY_ALL = "# Video Loader – no web access\nRequire all denied\n";

function out(string $s): void
{
    fwrite(STDOUT, $s . "\n");
}

function stop(string $s, int $code = 1): never
{
    fwrite(STDERR, "\nERROR: $s\n");
    exit($code);
}

function write_atomic(string $path, string $content, int $mode = 0644): void
{
    $tmp = $path . '.videoloader-tmp';
    if (@file_put_contents($tmp, $content) === false) {
        stop("cannot write: $path");
    }
    @chmod($tmp, $mode);
    if (!@rename($tmp, $path)) {
        @unlink($tmp);
        stop("cannot replace: $path");
    }
}

function symlink_atomic(string $target, string $link): void
{
    if (is_link($link) && readlink($link) === $target) {
        return;
    }
    $tmp = $link . '.videoloader-tmp';
    @unlink($tmp);
    if (!@symlink($target, $tmp)) {
        stop("cannot create symlink: $link");
    }
    if (!@rename($tmp, $link)) {
        @unlink($tmp);
        stop("cannot replace symlink: $link");
    }
}

function main_install(): void
{
    $pkg = __DIR__;
    $pkgName = basename($pkg);
    $installDir = dirname($pkg);
    if (!preg_match('/^videoloader-[A-Za-z0-9-]+$/', $pkgName)) {
        stop("the package directory must be named videoloader-<date>-<time> (is: $pkgName)");
    }
    $cfg = load_config();
    out("Video Loader installer – package $pkgName (build " . ($cfg['buildNumber'] ?? '?') . ')');
    out("Install directory: $installDir");

    foreach (['pdo_sqlite', 'openssl', 'curl', 'mbstring'] as $ext) {
        if (!extension_loaded($ext)) {
            stop("the command-line PHP lacks the extension $ext (the diagnostics page checks the web PHP)");
        }
    }
    if (PHP_VERSION_ID < 80200) {
        stop('the command-line PHP is older than 8.2');
    }

    $root = (string) $cfg['docRoot'];
    if (!is_dir($root)) {
        stop("docRoot does not exist: $root");
    }
    $realRoot = realpath($root);
    if ($realRoot !== false && (str_starts_with($pkg . '/', $realRoot . '/') || str_starts_with($installDir . '/', $realRoot . '/'))) {
        stop('the install directory must not be inside the docroot');
    }

    // 1. Data
    $data = rtrim((string) $cfg['dataPath'], '/');
    if (!is_dir($data) && !@mkdir($data, 0750, true)) {
        stop("cannot create dataPath: $data");
    }
    $realData = realpath($data);
    if ($realRoot !== false && $realData !== false && str_starts_with($realData . '/', $realRoot . '/')) {
        stop('dataPath must not be inside the docroot');
    }
    write_atomic("$data/.htaccess", DENY_ALL);
    write_atomic("$installDir/.htaccess", DENY_ALL);
    $keyFile = (string) $cfg['apns']['keyFile'];
    $src = "$pkg/apns/$keyFile";
    if (!is_file($src)) {
        stop("the package lacks apns/$keyFile");
    }
    write_atomic("$data/$keyFile", (string) file_get_contents($src), 0600);
    out("APNs key copied to the data directory.");

    // 2. Database
    $r = db_install();
    out($r['created'] ? 'Database created (new instance).' : ($r['from'] === $r['to'] ? 'Database up to date.' : "Database migrated: schema {$r['from']} → {$r['to']}."));

    // 3. Docroot
    $manifestFile = "$installDir/installed.json";
    $manifest = is_file($manifestFile) ? (json_decode((string) file_get_contents($manifestFile), true) ?: []) : [];
    $known = array_flip((array) ($manifest['docRoot'] ?? []));
    // Shared error pages: symlink <docRoot>/<folder name> → web.errorPages.path
    $errDir = rtrim((string) $cfg['errorPages']['path'], '/');
    $errLink = basename($errDir);
    $errPage = trim((string) $cfg['errorPages']['page'], '/');
    if (!is_dir("$errDir/$errPage")) {
        stop("the error page does not exist: $errDir/$errPage (web.errorPages)");
    }
    $htaccess = strtr((string) file_get_contents("$pkg/templates/htaccess"), [
        '{{ERROR_PAGE}}' => "/$errLink/$errPage/",
        '{{ERROR_DIR}}' => preg_quote($errLink, '#'),
    ]);
    $files = [
        '.htaccess' => $htaccess,
        'php.ini' => php_ini($cfg),
        'index.php' => str_replace('{{INSTALL}}', addslashes($installDir), (string) file_get_contents("$pkg/templates/index.php")),
    ];
    $foreign = [];
    foreach (array_diff(scandir($root) ?: [], ['.', '..']) as $e) {
        if ($e === $errLink && is_link("$root/$e") && (isset($known[$e]) || readlink("$root/$e") === $errDir)) {
            continue; // our link (or one already pointing to the shared error pages)
        }
        if ($e === '.app-new' || $e === '.app-old') {
            continue; // left over from an interrupted install_app()
        }
        if (!isset($known[$e]) && !isset($files[$e])) {
            $foreign[] = $e;
        } elseif (!isset($known[$e]) && isset($files[$e]) && is_file("$root/$e") && !str_contains((string) file_get_contents("$root/$e"), 'Video Loader')) {
            $foreign[] = $e;
        }
    }
    if ($foreign) {
        stop("docRoot ($root) contains files that do not come from Video Loader:\n  " . implode("\n  ", $foreign)
            . "\nPlease move them away and run install.php again.");
    }
    foreach ($files as $name => $content) {
        write_atomic("$root/$name", $content, $name === 'php.ini' ? 0640 : 0644);
    }
    symlink_atomic($errDir, "$root/$errLink");
    install_app("$pkg/app", "$root/app");
    foreach ((array) ($manifest['docRoot'] ?? []) as $old) { // error folder renamed in Config.json: remove the old link
        if ($old !== $errLink && !isset($files[$old]) && is_link("$root/$old")) {
            @unlink("$root/$old");
        }
    }
    $manifest['docRoot'] = array_merge(array_keys($files), [$errLink, 'app']);
    write_atomic($manifestFile, json_encode($manifest, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES) . "\n", 0640);
    out('docRoot: ' . implode(', ', array_keys($files)) . ", app/ (web app), $errLink → $errDir.");

    // 4. Switch current (atomically, last)
    $old = @readlink("$installDir/current");
    symlink_atomic($pkgName, "$installDir/current");
    out($old === false ? "current → $pkgName" : "current: $old → $pkgName");

    $versions = array_values(array_filter(scandir($installDir) ?: [], fn ($e) => preg_match('/^videoloader-/', $e) && is_dir("$installDir/$e")));
    out('Packages in the install directory: ' . implode(', ', $versions));
    out('');
    out('Done. Now open the diagnostics in the browser (the web PHP is what counts):');
    out('  ' . rtrim((string) $cfg['baseURL'], '/') . '/api/diag');
    if ($old !== false && $old !== $pkgName) {
        out("Back to the previous version (only without a schema change): php $installDir/$old/install.php");
    }
}

function copy_dir(string $from, string $to): void
{
    mkdir($to, 0755, true);
    foreach (array_diff(scandir($from) ?: [], ['.', '..']) as $e) {
        if (is_dir("$from/$e")) {
            copy_dir("$from/$e", "$to/$e");
        } elseif (!copy("$from/$e", "$to/$e")) {
            stop("cannot copy $from/$e");
        } else {
            chmod("$to/$e", 0644);
        }
    }
}

function remove_dir(string $dir): void
{
    if (is_link($dir) || is_file($dir)) {
        @unlink($dir);
        return;
    }
    foreach (array_diff(scandir($dir) ?: [], ['.', '..']) as $e) {
        remove_dir("$dir/$e");
    }
    @rmdir($dir);
}

/** The web app's static files into <docRoot>/app: copied next to it, then swapped in. */
function install_app(string $src, string $dest): void
{
    if (!is_file("$src/index.html")) {
        stop('the package lacks app/index.html');
    }
    $new = dirname($dest) . '/.app-new';
    $old = dirname($dest) . '/.app-old';
    remove_dir($new);
    remove_dir($old);
    copy_dir($src, $new);
    if (file_exists($dest)) {
        rename($dest, $old);
    }
    if (!rename($new, $dest)) {
        stop("cannot move the web app to $dest");
    }
    remove_dir($old);
}

function php_ini(array $cfg): string
{
    $ini = "; Video Loader – generated by install.php from web.phpIni in Config.json\n";
    foreach ((array) $cfg['phpIni'] as $k => $v) {
        $ini .= "$k = $v\n";
    }
    return $ini;
}

main_install();
