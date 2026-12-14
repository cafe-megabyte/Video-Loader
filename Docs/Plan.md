# Video Loader – design

Video Loader is a graphical front end for yt-dlp: a Mac app, an iOS app with a Share Extension, a web app and a small PHP relay. This document describes how the parts work and why they work that way. Setup and configuration are in [README.md](../README.md).

## Overview

- **One Xcode project, three buildable parts:** Mac (`Mac` scheme), iOS with Share Extension (`iOS`), and the relay package with the web app (`Web`).
- **Nothing to install on the Mac.** The Mac app downloads yt-dlp itself on first launch and keeps it up to date, so a yt-dlp update never needs an app update. ffmpeg, ffprobe and the JavaScript runtime QuickJS-ng are built from source by Xcode and ship signed inside the app bundle.
- **Only Xcode to build.** The project builds offline: no Homebrew, no downloaded binaries. Third-party code lives only as original source archives in `Vendor/<tool>/`; Xcode unpacks and compiles them in the build folder (see "Tools").
- **Remote access without VPN.** The relay runs on ordinary shared hosting (PHP + SQLite on its own subdomain). Shared hosting allows no permanent WebSockets and Web Push only reaches browsers, so the **Server-Mac** keeps a **long poll** (≈ 20 s) to the relay instead. No VPN, no port forwarding.
- **No secrets in app bundles.** One file, `Config/Config.json`, has the sections `shared`, `mac`, `ios` and `web`; each target receives only its own sections. Permissions are created at runtime per device.
- **No server in the Mac app.** The Mac app is published as a notarized release, so it contains no server address: the relay URL is typed in under Settings › Server. Without one, the app works on its own.
- **Exactly one Server-Mac**, paired with the admin password. Pairing another Mac replaces the previous one.
- **Mac app without App Sandbox**, with Hardened Runtime, Developer ID and notarization: under the sandbox, programs the app downloaded itself cannot be started (see "Signing").
- **Downloads keep the conventions of a per-download folder:** each download gets its own folder with a `URL.txt`, the URL as Finder comment on the video file, and an optional alternative yt-dlp version. When a job finishes or fails, all apps (Mac and iOS) show a notification.
- **Keyboard:** in the Mac app ⌘L focuses the URL field (as in Safari); ⌘N stays with the system. The iOS scheme's Run (⌘R) builds Release.

## Terms

| Term | Meaning |
|---|---|
| **Master** | A Mac app that runs downloads itself and owns the job list. Every app is a master unless it is a LAN client. |
| **LAN client** | A Mac app paired with a master over the LAN. It shows the master's list and runs nothing itself. |
| **Server-Mac** | The one master that is paired with the relay. Only it polls the relay. A Server-Mac is always a master. |
| **Device** | An iPhone (or a browser, see "Web app") with its own device token at the relay. |

## Architecture

```
iPhone app + Share Extension ──HTTPS──▶ PHP relay (SQLite) ◀──long poll── Server-Mac (= master) ──▶ yt-dlp / ffmpeg / qjs
Web app (browser)            ──HTTPS──▶      │ APNs (notifications)              ▲
                                             ▼                                   │ Bonjour + TLS-PSK (Network.framework)
                                          iPhone                            LAN clients (same UI, no downloads, no tools)
```

- The **master** is the only source of truth for the download list. It **stores it on disk** and always distributes **whole snapshots** with an increasing version number. No deltas: the list is small.
  - LAN clients receive the snapshot on every change, at most 4× per second.
  - The relay receives it (Server-Mac only) about every 2 s while something runs, otherwise on changes.
  - The snapshot version starts at the launch time in milliseconds, so a restarted master never goes backwards; the first snapshot of every connection is always accepted.
- **Everything yt-dlp needs runs on the master:** analysis (`-J`) and download. Clients and iPhones send only URLs and choices.
- Every message (LAN and relay) carries a **protocol version** `v`. On a mismatch the apps say "please update all apps" instead of failing silently.

### LAN roles and pairing

- On first launch every app is a **master**.
- **Pairing:**
  1. On the future client, "Mit Mac verbinden …" lists the Macs found by Bonjour (`_videoloader._tcp`).
  2. The client sends an **unencrypted pairing request** with only its `clientID` and Mac name. The master has a separate listener (`_videoload-pair._tcp`) that accepts only this one small message and keeps the connection open.
  3. The master shows "<Mac> möchte sich verbinden" with a **6-digit code**.
  4. The code is typed on the client. The client opens a TLS-PSK connection: PSK identity `pair:<clientID>`, key = HKDF(code, salt = `clientID`) – the pattern of Apple's sample "Building a custom peer-to-peer protocol".
  5. If the handshake succeeds, the master creates a **random 256-bit key for this client only** and sends it. Both store it in the keychain. All later connections use TLS-PSK with identity `<clientID>` and this key. Several clients are possible.
  6. A wrong code is reported back over the pairing connection (`pairCodeWrong`), because with Bonjour addresses the client cannot see it in the TLS state; there is also a 10-second limit. After 3 failed handshakes the master cancels the request.
- One listener accepts several PSK identities; a wrong key and an unknown identity are rejected. The server side cannot query the peer's identity, so the client names its `clientID` in the first packet.
- **Role change with a list of its own:** if the future client has running or waiting jobs, it first asks "N Jobs werden abgebrochen." and pairs only afterwards.
  - If it is the Server-Mac, the same dialog says it will be unpaired from the server.
  - Its own list stays in `jobs.json` and is visible again after disconnecting.
- A client needs no tools (see "LAN client without yt-dlp"). **Settings that belong to the master** (base folder, limit, language order, socket timeout, tools, alternative version) are shown read-only from the snapshot.
- **Master unreachable:** the client shows "Verbindung zu <Mac> getrennt – verbinde neu …" and the last list greyed out; input is blocked. It reconnects automatically via Bonjour.
- **Disconnecting** deletes the key locally at once and notifies the other side if reachable; otherwise the master deletes the key on the client's next connection attempt. The client becomes a master again, but **not** automatically the Server-Mac.

### LAN client without yt-dlp

A Mac paired with a master needs no local yt-dlp and deletes it; after disconnecting it downloads the current version again.

- **`ToolManager.removeForClientRole()`** stops the update check, sets `suspended`, remembers a chosen alternative in `state.restoreAlternative`, clears `main`/`alternative` and cleans up. A version that is in use is deleted by `cleanUp()` only after it is released. While `suspended`, `update()` and `setAlternative()` do nothing.
- **Triggers:** `LANClient.onPaired` after a successful pairing. In addition, `AppModel.launch()` checks on every launch as a client with `ToolManager.hasLocalYtdlp` whether anything is left (a version in the state or any entry in `yt-dlp/`) and then calls `removeForClientRole(atLaunch: true)`. Nothing unpacks at launch, so hidden leftovers (`.<version>-<UUID>` of an interrupted update) and the empty `yt-dlp/` folder go too. If nothing is there, nothing is written. Nothing is deleted while another instance runs (`-instance B`) or when this instance is not the default one: the tools folder is shared.
- **Disconnecting** goes through `becameMaster()` → `startMaster()` → `tools.start()`; that lifts `suspended`, downloads the current version and then the remembered alternative.
- ffmpeg, ffprobe and qjs are part of the app bundle and stay.

### Server-Mac

Several Macs can run unpaired apps at the same time, each a master locally. **Only the one Mac explicitly paired with the server handles server requests.** The last pairing wins. Unpaired Macs work only locally and in the LAN; they never poll the relay.

**Pairing** (no browser, no one-time code):
1. Settings › Server › "Server-URL": the relay's origin is typed in by hand (https only; plain http only for 127.0.0.1/localhost). It is stored per instance (`serverURL` in the defaults) and validated by `AppSettings.relayURL(from:)`. While the Mac is paired, the field is locked until "Entkoppeln" – unless the URL is missing, so a pairing that only lacks it resumes once it is entered.
2. "Als Server-Mac koppeln …" (disabled without a valid URL) opens a sheet with a note ("Ein bisher gekoppelter Server-Mac wird abgelöst") and the **admin password** field.
3. The app sends `POST /api/pair/claim` with password, Mac ID and Mac name.
   - Wrong passwords are throttled per IP (IPv6 per /64): after `loginMaxAttempts` failures a backoff of `loginBackoffSeconds` that doubles up to `loginBackoffMaxSeconds`.
