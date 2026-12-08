#!/bin/zsh
# Video Loader – build script (system tools: zsh, osascript, ditto, openssl; Xcode for the web app icons).
#
#   build.sh web          aggregate target "Web"
#                         ACTION=build   → $BUILT_PRODUCTS_DIR/videoloader-web/
#                         ACTION=install → $DSTROOT$INSTALL_PATH/videoloader-<date>-<time>/  (Product › Archive)
#   build.sh mac <plist>  build phase of the Mac app: the mac section of Config.json as <plist> (defaults without it)
#   build.sh ios <plist>  build phase of the iOS app and the Share Extension: shared + ios as <plist>
#
# Reads only Config/, Icon/ and Web/; writes only to DerivedData or DSTROOT (and a cache of rendered icons in
# PROJECT_TEMP_DIR or TMPDIR). No network, no PHP. The web app icons need Xcode (swift, Icon Composer's ictool).
# VIDEOLOADER_CONFIG may point to another Config.json (tests only).
set -euo pipefail
setopt null_glob extended_glob

SRC="${SRCROOT:-${0:A:h:h}}"
CONFIG="${VIDEOLOADER_CONFIG:-$SRC/Config/Config.json}"
CONFIG_DIR="${CONFIG:h}"
BUILDCONFIG="$SRC/Web/tools/buildconfig.js"

error() {
  print -u2 -- "$1: error: $2"
  exit 1
}

jsrun() {
  /usr/bin/osascript -l JavaScript "$BUILDCONFIG" "$@"
}

# BUILD_NUMBER (yyyyMMdd.HHmmss): the value "Generate Build Number" put into the Info.plists of all targets.
# Outside Xcode (tests) a fresh timestamp in the same format.
build_number() {
  local header="${PROJECT_TEMP_DIR:-}/BuildNumber.c"
  BUILD_NUMBER=""
  if [[ -n "${PROJECT_TEMP_DIR:-}" && -r "$header" ]]; then
    BUILD_NUMBER=$(awk '/BUILD_NUMBER_VALUE/ { print $3 }' "$header")
  fi
  [[ "$BUILD_NUMBER" == <->.<-> ]] || BUILD_NUMBER=$(date '+%Y%m%d.%H%M%S')
}

copy_tree() { # source destination
  mkdir -p "$2"
  /usr/bin/ditto --norsrc --noextattr --noqtn "$1" "$2"
}

# PNG icons of the web app (apple-touch-icon, manifest, maskable for Safari on the Mac), rendered from Icon/VideoLoader.icon by web-icons.swift.
# Cached by the content of the icon document and the script, so later builds and the tests only copy them.
web_icons() { # app dir
  local script="$SRC/Web/tools/web-icons.swift" key cache tmp
  key=$(cd "$SRC" && /usr/bin/find Icon/VideoLoader.icon Web/tools/web-icons.swift -type f -print0 | /usr/bin/sort -z \
        | /usr/bin/xargs -0 /usr/bin/shasum -a 256 | /usr/bin/shasum -a 256)
  cache="${PROJECT_TEMP_DIR:-${TMPDIR:-/tmp}}/videoloader-web-icons/${key%% *}"
  if [[ ! -f "$cache/icon-maskable.png" ]]; then
    tmp="$cache.$$"
    rm -rf "$tmp"
    /usr/bin/xcrun swift "$script" "$tmp" || error "$script" "cannot render the web app icons"
    rm -rf "$cache"
    mv "$tmp" "$cache"
  fi
  cp "$cache/apple-touch-icon.png" "$cache/icon-192.png" "$cache/icon-512.png" "$cache/icon-maskable.png" "$1/"
}

build_web() {
  jsrun check "$CONFIG" web
  build_number
  local keyfile
  keyfile=$(jsrun keyfile "$CONFIG")
  [[ -r "$CONFIG_DIR/$keyfile" ]] || error "$CONFIG" "the APNs key $keyfile is missing in ${CONFIG_DIR} (web.apns.keyFile)"
  if ! /usr/bin/openssl pkey -in "$CONFIG_DIR/$keyfile" -noout 2>/dev/null; then
    error "$CONFIG_DIR/$keyfile" "is not a readable private key (.p8 from the Apple Developer portal)"
  fi

  local bg
  bg=$(jsrun background "$CONFIG")
  if [[ "$bg" == /app/* && ! -f "$SRC/Web/app/${bg#/app/}" ]]; then
    error "$CONFIG" "web.backgroundImage: $bg is not a file in Web/app"
  fi

  local pkg
  if [[ "${ACTION:-build}" == install ]]; then
    # videoloader-<date>-<time> from the build number, e.g. 20261201.183012 → videoloader-2026-12-01-1830
    pkg="${DSTROOT:?}${INSTALL_PATH:-}/videoloader-${BUILD_NUMBER[1,4]}-${BUILD_NUMBER[5,6]}-${BUILD_NUMBER[7,8]}-${BUILD_NUMBER[10,13]}"
  else
    pkg="${VIDEOLOADER_WEB_OUT:-${BUILT_PRODUCTS_DIR:?}/videoloader-web}"
  fi
  rm -rf "$pkg"
  mkdir -p "$pkg/apns"

  cp "$SRC/Web/install.php" "$SRC/Web/reset.php" "$pkg/"
  copy_tree "$SRC/Web/server" "$pkg/server"
  copy_tree "$SRC/Web/templates" "$pkg/templates"
  copy_tree "$SRC/Web/app" "$pkg/app"
  web_icons "$pkg/app"
  cp "$CONFIG_DIR/$keyfile" "$pkg/apns/$keyfile"
  chmod 600 "$pkg/apns/$keyfile"
  jsrun web "$CONFIG" "$pkg" "$BUILD_NUMBER"
  find "$pkg" -name .DS_Store -delete
  print -- "Video Loader web package: $pkg (build $BUILD_NUMBER)"
}

build_plist() { # mac|ios <out>
  local out="${2:?target plist missing}"
  jsrun plist "$CONFIG" "$1" "$out"
}

case "${1:-}" in
  web) build_web ;;
  mac) build_plist mac "${2:-}" ;;
  ios) build_plist ios "${2:-}" ;;
  *) error "$0" "usage: build.sh web | build.sh mac <plist> | build.sh ios <plist>" ;;
esac
