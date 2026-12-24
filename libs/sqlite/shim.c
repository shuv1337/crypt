/* Length-explicit bindings and copied columns; no SQLite pointer crosses the public API. */
#if defined(__linux__) && !defined(_DEFAULT_SOURCE)
#define _DEFAULT_SOURCE
#endif
#if defined(__linux__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <wchar.h>
#include <winsqlite/winsqlite3.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/random.h>
#endif
#include <sqlite3.h>
#endif

#ifndef SQLITE_CALLBACK
#define SQLITE_CALLBACK
#endif

#define DB(h) ((sqlite3 *)(uintptr_t)(h))
#define ST(h) ((sqlite3_stmt *)(uintptr_t)(h))

#ifndef SQLITE_OPEN_MEMORY
#define SQLITE_OPEN_MEMORY 0x00000080
#endif

#ifndef SQLITE_OPEN_NOFOLLOW
#define SQLITE_OPEN_NOFOLLOW 0x01000000
#endif

#ifndef SQLITE_FCNTL_WIN32_GET_HANDLE
#define SQLITE_FCNTL_WIN32_GET_HANDLE 29
#endif

/* Checked column reader error codes (non-negative returns are byte lengths or booleans). */
#define COL_NO_ROW        (-1)
#define COL_OUT_OF_RANGE  (-2)
#define COL_TYPE_MISMATCH (-3)
#define COL_NOMEM         (-4)
#define COL_CORRUPT       (-5)
#define COL_BAD_UTF8      (-6)

/* Above this byte length, Blood's AVX2/SWAR std.bytes.validate_utf8 over an uninitialized
 * Bytes buffer beats the byte-wise std.rt.str_utf8_valid check in NullableCStr trampolines. */
#define TEXT_CSTR_MAX 128

#ifdef _WIN32
static wchar_t *utf8_to_wide(const char *s, int *out_rc) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0) {
        if (out_rc != NULL) *out_rc = SQLITE_CANTOPEN;
        return NULL;
    }
    wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
    if (w == NULL) {
        if (out_rc != NULL) *out_rc = SQLITE_NOMEM;
        return NULL;
    }
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) <= 0) {
        free(w);
        if (out_rc != NULL) *out_rc = SQLITE_CANTOPEN;
        return NULL;
    }
    return w;
}

static char *wide_to_utf8(const wchar_t *w) {
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, NULL, 0, NULL, NULL);
    if (n <= 0) return NULL;
    char *s = (char *)malloc((size_t)n);
    if (s == NULL) return NULL;
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, s, n, NULL, NULL) <= 0) {
        free(s);
        return NULL;
    }
    return s;
}

static int is_ascii_alpha_w(wchar_t c) {
    return (c >= L'A' && c <= L'Z') || (c >= L'a' && c <= L'z');
}

/* Resolves only the parent directory of `wpath` via CreateFileW + GetFinalPathNameByHandleW,
 * stripping `\\?\` (`\\?\UNC\srv\share` -> `\\srv\share`, `\\?\C:\...` -> `C:\...` when
 * shorter than 248 UTF-16 code units) and appending `\<leaf>`. Returns NULL when `wpath` has no
 * separator, names `.`/`..`/empty leaf, or its parent cannot be opened/resolved; the last of those
 * sets `*fail_rc`, so a caller that must fail closed can tell it apart from "nothing to resolve". */