4. The relay creates a **new agent token for this Mac only** and stores only its hash.
   - The previous Server-Mac's token becomes invalid in the same step.
   - Open commands are dropped with "Server-Mac gewechselt".
   - The server snapshot is cleared until the new Mac sends its first one.
5. The answer contains the token, the replaced Mac (name, time) and the **APNs key** (`.p8`, key ID, team ID, topic) for the push fallback. The Mac stores token and key in the keychain.

**Replaced Mac:**
- Its next agent request gets `401 agent_replaced` with name and time of the new Server-Mac. That works because the `agents` table keeps old token hashes.
- It shows "Abgelöst durch <Mac> am …" and a notification, stops polling the relay and deletes token and APNs key.
- **Downloads still running there finish locally.** They no longer appear on the iPhone.

**Unpairing:** a button in the settings sends `POST /api/agent/unpair`; the Mac then deletes token and APNs key locally.

**With the LAN:**
- If a Server-Mac becomes a LAN client, it is unpaired from the server automatically (dialog above).
- While a Mac is a LAN client, "Als Server-Mac koppeln …" is disabled.

### Setting up an iPhone

- Every iPhone gets its **own device token**. There is no shared app key.
- On the Server-Mac, Settings › Server › "iPhone hinzufügen …" shows a **6-digit code** and a **QR code** (`videoloader://pair?c=<code>`).
  - The code is valid for `deviceCodeMinutes`, once, with at most 5 failed attempts.
  - The Mac creates it with `POST /api/agent/device-codes`.
- On the iPhone: scan the QR code with the camera (opens the app) or type the code in the app. The app sends `POST /api/devices/claim` with code, device ID and device name and receives the device token.
- The token lives in the **keychain access group**, so the Share Extension can read it.
- The Server-Mac shows the **device list** (name, set up on, last seen) with "Entfernen". A removed device gets `401 device_revoked` and shows "Neu einrichten".
- Device tokens belong to the relay, not to the Mac. Changing the Server-Mac keeps them valid.

## Project and build

