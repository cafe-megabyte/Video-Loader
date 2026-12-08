#!/bin/zsh
# Video Loader – shared helpers for the vendor build scripts (sourced, not run).
#
# Rules (Plan.md, "Tools"):
#   - Vendor/<tool>/ holds exactly ONE unchanged original source archive; its file name does not matter.
#   - Optional patches in Vendor/<tool>/patches/*.patch are applied to the unpacked copy only (patch -p1).
#   - Everything is unpacked and compiled inside the build folder; the archive stays byte-identical.
#   - A result is rebuilt only when the SHA-256 of archive + patches + build script changes.
#
# Only tools that ship with macOS or Xcode are used. PATH is reduced on purpose, so that nothing from
# Homebrew (/opt/homebrew, /usr/local) can sneak into the build.

set -euo pipefail
setopt null_glob extended_glob

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
DEVELOPER_BIN="$(/usr/bin/xcode-select -p 2>/dev/null)/usr/bin"
[[ -d "$DEVELOPER_BIN" ]] && export PATH="$DEVELOPER_BIN:$PATH"
unset PKG_CONFIG_PATH PKG_CONFIG CPATH LIBRARY_PATH C_INCLUDE_PATH

# Prints an error in the format Xcode shows as a build error and stops.
vendor_error() { # <file> <message>
  print -u2 -- "$1: error: $2"
  exit 1
}

vendor_note() {
  print -- "[vendor] $*"
}

# Sets VENDOR_ARCHIVE to the one archive in <dir>.
vendor_find_archive() { # <dir>
  local dir="$1"
  [[ -d "$dir" ]] || vendor_error "$dir" "folder is missing – place the original source archive here (see Vendor/README.md)"
  local found=("$dir"/*.(tar.gz|tgz|tar.xz|txz|tar.bz2|tbz2|zip)(N.))
  if (( ${#found} != 1 )); then
    vendor_error "$dir" "must contain exactly one source archive (.tar.gz, .tar.xz, .tar.bz2 or .zip), found ${#found}"
  fi
  VENDOR_ARCHIVE="${found[1]}"
}

# Sets VENDOR_KEY: SHA-256 over archive, patches and the given extra files (build scripts).
vendor_key() { # <tool dir> <extra files...>
  local dir="$1"; shift
  local parts=("$VENDOR_ARCHIVE" "$dir"/patches/*.patch(N.) "$@")
  VENDOR_KEY=$(for f in "${parts[@]}"; do /usr/bin/shasum -a 256 "$f" | awk '{print $1}'; done | /usr/bin/shasum -a 256 | awk '{print $1}')
  VENDOR_KEY="${VENDOR_KEY[1,16]}"
}

# Unpacks VENDOR_ARCHIVE into <work>/src and applies the patches. Sets VENDOR_SRC to the top folder.
vendor_unpack() { # <tool dir> <work>
  local dir="$1" work="$2"
  rm -rf "$work/src"
  mkdir -p "$work/src"
  /usr/bin/tar -xf "$VENDOR_ARCHIVE" -C "$work/src" || vendor_error "$VENDOR_ARCHIVE" "cannot be unpacked"
  local tops=("$work"/src/*(N/))
  local all=("$work"/src/*(N))
  if (( ${#tops} == 1 && ${#all} == 1 )); then
    VENDOR_SRC="${tops[1]}"
  else
    VENDOR_SRC="$work/src"
  fi
  local p
  for p in "$dir"/patches/*.patch(N.); do
    vendor_note "patch ${p:t}"
    /usr/bin/patch -p1 -d "$VENDOR_SRC" -i "$p" --forward --silent || vendor_error "$p" "does not apply to ${VENDOR_ARCHIVE:t}"
  done
}

# Architectures and deployment target from Xcode, with sensible defaults for runs outside Xcode.
vendor_arch_flags() {
  VENDOR_ARCHS=(${=${ARCHS:-arm64}})
  VENDOR_MIN="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
  VENDOR_SDK="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
  export SDKROOT="$VENDOR_SDK"
  VENDOR_CC="$(/usr/bin/xcrun --sdk macosx -f clang)"
}

vendor_jobs() {
  /usr/sbin/sysctl -n hw.ncpu 2>/dev/null || print 4
}

# Signs a helper tool with the identity Xcode uses for the app (Hardened Runtime, no entitlements).
# Outside Xcode or with signing switched off, it signs ad hoc.
vendor_sign() { # <file>
  local id="${EXPANDED_CODE_SIGN_IDENTITY:-}"
  [[ -z "$id" || "${CODE_SIGNING_ALLOWED:-YES}" == NO ]] && id="-"
  local ts="--timestamp=none"
  [[ "${ACTION:-build}" == install && "$id" != "-" ]] && ts="--timestamp"
  /usr/bin/codesign --force --sign "$id" --options runtime $ts "$1" >/dev/null 2>&1 || vendor_error "$1" "codesign failed"
}

# Cache folder for a tool's build result. ffmpeg's configure cannot work in paths with spaces (the project is
# called "Video Loader"), so it uses OBJROOT (Xcode keeps that without spaces) and falls back to a folder in
# TMPDIR named after a hash of the path.
vendor_cache_root() { # <tool>
  local base="${OBJROOT:-${PROJECT_TEMP_DIR:-${TMPDIR:-/tmp}/videoloader-vendor}}"
  if [[ "$base" == *[[:space:]]* ]]; then
    base="${TMPDIR:-/tmp}/videoloader-vendor-$(print -rn -- "$base" | /usr/bin/shasum -a 256 | cut -c1-12)"
  fi
  print -r -- "$base/Vendor/$1"
}