static wchar_t *resolve_nofollow_parent_w(const wchar_t *wpath, int *fail_rc) {
    if (fail_rc != NULL) *fail_rc = 0;
    const wchar_t *sep = NULL;
    for (const wchar_t *p = wpath; *p != L'\0'; ++p) {
        if (*p == L'/' || *p == L'\\') sep = p;
    }
    if (sep == NULL) return NULL;
    const wchar_t *leaf = sep + 1;
    if (*leaf == L'\0' || wcscmp(leaf, L".") == 0 || wcscmp(leaf, L"..") == 0) return NULL;

    size_t parent_len = (size_t)(sep - wpath);
    wchar_t *wparent = NULL;
    if (parent_len == 0) {
        wparent = (wchar_t *)malloc(2 * sizeof(wchar_t));
        if (wparent == NULL) {
            if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
            return NULL;
        }
        wparent[0] = L'\\';
        wparent[1] = L'\0';
    } else if (parent_len == 2 && is_ascii_alpha_w(wpath[0]) && wpath[1] == L':') {
        /* Preserve drive root `C:\` instead of drive-relative `C:`. */
        wparent = (wchar_t *)malloc(4 * sizeof(wchar_t));
        if (wparent == NULL) {
            if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
            return NULL;
        }
        wparent[0] = wpath[0];
        wparent[1] = L':';
        wparent[2] = L'\\';
        wparent[3] = L'\0';
    } else if (parent_len == 6 && wcsncmp(wpath, L"\\\\?\\", 4) == 0 &&
               is_ascii_alpha_w(wpath[4]) && wpath[5] == L':') {
        wparent = (wchar_t *)malloc(8 * sizeof(wchar_t));
        if (wparent == NULL) {
            if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
            return NULL;
        }
        memcpy(wparent, wpath, 6 * sizeof(wchar_t));
        wparent[6] = L'\\';
        wparent[7] = L'\0';
    } else {
        wparent = (wchar_t *)malloc((parent_len + 1) * sizeof(wchar_t));
        if (wparent == NULL) {
            if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
            return NULL;
        }
        memcpy(wparent, wpath, parent_len * sizeof(wchar_t));
        wparent[parent_len] = L'\0';
    }

    HANDLE h = CreateFileW(
        wparent,
        0,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        NULL);
    free(wparent);
    if (h == INVALID_HANDLE_VALUE) {
        if (fail_rc != NULL) *fail_rc = SQLITE_CANTOPEN;
        return NULL;
    }

    DWORD need = GetFinalPathNameByHandleW(h, NULL, 0, VOLUME_NAME_DOS);
    if (need == 0) {
        CloseHandle(h);
        if (fail_rc != NULL) *fail_rc = SQLITE_CANTOPEN;
        return NULL;
    }
    wchar_t *final_parent = (wchar_t *)malloc((size_t)need * sizeof(wchar_t));
    if (final_parent == NULL) {
        CloseHandle(h);
        if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
        return NULL;
    }
    DWORD flen = GetFinalPathNameByHandleW(h, final_parent, need, VOLUME_NAME_DOS);
    CloseHandle(h);
    if (flen == 0 || flen >= need) {
        free(final_parent);
        if (fail_rc != NULL) *fail_rc = SQLITE_CANTOPEN;
        return NULL;
    }

    size_t llen = wcslen(leaf);
    const wchar_t *src = final_parent;
    size_t src_len = (size_t)flen;
    int unc_prefix = 0;

    if (src_len >= 8 && wcsncmp(final_parent, L"\\\\?\\UNC\\", 8) == 0) {
        size_t stripped_len = 2 + (src_len - 8);
        size_t sep_needed = (src_len > 8 && final_parent[src_len - 1] == L'\\') ? 0 : 1;
        if (stripped_len + sep_needed + llen < 248) {
            unc_prefix = 1;
            src = final_parent + 8;
            src_len -= 8;
        }
    } else if (src_len >= 6 && wcsncmp(final_parent, L"\\\\?\\", 4) == 0 &&
               is_ascii_alpha_w(final_parent[4]) && final_parent[5] == L':') {
        size_t stripped_len = src_len - 4;
        size_t sep_needed = (final_parent[src_len - 1] == L'\\') ? 0 : 1;
        if (stripped_len + sep_needed + llen < 248) {
            src = final_parent + 4;
            src_len -= 4;
        }
    }

    size_t prefix_len = unc_prefix ? 2 : 0;
    size_t sep_needed = (src_len > 0 && src[src_len - 1] == L'\\') ? 0 : 1;
    wchar_t *joined = (wchar_t *)malloc((prefix_len + src_len + sep_needed + llen + 1) * sizeof(wchar_t));
    if (joined == NULL) {
        free(final_parent);
        if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
        return NULL;
    }
    size_t at = 0;
    if (unc_prefix) {
        joined[at++] = L'\\';
        joined[at++] = L'\\';
    }
    if (src_len > 0) {
        memcpy(joined + at, src, src_len * sizeof(wchar_t));
        at += src_len;
    }
    if (sep_needed) joined[at++] = L'\\';
    memcpy(joined + at, leaf, (llen + 1) * sizeof(wchar_t));
    free(final_parent);
    return joined;
}

/* Closes the TOCTOU window between pre-open attribute checks and sqlite3_open_v2 by verifying
 * that the handle SQLite actually opened (SQLITE_FCNTL_WIN32_GET_HANDLE) is not a reparse point
 * and matches the exact (dwVolumeSerialNumber, nFileIndexHigh, nFileIndexLow) of `wtarget`
 * opened with FILE_FLAG_OPEN_REPARSE_POINT. */
