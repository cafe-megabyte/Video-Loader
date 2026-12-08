#!/bin/zsh
# Video Loader – puts the license texts into the Mac app, where "Video Loader › Lizenzen …" shows them:
#   VideoLoader.txt  the project's LICENSE (MIT)
#   ffmpeg.txt       LICENSE.md and COPYING.LGPLv2.1 from the original ffmpeg archive in Vendor/ffmpeg/
#   quickjs-ng.txt   LICENSE from the original QuickJS-ng archive in Vendor/quickjs-ng/
#
#   licenses.sh <output dir>        Xcode: Contents/Resources/Licenses
#
# The texts come straight from the archives, so an updated tool brings its current license along. A file is only
# rewritten when its archive, LICENSE or this script is newer than it.

SCRIPT_DIR="${0:A:h}"
source "$SCRIPT_DIR/common.sh"

OUT="${1:?usage: licenses.sh <output dir>}"
ROOT="${SCRIPT_DIR:h:h}"
SELF="$SCRIPT_DIR/licenses.sh"
mkdir -p "$OUT"

# Prints the file <name> from the top folder of VENDOR_ARCHIVE.
archive_file() { # <name>
  local member
  member=$(/usr/bin/tar -tf "$VENDOR_ARCHIVE" | /usr/bin/awk -F/ -v n="$1" 'NF == 2 && $2 == n { print; exit }')
  [[ -n "$member" ]] || vendor_error "$VENDOR_ARCHIVE" "contains no $1 – check the archive or Vendor/Build/licenses.sh"
  /usr/bin/tar -xOf "$VENDOR_ARCHIVE" "$member"
}

up_to_date() { # <output> <sources...>
  local out="$1" f; shift
  [[ -f "$out" ]] || return 1
  for f in "$@" "$SELF"; do [[ "$out" -nt "$f" ]] || return 1; done
}

[[ -f "$ROOT/LICENSE" ]] || vendor_error "$ROOT/LICENSE" "is missing"
up_to_date "$OUT/VideoLoader.txt" "$ROOT/LICENSE" || cp "$ROOT/LICENSE" "$OUT/VideoLoader.txt"

vendor_find_archive "$ROOT/Vendor/ffmpeg"
if ! up_to_date "$OUT/ffmpeg.txt" "$VENDOR_ARCHIVE"; then
  {
    print -- "ffmpeg and ffprobe, built from the unchanged source archive ${VENDOR_ARCHIVE:t}."
    print -- "License: GNU Lesser General Public License, version 2.1 or later (built without --enable-gpl and"
    print -- "without external libraries)."
    print -- "Source code: https://ffmpeg.org/releases/${VENDOR_ARCHIVE:t} – the same archive and the build script are"
    print -- "part of the Video Loader source code (Vendor/ffmpeg, Vendor/Build)."
    print -- ""
    archive_file LICENSE.md
    print -- ""
    print -- "--------------------------------------------------------------------------------"
    print -- ""
    archive_file COPYING.LGPLv2.1
  } > "$OUT/ffmpeg.txt.tmp" && mv "$OUT/ffmpeg.txt.tmp" "$OUT/ffmpeg.txt"
fi

vendor_find_archive "$ROOT/Vendor/quickjs-ng"
if ! up_to_date "$OUT/quickjs-ng.txt" "$VENDOR_ARCHIVE"; then
  {
    print -- "QuickJS-ng (qjs), built from the unchanged source archive ${VENDOR_ARCHIVE:t}."
    print -- "Source code: https://github.com/quickjs-ng/quickjs"
    print -- ""
    archive_file LICENSE
  } > "$OUT/quickjs-ng.txt.tmp" && mv "$OUT/quickjs-ng.txt.tmp" "$OUT/quickjs-ng.txt"
fi