- A normal `Video Loader.xcodeproj`, maintained in Xcode (no XcodeGen).
- **Targets:** `Mac`, `Mac Tests`, `iOS`, `iOS Share` (Share Extension) and `Web` (aggregate target running `Web/build.sh web`). **Schemes:** `Mac`, `iOS` (with the extension), `Web`.
- Products and modules: `Video Loader.app` (module `VideoLoader`), `MacTests.xctest` (`MacTests`), `Video Loader.app` for iOS (`VideoLoaderiOS`), `ShareExtension.appex` (`ShareExtension`). The visible name is "Video Loader" everywhere, including the share menu.
- Info.plists and entitlements are in `Mac/Support/` and `iOS/Support/`, named after their target. Xcode generates the standard keys (`GENERATE_INFOPLIST_FILE = YES`: identifiers, name, version, build number); the files contain only the other keys.
- **Signing and identifiers:** `Config/Signing.xcconfig` is the project's base configuration with `DEVELOPMENT_TEAM` and `BUNDLE_ID_PREFIX`; it includes an optional `Config/Signing.local.xcconfig` (ignored by git) in which others set their own team and prefix. Everything follows from the prefix: Mac app `<prefix>.videoloader.mac`, iOS app `<prefix>.videoloader.ios`, Share Extension `<prefix>.videoloader.ios.share`, tests `<prefix>.videoloader.mactests`, App Group `group.<prefix>.videoloader`, iOS keychain group `$(AppIdentifierPrefix)<prefix>.videoloader.shared`, APNs topic = iOS bundle ID. The code reads the prefix from the Info.plist key `VideoLoaderIDPrefix` (Mac: keychain service `<prefix>.videoloader`, defaults suite of a second instance; iOS: App Group, keychain service and group). URL scheme `videoloader://`; Bonjour `_videoloader._tcp` and `_videoload-pair._tcp` (at most 15 characters).
- Deployment target macOS 26 / iOS 26, Swift 6, SwiftUI.
- **`Web/build.sh`** uses only system tools: zsh, `/usr/bin/openssl`, `osascript -l JavaScript` for JSON, `ditto` (and Xcode's `swift` and Icon Composer for the web app icons). No network, no PHP. Besides Xcode only programs that ship with macOS are used (zsh, `/usr/bin/perl`, `tar`, `ditto`, `openssl`, `osascript`).
- For tests, `build.sh` accepts `VIDEOLOADER_CONFIG` (another `Config.json`) and `VIDEOLOADER_WEB_OUT` (output folder); `baseURL` may then be `http://127.0.0.1`.
- Release settings: `-O`, whole-module optimization, strip, no debug dylibs. The iOS scheme's Run action builds **Release** with "Debug executable" off: no breakpoints, logging via `os.Logger` and Console.app.

### Configuration

`Config/Config.json` (not under version control) and the `.p8` key in `Config/`; all keys are documented in the README.

- **iOS and the extension** get `shared` + `ios`, the **Mac** app only `mac`: `build.sh mac|ios <plist>` writes them into the bundle as `VideoLoaderConfig.plist`. Nothing in it is secret, and the Mac app gets no server values. Without `Config.json` the Mac app builds with defaults; iOS and Web need the file.
- **Web** gets `shared` + `web` as `server/config.json` in the package, plus the `.p8`.
- **Admin password:** stored only as a hash (`swift Web/tools/hash-password.swift`, PBKDF2-SHA256 with 600 000 rounds). A new hash does **not** invalidate agent or device tokens.
- **The build checks** (`Web/tools/buildconfig.js`) that the file exists and is complete, that there are no unknown keys or placeholders, that server paths are absolute, that `agentOfflineAfterSeconds ≥ longPollSeconds + 5`, and (Web only) that the `.p8` is present and readable. Errors appear as normal Xcode errors.

### Version and build number

All targets of one build get **the same** version and build number `yyyyMMdd.HHmmss` (e.g. `20261201.183012`). No target has version values of its own.

- **`Config/Version.xcconfig`** (included by `Signing.xcconfig`, the base configuration) sets `MARKETING_VERSION`, changed only by hand, and includes the optional `Config/BuildNumber.xcconfig`.
- **`Config/BuildNumber.xcconfig`** (ignored by git) contains `CURRENT_PROJECT_VERSION` and `KEEP_BUILD_NUMBER`. `Scripts/bump_build_number.sh` writes it.
- Both files are in `Config/` and also linked at the top of the project navigator, `Version` first.
- **The script is a build pre-action of every scheme** (Build › Pre-actions, "Provide build settings from" = the scheme's target). Pre-actions run before the build settings are read, so the new number already applies to the build being started. A run-script phase, even in an aggregate target, would be too late: its number would only apply to the next build. A new scheme needs the same pre-action.
- **Keeping a number:** every build gets a new one unless `KEEP_BUILD_NUMBER = YES` is set. That holds for one build of any scheme; the script then resets it to `NO`.
- **Errors:** Xcode neither shows the output of a pre-action nor stops the build if it fails. The script logs to `/tmp/videoloader-build-number.log`. Builds without a scheme (`xcodebuild -target`) keep the last number.
- **Web:** `build.sh web` takes `CURRENT_PROJECT_VERSION` from the environment; outside Xcode (tests) it takes a fresh timestamp in the same format. The number becomes `buildNumber` in `server/config.json` (shown by the diagnostics) and names the archive folder: `20261201.183012` → `videoloader-2026-12-01-1830`.
- **Consequences:** the iOS app and its extension always have the same `CFBundleVersion`, as Xcode requires for embedded extensions; the Mac app shows `MARKETING_VERSION (build number)` in the About window and in the settings.

## Mac app

**Window and background:**
- Main window **and** `MenuBarExtra`. The app keeps running when the last window closes; ⌘Q quits.
- Settings "Symbol in der Menüleiste" and "Symbol im Dock" (via `NSApp.setActivationPolicy(.regular/.accessory)`). At least one stays on; the last checkmark cannot be removed.
- The menu bar menu has: status (role, server, running jobs), "URL aus Zwischenablage laden", "Fenster öffnen", "Beenden".
- "Bei Anmeldung starten" via `SMAppService`.
- While downloads run, or while the app is the Server-Mac, App Nap and idle sleep are prevented with `ProcessInfo.beginActivity`. If the Mac sleeps anyway, it counts as offline after `agentOfflineAfterSeconds`.

**Toolbar:**
- URL field, focused by **⌘L**.
- Clipboard button: takes a URL from the clipboard and starts the analysis at once.
- "Leeren": removes only finished, failed and cancelled entries from the list. **Files are never touched.**
- Status: "Master" or "Verbunden mit <Mac>", plus the server status ("Server-Mac" / "Nicht gekoppelt" / "Abgelöst durch …").

**Cold start:**
- The URL field is focused.
- macOS asks the user when an app reads the general pasteboard programmatically. So at launch the app only checks with `NSPasteboard.detectPatterns` whether a URL is there, without reading it; the field then shows the placeholder "URL in der Zwischenablage – ↩ zum Übernehmen", and only Return reads it (unless "always allow" is set).

### Job rows

- Content: title, origin, progress bar, percent, speed, remaining time, state and phase.
- **States:** waiting · analyzing (playlist jobs only) · downloading · finished · failed · cancelled.
- **Phases** while downloading: video · audio · merging · post-processing.
- Actions: cancel (×), "Im Finder zeigen", **"Wiederholen"** for failed and cancelled entries.
- The origin is the Mac name or the device name from the iOS settings (`UIDevice.name` only returns "iPhone" since iOS 16).
- The view is the same on masters and clients.

### Show in Finder on a LAN client

- The master has the setting "Freigabe-URL des Download-Ordners", e.g. `smb://server.local/Downloads`. It sends it in the snapshot together with the **relative path** of every file.
- The client mounts the share when needed (`NetFSMountURLAsync`, credentials via the system dialog or the keychain) and then shows the file with `activateFileViewerSelecting`. Bonjour names keep spaces, DNS names use dashes; both are tried.
- Without a configured share the button is disabled on clients, with a tooltip.

### Cancel

- yt-dlp runs in its **own process group** (`posix_spawn` with `POSIX_SPAWN_SETPGROUP`).
- Signals go to the group, so ffmpeg ends too: SIGINT first, SIGTERM after 5 s, SIGKILL after another 5 s.
- Partial files stay.

### Retry

- Starts the same job in the **same folder** with the same format choice; yt-dlp resumes partial files. A job stores its chosen formats (one or two), so the master can start and retry without a new analysis.
- If an alternative yt-dlp version is set up, there is also "Mit alternativer Version wiederholen" (context menu).
- If the stored format IDs are missing in the new analysis (e.g. with the other version), `FormatSelector` chooses again in the job's mode. The triggering app analyzes first; if several sensible combinations exist, the sheet appears there.

### Quit and restart

- The list is stored as JSON in `~/Library/Application Support/Video Loader/jobs.json`.
- **⌘Q with running downloads asks first.** Then SIGINT to all process groups, escalating as for cancel. The jobs stay stored as downloading or waiting.
- On the next launch, running and waiting jobs **resume automatically**.
- **After a crash:** `jobs.json` holds the PGID of every running job. Before resuming, the app ends groups that are still alive, but only if their process really is its own yt-dlp from `~/Library/Application Support/Video Loader/tools/` (PIDs get reused).
- If resuming fails, the job is listed as failed with "Wiederholen".

### Concurrent downloads

- Setting "Max. gleichzeitige Downloads": a number field that accepts any integer ≥ 0. **Default 3. `0` or empty means unlimited.**
- Further jobs wait (FIFO). Playlist jobs take their slot already while analyzing.

### Notifications

- `UNUserNotificationCenter` on masters and clients when a job finishes or fails; clients receive the event over the LAN.

### Second instance

For LAN tests a second instance runs with `open -n "Video Loader.app" --args -instance B`. It has its own defaults suite, data folder (`~/Library/Application Support/Video Loader-B/`), keychain service, Bonjour name and base folder. The tools are shared with the first instance.

## Tools

**Ground rule:**
- The only requirement to build is **Xcode**. The project builds **offline**, without Homebrew and without downloaded binaries.
- **Single exception:** `yt-dlp_macos.zip`. It is neither part of the project nor of the bundle; the app downloads it **at runtime**.
- Third-party code in the project is only an **unchanged original source archive** in `Vendor/<tool>/`, with the file name the download gave it.
- The build script fixes **only the folder**. It expects **exactly one archive** there, whatever its name. An update means swapping the archive.
- Xcode unpacks the archive in the **build folder** and compiles there. If the bundled build scripts do not fit, patches are applied **only to the unpacked copy**.
- A tool is rebuilt only when the archive (SHA-256), the patches or the script change; otherwise the result stays in the build folder.
- `Vendor/README.md` lists every third-party tool with version, license and download URL.

| Tool | Source | Location |
|---|---|---|
| **ffmpeg, ffprobe** | Source archive from ffmpeg.org in `Vendor/ffmpeg/`, built by Xcode in about a minute, only against system libraries (zlib, bzip2, iconv, Secure Transport, VideoToolbox, AudioToolbox), `--disable-autodetect`, `PATH` without Homebrew. No external encoders: merging and remuxing only copy streams. Signed with Hardened Runtime, no entitlements | `Contents/Helpers/` |
| **yt-dlp** | **`yt-dlp_macos.zip`** from the official GitHub release of the yt-dlp project. Not in the app, not in `Vendor/`. Downloaded on first launch, unpacked **once**, then the ZIP is deleted. It has its own Python, so the Mac needs **no Python** | `~/Library/Application Support/Video Loader/tools/yt-dlp/<version>/` |
| **QuickJS-ng** (`qjs`) | JavaScript runtime for YouTube. Source archive from quickjs-ng's GitHub releases in `Vendor/quickjs-ng/`, built by Xcode **without CMake**, signed with Hardened Runtime, no entitlements | `Contents/Helpers/qjs` |

**Why `yt-dlp_macos`:**
- yt-dlp as a Python program needs Python ≥ 3.11; macOS and Xcode only bring 3.9. `yt-dlp_macos` is a ready-built program with its own embedded Python and does not use the Mac's Python at all.
- It is **official**: the yt-dlp project builds it itself with GitHub Actions and PyInstaller as a universal binary, in the same release and build run as the Python program and the source archive. The release includes `SHA2-256SUMS` and a GPG signature.
- Two forms exist: `yt-dlp_macos` unpacks itself into a temporary folder on **every** call (≈ 2.2 s per call); `yt-dlp_macos.zip` is the same content as a **ready folder**, unpacked once, after which every call starts directly (≈ 0.3 s). That matters because every analysis and every download is a new yt-dlp call – a 50-video playlist means at least 50 calls.
- It is not signed or notarized by Apple. Without a quarantine attribute it starts even with Gatekeeper on. It contains GPLv3 code; the app does not redistribute it, it downloads it on the user's Mac.

**JavaScript runtime:**
- YouTube requires yt-dlp to solve JavaScript challenges. That is done by the `yt-dlp-ejs` scripts together with a JS runtime (deno, node, bun or QuickJS). Without one yt-dlp runs, but warns, and YouTube returns fewer or no formats. The solver scripts are already included in the official PyInstaller builds such as `yt-dlp_macos`.
- **QuickJS-ng** builds with Xcode alone, is small and is supported by yt-dlp ("All versions of QuickJS-NG are supported"). Deno cannot be built from source with Xcode alone (Rust and V8).
- **Call:** `--js-runtimes 'quickjs:<bundle>/Contents/Helpers/qjs'`. yt-dlp only enables Deno by itself, so QuickJS is always passed explicitly.
- Known drawbacks: slower than Deno (a YouTube analysis takes ≈ 3.7 s; without a JS runtime 1.7 s, but 42 instead of 49 formats), and no sandboxing as with Deno (yt-dlp writes temporary script files per call).
- yt-dlp writes no cache for YouTube, and a cache folder brought no measurable gain, so every call uses `--no-cache-dir`.

**Building QuickJS-ng without CMake:**
- QuickJS-ng uses CMake (its Makefile only calls CMake), which is not part of Xcode. The build script compiles the C files **directly with clang**.
- **No fixed file list**, so updates build without changes: `qjs.c` plus every `.c` file in the top folder and in `gen/` that compiles and has no `main()` of its own goes into a static library; programs such as `qjsc.c`, tests and examples have their own `main()` and drop out by themselves. The linker takes only what `qjs` needs. Platform switches and compiler flags are in **one place** in the script.
- **Self-test after building:** the script runs `qjs` with a small script and checks the output. If compiling, linking or the self-test fails, Xcode shows a **clear error** saying that QuickJS-ng's layout changed. A broken `qjs` never ends up in the bundle.
- The same unchanged script builds 0.16.2, 0.17.0 and 0.18.0. It only needs adjusting if QuickJS-ng changes something fundamental, such as a new mandatory setting or code generated only through CMake.
- **Fallback** if it ever proves too brittle: CMake itself as a source archive in `Vendor/cmake/` (it bootstraps with clang and make in a few minutes), then the official build system.

### Downloading and updating yt-dlp

- **First launch as master:** the app downloads `yt-dlp_macos.zip` and shows the progress. Then:
  1. Check the SHA-256 against the release's `SHA2-256SUMS` and against the `digest` the GitHub API reports for the file. The GPG signature is not checked, because macOS has no `gpg`.
  2. Unpack it **once** with `ditto` into the version folder.
  3. **Delete the ZIP.**
  - Without yt-dlp, analysis and download are blocked, with a note.
- **Updating:** every `toolUpdateCheckHours` and with "Jetzt prüfen" the app asks the GitHub API. A new version is downloaded, checked and unpacked the same way into a **new version folder** and applies from the next job start. Old folders are deleted as soon as no process uses them; running jobs keep reading from their folder.
- **Alternative yt-dlp version:** in the settings one picks a **pinned release** from the release list, e.g. an older version. It is downloaded the same way, but never updated automatically.
- LAN clients download nothing.

### Signing

- **No App Sandbox.** Under the sandbox macOS refuses to start **any** program from the app's data area (`posix_spawn` → `EPERM`), regardless of quarantine and signature – even a copy of `/bin/echo`. The quarantine the sandbox attaches to every new file cannot be removed there either. The sandbox is only mandatory for the Mac App Store, not for Developer ID and notarization.
- **Hardened Runtime**, Developer ID export with secure timestamp, **notarization** via Archive. The Hardened Runtime applies only to the app's own process, not to the tools it starts (yt-dlp, ffmpeg, qjs).
- **Entitlements:** only `com.apple.security.automation.apple-events` (Finder comment via Apple Event).
- The app does **not** set `LSFileQuarantineEnabled`, so downloaded tools stay free of quarantine.
- **Keychain:** agent token, LAN keys and APNs key live in the login keychain (file-based, `kSecUseDataProtectionKeychain` off). The data-protection keychain would need a provisioning profile with a keychain group on the Mac. With ad-hoc signed test builds macOS asks for keychain access once after every rebuild; with team signing it does not.
- **Download base folder:** any path, default `~/Desktop/TMP/yt-dlp`. Because it is on the Desktop, macOS asks once for access to the Desktop folder; that permission also covers yt-dlp as a child process.
- **Data folder:** `~/Library/Application Support/Video Loader/` (`jobs.json`, `tools/`).
- `Info.plist` (Mac): `NSLocalNetworkUsageDescription`, `NSBonjourServices` (`_videoloader._tcp`, `_videoload-pair._tcp`), `NSAppleEventsUsageDescription`, `NSDesktopFolderUsageDescription`. `Info.plist` (iOS): URL scheme `videoloader`.

## Analysis

- Call: `<yt-dlp> -J --ignore-config --no-cache-dir --no-playlist --flat-playlist --socket-timeout <N> <JS runtime> --ffmpeg-location <helpers> -- <URL>`.
  - `<yt-dlp>` is `yt-dlp_macos` in the unpacked version folder under `tools/yt-dlp/<version>/`.
  - `--ignore-config` always, so that a user's old yt-dlp configuration file cannot change the results.
  - `--flat-playlist`: URLs that turn out to be playlists (channels …) return only the list instead of every video.
- `FormatParser` turns the output into a **reduced `ProbeResult`**: kind (video / playlist / video in playlist), title, duration, thumbnail URL, format list, the master's suggestions and, for playlists, the number of videos. This keeps the message to iOS small.
- Storyboard / `mhtml` formats are dropped.
- **Unknown codec** (e.g. ARD's "H.264" without audio codec, HLS audio tracks at Vimeo/YouTube, direct MP4 links): derived from the file extension (mp4/m4a → H.264/AAC, webm → VP9/Opus) and shown as "H.264?". At equal quality a named codec wins.
- **YouTube auto-dubs:** only the HLS entries are called "… - dubbed-auto"; the https entries of the same language are only called e.g. "German (DE)". The parser transfers the marker by language code.

### Playlists

- If the URL contains `list=` or yt-dlp returns `_type: playlist`, the sheet asks first:
  - for `watch?v=…&list=…`: "Nur dieses Video" or "Ganze Playlist (N Videos)",
  - for pure playlist URLs: confirmation of the whole playlist.
- For `watch?v&list`, `-J --no-playlist` (the video's formats) and `-J --flat-playlist` (count, list) run **in parallel**; both come back in one `ProbeResult`.
- A whole playlist becomes **one job per video**:
  - Every job starts in the analyzing state, runs its own `-J`, chooses automatically without a sheet (in the stored mode) and then downloads.
  - All jobs go into one shared folder.
  - **File name `001 - Title.ext`:** the position comes from `--flat-playlist` and is written as a literal into `-o`. The number of digits follows N, at least 3. (Without the prefix, `--no-overwrites` would silently skip videos with the same title.)
  - `URL.txt` holds the playlist URL; the Finder comment of each video is its own URL.
- The jobs count against the concurrent-downloads limit as usual.

### Format sheet

- If there is **only one sensible combination** (exactly one combined format after filtering, or exactly one video and one audio), the download starts at once without a sheet – on iOS too.
- Otherwise the sheet shows two lists with **all** formats:
  - Video: combined formats are listed here, marked, plus an entry "Kein Video".
  - Audio: with an entry "Kein Audio".
  - The suggestion is preselected. If a combined format is chosen, the audio list is disabled. "Kein Video" and "Kein Audio" together cannot be chosen.
- **Suggestion switch "Beste Qualität | Bestes MP4"** (Mac and iOS; the web app has it too):
  - It only controls the suggestion; switching selects that mode's suggestion. Nothing is **ever re-encoded**.
  - The last mode is remembered: on the Mac per instance, on iOS in the App Group (app and Share Extension share it).
  - It applies to whole playlists too, and a retry that must choose again uses the job's mode.
  - If "Bestes MP4" cannot deliver H.264 + AAC, a note says so (no H.264 / no AAC in this language).
- Below the lists a target line says what will be written, e.g. "MP4 – QuickTime-kompatibel", "MKV – nicht QuickTime-kompatibel, weil VP9/Opus", "Nur Audio – M4A".
- Optional switch "Alternative yt-dlp-Version": visible only when the master has one set up (reported in the snapshot), on **all devices**; it restarts the analysis, and the job remembers the version.

**Presentation:**
- **Mac:** two tables side by side. Video columns `#`, resolution, fps, codec, bitrate, size, hints; audio columns `#`, language, codec, bitrate, size, hints.
  - A column without any value is hidden (fps appears only if at least one format has a frame rate). "Hinweise" takes the remaining width.
  - Columns can be resized; a click on a header sorts ascending/descending. `#` is the suggestion rank (★ = suggestion); sorting by it restores the suggested order. "Kein Video/Audio" always stays on top.
  - Never a horizontal scroll bar: the format sheet is 1100 pt wide and the main window grows when needed (macOS clips wider sheets).
- **iOS:** a segment "Video | Audio" shows one list at a time; switch and target line stay visible above. Sections by resolution (the shorter side, so portrait is "1080p" too) or by language, in the order of their best entry. Rows have two lines.
- **Codec badge colour:** green = QuickTime plays it (MP4), grey = MKV.
- **Reading a format row** (Mac, iOS, web): line 1 names resolution and frame rate, next to it tags such as "mit Ton", "HLS", "DRC" and the codec badge. Line 2 contains only numbers, always "bitrate · size" (audio: size). A missing value is "–", an unknown one "?" (e.g. "1080p · ? fps", groups "Auflösung ?" and "Sprache ?", audio "? kbit/s"). "≈" marks estimates: a bitrate without codec information from yt-dlp (often a nominal value from the file name, e.g. "4000K", `Format.bitrateEstimated`) and a size from `filesize_approx` or bitrate × duration (`Format.sizeEstimated`, `FormatParser.estimateSizes`). A codec guessed from the extension is "H.264?" (`codecGuessed`): outlined grey on iOS and web, grey on the Mac. The Mac keeps a "Hinweise" column instead of tags.
- **Reason for the star:** `FormatSelector.videoReason` compares the suggestion with the best other format of the same resolution and names the first rule that decides (no sign language / audio description, frame rate known, higher frame rate, codec, codec known, higher data rate; in "Bestes MP4" possibly "H.264 für MP4"). The master sends the finished line per mode in `ProbeResult.suggestionReason` / `mp4SuggestionReason`, so the web app needs no selector: "★ Bei gleicher Auflösung entscheidet: Bildrate bekannt (30 fps)". Shown under the tables (Mac), in the suggestion's footer (iOS) and under the mode note (web).
- Sizes in lists are short: from 100 units on without decimals ("587 MB").

**Direct format URL** (Mac, iOS, web): the link symbol at the end of every format row copies the media URL yt-dlp reports for this format to the clipboard at once and shows it selectable with a note (it expires and may be bound to the Server-Mac's IP).
- `FormatParser` keeps the `url` of every kept format, `http(s)` only (`VideoInfo.formatURLs`). `ProbeResult.formatURLs` (optional, `[format ID: URL]`) and `directURL(_:)`. The URLs are only in the analysis result, not in `Format`, jobs or snapshots. Note text `FormatText.directURLNote`. Masters that do not send the field show no symbols.
- **Mac:** a narrow "URL" column at the end of both tables (only when URLs exist); a click copies and opens a popover with the selectable URL and "Nochmals kopieren".
- **iOS:** a link button on the right of every row; a click copies and opens a sheet (selectable URL, "Nochmals kopieren", "Teilen …").
- **Web:** a separate button next to every row (buttons cannot be nested), a dialog over the format sheet with the URL preselected, "Kopieren" and "Teilen …" (if the browser supports it). If the browser refuses the clipboard, only "In die Zwischenablage kopiert" is missing from the note. `formats.js` checks the scheme again.
- There is no download button in the web app: the relay would have to pass the file through from the Mac or store it on the host.

### Selection rules

`FormatSelector` in VideoLoaderKit, fully tested.

**0.** Sign-language versions (e.g. DGS at ZDF) go to the very end of the video choice, like audio description for sound. They stay selectable in the sheet.

**1. Video**, sorted by:
1. highest resolution as **pixel count** (width × height), so portrait videos compare correctly,
2. highest fps,
3. **codec rank:** H.264 > HEVC > AV1 > other compatible (ProRes) > incompatible (VP9 > VP8). AV1 and HEVC only win with a higher resolution or more fps,
4. highest bitrate (`vbr`, else `tbr`), meaningful **only within the same codec**.

`best` is never used. HDR is not a criterion of its own.

**2. Audio:**
1. **Audio description ("descriptive") last**, across all language tiers.
2. **Language tier** from the setting "Sprachreihenfolge Audio": a sortable list of languages and the placeholder **"Original"**, default `[German, Original, English]`. After it come all other real tracks, then **automatic dubs of all languages**.
   - Language: compared by the prefix of the language code, e.g. `de`, `de-DE`, `de-AT` → German.
   - **"Original":** `format_note` contains "original". Otherwise the language with the highest `language_preference`, **but only if exactly one language has that maximum**; otherwise there is no original and the next tier applies.
   - Auto-dub: markers such as "dubbed-auto" in `format_note` / `format_id`.
3. **Codec and bitrate** within the tier:
   - If the chosen video is QuickTime-compatible **or there is no video** (audio only), the best compatible track (e.g. AAC) wins as long as its `abr` is **≥ 75 %** of the best incompatible track (e.g. Opus). Otherwise the higher `abr` wins.
   - If the video is incompatible, the higher `abr` wins.
   - The threshold is a constant in `CompatibilityTable`.
4. On a tie: non-DRC before DRC.

**Mode "Bestes MP4":** the same rules with two restrictions.
- Video: only H.264 formats count, combined ones only with H.264 **and** AAC; among them the best by rule 1 wins. Without any H.264 the normal suggestion applies.
- Audio: the language tiers stay. **Language beats codec.** Within a tier AAC comes before everything else, without the 75 % threshold; a tier without AAC uses its best other track.
- The master sends both suggestions in the `ProbeResult` (`suggestion`, `mp4Suggestion`); without `mp4Suggestion` the apps fall back to `suggestion`. `StartRequest` and `Job` carry the mode (`mode`; missing = best quality).
- The master also sends the full orders (`ProbeResult.videoOrder` / `audioOrder` / `mp4AudioOrder`), so the web app needs no selector of its own.

### Container table

`CompatibilityTable`, one central table that is easy to change:
- QuickTime-compatible video: H.264 (`avc1`), HEVC (`hvc1`/`hev1`), AV1 (`av01`), ProRes.
- QuickTime-compatible audio: AAC (`mp4a`), AC-3, E-AC-3, ALAC, MP3.
- Incompatible: VP9, VP8, Opus, Vorbis. **Opus and FLAC in MP4 count as incompatible**, although AVFoundation plays them; AAC stays preferred.
- Checked with AVFoundation on real YouTube clips: H.264, AV1 and HEVC/`hvc1` play; HEVC/`hev1` and VP9 do not. AAC, AC-3, E-AC-3, ALAC, FLAC and Opus in MP4 play.
- **Always exactly one file.**

| Choice | Arguments |
|---|---|
| Video + audio, both compatible | `-f V+A --merge-output-format mp4` |
| Video + audio, otherwise | `-f V+A --merge-output-format mkv` |
| Combined format, compatible, container ≠ mp4 | `-f K --remux-video mp4` |
| Combined format, incompatible | `-f K --remux-video mkv` (unless it is mkv already) |
| Video only | `-f V`, compatible → `--remux-video mp4`, otherwise original container |
| Audio only | `-f A`, original container (m4a/webm/…), no conversion |
| HEVC in mp4 | additionally the `hvc1` tag: `--ppa 'VideoRemuxer+ffmpeg_o:-tag:v hvc1'`, and the same with `Merger+…` |

### Download command

`CommandBuilder`:

```
<yt-dlp> --ignore-config --no-cache-dir --no-overwrites --no-hls-use-mpegts --socket-timeout <N> \
       --no-mtime --no-playlist \
       --js-runtimes 'quickjs:<bundle>/Contents/Helpers/qjs' \
       -P '<job folder>' -o '<prefix>%(title)s.%(ext)s' \
       --ffmpeg-location '<bundle>/Contents/Helpers' \
       --newline --progress \
       --progress-template 'download:YTP%(progress)j|%(info.format_id)s' \
       --progress-template 'postprocess:YTM%(progress.postprocessor)s' \
       --print 'after_move:YTF%(filepath)s' \
       <format arguments from the table> -- '<URL>'
```

- `<prefix>` is empty or `001 - ` (playlist).
- `--no-mtime`: the video file's modification date is the **download time**, not the upload date.
- `YTP…` and `YTF…` arrive on stdout, `YTM…` and errors on **stderr**. `--print` implies `--quiet`; `--progress` keeps the progress output anyway.
- `YTF…` gives the final file path for the Finder comment and "Im Finder zeigen".
- The phase (video/audio) is recognized from the `format_id` in `YTP` (while merging, `%(info.format_id)s` names the respective part), "merging" from `YTM`.
- Socket timeout: default 30 s.

### Per download

- Folder `<base>/Download  ·  YYYY-MM-DD  ·  HH-MM-SS` (two spaces around each "·"). **Time = creation of the job:** folder and `URL.txt` are created at once, even while the job waits. If the folder exists, ` (2)`, ` (3)` … is appended.
- `URL.txt` with hidden extension (`URLResourceValues.hasHiddenExtension`); its content is only the URL without a trailing newline.
- **Video file:** modification date = download time (`--no-mtime`). **Finder comment = the URL, on the video file only**, set by an `osascript` child process talking to the Finder (an `NSAppleScript` on the main thread would block the whole UI while macOS asks "Video Loader möchte Finder steuern").

### Settings (⌘,)

- **General:** menu bar icon, Dock icon (at least one on), launch at login.
- **Downloads** (master only, read-only on clients): base folder (open panel) and the **share URL** of this folder for clients; max. concurrent downloads (default 3, `0`/empty = unlimited); audio language order; socket timeout.
- **Tools** (master only): installed versions of yt-dlp, ffmpeg and QuickJS-ng, "Jetzt prüfen", choice of the alternative yt-dlp version. On a client the tools row and the "Trennen" explanation describe that yt-dlp is removed and restored.
- **Server:** "Server-URL" (see "Server-Mac"), status (Server-Mac since … / not paired / no server entered / replaced by …), "Als Server-Mac koppeln …", "Entkoppeln"; **"iPhones und Browser"** with kind, way of sign-in and IP, "iPhone hinzufügen …", "Entfernen" (browsers: "Abmelden"); a link to open the web app. Without a server URL the toolbar shows no server status.
- **LAN:** role, paired Macs, disconnect.

## iOS app and Share Extension

**Setup:** without a device token the app only shows "Einrichten": scan the QR code or type the code (see "Setting up an iPhone").

**List:**
- All jobs from the relay (`GET /api/state?since=v`), by long poll while the app is in the foreground.
- Per job: progress bar, cancel, **retry**; plus clear and pull to refresh.
- Connection status with the Server-Mac's name: "<Mac> online", "<Mac> offline – zuletzt gesehen …" or "Kein Server-Mac gekoppelt".

**New download in the app:** URL field and paste button (`UIPasteControl`, so iOS does not ask).

### Share Extension

- Flow: full-screen sheet → analysis (relay → Server-Mac → `yt-dlp -J` → reduced `ProbeResult` back) → playlist question if needed → format choice → send. With only one sensible combination it sends at once.
- **Server-Mac offline:** the sheet shows "Mac nicht erreichbar" at once; nothing is parked. The same applies to "Senden" and to new downloads in the app.
- The extension reads the device token (keychain access group) and the device name (App Group).
- The suggestion comes from the master, which knows the language settings. iOS computes the target line (MP4/MKV) itself with `CompatibilityTable` from VideoLoaderKit.

**Browser sign-in:** `videoloader://web-login?c=<code>` shows "Browser anmelden?" with name, IP and time and the buttons "Ablehnen" / "Anmelden". Without setup the app shows a note. There is no session list in the iOS app; sessions are ended in the web app or on the Mac.

### APNs

- Notifications when a job finishes or fails. Push entitlement and token registration with `POST /api/devices/apns`.

### APNs environment

- In the simulator always `sandbox`.
- On a device the app reads `aps-environment` from the embedded provisioning profile; without one (App Store / TestFlight) it is `production`.
- Because Run builds Release but with development signing, this correctly gives `development`, i.e. sandbox.
- The relay sends per device to `api.sandbox.push.apple.com` or `api.push.apple.com`.

## PHP relay

### Installing

1. Archive the `Web` scheme → `videoloader-<date>-<time>/`.
2. Upload the folder by SFTP into an install folder **outside the docroot**, e.g. `~/videoloader/`.
3. Over SSH: `cd ~/videoloader/videoloader-… && php install.php` (with the host's PHP CLI binary). The script:
   1. creates `dataPath` (with `.htaccess` "Require all denied", likewise in the install folder) and copies the `.p8` there,
   2. creates the SQLite database or migrates its schema,
   3. writes `.htaccess`, `php.ini` and `index.php` into the docroot (with symlinks via `current/`) and copies the web app `app/` there (next to the old one, then swapped),
   4. links the shared error pages folder (see "Error pages"),
   5. switches `current` to the new package atomically, **last**.
   - Foreign files in the docroot abort the install. **An installation never touches data.**
4. **Roll back:** `php ~/videoloader/<previous>/install.php` (only without a schema change).
5. **Reset:** `php reset.php` (asks for the input `RESET`) empties `dataPath`. All tokens end; Server-Mac and iPhones pair again.
6. **Then open the diagnostics:** `https://<baseURL>/api/diag`. It shows only ok/failure, no values, and checks PHP version, SQLite/WAL, write access, **curl with HTTP/2** (for APNs), `dataPath` not reachable from outside, `php.ini` of the package in effect, OPcache (optional), `max_execution_time` long enough, the web app installed and current, error pages linked, the `Authorization` header reaching PHP, and a **long poll over 25 s**. The command line (`php install.php`) may use a different PHP with other settings than the web server; the diagnostics page is what counts.

### Apache and PHP settings

- **`.htaccess`:**
  - Access is blocked by file extension (`.php`, `.ini`, `.json`), and only `index.php` may run PHP. A rule that blocks every name (`<FilesMatch ".">`) would make every API route 403, because Apache checks access for the requested name (`diag` in `/api/diag`) **before** the rewrite to `index.php`. `php -S` in the tests reads no `.htaccess` and cannot show this.
  - `RewriteBase /`: many shared hosts map the subdomain to a folder that is not `DOCUMENT_ROOT`. Without it the rewrite to `index.php` becomes a filesystem-derived URL, is rewritten again and again, and Apache answers 500 after 10 internal redirects.
  - PHP as CGI/FastCGI does not see the `Authorization` header; a `RewriteRule … [E=HTTP_AUTHORIZATION:…]` passes it on.
  - Only `^api/` and the manifest go to `index.php`; `/` and `/app/` are the web app; everything else is 404.
  - Strict CSP for the API, the diagnostics and the web app (`script-src 'self'`, no inline scripts or styles); `Cache-Control: no-cache` for the web app.
- **`web.phpIni`:** `memory_limit` 128M and `post_max_size` 16M (the relay only receives JSON), `cgi.fix_pathinfo` 0, OPcache with a file cache. No `zend_extension = opcache.so`: from PHP 8.5 on OPcache is built in, and loading it by hand would cause a warning.

### Error pages

The relay uses a shared error-pages folder on the host, configured as `web.errorPages` = `{ "path": <absolute path>, "page": "out-of-service" }`.
- The build requires an absolute path ending in a plain folder name and a relative sub path.
- `install.php` aborts if `<path>/<page>` is missing, creates `<docRoot>/<folder name>` as a symlink and records it in its manifest. An existing symlink to the same folder does not count as foreign.
- `.htaccess`: `ErrorDocument 300/401/403/404/500/503 /<folder name>/<page>/`. The start page without the web app, `/index.php` called directly and unknown paths are 404 and show the error page; `/php.ini` is 403; without PHP it is 503.
- The error pages bring their own CSS, inline scripts and logo from another host, so they get no CSP. API and diagnostics keep the strict CSP, and `/api/…` keeps answering JSON (e.g. 401 `unauthorized`, 404 `unknown_route`).

### Database

- SQLite (PDO, WAL mode, `busy_timeout` 5 s) in `<dataPath>/relay.sqlite`. No PHP sessions, to avoid session locks during long polls.
- Tables:
  - `meta` (schema version, instance ID)
  - `agents` (all so far: token hash, Mac ID, Mac name, paired since, last seen, status `active`/`replaced`/`unpaired`, successor and time; at most one `active`)
  - `devices` (device token hash, device ID, name, APNs token, environment, set up, last seen, revoked; `kind` app/web, `via` code/qr/magic, `approved_by`, `ip`, `expires_ms`)
  - `device_codes` (code hash, expiry, failed attempts, used)
  - `login_attempts` (throttle for admin password and codes, per IP or /64)
  - `commands` (probe/start/cancel/retry/clear, status, result, pickup deadline, result deadline)
  - `state` (snapshot JSON + version)
  - `web_logins` and `magic_links` (web app, see there)
- JSON payloads are passed through as objects, so empty objects `{}` do not turn into `[]`.

### Authentication

- **Admin password:** only `POST /api/pair/claim`.
- **Agent token** (per Mac, only obtainable by pairing): only agent endpoints.
- **Device token** (per iPhone, only obtainable with a device code): only app endpoints. A browser's token is a cookie (see "Web app").
- Tokens as `Authorization: Bearer`. HTTPS only.

### Relay endpoints

**Pairing:**
- `POST /api/pair/claim` (password → agent token + APNs key, replaces the old Server-Mac)
- `POST /api/devices/claim` (device code → device token)

**App (iPhone and browser):**
- `POST /api/probe`, `GET /api/probe/{id}` (long poll)
- `POST /api/jobs`, `POST /api/jobs/{id}/cancel`, `POST /api/jobs/{id}/retry`
- `POST /api/clear`, `GET /api/state`, `POST /api/devices/apns`, `POST /api/devices/me` (change device name)
- Probe, jobs and retry answer **at once with `503 agent_offline`** if no Server-Mac is paired or it was not seen for `agentOfflineAfterSeconds`.
- **Probe deadlines:** the Mac must pick up the command within `probePickupSeconds`, otherwise `503 agent_offline`; the result must arrive within `probeResultSeconds` (long because of big playlists), otherwise `504 probe_timeout`.

**Agent (Server-Mac):**
- `GET /api/agent/commands?wait=<s>` (the Mac asks for 50 s; the relay caps every wait at its `longPollSeconds`)
- `POST /api/agent/probe/{id}`
- `POST /api/agent/state`
- `POST /api/agent/event`: triggers APNs. The answer says `push: server` or `push: mac` (see "APNs from the relay").
- `GET /api/agent/devices` (device list with APNs token and environment)
- `POST /api/agent/device-codes`, `POST /api/agent/devices/{id}/revoke`
- `POST /api/agent/unpair`
- All agent endpoints answer `401 agent_replaced` (with successor) or `401 agent_unpaired` when the token is no longer active.

### Long poll

- A loop of at most `longPollSeconds` with checks every 0.5 s, `set_time_limit` to match, `ignore_user_abort`.
- "Last seen" is set when an agent request **arrives**, not during the long poll; otherwise a vanished Mac would count as online for up to `longPollSeconds` longer. Hence `agentOfflineAfterSeconds ≥ longPollSeconds + 5`, which the build checks.
- If the host does not hold 20 s (see diagnostics), lower `longPollSeconds` in `Config.json`.

### APNs from the relay

- JWT ES256 via `openssl_sign` (DER → raw) and curl with HTTP/2, with the `.p8` from `dataPath`.
- Answers `410` / `BadDeviceToken` remove the device's APNs token.
- **Fallback if curl has no HTTP/2:** the relay detects it with `curl_version()` and answers `/api/agent/event` with `push: mac`. The Server-Mac then signs with the key it received at pairing (keychain), fetches the targets with `GET /api/agent/devices` and sends via `URLSession` (HTTP/2). Test switch: a file `test-no-http2` in `dataPath`.

## Web app

The relay's start page `https://<baseURL>/` is a web app (PWA; installing is optional, no offline mode, no service worker) with the iPhone app's functions: list, analysis, format choice, cancel, retry, clear. Without sign-in it shows only the login.

**Relay side (`server/lib/web.php`):**
- A browser is a device with `kind = 'web'`. Its token is in the cookie `vl_session` (`HttpOnly`, `SameSite=Strict`, `Path=/`, `Secure` on https), valid `webSessionDays` after the last use. All app endpoints work unchanged with it.
- **CSRF protection:** every browser request needs the header `X-VideoLoader: 1`; if the browser sends an `Origin`, it must be `baseURL`. A cookie never counts as a bearer token and vice versa.
- **QR login:** `POST /api/web/login` → a code (valid `webLoginSeconds`) and a secret only the browser knows. The page always shows the QR code (also on an iPhone, so another device can approve this browser) and always the link "… oder per App autorisieren", which opens the app directly. The app fetches `GET /api/web/login/<code>` with its token and answers `…/answer` – only yes/no, showing browser, IP and time, no Face ID. The browser waits by long poll; "ok" sets the cookie; an approval works once. At most 30 logins per IP in 10 minutes.
- **Magic link:** `POST /api/web/magic` → `<baseURL>/#magic=<token>`, single use, valid `magicLinkHours`, revocable; offered for copying, sharing or as a QR code and shown only when created. The token is in the fragment: it never reaches the server or its logs. Redeeming is throttled like the codes.
- **Redeeming only after a click:** the page asks "Diesen Browser mit dem Magic-Link anmelden?" with "Abbrechen" / "Anmelden" and sends the token only on the click; before that it only calls `/api/web/me`. Link previews (iMessage, Slack …) and mail scanners sometimes open links in a browser with JavaScript and would otherwise use up the link and get the session themselves. "Abbrechen" keeps the link valid. A second magic link in the same tab replaces the first question.
- **Sessions:** `GET /api/web/sessions` (sessions with kind, way, approved by, IP, last active, "this device"; open magic links), `POST /api/devices/<id>/revoke` (any session), `POST /api/web/logout`. An ended device learns it at once: the long poll on `/api/state` stops with `device_revoked`.
- **Logout** asks first, ends the session and empties the browser as far as possible. `Clear-Site-Data` sends only `"cache", "storage"`, not `"cookies"`: that directive covers the whole registrable domain with all subdomains and would log out of other sites there. Instead the server deletes its own cookie by name, and the web app deletes all other cookies of this host, local/session storage, Cache Storage and IndexedDB.

**Browser side (`Web/app`, no third-party code):**
- `formats.js`: target container, codec names, cells, groups and texts ported from `CompatibilityTable` / `FormatText`. The order comes from the Server-Mac (`ProbeResult.videoOrder` / `audioOrder` / `mp4AudioOrder`), so there is no second FormatSelector.
- `qr.js`: an own QR encoder (byte mode, level M, versions 1–10) instead of a library – nothing to download.
- `install.php` copies `app/` into the docroot; the diagnostics check that it matches the package.

**Background image:** `web.backgroundImage` (see README). The bundled image is `Web/app/background.jpg`, served as `/app/background.jpg`. `build.sh` writes `app/theme.css` with `:root { --bg-image: url("…"); }` (a file of its own, because the CSP allows no inline styles); in the source folder `theme.css` is empty. The image is a fixed layer behind the page (`body::before`, because iOS Safari ignores `background-attachment: fixed`); login card, list column and header are translucent with blur (`backdrop-filter`). Without an image the page is plain.

**Icons:**
- `icon.svg` is the favicon and logo; it switches between light and dark by itself.
- PNG icons are not stored in the project; the `Web` build renders them from `Icon/VideoLoader.icon` with `Web/tools/web-icons.swift` (run via `xcrun swift`, cached under `PROJECT_TEMP_DIR` – in tests `TMPDIR` – keyed by the hash of the icon document and the script):
  - `apple-touch-icon.png` (180), `icon-192.png`, `icon-512.png` with a **transparent** background: the background group is left out and every layer uses its "(dark)" artwork (blue sphere, light blue triangle, like `icon.svg`). `ictool` always puts a fill under the layers, so the icon is rendered twice (on black and on white) and each pixel's opacity is computed from the difference; glass, shadows and highlights stay semi-transparent, and the glass rim of the empty icon shape is faded out. iOS puts the transparent icon on a light or dark plate matching the home screen's icon style.
  - `icon-maskable.png` (1024, opaque, full-bleed): `Background (dark).svg` of the icon document with the same transparent artwork on top. Not `ictool`'s "Dark" rendition: its icon shape differs slightly from Safari's mask and shows as a dark rim in the corners.
- `index.html` has `<link rel="apple-touch-icon">` and `apple-mobile-web-app-title`. Safari does not use SVG for the home screen.
- **The manifest comes from PHP** (`serve_manifest` in `server/lib/core.php`; `.htaccess` routes `/app/manifest.webmanifest` to `index.php`) with `Content-Type: application/manifest+json` and `Vary: User-Agent`; its source is `app/manifest.webmanifest`. It lists the PNGs (`any`). Only for **Safari on the Mac** (`Macintosh` and `Version/… Safari/`, no Chrome/Edge/Firefox/Opera) PHP adds the `maskable` icon: Safari's "Add to Dock" bakes the manifest icon into the web app as a fixed image and would put a transparent icon on a white tile, also in dark mode; a `maskable` icon is used as a fixed tile instead. Chrome on the Mac keeps the transparent icon and macOS draws a tile that follows light/dark; iOS uses the `apple-touch-icon`.
- iPadOS identifies as Safari on the Mac by default and also gets the maskable icon in the manifest; for its home screen it uses the `apple-touch-icon`.
- Icons already added to the home screen or Dock are not updated by the system; add them again.

**App icon:** `Icon/VideoLoader.icon` (Icon Composer) for Mac and iOS. In the dark appearance the triangle uses a gradient #C4E2FF (top) → #86B8FF (bottom) (`Triangle (dark).svg`), so it stands out from the blue sphere; white or very light tones would be replaced by the system with its own blue. `Web/app/icon.svg` uses the same gradient.

## Licenses

- Video Loader is MIT-licensed (`LICENSE`, copyright "Café MegaByte"). Everywhere the apps show a copyright line (Mac and iOS Info.plists, the settings of both apps, the web app's footer) it reads "© 2026 Café MegaByte · MIT-Lizenz" (`AppCopyright` in VideoLoaderKit).
- The Mac app bundles ffmpeg/ffprobe (LGPL 2.1+, built without GPL parts and external libraries) and QuickJS-ng (MIT). `Vendor/Build/licenses.sh` (part of the "Build Helpers and Licenses" phase) copies their license texts straight from the original archives, plus the project's `LICENSE`, into `Contents/Resources/Licenses/`. The app shows them in a window opened from the app menu, "Video Loader › Lizenzen …", together with a note that yt-dlp is downloaded at runtime and not distributed with the app.
- The source code required by the LGPL is the unchanged archive in `Vendor/ffmpeg/` with the build scripts, in every tagged release of the repository, and the same archive at ffmpeg.org.

## Verification

**Automated:**
- **`swift test` in `Packages/VideoLoaderKit`**, against real `-J` fixtures (YouTube with multi-language dubs and auto-dubs, English only, playlist, `watch?v&list`, Vimeo, a single-format case, ARD and ZDF; cleaned of signed URLs and IP addresses). Among others: German auto-dub is skipped; no German → original; ambiguous original (equal `language_preference`) → English; `de-AT` counts as German; same resolution: H.264 beats AV1 and VP9; higher-resolution AV1 beats H.264; portrait 1080×1920 beats 1280×720; AAC 128k beats Opus 160k (≥ 75 %), AAC 96k loses – with video and audio only; one format → no sheet; audio only → no remux; playlist recognized; playlist prefix `001 - ` / `0001 - ` above 999; the table of container arguments; format cells, estimates and the reason line.
- **`WebAppTests`** (JavaScriptCore): cells, target line, MP4 note, groups, start request, direct URL and note of `formats.js` match the Swift kit on all fixtures, including `codecGuessed`, `isPlaceholder`, `tags` and the reason line; every QR code of versions 1–10 from `qr.js` is read by `CIDetector`.
- **Mac Tests:** process groups, job folders, instances, LAN client tool removal (`toolsRemovedForClient`, `toolsRemovedAtClientLaunch`), the relay end to end (pairing, device codes, probe, start, replacement, throttling, revocation, offline detection, pickup deadline, APNs fallback) and the web app sessions (QR login, magic links, session list, logout, CSRF, delivery of the web app, `theme.css`, `background.jpg`, the three PNG icons, the manifest for five browser identifications, `icon-maskable.png`).
- **Live test** (only with `TEST_RUNNER_VIDEOLOADER_LIVE_TESTS=1`): downloads yt-dlp from GitHub and really downloads, merges and checks a short YouTube video.

**Manual checks:**
- **Offline build:** a fresh copy builds all schemes without network and with Xcode only. A swapped archive in `Vendor/<tool>/` (other file name) builds without script changes; the archive stays byte-identical.
- **Builds:** `xcodebuild` for Mac, iOS and Web (build and archive). A missing or incomplete `Config.json` gives an Xcode error. No app bundle contains `web` values or the `.p8`. After an iOS build, app and extension have the same `CFBundleVersion`; the web archive's name matches the number in `server/config.json`.
- **Tools:** first launch downloads yt-dlp (checksum). "Jetzt prüfen" with an artificially old version updates; a running job keeps its version; the alternative version stays pinned.
- **End to end locally:** install the web package with `install.php` into a throw-away docroot and run `php -S` on it; pair the Mac with the admin password; set up the iOS simulator with the code; send a real download; check progress, cancel and retry on both sides. ⌘Q during a download asks, processes end, the next launch resumes. `kill -9` the app: the next launch ends the orphaned yt-dlp group and resumes without a duplicate process. Stop the agent: the Share Extension shows "Mac nicht erreichbar". Close the window: the app keeps running; menu bar and Dock icon can each be turned off, but not both.
- **Limit:** a fresh install has limit 3; with limit 1 and three jobs two wait; `0` or empty runs all.
- **LAN** (second instance): pairing including a wrong code, download from the client, cancel on both sides; pairing with running jobs asks first and the old list is back after disconnecting; quitting the master makes the client reconnect by itself; "Im Finder zeigen" via the share; disconnecting makes the client a master again, not the Server-Mac.
- **Server-Mac:** pair Mac A, start a download from the iPhone, then pair Mac B: A shows "Abgelöst durch B", its download finishes locally, the iPhone sees only B's list and stays set up. Wrong admin password 5× → backoff. Device code expired, 5 failed attempts, used twice → rejected. Remove a device → the iPhone shows "Neu einrichten". Server-Mac A becomes a LAN client → unpaired after the dialog.
- **Notarization:** Archive (Mac) → Developer ID → notarize; on a Mac with Gatekeeper on, the app opens without a warning, downloads the tools and analyzes a video.

## Open points

- "Im Finder zeigen" through an SMB share on a second physical Mac, APNs on a real iPhone, and a notarized app with Gatekeeper on still need checking on real hardware.
- The browser sign-in dialog in the iOS app is built but has not been looked at in the simulator, because opening the link there goes through a system prompt.
- The maskable web app icon on an iPad is untested.