static int win32_verify_nofollow_handle(sqlite3 *db, const wchar_t *wtarget) {
    HANDLE db_handle = NULL;
    int fc = sqlite3_file_control(db, "main", SQLITE_FCNTL_WIN32_GET_HANDLE, &db_handle);
    if (fc != SQLITE_OK || db_handle == NULL || db_handle == INVALID_HANDLE_VALUE) {
        return SQLITE_CANTOPEN;
    }
    BY_HANDLE_FILE_INFORMATION opened_info;
    if (!GetFileInformationByHandle(db_handle, &opened_info)) {
        return SQLITE_CANTOPEN;
    }
    if ((opened_info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
        return SQLITE_CANTOPEN;
    }
    HANDLE check_handle = CreateFileW(
        wtarget,
        0,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
        NULL);
    if (check_handle == INVALID_HANDLE_VALUE) {
        return SQLITE_CANTOPEN;
    }
    BY_HANDLE_FILE_INFORMATION path_info;
    BOOL ok = GetFileInformationByHandle(check_handle, &path_info);
    CloseHandle(check_handle);
    if (!ok) {
        return SQLITE_CANTOPEN;
    }
    if ((path_info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
        return SQLITE_CANTOPEN;
    }
    if (opened_info.dwVolumeSerialNumber != path_info.dwVolumeSerialNumber ||
        opened_info.nFileIndexHigh != path_info.nFileIndexHigh ||
        opened_info.nFileIndexLow != path_info.nFileIndexLow) {
        return SQLITE_CANTOPEN;
    }
    return SQLITE_OK;
}
#else
/* SQLite's SQLITE_OPEN_NOFOLLOW refuses a symbolic link anywhere in the path, so a symlinked
 * parent (macOS /tmp -> /private/tmp) fails even though the database file itself is not a link.
 * Resolve only the parent directory with realpath(3) and hand SQLite the resolved parent plus the
 * untouched leaf: NOFOLLOW then refuses exactly a symlink standing at the database path, which is
 * std.sys.Fs.write's rule too. A parent that cannot be resolved is left for sqlite3_open_v2 to
 * report (a missing directory, a path with no slash, or a trailing slash). Returns NULL when the
 * path already names a canonical parent, so the common case allocates nothing, and a parent that
 * cannot be resolved sets `*fail_rc` (`SQLITE_CANTOPEN`, or `SQLITE_NOMEM` when out of memory), so
 * a caller that must fail closed can tell it apart from "nothing to resolve". */
static char *resolve_nofollow_parent(const char *path, int *fail_rc) {
    if (fail_rc != NULL) *fail_rc = 0;
    const char *slash = strrchr(path, '/');
    if (slash == NULL) return NULL;
    const char *leaf = slash + 1;
    if (*leaf == '\0' || strcmp(leaf, ".") == 0 || strcmp(leaf, "..") == 0) return NULL;
    size_t parent_len = (size_t)(slash - path);
    char *parent = NULL;
    if (parent_len == 0) {
        parent = realpath("/", NULL);
    } else {
        char *named = (char *)malloc(parent_len + 1);
        if (named == NULL) {
            if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
            return NULL;
        }
        memcpy(named, path, parent_len);
        named[parent_len] = '\0';
        parent = realpath(named, NULL);
        free(named);
    }
    if (parent == NULL) {
        if (fail_rc != NULL) *fail_rc = errno == ENOMEM ? SQLITE_NOMEM : SQLITE_CANTOPEN;
        return NULL;
    }
    size_t plen = strlen(parent);
    size_t llen = strlen(leaf);
    char *joined = (char *)malloc(plen + 1 + llen + 1);
    if (joined == NULL) {
        free(parent);
        if (fail_rc != NULL) *fail_rc = SQLITE_NOMEM;
        return NULL;
    }
    memcpy(joined, parent, plen);
    size_t at = plen;
    if (!(plen == 1 && parent[0] == '/')) joined[at++] = '/';
    memcpy(joined + at, leaf, llen + 1);
    int same = strcmp(joined, path) == 0;
    free(parent);
    if (same) {
        free(joined);
        return NULL;
    }
    return joined;
}
#endif

uint64_t blood_sqlite_open(const char *path, int flags, int *rc) {
    if (path == NULL) {
        if (rc != NULL) *rc = SQLITE_MISUSE;
        return 0;
    }
    char *resolved = NULL;
    const char *use = path;
#ifdef _WIN32
    wchar_t *wpath = NULL;
    wchar_t *wresolved = NULL;
    const wchar_t *wtarget = NULL;
#endif
    int check_nofollow = (flags & SQLITE_OPEN_NOFOLLOW) != 0 &&
                         (flags & SQLITE_OPEN_MEMORY) == 0 &&
                         strcmp(path, ":memory:") != 0 &&
                         path[0] != '\0';
    if (check_nofollow) {
#ifdef _WIN32
        int conv_rc = SQLITE_CANTOPEN;
        wpath = utf8_to_wide(path, &conv_rc);
        if (wpath == NULL) {
            if (rc != NULL) *rc = conv_rc;
            return 0;
        }
        wresolved = resolve_nofollow_parent_w(wpath, NULL);
        wtarget = wresolved != NULL ? wresolved : wpath;
        /* Upstream SQLite's Windows VFS ignores SQLITE_OPEN_NOFOLLOW, so refuse any reparse point
         * standing at the target path and fail closed on any attribute error other than missing. */
        DWORD attr = GetFileAttributesW(wtarget);
        if (attr == INVALID_FILE_ATTRIBUTES) {
            DWORD err = GetLastError();
            if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) {
                free(wresolved);
                free(wpath);
                if (rc != NULL) *rc = SQLITE_CANTOPEN;
                return 0;
            }
        } else if ((attr & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
            free(wresolved);
            free(wpath);
            if (rc != NULL) *rc = SQLITE_CANTOPEN;
            return 0;
        }
        if (wresolved != NULL && wcscmp(wresolved, wpath) != 0) {
            resolved = wide_to_utf8(wresolved);
            if (resolved == NULL) {
                free(wresolved);
                free(wpath);
                if (rc != NULL) *rc = SQLITE_NOMEM;
                return 0;
            }
            use = resolved;
        }
#else
        resolved = resolve_nofollow_parent(path, NULL);
        if (resolved != NULL) use = resolved;
#endif
    }
    sqlite3 *db = NULL;
    int code = sqlite3_open_v2(use, &db, flags, NULL);
    free(resolved);
#ifdef _WIN32
    if (check_nofollow && code == SQLITE_OK && db != NULL) {
        int verify = win32_verify_nofollow_handle(db, wtarget);
        if (verify != SQLITE_OK) {
            sqlite3_close_v2(db);
            db = NULL;
            code = verify;
        }
    }
    free(wresolved);
    free(wpath);
#endif
    if (rc != NULL) *rc = code;
    return (uint64_t)(uintptr_t)db;
}

/* A code this function decides itself is not the connection's last statement error, but
 * sqlite3_extended_errcode and sqlite3_errmsg keep reporting that older failure, so blood's
 * error_of would borrow a message like "no such table" for an "output file exists" refusal. One
 * successful prepare resets the connection's sticky error state, so the caller names this
 * refusal instead. */
static void clear_connection_error(sqlite3 *db) {
    sqlite3_stmt *st = NULL;
    if (db == NULL) return;
    if (sqlite3_prepare_v2(db, "", 0, &st, NULL) == SQLITE_OK) sqlite3_finalize(st);
}

#ifndef _WIN32
/* Fills `out` from the OS CSPRNG; 0 on success. The staging name has to be unguessable, not
 * merely unique: a counter is readable from a directory listing and starts over in every process,
 * so a second thread could pre-create the next name and watch the copy land there, and a shared
 * `++` across threads is itself a data race. 128 bits from the kernel have neither a race nor a
 * predictable successor. POSIX only: the Windows path writes the caller's name (see the follow-up
 * note on blood_sqlite_vacuum_into), so no Windows RNG is linked here. */
static int random_fill(unsigned char *out, size_t n) {
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__) || defined(__DragonFly__)
    arc4random_buf(out, n);
    return 0;
#else
    size_t got = 0;
#if defined(__linux__)
    while (got < n) {
        ssize_t r = getrandom(out + got, n - got, 0);
        if (r < 0) {
            if (errno == EINTR) continue;
            break; /* ENOSYS on an older kernel or a filtered syscall: use /dev/urandom. */
        }
        if (r == 0) break;
        got += (size_t)r;
    }
#endif
    if (got < n) {
        int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
        if (fd < 0) return -1;
        while (got < n) {
            ssize_t r = read(fd, out + got, n - got);
            if (r < 0) {
                if (errno == EINTR) continue;
                close(fd);
                return -1;
            }
            if (r == 0) {
                close(fd);
                return -1;
            }
            got += (size_t)r;
        }
        close(fd);
    }
    return 0;
#endif
}

/* A sibling name beside `use` for the copy VACUUM INTO writes. Nothing is created at it before
 * SQL runs (VACUUM INTO refuses any existing file, a 0-byte one included), so the name is
 * reserved by being unguessable and the atomic link(2) after the copy is what publishes it. */
static char *vacuum_staging_path(const char *use) {
    static const char hex[] = "0123456789abcdef";
    size_t n = strlen(use);
    if (n > SIZE_MAX - sizeof ".b2vac-" - 33) return NULL;
    size_t room = n + sizeof ".b2vac-" + 32 + 1;
    char *p = (char *)malloc(room);
    if (p == NULL) return NULL;
    int at = snprintf(p, room, "%s.b2vac-", use);
    if (at < 0 || (size_t)at != n + sizeof ".b2vac-" - 1) {
        free(p);
        return NULL;
    }
    for (int attempt = 0; attempt < 8; attempt++) {
        unsigned char raw[16];
        if (random_fill(raw, sizeof raw) != 0) break;
        for (size_t i = 0; i < sizeof raw; i++) {
            p[at + i * 2] = hex[raw[i] >> 4];
            p[at + i * 2 + 1] = hex[raw[i] & 0x0f];
        }
        p[at + 32] = 0;
        struct stat st;
        if (lstat(p, &st) != 0 && errno == ENOENT) return p;
    }
    free(p);
    return NULL;
}
#endif

/* One transactionally consistent copy of the whole database. The destination's parent is resolved
 * by the same rule blood_sqlite_open uses (so a symlinked parent such as macOS /tmp is the real
 * directory), the leaf is never resolved, and the path is written as a SQL string literal with
 * every ' doubled: no byte of a file name can end the literal early.
 *
 * VACUUM INTO opens its output with O_TRUNC and reads a 0-byte entry as absent, and it follows a
 * link standing at the leaf unless the connection's NOFOLLOW reaches the copy (the Windows VFS
 * ignores it). Either would let a "fresh" backup destroy a file the caller already had or write
 * through a link outside the directory it named, so on POSIX the copy is never written at the
 * caller's name: VACUUM INTO writes a fresh sibling staging path named from 128 OS-random bits (no
 * counter to race on or predict), and only a successful copy is published with link(2), which
 * fails EEXIST rather than replacing a file (or following a link) that appeared at the destination
 * while the copy ran. The leaf probe below still runs first so the caller sees the same refusal
 * codes it always did. Windows keeps writing the caller's name: its reparse-point probe refuses a
 * link or junction up front, and a CreateFileW(CREATE_NEW) staging name published with
 * MoveFileExW without MOVEFILE_REPLACE_EXISTING is the remaining follow-up. */
int blood_sqlite_vacuum_into(uint64_t db, const char *dest) {
    if (db == 0 || dest == NULL || dest[0] == '\0') return SQLITE_MISUSE;
    static const char head[] = "VACUUM INTO '";
    char *resolved = NULL;
    char *staging = NULL;
    const char *use = dest;
#ifdef _WIN32
    int conv_rc = SQLITE_CANTOPEN;
    wchar_t *wpath = utf8_to_wide(dest, &conv_rc);
    if (wpath == NULL) return conv_rc;
    int fail_rc = 0;
    wchar_t *wresolved = resolve_nofollow_parent_w(wpath, &fail_rc);
    if (fail_rc != 0) {
        free(wpath);
        return fail_rc;
    }
    const wchar_t *wtarget = wresolved != NULL ? wresolved : wpath;
    /* A reparse point at the leaf (a link or junction, dangling or not), an existing file (a
     * 0-byte one included) or an existing directory all refuse: a backup writes one new file. */
    HANDLE probe = CreateFileW(
        wtarget,
        0,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
        NULL);
    if (probe == INVALID_HANDLE_VALUE) {
        DWORD err = GetLastError();
        if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) {
            free(wresolved);
            free(wpath);
            clear_connection_error(DB(db));
            return SQLITE_CANTOPEN;
        }
    } else {
        BY_HANDLE_FILE_INFORMATION info;
        DWORD attr = GetFileInformationByHandle(probe, &info) ? info.dwFileAttributes : 0;
        CloseHandle(probe);
        free(wresolved);
        free(wpath);
        int code = (attr & FILE_ATTRIBUTE_REPARSE_POINT) != 0 ? SQLITE_CANTOPEN : SQLITE_ERROR;
        clear_connection_error(DB(db));
        return code;
    }
    if (wresolved != NULL && wcscmp(wresolved, wpath) != 0) {
        resolved = wide_to_utf8(wresolved);
        if (resolved == NULL) {
            free(wresolved);
            free(wpath);
            return SQLITE_NOMEM;
        }
        use = resolved;
    }
    free(wresolved);
    free(wpath);
#else
    int fail_rc = 0;
    resolved = resolve_nofollow_parent(dest, &fail_rc);
    if (fail_rc != 0) return fail_rc;
    if (resolved != NULL) use = resolved;
    struct stat leaf;
    if (lstat(use, &leaf) == 0) {
        int code = S_ISLNK(leaf.st_mode) ? SQLITE_CANTOPEN : SQLITE_ERROR;
        free(resolved);
        clear_connection_error(DB(db));
        return code;
    }
    if (errno != ENOENT) {
        free(resolved);
        clear_connection_error(DB(db));
        return SQLITE_CANTOPEN;
    }
    staging = vacuum_staging_path(use);
    if (staging == NULL) {
        free(resolved);
        return SQLITE_NOMEM;
    }
#endif
    const char *target = staging != NULL ? staging : use;
    size_t n = strlen(target);
    if (n > ((size_t)INT_MAX - (sizeof head - 1) - 1) / 2) {
        free(staging);
        free(resolved);
        return SQLITE_TOOBIG;
    }
    char *sql = (char *)malloc((sizeof head - 1) + n * 2 + 1 + 1);
    if (sql == NULL) {
        free(staging);
        free(resolved);
        return SQLITE_NOMEM;
    }
    size_t at = sizeof head - 1;
    memcpy(sql, head, at);
    for (size_t i = 0; i < n; i++) {
        if (target[i] == '\'') sql[at++] = '\'';
        sql[at++] = target[i];
    }
    sql[at++] = '\'';
    sqlite3_stmt *st = NULL;
    int rc = sqlite3_prepare_v2(DB(db), sql, (int)at, &st, NULL);
    free(sql);
    if (rc != SQLITE_OK) {
        if (st != NULL) sqlite3_finalize(st);
#ifndef _WIN32
        if (staging != NULL) {
            unlink(staging);
            free(staging);
        }
#endif
        free(resolved);
        return rc;
    }
    do { rc = sqlite3_step(st); } while (rc == SQLITE_ROW);
    int fin = sqlite3_finalize(st);
    int out = rc == SQLITE_DONE ? fin : rc;
#ifndef _WIN32
    if (staging != NULL) {
        if (out == SQLITE_OK) {
            struct stat staged;
            if (lstat(staging, &staged) != 0 || !S_ISREG(staged.st_mode)) {
                out = SQLITE_CANTOPEN;
            } else if (link(staging, use) != 0) {
                if (errno == EEXIST) {
                    struct stat now;
                    out = (lstat(use, &now) == 0 && S_ISLNK(now.st_mode)) ? SQLITE_CANTOPEN : SQLITE_ERROR;
                } else {
                    out = SQLITE_CANTOPEN;
                }
            }
        }
        unlink(staging);
        free(staging);
        if (out != SQLITE_OK) clear_connection_error(DB(db));
    }
#endif
    free(resolved);
    return out;
}
int blood_sqlite_exec(uint64_t db, const uint8_t *sql, size_t n, uint32_t *err_base) {
    if (err_base != NULL) *err_base = 0;
    if (db == 0) return SQLITE_MISUSE;
    if (n == 0) return SQLITE_OK;
    if (sql == NULL) return SQLITE_MISUSE;
    if (n > (size_t)INT_MAX) return SQLITE_TOOBIG;
    if (memchr(sql, 0, n) != NULL) return SQLITE_MISUSE;
    const char *at = (const char *)sql;
    const char *end = at + n;
    while (at < end) {
        sqlite3_stmt *st = NULL;
        const char *tail = at;
        int rc = sqlite3_prepare_v2(DB(db), at, (int)(end - at), &st, &tail);
        if (rc != SQLITE_OK) {
            if (err_base != NULL) *err_base = (uint32_t)(at - (const char *)sql);
            if (st != NULL) sqlite3_finalize(st);
            return rc;
        }
        if (st != NULL) {
            do {
                rc = sqlite3_step(st);
            } while (rc == SQLITE_ROW);
            int fin = sqlite3_finalize(st);
            if (rc != SQLITE_DONE) return rc;
            if (fin != SQLITE_OK) return fin;
        }
        if (tail <= at) break;
        at = tail;
    }
    return SQLITE_OK;
}

