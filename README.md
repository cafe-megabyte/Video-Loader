<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Docs/Images/icon-dark.png">
    <img src="Docs/Images/icon-light.png" width="128" height="128" alt="Video Loader app icon">
  </picture>
</p>

# Video Loader

Video Loader is a graphical front end for [yt-dlp](https://github.com/yt-dlp/yt-dlp): paste a video or playlist URL, pick a format and the Mac downloads it. The Mac app works entirely on its own; it fetches and updates yt-dlp itself and brings ffmpeg and a JavaScript runtime in its bundle, so nothing has to be installed. An optional PHP relay server connects the iPhone app (with its Share Extension) and a web app to the Mac from anywhere, without a VPN or open ports: the Mac keeps a long poll to the relay and does the actual downloads.

Several Macs in the same network can share one download list (one Mac is the master, the others are LAN clients). How everything works in detail is described in [Docs/Plan.md](Docs/Plan.md).

## Requirements

- **Xcode only.** Everything builds offline from source; ffmpeg and QuickJS-ng are compiled from the archives in [Vendor/](Vendor/README.md) on the first build (about a minute). Homebrew is not needed; a local PHP is only used by the relay tests.
- An Apple Developer team. Team ID and bundle ID prefix are in [`Config/Signing.xcconfig`](Config/Signing.xcconfig); to build with your own team, create `Config/Signing.local.xcconfig` (ignored by git) and set your own values there:
  ```
  DEVELOPMENT_TEAM = ABCDE12345
  BUNDLE_ID_PREFIX = com.example
  ```
  All identifiers follow from the prefix: `<prefix>.videoloader.mac`, `….ios` (Push, App Group, Keychain Sharing), `….ios.share` (App Group, Keychain Sharing), App Group `group.<prefix>.videoloader`. Automatic signing registers them and creates the profiles.
- For the relay and push notifications: an **APNs key** (`.p8`).
- For the relay: a web host with Apache, PHP 8.2 or newer (with SQLite and curl), SSH access and a subdomain served over HTTPS.

## Configuration: `Config/Config.json`

The iOS app and the relay are configured from one file. It is not under version control; start from the sample:

```sh
cp Config/Config.sample.json Config/Config.json
swift Web/tools/hash-password.swift            # prints web.adminPasswordHash; --random generates a password
```

Each target only receives its own sections: the **iOS** app and its Share Extension get `shared` + `ios` (embedded as `VideoLoaderConfig.plist`, nothing secret), the **Web** package gets `shared` + `web` as `server/config.json` plus the `.p8` key, and the **Mac** app gets only `mac`. The Mac app contains no server address: the relay URL is typed in under Settings › Server, so a released Mac app works with any relay – or with none. Without `Config.json` the Mac app still builds, with default values.

The build (`Web/tools/buildconfig.js`) validates the file and reports every problem as an Xcode build error: missing or unknown keys, placeholder values, relative paths, timing rules and a missing or unreadable `.p8`. If `shared` or `ios` changes, rebuild the iOS app; if `web` changes, a new web package and `install.php` are enough.

### `shared` – iOS app and relay

| Key | Example | Meaning |
|---|---|---|
| `baseURL` | `"https://videoloader.example.com"` | Origin of the relay: `https://` and host, no path, no trailing slash. `http://127.0.0.1` or `localhost` is accepted for local tests. The Mac app takes the same URL as a setting. |
| `longPollSeconds` | `20` | How long one long poll (Mac ↔ relay, app ↔ relay) is held open at most. The relay caps every wait at this value, so the Mac app follows it without a copy. Lower it if the host cuts long requests (the relay diagnostics test this). |

### `mac` – Mac app

| Key | Example | Meaning |
|---|---|---|
| `toolUpdateCheckHours` | `24` | How often the app checks GitHub for a new yt-dlp release. "Check now" in the settings does it at once. |

### `ios` – iOS app and Share Extension

Currently empty (`{}`); it must exist.

### `web` – relay server

| Key | Example | Meaning |
|---|---|---|
| `docRoot` | `"/path/to/videoloader-public"` | Absolute path of the subdomain's document root on the server. `install.php` writes `.htaccess`, `php.ini`, `index.php` and the web app there. |
| `dataPath` | `"/path/to/videoloader-data"` | Absolute path for the SQLite database and the `.p8` key. Must be **outside** the docroot (neither may contain the other). |
| `adminPasswordHash` | `"pbkdf2-sha256$600000$…"` | Output of `hash-password.swift`. The password pairs a Mac as Server-Mac; it is stored nowhere else. A new hash does not end existing tokens. |
| `agentOfflineAfterSeconds` | `30` | After this time without a request the Server-Mac counts as offline, and the apps get "Mac nicht erreichbar" at once. Must be ≥ `longPollSeconds` + 5. |
| `deviceCodeMinutes` | `5` | Lifetime of the 6-digit code (and QR code) that sets up an iPhone. |
| `probePickupSeconds` | `30` | The Server-Mac must pick up an analysis request within this time, otherwise the app gets `agent_offline`. |
| `probeResultSeconds` | `180` | Deadline for the analysis result (long for big playlists), otherwise `probe_timeout`. |
| `loginMaxAttempts` | `5` | Wrong admin passwords or codes per IP (IPv6 per /64) before the backoff starts. |
| `loginBackoffSeconds` | `60` | First backoff; it doubles with every further failure … |
| `loginBackoffMaxSeconds` | `3600` | … up to this maximum (must be ≥ `loginBackoffSeconds`). |
| `webSessionDays` | `30` | A browser stays signed in to the web app for this many days after its last use. |
| `webLoginSeconds` | `120` | Lifetime of the web app's QR login code (it renews itself). |
| `magicLinkHours` | `24` | Lifetime of a single-use magic link. |
| `backgroundImage` | `"/app/background.jpg"` | Optional background of the web app: a file in `Web/app/` (served as `/app/…`) or an `https://` URL; `""` or missing means none. No quotes, spaces or brackets (the value ends up in CSS). |
| `errorPages.path` | `"/path/to/shared-errors"` | Absolute path of a folder with error pages on the server. It must end in a plain folder name: `install.php` links it into the docroot under that name. |
| `errorPages.page` | `"out-of-service"` | Sub path of the page inside that folder. Apache's own errors (300, 401, 403, 404, 500, 503) and everything outside `/`, `/app/` and `/api/` show it; API errors stay JSON. |
| `apns.teamID` | `"ABCDE12345"` | 10-character Apple Team ID. |
| `apns.keyID` | `"FGHIJ67890"` | 10-character ID of the APNs key. |
| `apns.topic` | `"com.example.videoloader.ios"` | The iOS app's bundle identifier: `<BUNDLE_ID_PREFIX>.videoloader.ios`. |
| `apns.keyFile` | `"AuthKey_FGHIJ67890.p8"` | File name of the `.p8` key. Put the file into `Config/` next to `Config.json` (it is not under version control either). |
| `phpIni` | `{ "max_execution_time": "60", … }` | Lines for the `php.ini` that `install.php` writes into the docroot (name → value as text). `max_execution_time` must be well above `longPollSeconds`. The sample has sensible memory and OPcache values. |

### `test` – tests only

| Key | Example | Meaning |
|---|---|---|
| `php` | `"/opt/homebrew/bin/php"` | PHP binary for the relay tests (`php -S`). Without it the tests try `/opt/homebrew/bin/php` and `/usr/local/bin/php`. Never used for building. |

## Building

| Scheme | Build / Run | Archive |
|---|---|---|
| **Mac** | `Video Loader.app` with `Contents/Helpers/{ffmpeg,ffprobe,qjs}` | Developer ID, then notarize |
| **iOS** | App and Share Extension; Run builds **Release** (logging via `os.Logger` / Console.app) | App Store / Ad Hoc |
| **Web** | `videoloader-web/` in DerivedData | Organizer › Distribute Content › Built Products → `videoloader-<date>-<time>/` |

All targets of one build share the build number `yyyyMMdd.HHmmss`. A pre-action of each scheme writes a new one to `Config/BuildNumber.xcconfig` (ignored by git) before every build. To keep the number for the next build, e.g. to give the Mac app the same one as the iOS app, set `KEEP_BUILD_NUMBER = YES` there; it resets itself to `NO`. The Mac app shows the number under "About" and in the settings, the relay diagnostics show it too. The web app's PNG icons are rendered from `Icon/VideoLoader.icon` during the build (needs Icon Composer, which is part of Xcode).

## Installing the relay

1. Archive the **Web** scheme → folder `videoloader-<date>-<time>/`.
2. Upload it by SFTP into an install folder **outside the docroot**, e.g. `~/videoloader/`.
3. Over SSH, inside the uploaded folder: `php install.php` (use the host's PHP CLI binary). It creates `dataPath` (with "Require all denied"), copies the `.p8` there, creates or migrates the database, writes the docroot files and the web app and switches `current` to the new package last. Foreign files in the docroot stop it; data is never touched.
4. Open `https://<baseURL>/api/diag`. It checks PHP, SQLite/WAL, write access, curl with HTTP/2, `dataPath` outside the docroot, the installed web app, the `Authorization` header and a 25-second long poll (so it takes about 30 seconds).
5. Roll back: run `install.php` of the previous package (only without a schema change). Reset: `php reset.php` (type `RESET`) empties `dataPath`; afterwards the Server-Mac and all iPhones pair again.

## First steps

- **Mac:** on first launch the app downloads yt-dlp and verifies its checksum. ⌘L focuses the URL field, Return analyzes.
- **Server-Mac:** Settings › Server: type the relay URL (the `baseURL`), then "Als Server-Mac koppeln …" with the admin password. Pairing another Mac replaces the previous one. Without a URL the app simply works on its own.
- **iPhone:** Settings › Server › "iPhone hinzufügen …" on the Server-Mac shows a code and a QR code; scan it with the iPhone camera or type the code into the app.
- **Web app:** `https://<baseURL>/` shows a QR code; approve it in the iPhone app. Sessions, magic links and logout are in the web app; the Mac lists browsers under "iPhones und Browser".
- **LAN:** Settings › LAN › "Mit Mac verbinden …" and type the code shown on the other Mac. A LAN client needs no yt-dlp of its own.

## Tests

```sh
cd Packages/VideoLoaderKit && swift test
```

```sh
xcodebuild -project "Video Loader.xcodeproj" -scheme Mac test
```

```sh
TEST_RUNNER_VIDEOLOADER_LIVE_TESTS=1 xcodebuild -project "Video Loader.xcodeproj" -scheme Mac test
```

- **VideoLoaderKit:** selection rules, container table, playlists, progress and protocol against real yt-dlp `-J` fixtures (cleaned of signed URLs and IP addresses), plus `WebAppTests`, which run `Web/app/formats.js` and `qr.js` in JavaScriptCore against the Swift kit.
- **Mac Tests:** process groups, job folders, instances, LAN client tool removal, the relay end to end (builds the web package with a test configuration, installs it with `install.php`, runs `php -S`) and the web app sessions. Needs PHP (see `test.php`).
- **Live test** (only with the switch above): downloads yt-dlp from GitHub and really downloads a short YouTube video.

## Releasing the Mac app

1. Set `MARKETING_VERSION` in [`Config/Version.xcconfig`](Config/Version.xcconfig) (applies to all targets).
2. Product › Archive (scheme **Mac**), then Organizer › Distribute App › Direct Distribution (Developer ID). Xcode signs, notarizes and staples the app.
3. Pack it, e.g. `ditto -c -k --keepParent "Video Loader.app" "Video Loader.zip"`, and attach it to a GitHub release of the matching tag.
4. The release notes should say that the app is MIT-licensed and contains ffmpeg/ffprobe (LGPL 2.1+, source in `Vendor/ffmpeg` of that tag and at ffmpeg.org) and QuickJS-ng (MIT).

## License

© 2026 Café MegaByte · MIT-Lizenz

Video Loader is released under the [MIT License](LICENSE).

The Mac app contains ffmpeg and ffprobe (GNU LGPL 2.1 or later, built without GPL parts and without external libraries) and QuickJS-ng (MIT), both built from the unchanged source archives in [Vendor/](Vendor/README.md). Their license texts are shown in the app under Video Loader › Lizenzen … . yt-dlp is not part of the app or of this repository: the app downloads the official release on first launch.

## Limits

- Direct format URLs expire, and some sites (e.g. YouTube) bind them to the Server-Mac's IP address. HLS/DASH formats give a playlist URL (`.m3u8`/`.mpd`), not a file.
- There is no Web Push: the Server-Mac holds a long poll to the relay, and iPhone notifications go through APNs.
- The Mac app runs without the App Sandbox (it starts the downloaded yt-dlp), with Hardened Runtime, Developer ID and notarization.

Proudly generated with Claude.