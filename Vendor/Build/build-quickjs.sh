#!/bin/zsh
# Video Loader – builds `qjs` (QuickJS-ng) from Vendor/quickjs-ng/ WITHOUT CMake.
#
#   build-quickjs.sh <output dir>            Xcode: output dir = where qjs is placed (Contents/Helpers)
#   build-quickjs.sh <output dir> <archive>  test: build a given archive instead of Vendor/quickjs-ng/
#
# No fixed file list (so that updates build without changes to this script):
#   1. qjs.c is the command line program.
#   2. Every other .c file in the top folder and in gen/ is a candidate. Files that do not compile on this
#      platform (fuzzer, WASI, test drivers) are skipped, objects that define their own main() (qjsc, tests,
#      examples) are dropped.
#   3. The rest goes into a static library. The linker takes from it only what qjs.c really needs, so
#      unrelated sources that happen to compile do not end up in qjs.
#   4. Self-test: qjs runs a small script and must print the expected line. A broken qjs never reaches the bundle.
# Platform switches and compiler flags are below in ONE place.

SCRIPT_DIR="${0:A:h}"
source "$SCRIPT_DIR/common.sh"

OUT="${1:?usage: build-quickjs.sh <output dir> [archive]}"
TOOL_DIR="${SCRIPT_DIR:h}/quickjs-ng"

# ---- platform switches and flags (the only place to change) ----------------------------------------
QJS_DEFINES=(-D_GNU_SOURCE -DQUICKJS_NG_BUILD)
QJS_CFLAGS=(-O2 -funsigned-char -fno-strict-aliasing -w)
QJS_LIBS=(-lm -lpthread)
# ------------------------------------------------------------------------------------------------------

if [[ -n "${2:-}" ]]; then
  VENDOR_ARCHIVE="${2:A}"
else
  vendor_find_archive "$TOOL_DIR"
fi
vendor_arch_flags
vendor_key "$TOOL_DIR" "$SCRIPT_DIR/build-quickjs.sh" "$SCRIPT_DIR/common.sh"
VENDOR_KEY="$VENDOR_KEY-${(j:_:)VENDOR_ARCHS}-$VENDOR_MIN"

CACHE_ROOT="$(vendor_cache_root quickjs-ng)"
CACHE="$CACHE_ROOT/$VENDOR_KEY"
FAIL_HINT="the build of QuickJS-ng (${VENDOR_ARCHIVE:t}) failed – its source layout has probably changed; see Vendor/Build/build-quickjs.sh"

selftest() { # <qjs>
  local got
  got=$("$1" -e 'console.log([1,2,3].map(x => x * 2).join(","), JSON.stringify({a: [1, "x"]}), /a(b+)/.exec("xabbb")[1], (2n ** 64n).toString(), typeof Promise)' 2>&1) || true
  [[ "$got" == '2,4,6 {"a":[1,"x"]} bbb 18446744073709551616 function' ]]
}

if [[ ! -x "$CACHE/qjs" ]] || ! selftest "$CACHE/qjs"; then
  vendor_note "QuickJS-ng: building ${VENDOR_ARCHIVE:t} (${(j: :)VENDOR_ARCHS})"
  rm -rf "$CACHE"
  WORK="$CACHE.work"
  rm -rf "$WORK"
  mkdir -p "$WORK"
  vendor_unpack "$TOOL_DIR" "$WORK"
  SRC="$VENDOR_SRC"
  [[ -f "$SRC/qjs.c" && -f "$SRC/quickjs.h" ]] || vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (qjs.c or quickjs.h not found)"

  candidates=("$SRC"/*.c(N.) "$SRC"/gen/*.c(N.))
  thin=()
  for arch in "${VENDOR_ARCHS[@]}"; do
    obj="$WORK/obj-$arch"
    mkdir -p "$obj"
    common=(-arch "$arch" -isysroot "$VENDOR_SDK" -mmacosx-version-min="$VENDOR_MIN" -I"$SRC" "${QJS_DEFINES[@]}" "${QJS_CFLAGS[@]}")
    "$VENDOR_CC" "${common[@]}" -c "$SRC/qjs.c" -o "$obj/qjs.o" 2>"$WORK/qjs.log" \
      || { cat "$WORK/qjs.log" >&2; vendor_error "$SRC/qjs.c" "$FAIL_HINT (qjs.c does not compile)"; }

    lib_objs=()
    pids=()
    for c in "${candidates[@]}"; do
      [[ "${c:t}" == qjs.c ]] && continue
      name="${${c#$SRC/}//\//_}"
      ( "$VENDOR_CC" "${common[@]}" -c "$c" -o "$obj/${name%.c}.o" 2>"$obj/${name%.c}.log" || rm -f "$obj/${name%.c}.o" ) &
      pids+=($!)
      if (( ${#pids} >= $(vendor_jobs) )); then wait "${pids[1]}"; shift pids; fi
    done
    wait
    skipped=()
    for c in "${candidates[@]}"; do
      [[ "${c:t}" == qjs.c ]] && continue
      name="${${c#$SRC/}//\//_}"
      o="$obj/${name%.c}.o"
      if [[ ! -f "$o" ]]; then
        skipped+=("${c#$SRC/} (does not compile here)")
        continue
      fi
      if /usr/bin/nm -g --defined-only "$o" 2>/dev/null | awk '{print $NF}' | grep -qx '_main'; then
        skipped+=("${c#$SRC/} (own main)")
        continue
      fi
      lib_objs+=("$o")
    done
    vendor_note "QuickJS-ng ($arch): library from ${#lib_objs} files; left out: ${(j:, :)skipped}"
    /usr/bin/libtool -static -no_warning_for_no_symbols -o "$obj/libqjs.a" "${lib_objs[@]}" 2>/dev/null \
      || vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (libtool)"
    "$VENDOR_CC" -arch "$arch" -isysroot "$VENDOR_SDK" -mmacosx-version-min="$VENDOR_MIN" \
      -o "$obj/qjs" "$obj/qjs.o" "$obj/libqjs.a" "${QJS_LIBS[@]}" -Wl,-dead_strip 2>"$WORK/link.log" \
      || { cat "$WORK/link.log" >&2; vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (link failed – a needed source file may be missing or not compile)"; }
    thin+=("$obj/qjs")
  done
  mkdir -p "$WORK/out"
  if (( ${#thin} == 1 )); then
    cp "${thin[1]}" "$WORK/out/qjs"
  else
    /usr/bin/lipo -create -output "$WORK/out/qjs" "${thin[@]}"
  fi
  /usr/bin/strip -x "$WORK/out/qjs"
  /usr/bin/codesign --force --sign - "$WORK/out/qjs" >/dev/null 2>&1 || true
  selftest "$WORK/out/qjs" || vendor_error "$VENDOR_ARCHIVE" "$FAIL_HINT (self-test failed)"
  version=$(sed -n 's/^#define QJS_VERSION_STRING *"\(.*\)"/\1/p' "$SRC/quickjs.h" | head -1)
  [[ -z "$version" ]] && version=$("$WORK/out/qjs" -h 2>&1 | sed -n 's/^QuickJS-ng version \([^ ]*\).*/\1/p' | head -1)
  print -- "${version:-unknown}" > "$WORK/out/VERSION"
  mv "$WORK/out" "$CACHE"
  rm -rf "$WORK"
  vendor_note "QuickJS-ng ${version:-?}: built and self-tested"
else
  vendor_note "QuickJS-ng: up to date ($(cat "$CACHE/VERSION"))"
fi

mkdir -p "$OUT"
cp "$CACHE/qjs" "$OUT/qjs"
vendor_sign "$OUT/qjs"