uint64_t blood_sqlite_prepare(uint64_t db, const uint8_t *sql, size_t n, int *rc, uint32_t *err_base) {
    if (err_base != NULL) *err_base = 0;
    if (rc == NULL) return 0;
    *rc = SQLITE_MISUSE;
    if (db == 0 || n == 0 || sql == NULL) return 0;
    if (n > (size_t)INT_MAX) {
        *rc = SQLITE_TOOBIG;
        return 0;
    }
    if (memchr(sql, 0, n) != NULL) return 0;
    sqlite3_stmt *st = NULL;
    const char *tail = NULL;
    const char *end = (const char *)sql + n;
    *rc = sqlite3_prepare_v2(DB(db), (const char *)sql, (int)n, &st, &tail);
    if (*rc != SQLITE_OK) return (uint64_t)(uintptr_t)st;
    if (st == NULL) {
        *rc = SQLITE_MISUSE;
        return 0;
    }
    /* A prepared statement is exactly one statement, with optional trailing comments. A trailing
     * syntax error keeps its own code: finalizing a never-stepped statement leaves it intact. */
    while (tail < end) {
        unsigned char c = (unsigned char)*tail;
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v') {
            ++tail;
            continue;
        }
        sqlite3_stmt *extra = NULL;
        const char *next = tail;
        int extra_rc = sqlite3_prepare_v2(DB(db), tail, (int)(end - tail), &extra, &next);
        if (extra_rc != SQLITE_OK) {
            if (err_base != NULL) *err_base = (uint32_t)(tail - (const char *)sql);
            if (extra != NULL) sqlite3_finalize(extra);
            sqlite3_finalize(st);
            *rc = extra_rc;
            return 0;
        }
        if (extra != NULL) {
            sqlite3_finalize(extra);
            sqlite3_finalize(st);
            *rc = SQLITE_MISUSE;
            return 0;
        }
        if (next <= tail) break;
        tail = next;
    }
    return (uint64_t)(uintptr_t)st;
}

