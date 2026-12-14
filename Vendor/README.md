# Third-party code (Vendor)

Ground rule: building needs **only Xcode**. Third-party code lives here only as an **unchanged original source archive**, with the file name the download gave it. Xcode unpacks and compiles it inside the build folder (scripts in `Vendor/Build/`). The archive stays byte-identical.

| Tool | Version | License | Archive | Download |
|---|---|---|---|---|
| ffmpeg / ffprobe | 9.1 | LGPL 2.1+ (as built: without `--enable-gpl`, without external libraries) | `ffmpeg/ffmpeg-9.1.tar.xz` | https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz |
| QuickJS-ng (`qjs`) | 0.18.0 | MIT | `quickjs-ng/quickjs-0.18.0.tar.gz` | https://github.com/quickjs-ng/quickjs/archive/refs/tags/v0.18.0.tar.gz |

SHA-256 of the archives:

```
1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433  ffmpeg/ffmpeg-9.1.tar.xz
28bcd89aa3683fd2a946537e5ce3f11cc46b5cbf3383c7561aaef3df5ff9f1dd  quickjs-ng/quickjs-0.18.0.tar.gz
```

**Not here:** yt-dlp. On first launch the Mac app downloads the official `yt-dlp_macos.zip` (yt-dlp's GitHub release, with its own Python), checks it against `SHA2-256SUMS` and the GitHub digest, unpacks it once to `~/Library/Application Support/Video Loader/tools/yt-dlp/<version>/` and deletes the ZIP. It is the only exception to "no binaries".

## Updating

1. Download the new original archive, delete the old one in `Vendor/<tool>/` and put the new one there. **Exactly one archive per folder**; the file name does not matter (`.tar.gz`, `.tar.xz`, `.tar.bz2`, `.zip`).
2. Update the table above (version, URL, SHA-256).
3. Build in Xcode. The script notices the change by its checksum and rebuilds once (ffmpeg ≈ 1 minute, QuickJS-ng a few seconds). Without a change the result stays in the build folder.

If the bundled build scripts no longer fit, patches go to `Vendor/<tool>/patches/*.patch` (`patch -p1` format). They are applied to the unpacked copy only.

## How it is built

- `Build/common.sh`: finds the one archive, forms the cache key (SHA-256 of archive, patches and script), unpacks with `tar`, patches, signs. `PATH` holds only system and Xcode folders, so nothing from Homebrew leaks in.
- `Build/build-ffmpeg.sh`: `configure --disable-autodetect` and only parts of macOS itself (zlib, bzlib, iconv, Secure Transport for https, VideoToolbox, AudioToolbox). No external codecs: merging and remuxing only copy streams. Self-test: encode a test clip, remux it to MKV and MP4, read it with ffprobe.
- `Build/build-quickjs.sh`: **without CMake**. No fixed file list: `qjs.c` plus every `.c` file in the top folder and in `gen/` that compiles here and has no `main()` of its own goes into a static library; the linker takes only what `qjs` needs. Self-test with a small script. The same unchanged script builds QuickJS-ng 0.16.2, 0.17.0 and 0.18.0.
- The results are signed (Developer ID or Xcode's development certificate, Hardened Runtime, no entitlements) and placed in `Video Loader.app/Contents/Helpers/`.
- `Build/licenses.sh`: copies the license texts straight from the archives (ffmpeg: `LICENSE.md` and `COPYING.LGPLv2.1`, QuickJS-ng: `LICENSE`) and the project's `LICENSE` into `Video Loader.app/Contents/Resources/Licenses/`; the app shows them under Video Loader › Lizenzen … .

If a build or self-test fails, Xcode shows a clear error. A broken tool never ends up in the bundle.

**Fallback** (only if ever needed): CMake as a source archive in `Vendor/cmake/`, and QuickJS-ng built with its official build system.

## Licenses

ffmpeg is built as LGPL 2.1+ (no `--enable-gpl`, no external libraries). When the Mac app is distributed, the LGPL requires its license text (shown in the app) and access to the source code: the unchanged archive in this folder, the build scripts in `Build/` and the ffmpeg.org download above. If patches are ever added, they are part of the source code too. QuickJS-ng is MIT-licensed; its notice is shown in the app as well.
