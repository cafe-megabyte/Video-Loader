<?php
// Video Loader relay – entry point of the server logic. Included by the index.php stub in the docroot:
//   require <install dir>/<package>/server/bootstrap.php;  \VideoLoader\main();
declare(strict_types=1);

namespace VideoLoader;

const SERVER_DIR = __DIR__;
const SCHEMA_VERSION = 2;
/** Wire protocol version (VideoLoaderKit WireProtocol.version). */
const PROTOCOL_VERSION = 1;

require __DIR__ . '/lib/core.php';
require __DIR__ . '/lib/db.php';
require __DIR__ . '/lib/auth.php';
require __DIR__ . '/lib/commands.php';
require __DIR__ . '/lib/state.php';
require __DIR__ . '/lib/devices.php';
require __DIR__ . '/lib/web.php';
require __DIR__ . '/lib/apns.php';
require __DIR__ . '/lib/diag.php';
require __DIR__ . '/api/routes.php';