int blood_sqlite_harden(uint64_t d) {
    if (d == 0) return SQLITE_MISUSE;
#ifdef SQLITE_DBCONFIG_DEFENSIVE
    int def_on = 0;
    int drc = sqlite3_db_config(DB(d), SQLITE_DBCONFIG_DEFENSIVE, 1, &def_on);
    if (drc != SQLITE_OK) return drc;
    if (def_on != 1) return SQLITE_ERROR;
#endif
    if (sqlite3_compileoption_used("OMIT_LOAD_EXTENSION")) return SQLITE_OK;
    int off = 0;
    int rc = sqlite3_db_config(DB(d), SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, 0, &off);
    if (rc != SQLITE_OK) return rc;
    return off == 0 ? SQLITE_OK : SQLITE_ERROR;
}

int blood_sqlite_stmt_readonly(uint64_t s) {
    if (s == 0) return 0;
    return sqlite3_stmt_readonly(ST(s)) != 0 ? 1 : 0;
}

/* FTS5 reads data_version while a MATCH query runs: the one pragma a snapshot still allows. */
static int read_pragma_allowed(const char *name) {
    static const char want[] = "data_version";
    size_t i = 0;
    if (name == NULL) return 0;
    for (; want[i] != '\0'; ++i) {
        char c = name[i];
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        if (c != want[i]) return 0;
    }
    return name[i] == '\0';
}

