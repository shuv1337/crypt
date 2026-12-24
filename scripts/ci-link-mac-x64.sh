#!/usr/bin/env bash
# Compile and LTO-link a cross-emitted x86_64-apple-darwin Blood IR bundle into a
# standalone macOS Intel executable linking strictly against system libraries.
# Full LTO resolves cross-shard @.site_.fn_* Mach-O relative blame-site pointers.
#
# Usage: scripts/ci-link-mac-x64.sh <ir-dir> <out-bin>
set -euo pipefail

[[ $# -eq 2 ]] || { echo "Usage: $0 <ir-dir> <out-bin>" >&2; exit 2; }
IR_DIR="$(cd "$1" && pwd)"
OUT_BIN="$2"
case "$OUT_BIN" in /*) ;; *) OUT_BIN="$PWD/$OUT_BIN" ;; esac

[[ -f "$IR_DIR/MANIFEST.txt" ]] || { echo "Missing $IR_DIR/MANIFEST.txt" >&2; exit 1; }
mkdir -p "$(dirname "$OUT_BIN")"

WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/crypt-x64.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/obj"

c_esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}
R_VER="$(c_esc "${CRYPT_RELEASE_VERSION:-0.3.2}")"
R_BLD="$(c_esc "${CRYPT_BUILD_NUMBER:-0}")"
R_PK="$(c_esc "${CRYPT_UPDATE_PUBLIC_KEY:-}")"
export WORK R_VER R_BLD R_PK

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
cd "$IR_DIR"

sed -n 's/^\([0-9][0-9][0-9][0-9]-[^ ]*\.ll\) [0-9].*/\1/p' MANIFEST.txt | \
  xargs -P "$JOBS" -I {} clang -c -O2 -march=x86-64-v3 -ffp-contract=off -Wno-override-module \
    --target=x86_64-apple-macosx15.0 -flto "{}" -o "$WORK/obj/{}.o"

while IFS= read -r src; do
  [[ -n "$src" ]] || continue
  out="$WORK/obj/$(printf '%s' "$src" | tr '/' '__').o"
  case "$src" in
    *oauth_bundle.c)
      clang -c -O2 -std=c23 -march=x86-64-v3 --target=x86_64-apple-macosx15.0 \
        '-DCRYPT_GOOGLE_CLIENT_ID=""' \
        '-DCRYPT_GOOGLE_CLIENT_SECRET=""' \
        '-DINBOX_MICROSOFT_APP_ID=""' \
        '-DINBOX_MICROSOFT_TENANT=""' \
        "-DCRYPT_RELEASE_VERSION=\"$R_VER\"" \
        "-DCRYPT_BUILD_NUMBER=\"$R_BLD\"" \
        "-DCRYPT_UPDATE_PUBLIC_KEY=\"$R_PK\"" \
        "$src" -o "$out"
      ;;
    *.m)
      clang -c -O2 -fobjc-arc -std=c23 -march=x86-64-v3 --target=x86_64-apple-macosx15.0 \
        -Inative/p0001 -Inative/p0001/mac -Inative/p0003/native \
        "$src" -o "$out"
      ;;
    *.c)
      clang -c -O2 -std=c23 -march=x86-64-v3 --target=x86_64-apple-macosx15.0 \
        -Inative/p0001 -Inative/p0001/mac -Inative/p0002 -Inative/p0003/native \
        "$src" -o "$out"
      ;;
  esac
done < <(sed -n 's/^native-src: \([^ ]*\) [0-9].*/\1/p' MANIFEST.txt)

LC_ALL=C ls "$WORK/obj/"*.o > "$WORK/objs.rsp"
clang -O2 -flto --target=x86_64-apple-macosx15.0 -Wl,-dead_strip \
  -o "$OUT_BIN" -Wl,-filelist,"$WORK/objs.rsp" \
  -lsqlite3 -lm \
  -framework AppKit -framework UniformTypeIdentifiers -framework Network \
  -framework CoreGraphics -framework ImageIO -framework UserNotifications \
  -framework Security -framework LocalAuthentication -framework ServiceManagement \
  -framework Contacts -framework Quartz -framework Metal -framework QuartzCore \
  -framework CoreText -framework Carbon -framework CoreVideo -framework IOSurface \
  -framework Foundation

strip -x "$OUT_BIN"
[[ "$(lipo -archs "$OUT_BIN")" == "x86_64" ]] || { echo "Expected x86_64 Mach-O" >&2; exit 1; }
bad="$(otool -L "$OUT_BIN" | awk 'NR>1 && $1 !~ /^\/usr\/lib\// && $1 !~ /^\/System\/Library\// {print $1}')"
if [[ -n "$bad" ]]; then
  printf 'Disallowed dynamic libraries in %s:\n%s\n' "$OUT_BIN" "$bad" >&2
  exit 1
fi
printf 'Linked macOS x64 binary: %s (%s bytes)\n' "$OUT_BIN" "$(wc -c < "$OUT_BIN" | tr -d ' ')"