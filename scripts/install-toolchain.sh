#!/usr/bin/env bash
# Download, SHA-256-verify, and unpack the pinned public Blood 0.0.26 toolchain
# (compiler + std-store + matching pkg/* from anomalyco/blood v0.0.26) into
# .toolchain/blood-0.0.26/ and stage pkg/ in the repository root.
#
# Usage:
#   bash scripts/install-toolchain.sh [--force] [--tarball FILE] [--src-tarball FILE]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="0.0.26"
COMMIT="5e39bf1d"
TAG="v${VERSION}"
BLOOD_REPO="${BLOOD_REPOSITORY:-anomalyco/blood}"
STAMP_VERSION="${VERSION}-${COMMIT}+r1"

# Note: anomalyco/blood v0.0.26 publishes platform compiler archives without a separate pkg
# release asset, so pkg/ is fetched from the v0.0.26 tag archive and pinned by SHA-256.
# Switch to the dedicated release asset once upstream publishes one.
SRC_NAME="v${VERSION}.tar.gz"
SRC_SHA256="9f8c3d6cc20dab58c10172449c97c37328db9f6a08522da2ee43ab48b96d862b"

case "$(uname -s):$(uname -m)" in
  Darwin:arm64)
    TAR_NAME="blood-${VERSION}-macos-arm64.tar.gz"
    BIN_SHA256="d057a989731a975d68da322a5cee546b72dff5a0553ae9a7df0bf3cdbe2bf028"
    ;;
  Linux:x86_64)
    TAR_NAME="blood-${VERSION}-linux-x86_64.tar.gz"
    BIN_SHA256="48d8559540831112ae35d5699db990eec5176566eee8e3ac29505fd34e62c1e6"
    ;;
  Linux:aarch64|Linux:arm64)
    TAR_NAME="blood-${VERSION}-linux-arm64.tar.gz"
    BIN_SHA256="5dfb7513c951b806aa32caf6c2bfedefd07e509571634624f5f27062ad219870"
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
SWAP_BAK=""
SWAP_DST=""
cleanup() {
  local p
  if [[ -n "$SWAP_BAK" && ( -e "$SWAP_BAK" || -L "$SWAP_BAK" ) ]]; then
    if [[ -n "$SWAP_DST" && ! -e "$SWAP_DST" && ! -L "$SWAP_DST" ]]; then
      if ! mv "$SWAP_BAK" "$SWAP_DST"; then
        printf 'ERROR: interrupted swap could not restore %s; backup kept at %s\n' "$SWAP_DST" "$SWAP_BAK" >&2
      fi
    else
      chmod -R u+w "$SWAP_BAK" 2>/dev/null || true
      rm -rf "$SWAP_BAK"
    fi
    SWAP_BAK=""
    SWAP_DST=""
  fi
  for p in ${CLEANUPS[@]+"${CLEANUPS[@]}"}; do
    [[ -n "$p" && ( -e "$p" || -L "$p" ) ]] || continue
    chmod -R u+w "$p" 2>/dev/null || true
    rm -rf "$p"
  done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
  if [[ -e "$dst" || -L "$dst" ]]; then
    bak="$(mktemp -d "$parent/.swap-old.XXXXXX")"
    rmdir "$bak"
    SWAP_DST="$dst"
    SWAP_BAK="$bak"
    mv "$dst" "$bak"
  fi
  if ! mv "$src" "$dst"; then
    if [[ -n "$bak" && ( -e "$bak" || -L "$bak" ) ]]; then
      if ! mv "$bak" "$dst"; then
        printf 'ERROR: swap failed and rollback could not restore %s; backup kept at %s\n' "$dst" "$bak" >&2
      fi
    fi
    SWAP_BAK=""
    SWAP_DST=""
    exit 1
  fi
  SWAP_BAK=""
  SWAP_DST=""
  if [[ -n "$bak" && ( -e "$bak" || -L "$bak" ) ]]; then CLEANUPS+=("$bak"); fi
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

REQ_PKGS=(abi color gpu html motion tls tls/io diff verify schedule http ui/authority ui/doc ui/handoff ui/render_plan ui/tokens ui image)
has_req_pkgs() {
  local base="$1" p
  for p in "${REQ_PKGS[@]}"; do
    [[ -f "$base/$p/package.blood" ]] || return 1
  done
  [[ -f "$base/http/h1/fetch.blood" ]]
}

if [[ "$FORCE" -ne 0 || ! -x "$DEST/bin/blood" || ! -d "$DEST/bin/std-store" \
      || ! -f "$STAMP" || "$(cat "$STAMP")" != "$WANT_STAMP" ]] || ! has_req_pkgs "$DEST/pkg"; then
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
    "blood-${VERSION}/pkg/color" \
    "blood-${VERSION}/pkg/gpu" \
    "blood-${VERSION}/pkg/html" \
    "blood-${VERSION}/pkg/motion" \
    "blood-${VERSION}/pkg/tls" \
    "blood-${VERSION}/pkg/diff" \
    "blood-${VERSION}/pkg/verify" \
    "blood-${VERSION}/pkg/schedule" \
    "blood-${VERSION}/pkg/http" \
    "blood-${VERSION}/pkg/ui" \
    "blood-${VERSION}/pkg/image"

  # Expose minimal buffer/head helpers on http.Reader (plain/body/head are priv in v0.0.26) for libs/provider.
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
  has_req_pkgs "$STAGE/pkg" || { echo "Extracted source archive missing required pkg/* manifests" >&2; exit 1; }

  printf '%s\n' "$WANT_STAMP" > "$STAGE/pkg/.stamp"
  printf '%s\n' "$WANT_STAMP" > "$STAGE/.stamp"
  swap_dir "$STAGE" "$DEST"
  printf 'Installed Blood %s (%s) into %s\n' "$VERSION" "$COMMIT" "$DEST" >&2
fi

mkdir -p "$ROOT/.blood"
if [[ "$FORCE" -ne 0 || ! -f "$PKG_STAMP" || "$(cat "$PKG_STAMP")" != "$WANT_STAMP" ]] || ! has_req_pkgs "$ROOT/pkg"; then
  has_req_pkgs "$DEST/pkg" || { echo "Toolchain missing required pkg/* manifests" >&2; exit 1; }
  PKG_STAGE="$(mktemp -d "$ROOT/.blood/pkg-stage.XXXXXX")"
  CLEANUPS+=("$PKG_STAGE")
  cp -R "$DEST/pkg" "$PKG_STAGE/pkg"
  swap_dir "$PKG_STAGE/pkg" "$ROOT/pkg"
fi