/* query_only enforces writes, including statements prepared before the snapshot.
 * The authorizer is a strict read allowlist: DDL and DML fail in sqlite3_prepare_v2, and SQL
 * cannot turn query_only off, open another database, or move the transaction. */
static int SQLITE_CALLBACK read_authorize(void *ctx, int action, const char *a, const char *b,
                                          const char *db, const char *trigger) {
    (void)ctx;
    (void)db;
    (void)trigger;
    switch (action) {
        case SQLITE_SELECT:
        case SQLITE_READ:
        case SQLITE_FUNCTION:
        case SQLITE_RECURSIVE:
            return SQLITE_OK;
        case SQLITE_PRAGMA:
            return (b == NULL && read_pragma_allowed(a)) ? SQLITE_OK : SQLITE_DENY;
        default:
            return SQLITE_DENY;
    }
}

int blood_sqlite_read_guard(uint64_t d, int on) {
    if (d == 0) return SQLITE_MISUSE;
    return sqlite3_set_authorizer(DB(d), on ? read_authorize : NULL, NULL);
}

int blood_sqlite_bind_text(uint64_t s, int i, const uint8_t *p, size_t n) {
    if (p == NULL) {
        if (s == 0 || n != 0) return SQLITE_MISUSE;
        return sqlite3_bind_text64(ST(s), i, "", 0, SQLITE_STATIC, SQLITE_UTF8);
    }
    if (s == 0) return SQLITE_MISUSE;
    return sqlite3_bind_text64(ST(s), i, (const char *)p, n, SQLITE_TRANSIENT, SQLITE_UTF8);
}

int blood_sqlite_bind_blob(uint64_t s, int i, const uint8_t *p, size_t n) {
    if (p == NULL) {
        if (s == 0 || n != 0) return SQLITE_MISUSE;
        return sqlite3_bind_blob64(ST(s), i, "", 0, SQLITE_STATIC);
    }
    if (s == 0) return SQLITE_MISUSE;
    return sqlite3_bind_blob64(ST(s), i, p, n, SQLITE_TRANSIENT);
}

/* Returns 1 for valid UTF-8 with no interior NUL, -1 if an interior NUL is present (caller
 * falls back to length-explicit copy), or 0 for malformed UTF-8 (prevents FFI trap). */
static int utf8_valid_no_nul(const uint8_t *p, size_t n) {
    size_t i = 0;
    while (i + 8 <= n) {
        uint64_t w;
        memcpy(&w, p + i, 8);
        if ((w & 0x8080808080808080ULL) != 0) break;
        if (((w - 0x0101010101010101ULL) & ~w & 0x8080808080808080ULL) != 0) return -1;
        i += 8;
    }
    while (i < n) {
        uint8_t b = p[i];
        if (b == 0) return -1;
        if (b < 0x80) { ++i; continue; }
        if (b < 0xC2 || b > 0xF4) return 0;
        size_t w = (b >= 0xF0) ? 4 : (b >= 0xE0) ? 3 : 2;
        if (n - i < w) return 0;
        uint8_t b1 = p[i + 1];
        uint8_t lo = (b == 0xE0) ? 0xA0 : (b == 0xF0) ? 0x90 : 0x80;
        uint8_t hi = (b == 0xED) ? 0x9F : (b == 0xF4) ? 0x8F : 0xBF;
        if (b1 < lo || b1 > hi) return 0;
        if (w >= 3 && (p[i + 2] & 0xC0) != 0x80) return 0;
        if (w == 4 && (p[i + 3] & 0xC0) != 0x80) return 0;
        i += w;
    }
    return 1;
}

