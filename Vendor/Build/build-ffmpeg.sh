#!/bin/zsh
# Video Loader – builds `ffmpeg` and `ffprobe` from Vendor/ffmpeg/ (source archive from ffmpeg.org).
#
#   build-ffmpeg.sh <output dir>            Xcode: output dir = Contents/Helpers
#   build-ffmpeg.sh <output dir> <archive>  test: build a given archive instead of Vendor/ffmpeg/
#
# Only built-in codecs, no external libraries (--disable-autodetect). Explicitly switched on are parts of
# macOS itself: zlib, bzlib, iconv, Secure Transport (https), VideoToolbox and AudioToolbox.
# yt-dlp needs ffmpeg for merging and remuxing (stream copy) and ffprobe for inspecting files.
# Self-test: encode a short test clip with built-in encoders, remux it to MKV and MP4 and read it back with ffprobe.

SCRIPT_DIR="${0:A:h}"
source "$SCRIPT_DIR/common.sh"

OUT="${1:?usage: build-ffmpeg.sh <output dir> [archive]}"
TOOL_DIR="${SCRIPT_DIR:h}/ffmpeg"

# ---- configure options (the only place to change) -----------------------------------------------------
FF_OPTIONS=(
  --disable-autodetect
  --enable-zlib --enable-bzlib --enable-iconv
  --enable-securetransport
  --enable-videotoolbox --enable-audiotoolbox
  --enable-pthreads
  --disable-ffplay --disable-doc --disable-debug
  --enable-static --disable-shared
  --enable-pic
)
# ------------------------------------------------------------------------------------------------------

if [[ -n "${2:-}" ]]; then
  VENDOR_ARCHIVE="${2:A}"
else
  vendor_find_archive "$TOOL_DIR"
fi
vendor_arch_flags
vendor_key "$TOOL_DIR" "$SCRIPT_DIR/build-ffmpeg.sh" "$SCRIPT_DIR/common.sh"
VENDOR_KEY="$VENDOR_KEY-${(j:_:)VENDOR_ARCHS}-$VENDOR_MIN"

CACHE_ROOT="$(vendor_cache_root ffmpeg)"
CACHE="$CACHE_ROOT/$VENDOR_KEY"
FAIL_HINT="the build of ffmpeg (${VENDOR_ARCHIVE:t}) failed – see the log above and Vendor/Build/build-ffmpeg.sh"

selftest() { # <dir with ffmpeg and ffprobe>
  local d="$1" t
  t=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/videoloader-ffmpeg-test.XXXXXX")
  {
    "$d/ffmpeg" -hide_banner -loglevel error -f lavfi -i testsrc=duration=1:size=320x240:rate=25 \
      -f lavfi -i sine=frequency=440:duration=1 -c:v mpeg4 -c:a aac -shortest "$t/a.mp4" &&
    "$d/ffmpeg" -hide_banner -loglevel error -i "$t/a.mp4" -map 0 -c copy "$t/b.mkv" &&
    "$d/ffmpeg" -hide_banner -loglevel error -i "$t/b.mkv" -map 0 -c copy -movflags +faststart "$t/c.mp4" &&
    [[ "$("$d/ffprobe" -v error -show_entries stream=codec_name -of csv=p=0 "$t/c.mp4" | tr '\n' ' ')" == "mpeg4 aac " ]]
  }
  local r=$?
  rm -rf "$t"
  return $r
}

if [[ ! -x "$CACHE/ffmpeg" || ! -x "$CACHE/ffprobe" ]] || ! selftest "$CACHE"; then
  vendor_note "ffmpeg: building ${VENDOR_ARCHIVE:t} (${(j: :)VENDOR_ARCHS}) – this takes a few minutes once"
  rm -rf "$CACHE"
  WORK="$CACHE.work"
  rm -rf "$WORK"
  mkdir -p "$WORK"
  vendor_unpack "$TOOL_DIR" "$WORK"
  SRC="$VENDOR_SRC"
  [[ -x "$SRC/configure" ]] || vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (no configure script – wrong archive?)"
  MAKE="$(/usr/bin/xcrun -f make 2>/dev/null || print /usr/bin/make)"
  for arch in "${VENDOR_ARCHS[@]}"; do
    b="$WORK/build-$arch"
    mkdir -p "$b"
    flags="-arch $arch -isysroot $VENDOR_SDK -mmacosx-version-min=$VENDOR_MIN"
    cross=()
    [[ "$arch" != "$(/usr/bin/uname -m)" ]] && cross=(--enable-cross-compile --target-os=darwin)
    ( cd "$b" && "$SRC/configure" --cc="$VENDOR_CC" --arch="$arch" "${cross[@]}" \
        --extra-cflags="$flags" --extra-ldflags="$flags" --extra-libs="-liconv" --pkg-config=false "${FF_OPTIONS[@]}" >"$b/configure.out" 2>&1 ) \
      || { tail -30 "$b/configure.out" >&2; [[ -f "$b/ffbuild/config.log" ]] && tail -30 "$b/ffbuild/config.log" >&2; vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (configure)"; }
    ( cd "$b" && "$MAKE" -j"$(vendor_jobs)" ffmpeg ffprobe >"$b/make.out" 2>&1 ) \
      || { tail -40 "$b/make.out" >&2; vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (make)"; }
  done
  mkdir -p "$WORK/out"
  for p in ffmpeg ffprobe; do
    thin=("$WORK"/build-*/$p)
    if (( ${#thin} == 1 )); then
      cp "${thin[1]}" "$WORK/out/$p"
    else
      /usr/bin/lipo -create -output "$WORK/out/$p" "${thin[@]}"
    fi
    /usr/bin/strip -x "$WORK/out/$p"
    /usr/bin/codesign --force --sign - "$WORK/out/$p" >/dev/null 2>&1 || true
  done
  selftest "$WORK/out" || vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (self-test failed)"
  "$WORK/out/ffmpeg" -hide_banner -version | head -1 | awk '{print $3}' > "$WORK/out/VERSION"
  mv "$WORK/out" "$CACHE"
  rm -rf "$WORK"
  vendor_note "ffmpeg $(cat "$CACHE/VERSION"): built and self-tested"
else
  vendor_note "ffmpeg: up to date ($(cat "$CACHE/VERSION"))"
fi

mkdir -p "$OUT"
for p in ffmpeg ffprobe; do
  cp "$CACHE/$p" "$OUT/$p"
  vendor_sign "$OUT/$p"
done
