<?php
// Video Loader relay – routes. Admin password only for /api/pair/claim, agent token for /api/agent/*,
// device token for the app endpoints.
declare(strict_types=1);

namespace VideoLoader;

function dispatch(string $method, string $path): void
{
    if (!is_file(db_file())) {
        fail(503, 'not_installed');
    }
    if (is_file(data_path('test-no-http2'))) {
        App::$forceNoHttp2 = true; // test switch for the APNs fallback
    }
    $routes = [
        ['POST', '#^/api/pair/claim$#', fn () => api_pair_claim()],
        ['POST', '#^/api/devices/claim$#', fn () => api_device_claim()],
        // App (iPhone)
        ['POST', '#^/api/probe$#', fn () => api_probe_create()],
        ['GET', '#^/api/probe/([0-9a-f]{32})$#', fn ($m) => api_probe_get($m[1])],
        ['POST', '#^/api/jobs$#', fn () => api_jobs_create()],
        ['POST', '#^/api/jobs/([0-9A-Fa-f-]{36})/cancel$#', fn ($m) => api_job_cancel($m[1])],
        ['POST', '#^/api/jobs/([0-9A-Fa-f-]{36})/retry$#', fn ($m) => api_job_retry($m[1])],
        ['POST', '#^/api/clear$#', fn () => api_clear()],
        ['GET', '#^/api/state$#', fn () => api_state()],
        ['POST', '#^/api/devices/apns$#', fn () => api_device_apns()],
        ['POST', '#^/api/devices/me$#', fn () => api_device_rename()],
        ['POST', '#^/api/devices/([0-9a-f]{32})/revoke$#', fn ($m) => api_device_revoke($m[1])],
        // Web app (browser sessions; QR login and magic links are approved/created by a device)
        ['POST', '#^/api/web/login$#', fn () => api_web_login_start()],
        ['POST', '#^/api/web/login/poll$#', fn () => api_web_login_poll()],
        ['GET', '#^/api/web/login/([A-Za-z0-9_-]{22})$#', fn ($m) => api_web_login_info($m[1])],
        ['POST', '#^/api/web/login/([A-Za-z0-9_-]{22})/answer$#', fn ($m) => api_web_login_answer($m[1])],
        ['POST', '#^/api/web/magic$#', fn () => api_web_magic_create()],
        ['POST', '#^/api/web/magic/redeem$#', fn () => api_web_magic_redeem()],
        ['POST', '#^/api/web/magic/([0-9a-f]{32})/revoke$#', fn ($m) => api_web_magic_revoke($m[1])],
        ['GET', '#^/api/web/me$#', fn () => api_web_me()],
        ['GET', '#^/api/web/sessions$#', fn () => api_web_sessions()],
        ['POST', '#^/api/web/logout$#', fn () => api_web_logout()],
        // Agent (Server-Mac)
        ['GET', '#^/api/agent/commands$#', fn () => api_agent_commands()],
        ['POST', '#^/api/agent/probe/([0-9a-f]{32})$#', fn ($m) => api_agent_probe_result($m[1])],
        ['POST', '#^/api/agent/state$#', fn () => api_agent_state()],
        ['POST', '#^/api/agent/event$#', fn () => api_agent_event()],
        ['GET', '#^/api/agent/devices$#', fn () => api_agent_devices()],
        ['POST', '#^/api/agent/device-codes$#', fn () => api_agent_device_code()],
        ['POST', '#^/api/agent/devices/([0-9a-f]{32})/revoke$#', fn ($m) => api_agent_device_revoke($m[1])],
        ['POST', '#^/api/agent/magic/([0-9a-f]{32})/revoke$#', fn ($m) => api_agent_magic_revoke($m[1])],
        ['POST', '#^/api/agent/unpair$#', fn () => api_agent_unpair()],
    ];
    $allowed = [];
    foreach ($routes as [$m, $re, $fn]) {
        if (preg_match($re, $path, $match)) {
            if ($m === $method) {
                $fn($match);
                json_out(['ok' => true]);
            }
            $allowed[] = $m;
        }
    }
    if ($allowed) {
        header('Allow: ' . implode(', ', $allowed));
        fail(405, 'method_not_allowed');
    }
    fail(404, 'unknown_route');
}
