#!/usr/bin/env bash
# Compile and link a cross-emitted Linux Blood IR bundle (x86_64 or aarch64) against
# system desktop libraries and pinned wgpu-native v29.0.1.1 (Vulkan).
#
# Usage: scripts/ci-link-linux.sh <ir-dir> <out-bin> <wgpu-out-dir>
set -euo pipefail

[[ $# -eq 3 ]] || { echo "Usage: $0 <ir-dir> <out-bin> <wgpu-out-dir>" >&2; exit 2; }
IR_DIR="$(cd "$1" && pwd)"
OUT_BIN="$2"
WGPU_OUT="$3"
case "$OUT_BIN" in /*) ;; *) OUT_BIN="$PWD/$OUT_BIN" ;; esac
case "$WGPU_OUT" in /*) ;; *) WGPU_OUT="$PWD/$WGPU_OUT" ;; esac

[[ -f "$IR_DIR/MANIFEST.txt" ]] || { echo "Missing $IR_DIR/MANIFEST.txt" >&2; exit 1; }
mkdir -p "$(dirname "$OUT_BIN")" "$WGPU_OUT"

CC="${CC:-}"
if [[ -z "$CC" ]]; then
  for cand in clang-21 clang-20 clang-19 clang; do
    if command -v "$cand" >/dev/null 2>&1; then CC="$cand"; break; fi
  done
fi
[[ -n "$CC" ]] || { echo "Missing clang (>= 19 required for C23 #embed)" >&2; exit 1; }
"$CC" --version | head -n 1

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)
    TRIPLE="x86_64-unknown-linux-gnu"
    MARCH="-march=x86-64-v3"
    WGPU_ZIP="wgpu-linux-x86_64-release.zip"
    WGPU_SHA="95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a"
    ;;
  aarch64)
    TRIPLE="aarch64-unknown-linux-gnu"
    MARCH="-march=armv8.2-a+dotprod+lse"
    WGPU_ZIP="wgpu-linux-aarch64-release.zip"
    WGPU_SHA="015fcdf1dbae82e614a783cc38017e5399ae0927a889fe9b69c9b664bc61b47a"
    ;;
  *) echo "Unsupported Linux arch: $ARCH" >&2; exit 1 ;;
esac

WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/crypt-lin.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/obj" "$WORK/wgpu"

WGPU_URL="https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/${WGPU_ZIP}"
curl --proto '=https' -fsSL --retry 3 --retry-delay 5 -o "$WORK/$WGPU_ZIP" "$WGPU_URL"
printf '%s  %s\n' "$WGPU_SHA" "$WORK/$WGPU_ZIP" | sha256sum -c - >/dev/null
unzip -q "$WORK/$WGPU_ZIP" -d "$WORK/wgpu"

WGPU_HDR="$(find "$WORK/wgpu" -name 'webgpu.h' -print -quit)"
WGPU_SO="$(find "$WORK/wgpu" -name 'libwgpu_native.so' -print -quit)"
[[ -n "$WGPU_HDR" && -n "$WGPU_SO" ]] || { echo "wgpu-native archive missing webgpu.h or libwgpu_native.so" >&2; exit 1; }
WGPU_INC="$(dirname "$(dirname "$WGPU_HDR")")"
WGPU_LIB="$(dirname "$WGPU_SO")"
cp -L "$WGPU_SO" "$WGPU_OUT/libwgpu_native.so"

c_esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}
R_VER="$(c_esc "${CRYPT_RELEASE_VERSION:-0.3.2}")"
R_BLD="$(c_esc "${CRYPT_BUILD_NUMBER:-0}")"
R_PK="$(c_esc "${CRYPT_UPDATE_PUBLIC_KEY:-}")"

PKG_CFLAGS="$(pkg-config --cflags freetype2 harfbuzz fontconfig dbus-1 wayland-client xkbcommon xcb xcb-randr)"
PKG_LIBS="$(pkg-config --libs wayland-client xkbcommon xcb xcb-randr harfbuzz fontconfig freetype2 dbus-1)"

JOBS="$(nproc 2>/dev/null || echo 4)"
cd "$IR_DIR"

sed -n 's/^\([0-9][0-9][0-9][0-9]-[^ ]*\.ll\) [0-9].*/\1/p' MANIFEST.txt | \
  xargs -P "$JOBS" -I {} "$CC" -c -O2 "$MARCH" -ffp-contract=off -Wno-override-module \
    -ffunction-sections -fdata-sections -fPIC "--target=$TRIPLE" "{}" -o "$WORK/obj/{}.o"

# shellcheck disable=SC2086
while IFS= read -r src; do
  [[ -n "$src" ]] || continue
  out="$WORK/obj/$(printf '%s' "$src" | tr '/' '__').o"
  case "$src" in
    *oauth_bundle.c)
      "$CC" -c -O2 -std=c23 "$MARCH" -fPIC "--target=$TRIPLE" \
        '-DCRYPT_GOOGLE_CLIENT_ID=""' \
        '-DCRYPT_GOOGLE_CLIENT_SECRET=""' \
        '-DINBOX_MICROSOFT_APP_ID=""' \
        '-DINBOX_MICROSOFT_TENANT=""' \
        "-DCRYPT_RELEASE_VERSION=\"$R_VER\"" \
        "-DCRYPT_BUILD_NUMBER=\"$R_BLD\"" \
        "-DCRYPT_UPDATE_PUBLIC_KEY=\"$R_PK\"" \
        "$src" -o "$out"
      ;;
    *)
      "$CC" -c -O2 -std=c23 "$MARCH" -fPIC "--target=$TRIPLE" \
        "-I$WGPU_INC" $PKG_CFLAGS \
        -Inative/p0001 -Inative/p0001/linux -Inative/p0001/linux/third_party -Inative/p0001/mac \
        -Inative/p0002 -Inative/p0003/native \
        "$src" -o "$out"
      ;;
  esac
done < <(sed -n 's/^native-src: \([^ ]*\) [0-9].*/\1/p' MANIFEST.txt)

LC_ALL=C ls "$WORK/obj/"*.o > "$WORK/objs.rsp"
# shellcheck disable=SC2086
"$CC" -O2 "--target=$TRIPLE" -fuse-ld=lld -Wl,--gc-sections \
  '-Wl,-rpath,$ORIGIN/../lib/crypt' \
  -o "$OUT_BIN" "@$WORK/objs.rsp" \
  "-L$WGPU_LIB" -lwgpu_native -lsqlite3 -lssl -lcrypto $PKG_LIBS -ldl -lpthread -lm

strip --strip-unneeded "$OUT_BIN"
readelf -d "$OUT_BIN" | grep NEEDED
HOME_TMP="$(mktemp -d)"
trap 'rm -rf "$WORK" "$HOME_TMP"' EXIT
env -i HOME="$HOME_TMP" PATH=/usr/bin:/bin "LD_LIBRARY_PATH=$WGPU_OUT" "$OUT_BIN" --version
[[ -z "$(ls -A "$HOME_TMP")" ]] || { echo "inbox --version wrote into HOME" >&2; exit 1; }
printf 'Linked Linux %s binary: %s (%s bytes)\n' "$ARCH" "$OUT_BIN" "$(wc -c < "$OUT_BIN" | tr -d ' ')"