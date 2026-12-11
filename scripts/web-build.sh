#!/bin/sh
# Builds the web UI (apps/web) into target/web, with Brotli copies beside the files worth them.
# usage: scripts/web-build.sh [--dev]   (--dev: no wasm-opt and no Brotli, with function names)
# Needs the wasm32-unknown-unknown target, the wasm-bindgen CLI of Cargo.lock's version, and
# (without --dev) wasm-opt and brotli.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
# Packaging on a minimal Linux builder can serve the release wasm and identity-encoded assets
# directly when the optional size optimizers are not installed.
package=false
[ "${1:-}" = "--package" ] && package=true
dev=false
[ "${1:-}" = "--dev" ] && dev=true
version=$(awk '/^name = "wasm-bindgen"$/ { getline; gsub(/"/, "", $3); print $3 }' Cargo.lock)
[ "$(wasm-bindgen --version 2>/dev/null)" = "wasm-bindgen $version" ] || { echo "web-build: cargo install wasm-bindgen-cli --version $version --locked" >&2; exit 2; }
meta=$(cargo metadata --format-version 1 --locked)
field() { printf '%s' "$meta" | python3 -I -c "import json,sys; m=json.load(sys.stdin); $1"; }
target=$(field 'print(m["target_directory"])')
# The app's faces, from the Rune this build pins.
fonts=$(field 'import os; print(os.path.join(os.path.dirname(next(p["manifest_path"] for p in m["packages"] if p["name"]=="rune")), "../../themes/opencode/assets/fonts"))')
# For size: the profile's numbers for this build alone.
export CARGO_PROFILE_RELEASE_OPT_LEVEL=s CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_STRIP=debuginfo
if ! $dev; then export CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1; fi
# The builder's folders stay out of panic messages. RUSTFLAGS would replace .cargo/config.toml's.
dir="$target"
$dev || dir="$target/web-release"
CARGO_TARGET_DIR="$dir" cargo build --locked --release -p inbox-web --target wasm32-unknown-unknown --config "target.wasm32-unknown-unknown.rustflags=['--remap-path-prefix=$HOME=/home']"
out="$target/web"
next="$target/web.next"
rm -rf "$next"
mkdir -p "$next/fonts"
names=--remove-name-section
$dev && names=--keep-debug
wasm-bindgen --target web --no-typescript $names --out-dir "$next" --out-name app "$dir/wasm32-unknown-unknown/release/inbox_web.wasm"
if ! $dev && { ! $package || command -v wasm-opt >/dev/null; }; then
    wasm-opt -Oz --enable-simd --enable-bulk-memory --enable-nontrapping-float-to-int --enable-sign-ext --enable-reference-types --enable-mutable-globals --enable-multivalue "$next/app_bg.wasm" -o "$next/app_bg.opt.wasm"
    mv "$next/app_bg.opt.wasm" "$next/app_bg.wasm"
fi
cp -R apps/web/site/. "$next/"
# Faces fetched by the page only for a message that needs them: Noto and Nanum Gothic (OFL), and
# Droid Sans Fallback (Apache 2.0: Chinese and Japanese), each held to its checksum.
face() {
    kept="$target/web-fonts/$1"
    if ! echo "$2  $kept" | check_sha256 >/dev/null 2>&1; then
        mkdir -p "$target/web-fonts"
        curl -sSfL -o "$kept" "$3"
        echo "$2  $kept" | check_sha256 >/dev/null || { echo "web-build: $1 isn't the file expected" >&2; exit 1; }
    fi
    cp "$kept" "$next/fonts/$1"
}
check_sha256() {
    if command -v sha256sum >/dev/null; then sha256sum -c; else shasum -a 256 -c; fi
}
noto=https://github.com/google/fonts/raw/5026800714d07231937d92eb4cceabf06e05d74e/ofl
face NotoColorEmoji.ttf 23549f29b5ad741fcb4c025b8dc44652ff0f459892467ebcccec1e6bbe839b44 https://github.com/googlefonts/noto-emoji/raw/v2.047/fonts/Noto-COLRv1.ttf
face NotoSansArabic.ttf 63111b5b2e074dd48cc67692e0a2726d86ee94c1c37fe8598257b7b4e87e869e "$noto/notosansarabic/NotoSansArabic%5Bwdth%2Cwght%5D.ttf"
face NotoSansHebrew.ttf 7ef36a2c3593758cdb622e1bdef4f84523e92fbc3ccc667438dd80ff54c2de88 "$noto/notosanshebrew/NotoSansHebrew%5Bwdth%2Cwght%5D.ttf"
face NotoSansThai.ttf 5a1c559bb539583c8a1fd99d1c5b9491e5e14478c9cd2bd0970d5c3096cc9ef8 "$noto/notosansthai/NotoSansThai%5Bwdth%2Cwght%5D.ttf"
face NotoSansDevanagari.ttf 14ec4af41f27482216d1c2229f417ff9b1425e1babb014e57d1d40d03229853e "$noto/notosansdevanagari/NotoSansDevanagari%5Bwdth%2Cwght%5D.ttf"
face DroidSansFallbackFull.ttf 97320619b0f1ce4a7cda74cf064a0ce44ef3091287bc42755597e177cccf94c2 https://github.com/aosp-mirror/platform_frameworks_base/raw/android-4.4.4_r2/data/fonts/DroidSansFallbackFull.ttf
face NanumGothic.ttf 76f45ef4a6bcff344c837c95a7dcc26e017e38b5846d5ae0cdcb5b86be2e2d31 "$noto/nanumgothic/NanumGothic-Regular.ttf"
cp "$fonts/InterVariable.ttf" "$fonts/IBMPlexMono-Regular.ttf" "$next/fonts/"
if ! $dev && { ! $package || command -v brotli >/dev/null; }; then
    find "$next" -type f \( -name '*.wasm' -o -name '*.js' -o -name '*.css' -o -name '*.html' -o -name '*.ttf' -o -name '*.webmanifest' \) -exec brotli -q 11 -f {} \;
fi
# The whole folder at once, so a page never gets files of two builds.
rm -rf "$out.old"
[ -d "$out" ] && mv "$out" "$out.old"
mv "$next" "$out"
rm -rf "$out.old"
ls -l "$out" | awk 'NR > 1 { printf "%12d  %s\n", $5, $9 }'
echo "Web UI: $out"