/* Callers hold the connection's recursive mutex so row state, type, length and bytes are one
 * atomic observation; sqlite3_db_mutex and sqlite3_mutex_enter are NULL-safe. */
static inline int col_check_row(sqlite3_stmt *st, uint32_t col) {
    int dc = sqlite3_data_count(st);
    if (dc <= 0) return COL_NO_ROW;
    if (col >= (uint32_t)dc) return COL_OUT_OF_RANGE;
    return SQLITE_OK;
}

int blood_sqlite_col_is_null(uint64_t s, uint32_t col) {
    sqlite3_stmt *st = ST(s);
    if (st == NULL) return COL_NO_ROW;
    sqlite3_mutex *m = sqlite3_db_mutex(sqlite3_db_handle(st));
    sqlite3_mutex_enter(m);
    int rc = col_check_row(st, col);
    if (rc == SQLITE_OK) {
        rc = sqlite3_column_type(st, (int)col) == SQLITE_NULL ? 1 : 0;
    }
    sqlite3_mutex_leave(m);
    return rc;
}

int blood_sqlite_col_int64(uint64_t s, uint32_t col, int64_t *out) {
    sqlite3_stmt *st = ST(s);
    if (st == NULL || out == NULL) return COL_NO_ROW;
    sqlite3_mutex *m = sqlite3_db_mutex(sqlite3_db_handle(st));
    sqlite3_mutex_enter(m);
    int rc = col_check_row(st, col);
    if (rc == SQLITE_OK) {
        if (sqlite3_column_type(st, (int)col) != SQLITE_INTEGER) {
            rc = COL_TYPE_MISMATCH;
        } else {
            *out = sqlite3_column_int64(st, (int)col);
        }
    }
    sqlite3_mutex_leave(m);
    return rc;
}

int blood_sqlite_col_double(uint64_t s, uint32_t col, double *out) {
    sqlite3_stmt *st = ST(s);
    if (st == NULL || out == NULL) return COL_NO_ROW;
    sqlite3_mutex *m = sqlite3_db_mutex(sqlite3_db_handle(st));
    sqlite3_mutex_enter(m);
    int rc = col_check_row(st, col);
    if (rc == SQLITE_OK) {
        if (sqlite3_column_type(st, (int)col) != SQLITE_FLOAT) {
            rc = COL_TYPE_MISMATCH;
        } else {
            *out = sqlite3_column_double(st, (int)col);
        }
    }
    sqlite3_mutex_leave(m);
    return rc;
}

/* Direct C-string fast path for short Stmt.text (<= TEXT_CSTR_MAX): Blood's NullableCStr
 * trampoline copies straight from SQLite's NUL-terminated statement buffer into SSO (<=23 B,
 * 0 heap allocs) or one owned str block before returning. Valid because Stmt is linear/Pinned
 * (single-thread owner) and p stays valid until the next step/reset/finalize on this statement.
 * Returns NULL on empty (status=0), n > TEXT_CSTR_MAX or interior NUL (status=len -> Blood's
 * uninitialized Bytes + AVX2/SWAR validate_utf8 path), malformed UTF-8, or error (status<0). */
const char *blood_sqlite_col_text_cstr(uint64_t s, uint32_t col, int *status) {
    sqlite3_stmt *st = ST(s);
    if (st == NULL) {
        if (status != NULL) *status = COL_NO_ROW;
        return NULL;
    }
    sqlite3 *db = sqlite3_db_handle(st);
    sqlite3_mutex *m = sqlite3_db_mutex(db);
    sqlite3_mutex_enter(m);
    const char *ret = NULL;
    int rc = col_check_row(st, col);
    if (rc == SQLITE_OK) {
        if (sqlite3_column_type(st, (int)col) != SQLITE_TEXT) {
            rc = COL_TYPE_MISMATCH;
        } else {
            const unsigned char *p = sqlite3_column_text(st, (int)col);
            int n = sqlite3_column_bytes(st, (int)col);
            if (p == NULL && (n != 0 || sqlite3_errcode(db) == SQLITE_NOMEM)) {
                rc = COL_NOMEM;
            } else if (n < 0) {
                rc = COL_CORRUPT;
            } else if (n == 0 || n > TEXT_CSTR_MAX) {
                rc = n;
            } else {
                int v = utf8_valid_no_nul(p, (size_t)n);
                if (v == 1 && p[n] == '\0') {
                    rc = n;
                    ret = (const char *)p;
                } else if (v == 0) {
                    rc = COL_BAD_UTF8;
                } else {
                    rc = n;
                }
            }
        }
    }
    sqlite3_mutex_leave(m);
    if (status != NULL) *status = rc;
    return ret;
}

const char *blood_sqlite_col_name_cstr(uint64_t s, uint32_t col, int *status) {
    sqlite3_stmt *st = ST(s);
    if (st == NULL) {
        if (status != NULL) *status = COL_NO_ROW;
        return NULL;
    }
    sqlite3_mutex *m = sqlite3_db_mutex(sqlite3_db_handle(st));
    sqlite3_mutex_enter(m);
    const char *ret = NULL;
    int rc = col_check_row(st, col);
    if (rc == SQLITE_OK) {
        const char *p = sqlite3_column_name(st, (int)col);
        if (p == NULL) {
            rc = COL_NOMEM;
        } else {
            size_t n = strlen(p);
            if (n > (size_t)INT_MAX) {
                rc = COL_NOMEM;
            } else if (n == 0) {
                rc = 0;
            } else if (utf8_valid_no_nul((const uint8_t *)p, n) == 1) {
                rc = (int)n;
                ret = p;
            } else {
                rc = COL_BAD_UTF8;
            }
        }
    }
    sqlite3_mutex_leave(m);
    if (status != NULL) *status = rc;
    return ret;
}

