#!/usr/bin/env bash
# Download, SHA-256-verify, and unpack the pinned public Blood 0.0.21 toolchain
# (compiler + std-store + matching pkg/* from anomalyco/blood v0.0.21) into
# .toolchain/blood-0.0.21/ and stage pkg/ in the repository root.
#
# Usage:
#   bash scripts/install-toolchain.sh [--force] [--tarball FILE] [--src-tarball FILE]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="0.0.21"
COMMIT="6a1e4800"
TAG="v${VERSION}"
BLOOD_REPO="${BLOOD_REPOSITORY:-anomalyco/blood}"
STAMP_VERSION="${VERSION}-${COMMIT}+r2"

# Note: anomalyco/blood v0.0.21 publishes platform compiler archives without a separate pkg
# release asset, so pkg/ is fetched from the v0.0.21 tag archive and pinned by SHA-256.
# Switch to the dedicated release asset once upstream publishes one.
SRC_NAME="v${VERSION}.tar.gz"
SRC_SHA256="2cacf1e623235352eae8961b144e359e2839106c75a905e5bcf6b4227dfcd4ee"

case "$(uname -s):$(uname -m)" in
  Darwin:arm64)
    TAR_NAME="blood-${VERSION}-macos-arm64.tar.gz"
    BIN_SHA256="6e9ab48ee402bbec2d22ac5fcf414ab01d2fe5faec5a52c6204df1d299245f5a"
    ;;
  Linux:x86_64)
    TAR_NAME="blood-${VERSION}-linux-x86_64.tar.gz"
    BIN_SHA256="d04da5052614a835d88a8b8f8e6a49d1a0351bdb8d20b0428f71d397247ab53c"
    ;;
  Linux:aarch64|Linux:arm64)
    TAR_NAME="blood-${VERSION}-linux-arm64.tar.gz"
    BIN_SHA256="6b64e1616218c160e4d42788cf559bff881f454b457e60e7df96f60ffa298870"
    ;;
  *)
    printf 'Unsupported platform for Blood %s: %s/%s\n' "$VERSION" "$(uname -s)" "$(uname -m)" >&2
    exit 1
    ;;
esac

DEST="$ROOT/.toolchain/blood-${VERSION}"
STAMP="$DEST/.stamp"
PKG_STAMP="$ROOT/pkg/.stamp"
WANT_STAMP="${STAMP_VERSION}:${BIN_SHA256}:${SRC_SHA256}"

CLEANUPS=()
cleanup() {
  local p
  for p in ${CLEANUPS[@]+"${CLEANUPS[@]}"}; do
    [[ -n "$p" && -e "$p" ]] || continue
    chmod -R u+w "$p" 2>/dev/null || true
    rm -rf "$p"
  done
}
trap cleanup EXIT

sha_check() {
  local want="$1" file="$2"
  if command -v shasum >/dev/null 2>&1; then
    printf '%s  %s\n' "$want" "$file" | shasum -a 256 -c - >/dev/null
  else
    printf '%s  %s\n' "$want" "$file" | sha256sum -c - >/dev/null
  fi
}

# Replace target directory via rename-aside backup so an interrupted swap never drops target.
swap_dir() {
  local src="$1" dst="$2" parent bak=""
  parent="$(dirname "$dst")"
  mkdir -p "$parent"
  if [[ -e "$dst" ]]; then
    bak="$(mktemp -d "$parent/.swap-old.XXXXXX")"
    rmdir "$bak"
    mv "$dst" "$bak"
    CLEANUPS+=("$bak")
  fi
  if ! mv "$src" "$dst"; then
    if [[ -n "$bak" && -e "$bak" ]]; then mv "$bak" "$dst" || true; fi
    exit 1
  fi
}

FORCE=0
LOCAL_TARBALL=""
LOCAL_SRC=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --tarball) LOCAL_TARBALL="$2"; shift 2 ;;
    --src-tarball) LOCAL_SRC="$2"; shift 2 ;;
    *) printf 'usage: scripts/install-toolchain.sh [--force] [--tarball FILE] [--src-tarball FILE]\n' >&2; exit 2 ;;
  esac
done

fetch_file() {
  local url="$1" out="$2"
  printf 'Downloading %s...\n' "$url" >&2
  curl --proto '=https' --tlsv1.2 --proto-redir '=https' \
    -fsSL --retry 3 --retry-delay 5 --connect-timeout 15 --max-time 300 \
    -o "$out" "$url"
}

