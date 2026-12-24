#!/usr/bin/env bash
# Package a Linux Blood Crypt binary + libwgpu_native.so + web/dist + Inter fonts
# into Crypt-linux-<arch>.deb and a FUSE-less Crypt-linux-<arch>.AppImage.
#
# Usage: scripts/package-linux-ci.sh <inbox-bin> <wgpu-dir> <web-dist> <out-dir> <arch>
set -euo pipefail
export LC_ALL=C

[[ $# -eq 5 ]] || { echo "Usage: $0 <inbox-bin> <wgpu-dir> <web-dist> <out-dir> <arch>" >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$1"
WGPU_DIR="$2"
WEB_DIR="$3"
OUT_DIR="$4"
ARCH="$5"
for var in BIN WGPU_DIR WEB_DIR OUT_DIR; do
  val="${!var}"
  case "$val" in /*) ;; *) printf -v "$var" '%s/%s' "$PWD" "$val" ;; esac
done

[[ -x "$BIN" ]] || { echo "Missing executable: $BIN" >&2; exit 1; }
[[ -f "$WGPU_DIR/libwgpu_native.so" ]] || { echo "Missing $WGPU_DIR/libwgpu_native.so" >&2; exit 1; }
[[ -f "$WEB_DIR/index.html" ]] || { echo "Missing $WEB_DIR/index.html" >&2; exit 1; }

case "$ARCH" in
  x64) deb_arch=amd64 ;;
  arm64) deb_arch=arm64 ;;
  *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;;
esac

STAGE="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/crypt-lpkg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$OUT_DIR"

HOME_TMP="$(mktemp -d "$STAGE/home.XXXXXX")"
ver_out="$(env -i HOME="$HOME_TMP" PATH=/usr/bin:/bin "LD_LIBRARY_PATH=$WGPU_DIR" "$BIN" --version)"
line="${ver_out%%$'\n'*}"
stamp_re='^Crypt ([0-9]+\.[0-9]+\.[0-9]+)(-dev-([1-9][0-9]*))? \(([1-9][0-9]*)\)$'
[[ "$line" =~ $stamp_re ]] || { echo "Invalid Crypt --version output: $line" >&2; exit 1; }
version="${BASH_REMATCH[1]}"
if [[ -n "${BASH_REMATCH[2]}" ]]; then
  version+="+dev${BASH_REMATCH[3]}"
fi
[[ -z "$(ls -A "$HOME_TMP")" ]] || { echo "inbox --version wrote to HOME" >&2; exit 1; }
echo "Packaging Linux $ARCH: $line (deb version $version)"

desktop="$STAGE/ly.anoma.inbox.desktop"
cat > "$desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Crypt
Exec=inbox %u
Icon=ly.anoma.inbox
Categories=Network;Email;
MimeType=x-scheme-handler/mailto;x-scheme-handler/inbox;
StartupWMClass=ly.anoma.inbox
StartupNotify=true
EOF
desktop_deb="$STAGE/ly.anoma.inbox.deb.desktop"
sed 's|^Exec=inbox |Exec=/usr/bin/inbox |' "$desktop" > "$desktop_deb"
if command -v desktop-file-validate >/dev/null 2>&1; then
  desktop-file-validate "$desktop_deb" "$desktop"
fi

populate_usr() {
  local usr="$1"
  install -d -m 755 "$usr/bin" "$usr/lib/crypt" "$usr/share/applications" \
    "$usr/share/icons/hicolor/512x512/apps" "$usr/share/crypt/web" "$usr/share/fonts/inter"
  install -m 755 "$BIN" "$usr/bin/inbox"
  ln -sf inbox "$usr/bin/inboxctl"
  install -m 644 "$WGPU_DIR/libwgpu_native.so" "$usr/lib/crypt/libwgpu_native.so"
  install -m 644 "$ROOT/assets/Crypt.png" "$usr/share/icons/hicolor/512x512/apps/ly.anoma.inbox.png"
  cp -R "$WEB_DIR/." "$usr/share/crypt/web/"
  if [[ -d "$ROOT/assets/fonts" ]]; then
    install -m 644 "$ROOT/assets/fonts/"*.ttf "$usr/share/fonts/inter/"
    [[ -f "$ROOT/assets/fonts/LICENSE.txt" ]] && install -m 644 "$ROOT/assets/fonts/LICENSE.txt" "$usr/share/fonts/inter/"
  fi
}

# 1. Debian package
pkg="$STAGE/deb"
install -d -m 755 "$pkg/DEBIAN"
populate_usr "$pkg/usr"
install -m 644 "$desktop_deb" "$pkg/usr/share/applications/ly.anoma.inbox.desktop"
cat > "$pkg/DEBIAN/control" <<EOF
Package: inbox
Version: $version
Section: mail
Priority: optional
Architecture: $deb_arch
Maintainer: Crypt <inbox@anoma.ly>
Depends: libc6, libdbus-1-3, libfontconfig1, libfreetype6, libharfbuzz0b, libsqlite3-0, libssl3t64 | libssl3, libvulkan1 | libgl1, libwayland-client0, libxcb1, libxcb-randr0, libxkbcommon0, xdg-utils
Description: Crypt desktop email client
EOF
cat > "$pkg/DEBIAN/postinst" <<'EOF'
#!/bin/sh
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications || true
fi
EOF
cat > "$pkg/DEBIAN/postrm" <<'EOF'
#!/bin/sh
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications || true
fi
EOF
chmod 0755 "$pkg/DEBIAN/postinst" "$pkg/DEBIAN/postrm"
deb="$OUT_DIR/Crypt-linux-${ARCH}.deb"
dpkg-deb --root-owner-group --build "$pkg" "$deb" >/dev/null

# 2. AppImage (FUSE-less unsquashfs launcher matching anomalyco/crypt's INBOXAI1 format)
appdir="$STAGE/Crypt.AppDir"
populate_usr "$appdir/usr"
install -m 644 "$desktop" "$appdir/usr/share/applications/ly.anoma.inbox.desktop"
install -m 644 "$desktop" "$appdir/ly.anoma.inbox.desktop"
install -m 644 "$ROOT/assets/Crypt.png" "$appdir/ly.anoma.inbox.png"
ln -sf ly.anoma.inbox.png "$appdir/.DirIcon"
cat > "$appdir/AppRun" <<'EOF'
#!/bin/sh
if [ -z "${APPDIR:-}" ]; then
    APPDIR=$(dirname "$(readlink -f "$0")")
    export APPDIR
fi
exec "$APPDIR/usr/bin/inbox" "$@"
EOF
chmod 0755 "$appdir/AppRun"
mksquashfs "$appdir" "$STAGE/payload.sqfs" -root-owned -noappend -comp gzip >/dev/null

cat > "$STAGE/inbox-appimage.c" <<'LAUNCHER'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <inttypes.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static const char magic[] = "INBOXAI1";

static int complain(const char *what) {
    fprintf(stderr, "inbox: %s: %s\n", what, strerror(errno));
    return 1;
}

static int payload_offset(const char *self, uint64_t *offset) {
    unsigned char trailer[16], image[4];
    struct stat st;
    int fd = open(self, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return complain(self);
    if (fstat(fd, &st) < 0) { int e = errno; close(fd); errno = e; return complain(self); }
    if (st.st_size < (off_t)sizeof trailer ||
        pread(fd, trailer, sizeof trailer, st.st_size - (off_t)sizeof trailer) != (ssize_t)sizeof trailer ||
        memcmp(trailer + 8, magic, 8) != 0) {
        close(fd);
        fprintf(stderr, "inbox: %s is not a Crypt AppImage\n", self);
        return 1;
    }
    *offset = 0;
    for (int i = 7; i >= 0; i--) *offset = (*offset << 8) | trailer[i];
    if (pread(fd, image, 4, (off_t)*offset) != 4 || memcmp(image, "hsqs", 4) != 0) {
        close(fd);
        fprintf(stderr, "inbox: %s is damaged\n", self);
        return 1;
    }
    close(fd);
    return 0;
}

static int remove_entry(const char *path, const struct stat *st, int type, struct FTW *walk) {
    (void)st; (void)type; (void)walk;
    return remove(path);
}

static void remove_tree(const char *path) { nftw(path, remove_entry, 16, FTW_DEPTH | FTW_PHYS); }

static int unpack(const char *self, uint64_t offset, const char *dest) {
    char at[32];
    snprintf(at, sizeof at, "%" PRIu64, offset);
    pid_t pid = fork();
    if (pid < 0) return complain("cannot start unsquashfs");
    if (pid == 0) {
        execlp("unsquashfs", "unsquashfs", "-q", "-n", "-o", at, "-d", dest, self, (char *)NULL);
        fprintf(stderr, "inbox: cannot run unsquashfs (is squashfs-tools installed?): %s\n", strerror(errno));
        _exit(127);
    }
    int status;
    if (waitpid(pid, &status, 0) < 0) return complain("cannot wait for unsquashfs");
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "inbox: unsquashfs could not unpack %s\n", self);
        return 1;
    }
    return 0;
}

static int usable(const char *dir) {
    struct stat st;
    return lstat(dir, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == getuid() && (st.st_mode & 077) == 0;
}

static int populate(const char *self, uint64_t offset, const char *dir) {
    char temp[PATH_MAX];
    int n = snprintf(temp, sizeof temp, "%s.XXXXXX", dir);
    if (n < 0 || (size_t)n >= sizeof temp) return 1;
    if (!mkdtemp(temp)) return complain("cannot make a folder in TMPDIR");
    if (unpack(self, offset, temp)) { remove_tree(temp); return 1; }
    chmod(temp, 0700);
    if (rename(temp, dir) != 0) {
        int e = errno;
        remove_tree(temp);
        if ((e != EEXIST && e != ENOTEMPTY) || !usable(dir)) { errno = e; return complain(dir); }
    }
    return 0;
}

static int appdir(char *out, size_t cap, const char *self, uint64_t offset) {
    struct stat st;
    char key[64];
    if (stat(self, &st) < 0) return complain(self);
    snprintf(key, sizeof key, ":%ju:%jd:%ld:%" PRIu64, (uintmax_t)st.st_size, (intmax_t)st.st_mtime, (long)st.st_mtim.tv_nsec, offset);
    uint64_t hash = 14695981039346656037ULL;
    for (const char *s = self; *s; s++) hash = (hash ^ (unsigned char)*s) * 1099511628211ULL;
    for (const char *s = key; *s; s++) hash = (hash ^ (unsigned char)*s) * 1099511628211ULL;
    const char *tmp = getenv("TMPDIR");
    int priv = tmp != NULL && *tmp != '\0';
    if (!priv) tmp = "/tmp";
    int n = priv
        ? snprintf(out, cap, "%s/inbox-appimage-%016" PRIx64, tmp, hash)
        : snprintf(out, cap, "%s/inbox-appimage-%lu-%016" PRIx64, tmp, (unsigned long)getuid(), hash);
    return (n < 0 || (size_t)n >= cap) ? 1 : 0;
}

static int exec_appdir(const char *dir, const char *self, char **argv) {
    char run[PATH_MAX];
    int n = snprintf(run, sizeof run, "%s/AppRun", dir);
    if (n < 0 || (size_t)n >= sizeof run) return 1;
    setenv("APPIMAGE", self, 1);
    setenv("APPDIR", dir, 1);
    argv[0] = run;
    execv(run, argv);
    return complain(run);
}

static int run_cached(const char *self, uint64_t offset, char **argv) {
    char dir[PATH_MAX], run[PATH_MAX];
    if (appdir(dir, sizeof dir, self, offset)) return 1;
    snprintf(run, sizeof run, "%s/AppRun", dir);
    if (usable(dir)) {
        if (access(run, X_OK) == 0) return exec_appdir(dir, self, argv);
        remove_tree(dir);
    } else {
        struct stat st;
        if (lstat(dir, &st) == 0) return 1;
    }
    if (populate(self, offset, dir)) return 1;
    return exec_appdir(dir, self, argv);
}

static int run_once(const char *self, uint64_t offset, char **argv) {
    const char *tmp = getenv("TMPDIR");
    char dir[PATH_MAX];
    if (tmp == NULL || *tmp == '\0') tmp = "/tmp";
    snprintf(dir, sizeof dir, "%s/inbox-appimage-XXXXXX", tmp);
    if (!mkdtemp(dir)) return complain("cannot make a folder in TMPDIR");
    chmod(dir, 0700);
    if (unpack(self, offset, dir)) { remove_tree(dir); return 1; }
    pid_t pid = fork();
    if (pid < 0) { remove_tree(dir); return complain("cannot start Crypt"); }
    if (pid == 0) { exec_appdir(dir, self, argv + 1); _exit(127); }
    int status;
    if (waitpid(pid, &status, 0) < 0) { remove_tree(dir); return complain("cannot wait for Crypt"); }
    remove_tree(dir);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

int main(int argc, char **argv) {
    char self[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", self, sizeof self - 1);
    if (n < 0) return complain("cannot find this AppImage");
    self[n] = '\0';
    uint64_t offset = 0;
    if (payload_offset(self, &offset)) return 1;
    if (argc > 1 && strcmp(argv[1], "--appimage-extract") == 0) {
        if (argc > 2) return 1;
        struct stat st;
        if (lstat("squashfs-root", &st) == 0) return 1;
        return unpack(self, offset, "squashfs-root");
    }
    if (argc > 1 && strcmp(argv[1], "--appimage-extract-and-run") == 0) return run_once(self, offset, argv);
    return run_cached(self, offset, argv);
}
LAUNCHER

cc -O2 -s "$STAGE/inbox-appimage.c" -o "$STAGE/inbox-appimage"
u64_le() {
  local n="$1" byte
  for _ in 1 2 3 4 5 6 7 8; do
    byte=$((n & 255))
    printf "\\$(printf '%03o' "$byte")"
    n=$((n >> 8))
  done
}
offset="$(stat -c %s "$STAGE/inbox-appimage")"
appimage="$OUT_DIR/Crypt-linux-${ARCH}.AppImage"
{ cat "$STAGE/inbox-appimage" "$STAGE/payload.sqfs"; u64_le "$offset"; printf 'INBOXAI1'; } > "$appimage"
# Stamp AppImage Type 2 magic (AI\x02) in unused ELF e_ident padding bytes 8..10 so launchers recognize it.
printf 'AI\002' | dd of="$appimage" bs=1 seek=8 count=3 conv=notrunc status=none
[[ "$(od -An -tx1 -j8 -N3 "$appimage" | tr -d ' \n')" == "414902" ]] || { echo "Missing AppImage AI\\x02 magic" >&2; exit 1; }
chmod 0755 "$appimage"

# Verify AppImage extraction & --version without LD_LIBRARY_PATH
mkdir -p "$STAGE/extract"
(cd "$STAGE/extract" && "$appimage" --appimage-extract >/dev/null)
cmp -s "$BIN" "$STAGE/extract/squashfs-root/usr/bin/inbox"
got_ai="$(env -i HOME="$HOME_TMP" PATH=/usr/bin:/bin "$appimage" --appimage-extract-and-run --version)"
[[ "${got_ai%%$'\n'*}" == "$line" ]] || { echo "AppImage --version mismatch: $got_ai" >&2; exit 1; }
[[ -z "$(ls -A "$HOME_TMP")" ]] || { echo "AppImage --version wrote to HOME" >&2; exit 1; }

# Verify deb payload
mkdir -p "$STAGE/deb-check"
dpkg-deb --extract "$deb" "$STAGE/deb-check"
cmp -s "$BIN" "$STAGE/deb-check/usr/bin/inbox"
[[ "$(readlink "$STAGE/deb-check/usr/bin/inboxctl")" == "inbox" ]]
[[ -f "$STAGE/deb-check/usr/share/crypt/web/index.html" ]]
[[ -f "$STAGE/deb-check/usr/lib/crypt/libwgpu_native.so" ]]

sha256sum "$appimage" "$deb"