static int col_bytes_into(uint64_t s, uint32_t col, int kind, uint8_t *out, size_t cap) {
    sqlite3_stmt *st = ST(s);
    if (st == NULL) return COL_NO_ROW;
    if (out == NULL && cap > 0) return COL_CORRUPT;
    sqlite3 *db = sqlite3_db_handle(st);
    sqlite3_mutex *m = sqlite3_db_mutex(db);
    sqlite3_mutex_enter(m);
    int rc = col_check_row(st, col);
    if (rc == SQLITE_OK) {
        if (sqlite3_column_type(st, (int)col) != kind) {
            rc = COL_TYPE_MISMATCH;
        } else {
            const void *p = kind == SQLITE_TEXT
                ? (const void *)sqlite3_column_text(st, (int)col)
                : sqlite3_column_blob(st, (int)col);
            int n = sqlite3_column_bytes(st, (int)col);
            if (p == NULL && (n != 0 || sqlite3_errcode(db) == SQLITE_NOMEM)) {
                rc = COL_NOMEM;
            } else if (n < 0 || (size_t)n > cap) {
                rc = COL_CORRUPT;
            } else {
                if (n > 0) memcpy(out, p, (size_t)n);
                rc = n;
            }
        }
    }
    sqlite3_mutex_leave(m);
    return rc;
}

int blood_sqlite_col_text_copy(uint64_t s, uint32_t col, uint8_t *out, size_t cap) {
    return col_bytes_into(s, col, SQLITE_TEXT, out, cap);
}

int blood_sqlite_col_blob_len(uint64_t s, uint32_t col) {
    sqlite3_stmt *st = ST(s);
    if (st == NULL) return COL_NO_ROW;
    sqlite3 *db = sqlite3_db_handle(st);
    sqlite3_mutex *m = sqlite3_db_mutex(db);
    sqlite3_mutex_enter(m);
    int rc = col_check_row(st, col);
    if (rc == SQLITE_OK) {
        if (sqlite3_column_type(st, (int)col) != SQLITE_BLOB) {
            rc = COL_TYPE_MISMATCH;
        } else {
            const void *p = sqlite3_column_blob(st, (int)col);
            int n = sqlite3_column_bytes(st, (int)col);
            rc = (p == NULL && (n != 0 || sqlite3_errcode(db) == SQLITE_NOMEM)) ? COL_NOMEM
                : (n < 0 ? COL_CORRUPT : n);
        }
    }
    sqlite3_mutex_leave(m);
    return rc;
}

int blood_sqlite_col_blob_copy(uint64_t s, uint32_t col, uint8_t *out, size_t cap) {
    return col_bytes_into(s, col, SQLITE_BLOB, out, cap);
}

static int copy_text(const char *p, uint8_t *out, size_t cap) {
    if (p == NULL || out == NULL || cap == 0) return 0;
    size_t len = strlen(p);
    size_t n = len < cap ? len : cap;
    if (n > (size_t)INT_MAX) n = INT_MAX;
    /* Never split a UTF-8 codepoint when the diagnostic exceeds the buffer. */
    if (n < len) {
        while (n > 0 && ((unsigned char)p[n] & 0xc0) == 0x80) --n;
    }
    if (n > 0) memcpy(out, p, n);
    return (int)n;
}

int blood_sqlite_close(uint64_t d) {
    if (d == 0) return SQLITE_MISUSE;
    return sqlite3_close_v2(DB(d));
}

int blood_sqlite_busy_timeout(uint64_t d, int ms) {
    if (d == 0) return SQLITE_MISUSE;
    return sqlite3_busy_timeout(DB(d), ms);
}

int blood_sqlite_extended_result_codes(uint64_t d, int on) {
    if (d == 0) return SQLITE_MISUSE;
    return sqlite3_extended_result_codes(DB(d), on);
}

int blood_sqlite_finalize(uint64_t s) {
    if (s == 0) return SQLITE_MISUSE;
    return sqlite3_finalize(ST(s));
}

int blood_sqlite_errmsg_copy(uint64_t d, uint8_t *o, size_t c) {
    if (d == 0 || o == NULL || c == 0) return 0;
    sqlite3 *db = DB(d);
    sqlite3_mutex *m = sqlite3_db_mutex(db);
    sqlite3_mutex_enter(m);
    int n = copy_text(sqlite3_errmsg(db), o, c);
    sqlite3_mutex_leave(m);
    return n;
}

int blood_sqlite_errstr_copy(int code, uint8_t *o, size_t c) {
    return copy_text(sqlite3_errstr(code), o, c);
}

int blood_sqlite_error_offset(uint64_t d) {
    if (d == 0) return -1;
    return sqlite3_error_offset(DB(d));
}

int blood_sqlite_extended_errcode(uint64_t d) {
    if (d == 0) return SQLITE_OK;
    return sqlite3_extended_errcode(DB(d));
}

int64_t blood_sqlite_changes(uint64_t d) {
    if (d == 0) return 0;
    return sqlite3_changes64(DB(d));
}

int64_t blood_sqlite_last_insert_rowid(uint64_t d) {
    if (d == 0) return 0;
    return sqlite3_last_insert_rowid(DB(d));
}

int blood_sqlite_serialized(uint64_t d) {
    if (d == 0) return 0;
    return sqlite3_db_mutex(DB(d)) != NULL;
}
