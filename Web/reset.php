<?php
// Video Loader relay – reset. Command line only:  php reset.php
// Empties dataPath completely (database, APNs key). All tokens end: the Server-Mac and every iPhone must pair
// again. Afterwards  php install.php  recreates the database and copies the key again.
declare(strict_types=1);

namespace VideoLoader;

if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}

require __DIR__ . '/server/bootstrap.php';

function remove_tree(string $dir): int
{
    $n = 0;
    foreach (array_diff(scandir($dir) ?: [], ['.', '..']) as $e) {
        $p = "$dir/$e";
        if (is_dir($p) && !is_link($p)) {
            $n += remove_tree($p);
            if (!@rmdir($p)) {
                throw new \RuntimeException("cannot delete directory: $p");
            }
        } else {
            if (!@unlink($p)) {
                throw new \RuntimeException("cannot delete file: $p");
            }
            $n++;
        }
    }
    return $n;
}

$cfg = load_config();
$data = rtrim((string) $cfg['dataPath'], '/');
if (!is_dir($data)) {
    fwrite(STDOUT, "dataPath does not exist – nothing to do.\n");
    exit(0);
}
fwrite(STDOUT, "Reset Video Loader relay\n\n");
fwrite(STDOUT, "EVERYTHING in $data will be deleted: the database (Server-Mac, iPhones, commands, state) and the APNs key.\n");
fwrite(STDOUT, "The Server-Mac and all iPhones must pair again. This cannot be undone.\n");
fwrite(STDOUT, "Type RESET to confirm: ");
$answer = trim((string) fgets(STDIN));
if ($answer !== 'RESET') {
    fwrite(STDOUT, "Cancelled, nothing deleted.\n");
    exit(1);
}
try {
    $n = remove_tree($data);
} catch (\Throwable $e) {
    fwrite(STDERR, 'ERROR: ' . $e->getMessage() . "\n");
    exit(1);
}
fwrite(STDOUT, "$n files deleted. Now run  php install.php  again.\n");
