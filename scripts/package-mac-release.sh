#!/bin/sh
# Package Crypt.app for macOS distribution: verifies linked libraries, optionally signs
# with Developer ID and notarizes via notarytool, builds DMG and/or ZIP, and prints SHA-256.
#
# Environment:
#   CRYPT_APP_NAME        Default: Crypt
#   CRYPT_BUNDLE_ID       Default: ly.anoma.inbox
#   CRYPT_EXEC_NAME       Default: inbox
#   CRYPT_VERSION         Default: 0.3.2
#   CRYPT_BUILD           Default: 3000
#   CRYPT_SIGN_IDENTITY   Developer ID Application identity (empty => unsigned)
#   CRYPT_NOTARIZE        Set to 1 to submit to Apple notarization (requires CRYPT_SIGN_IDENTITY)
#   CRYPT_NOTARY_PROFILE  Keychain profile for notarytool (default: isocast-notary)
#   CRYPT_PACKAGE_FORMAT  dmg | zip | both (default: both)
#   CRYPT_OUT_DIR         Output directory for release artifacts (default: out)
set -eu
export LC_ALL=C
CDPATH='' cd -- "$(dirname "$0")/.."

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die 'macOS is required.'

APP_NAME=${CRYPT_APP_NAME:-Crypt}
BUNDLE_ID=${CRYPT_BUNDLE_ID:-ly.anoma.inbox}
EXEC_NAME=${CRYPT_EXEC_NAME:-inbox}
VERSION=${CRYPT_VERSION:-0.3.2}
BUILD=${CRYPT_BUILD:-3000}
SIGN_IDENTITY=${CRYPT_SIGN_IDENTITY:-}
NOTARIZE=${CRYPT_NOTARIZE:-0}
NOTARY_PROFILE=${CRYPT_NOTARY_PROFILE:-isocast-notary}
FORMAT=${CRYPT_PACKAGE_FORMAT:-both}
OUT_DIR=${CRYPT_OUT_DIR:-out}

case "$FORMAT" in
    dmg|zip|both) ;;
    *) die "Unsupported CRYPT_PACKAGE_FORMAT '$FORMAT' (expected dmg, zip, or both)." ;;
esac
case "$NOTARIZE" in
    0|1) ;;
    *) die "Unsupported CRYPT_NOTARIZE '$NOTARIZE' (expected 0 or 1)." ;;
esac
if [ "$NOTARIZE" = 1 ] && [ -z "$SIGN_IDENTITY" ]; then
    die 'CRYPT_NOTARIZE=1 requires CRYPT_SIGN_IDENTITY to be set.'
fi

export CRYPT_APP_NAME="$APP_NAME"
export CRYPT_BUNDLE_ID="$BUNDLE_ID"
export CRYPT_EXEC_NAME="$EXEC_NAME"
export CRYPT_VERSION="$VERSION"
export CRYPT_BUILD="$BUILD"

echo "Building bundle via scripts/bundle-mac..."
app=$(./scripts/bundle-mac)
[ -d "$app" ] || die "Bundle missing at $app"
bin="$app/Contents/MacOS/${EXEC_NAME}"
ctl="$app/Contents/Helpers/inboxctl"
[ -x "$bin" ] || die "Missing executable: $bin"
[ -L "$ctl" ] || die "Missing helper symlink: $ctl"
plutil -lint "$app/Contents/Info.plist" >/dev/null

# Mach-O magic: thin or universal, 32/64-bit, either byte order. A Linux or Windows build stops here.
case $(od -An -tx1 -N 4 "$bin" | tr -d ' \n') in
    feedface|cefaedfe|feedfacf|cffaedfe|cafebabe|bebafeca|cafebabf|bfbafeca) ;;
    *) die "$bin is not a macOS Mach-O executable." ;;
esac