if [[ "$FORCE" -ne 0 || ! -x "$DEST/bin/blood" || ! -d "$DEST/bin/std-store" \
      || ! -d "$DEST/pkg/ui" || ! -d "$DEST/pkg/http" \
      || ! -f "$STAMP" || "$(cat "$STAMP")" != "$WANT_STAMP" ]]; then
  TMP_BASE="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
  mkdir -p "$TMP_BASE" "$ROOT/.toolchain"
  TMP_DL="$(mktemp -d "$TMP_BASE/crypt-tc.XXXXXX")"
  STAGE="$(mktemp -d "$ROOT/.toolchain/.stage.XXXXXX")"
  CLEANUPS+=("$TMP_DL" "$STAGE")

  TAR_PATH="$TMP_DL/$TAR_NAME"
  if [[ -n "$LOCAL_TARBALL" ]]; then
    cp "$LOCAL_TARBALL" "$TAR_PATH"
  else
    fetch_file "https://github.com/${BLOOD_REPO}/releases/download/${TAG}/${TAR_NAME}" "$TAR_PATH"
  fi
  sha_check "$BIN_SHA256" "$TAR_PATH"

  SRC_PATH="$TMP_DL/$SRC_NAME"
  if [[ -n "$LOCAL_SRC" ]]; then
    cp "$LOCAL_SRC" "$SRC_PATH"
  else
    fetch_file "https://github.com/${BLOOD_REPO}/archive/refs/tags/${TAG}.tar.gz" "$SRC_PATH"
  fi
  sha_check "$SRC_SHA256" "$SRC_PATH"

  mkdir -p "$STAGE/bin"
  tar -xzf "$TAR_PATH" -C "$STAGE/bin"
  chmod +x "$STAGE/bin/blood"
  [[ -d "$STAGE/bin/std-store" ]] || { echo "Compiler archive missing std-store/" >&2; exit 1; }

  tar -xzf "$SRC_PATH" -C "$STAGE" --strip-components=1 -- \
    "blood-${VERSION}/pkg/abi" \
    "blood-${VERSION}/pkg/tls" \
    "blood-${VERSION}/pkg/diff" \
    "blood-${VERSION}/pkg/verify" \
    "blood-${VERSION}/pkg/schedule" \
    "blood-${VERSION}/pkg/http" \
    "blood-${VERSION}/pkg/ui" \
    "blood-${VERSION}/pkg/image"

  # Expose minimal buffer/head helpers on http.Reader (plain/body/head are priv in v0.0.21) for libs/provider.
  FETCH_BLOOD="$STAGE/pkg/http/h1/fetch.blood"
  ANCHOR='pub fn http.Reader.consumed(r: http.Reader) -> u64 {'
  grep -Fq "$ANCHOR" "$FETCH_BLOOD" || { echo "Unexpected pkg/http/h1/fetch.blood layout" >&2; exit 1; }
  awk '
    !done && index($0, "pub fn http.Reader.consumed(r: http.Reader) -> u64 {") {
      print "pub fn http.Reader.push_bytes(mut r: http.Reader, bytes: [u8]) { r.plain.push_bytes(bytes) }"
      print "pub fn http.Reader.plain_len(r: http.Reader) -> u64 { r.plain.len() }"
      print "pub fn http.Reader.plain_view(r: http.Reader) -> [u8] from { r } { r.plain.view_of() }"
      print "pub fn http.Reader.reserve_plain(mut r: http.Reader, cap: u64) { r.plain.reserve(cap) }"
      print "pub fn http.Reader.zeroize_plain(mut r: http.Reader) { r.plain.zeroize() }"
      print "pub fn http.Reader.reserve_body(mut r: http.Reader, cap: u64) { r.body.reserve(cap) }"
      print "pub fn http.Reader.zeroize_body(mut r: http.Reader) { r.body.zeroize() }"
      print "pub fn http.Reader.head_cloned(r: http.Reader) -> Option<http.ReplyHead> { r.head.clone() }"
      print ""
      done = 1
    }
    { print }
  ' "$FETCH_BLOOD" > "$FETCH_BLOOD.tmp"
  mv "$FETCH_BLOOD.tmp" "$FETCH_BLOOD"
  grep -Fq 'pub fn http.Reader.head_cloned(' "$FETCH_BLOOD" || { echo "Failed to patch pkg/http/h1/fetch.blood" >&2; exit 1; }

  printf '%s\n' "$WANT_STAMP" > "$STAGE/pkg/.stamp"
  printf '%s\n' "$WANT_STAMP" > "$STAGE/.stamp"
  swap_dir "$STAGE" "$DEST"
  printf 'Installed Blood %s (%s) into %s\n' "$VERSION" "$COMMIT" "$DEST" >&2
fi

mkdir -p "$ROOT/.blood"
if [[ "$FORCE" -ne 0 || ! -d "$ROOT/pkg/ui" || ! -d "$ROOT/pkg/http" \
      || ! -f "$PKG_STAMP" || "$(cat "$PKG_STAMP")" != "$WANT_STAMP" ]]; then
  [[ -d "$DEST/pkg/ui" && -d "$DEST/pkg/http" ]] || { echo "Toolchain missing pkg/ui or pkg/http" >&2; exit 1; }
  PKG_STAGE="$(mktemp -d "$ROOT/.blood/pkg-stage.XXXXXX")"
  CLEANUPS+=("$PKG_STAGE")
  cp -R "$DEST/pkg" "$PKG_STAGE/pkg"
  swap_dir "$PKG_STAGE/pkg" "$ROOT/pkg"
fi