# Verify the binary links strictly against macOS system libraries (/usr/lib and /System/Library).
otool_out=$(otool -L "$bin") || die "otool failed for $bin."
header=$(printf '%s\n' "$otool_out" | sed -n '1p')
[ "$header" = "$bin:" ] || die "otool output does not describe $bin: $header"
deps=$(printf '%s\n' "$otool_out" | sed -n '2,$p')
dep_count=$(printf '%s\n' "$deps" | awk 'NF > 0 { n++ } END { print n + 0 }')
[ "$dep_count" -gt 0 ] || die "otool reported no dynamic library dependencies for $bin."
bad_deps=$(printf '%s\n' "$deps" | awk '
    NF == 0 { next }
    {
        dep = $1
        if (dep !~ /^\/usr\/lib\// && dep !~ /^\/System\/Library\//) {
            print dep
        }
    }
')
if [ -n "$bad_deps" ]; then
    printf 'error: disallowed dynamic library dependencies in %s:\n%s\n' "$bin" "$bad_deps" >&2
    exit 1
fi
echo "Dependency check passed: only /usr/lib and /System/Library linked."

# Detect architecture for artifact naming.
lipo_arch=$(lipo -archs "$bin" 2>/dev/null) || die "$bin is not a valid Mach-O executable (lipo failed)."
[ -n "$lipo_arch" ] || die "$bin has no macOS architecture."
case "$lipo_arch" in
    arm64) arch=arm64 ;;
    x86_64) arch=x64 ;;
    *' '*) arch=universal ;;
    *) arch=$(echo "$lipo_arch" | tr ' ' '-') ;;
esac

mkdir -p "$OUT_DIR"
stage=$(mktemp -d "${OUT_DIR}/.package-mac.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM

signed_label='UNSIGNED'
if [ -n "$SIGN_IDENTITY" ]; then
    echo "Signing $app with Developer ID: $SIGN_IDENTITY"
    codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp \
        --identifier "$BUNDLE_ID" "$app"
    codesign --verify --deep --strict --verbose=2 "$app"
    signed_label='signed'
    if [ "$NOTARIZE" = 1 ]; then
        echo "Submitting $app for notarization (profile: $NOTARY_PROFILE)..."
        notary_zip="$stage/notarize-app.zip"
        ditto -c -k --keepParent "$app" "$notary_zip"
        xcrun notarytool submit "$notary_zip" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$app"
        xcrun stapler validate "$app"
        signed_label='signed+notarized'
    fi
else
    echo "WARNING: UNSIGNED build (CRYPT_SIGN_IDENTITY is unset); skipping codesign and notarization." >&2
    echo "WARNING: Gatekeeper will block unsigned apps; do not distribute as a signed release." >&2
fi

base="${APP_NAME}-${VERSION}-macos-${arch}"
if [ -z "$SIGN_IDENTITY" ]; then
    base="${base}-unsigned"
fi

if [ "$FORMAT" = zip ] || [ "$FORMAT" = both ]; then
    zip_path="${OUT_DIR}/${base}.zip"
    tmp_zip="$stage/${base}.zip"
    ditto -c -k --keepParent "$app" "$tmp_zip"
    mv -f "$tmp_zip" "$zip_path"
    echo "Built ZIP ($signed_label): $zip_path"
    shasum -a 256 "$zip_path"
fi

if [ "$FORMAT" = dmg ] || [ "$FORMAT" = both ]; then
    dmg_path="${OUT_DIR}/${base}.dmg"
    disk="$stage/disk"
    tmp_dmg="$stage/${base}.dmg"
    mkdir -p "$disk"
    ditto "$app" "$disk/${APP_NAME}.app"
    ln -s /Applications "$disk/Applications"
    hdiutil create -quiet -fs APFS -format UDZO -volname "$APP_NAME" -srcfolder "$disk" "$tmp_dmg"
    if [ -n "$SIGN_IDENTITY" ]; then
        codesign --force --sign "$SIGN_IDENTITY" --timestamp "$tmp_dmg"
        if [ "$NOTARIZE" = 1 ]; then
            echo "Submitting DMG for notarization (profile: $NOTARY_PROFILE)..."
            xcrun notarytool submit "$tmp_dmg" --keychain-profile "$NOTARY_PROFILE" --wait
            xcrun stapler staple "$tmp_dmg"
            xcrun stapler validate "$tmp_dmg"
        fi
    fi
    mv -f "$tmp_dmg" "$dmg_path"
    echo "Built DMG ($signed_label): $dmg_path"
    shasum -a 256 "$dmg_path"
fi

echo "Done: ${APP_NAME} ${VERSION} (${BUILD}), bundle ID ${BUNDLE_ID}, status: ${signed_label}."
