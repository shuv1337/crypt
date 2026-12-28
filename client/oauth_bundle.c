// Build-time bundled OAuth client metadata plus cross-platform policy and owner-only
// `CRYPT_SECRET_FILE` isolation helpers for `extern service NativeKeychain`.
//
// Macros default to empty strings so dev builds carry no credentials. `scripts/build` may
// inject `-DCRYPT_GOOGLE_CLIENT_ID="\"...\""` (etc.) when building with OAuth env vars set.
// Never logs or prints secret values.

#if !defined(_WIN32) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef __APPLE__
#include <sys/xattr.h>
#endif

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <sddl.h>
#include <wchar.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#ifndef CRYPT_GOOGLE_CLIENT_ID
#define CRYPT_GOOGLE_CLIENT_ID ""
#endif
#ifndef CRYPT_GOOGLE_CLIENT_SECRET
#define CRYPT_GOOGLE_CLIENT_SECRET ""
#endif
#ifndef INBOX_MICROSOFT_APP_ID
#define INBOX_MICROSOFT_APP_ID ""
#endif
#ifndef INBOX_MICROSOFT_TENANT
#define INBOX_MICROSOFT_TENANT ""
#endif
#ifndef CRYPT_RELEASE_VERSION
#define CRYPT_RELEASE_VERSION "0.3.3"
#endif
#ifndef CRYPT_BUILD_NUMBER
#define CRYPT_BUILD_NUMBER "0"
#endif
#ifndef CRYPT_UPDATE_PUBLIC_KEY
#define CRYPT_UPDATE_PUBLIC_KEY ""
#endif

enum {
    BLOOD_CRYPT_KC_OK = 0,
    BLOOD_CRYPT_KC_MISSING = 1,
    BLOOD_CRYPT_KC_LOCKED = 2,
    BLOOD_CRYPT_KC_DENIED = 3,
    BLOOD_CRYPT_KC_UNAVAILABLE = 4,
    BLOOD_CRYPT_KC_TOO_LARGE = 5,
    BLOOD_CRYPT_KC_ERROR = 6,
};

enum {
    KC_MAX_PATH = 4096,
    KC_MAX_FILE = 4194304,
};

// Default matches Rust secrets.rs Policy::Write (2).
static uint64_t g_policy = 2;
static char g_secret_file[KC_MAX_PATH + 1];
static size_t g_secret_file_len = 0;
static uint64_t g_tmp_seq = 0;

#ifdef _WIN32
static SRWLOCK g_state_lock = SRWLOCK_INIT;
static void state_lock(void) { AcquireSRWLockExclusive(&g_state_lock); }
static void state_unlock(void) { ReleaseSRWLockExclusive(&g_state_lock); }
static void kc_wipe(void *p, size_t n) {
    if (p && n > 0) SecureZeroMemory(p, n);
}
#else
static pthread_mutex_t g_state_lock = PTHREAD_MUTEX_INITIALIZER;
static void state_lock(void) { pthread_mutex_lock(&g_state_lock); }
static void state_unlock(void) { pthread_mutex_unlock(&g_state_lock); }
static void kc_wipe(void *p, size_t n) {
    if (!p || n == 0) return;
    volatile uint8_t *b = (volatile uint8_t *)p;
    while (n--) *b++ = 0;
}
#endif

static int is_ascii_space(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

uint64_t blood_crypt_bundle_oauth(uint64_t which, uint8_t *out, uint64_t cap) {
    const char *raw = NULL;
    switch (which) {
        case 0: raw = CRYPT_GOOGLE_CLIENT_ID; break;
        case 1: raw = CRYPT_GOOGLE_CLIENT_SECRET; break;
        case 2: raw = INBOX_MICROSOFT_APP_ID; break;
        case 3: raw = INBOX_MICROSOFT_TENANT; break;
        case 4: raw = CRYPT_RELEASE_VERSION; break;
        case 5: raw = CRYPT_BUILD_NUMBER; break;
        case 6: raw = CRYPT_UPDATE_PUBLIC_KEY; break;
        default: return 0;
    }
    if (!raw) return 0;
    size_t start = 0;
    size_t end = strlen(raw);
    while (start < end && is_ascii_space(raw[start])) start++;
    while (end > start && is_ascii_space(raw[end - 1])) end--;
    size_t len = end - start;
    if (out && len > 0 && len <= cap) {
        memcpy(out, raw + start, len);
    }
    return (uint64_t)len;
}

void blood_crypt_kc_set_policy(uint64_t policy) {
    state_lock();
    g_policy = policy <= 2 ? policy : 0; // Fail closed on unknown values.
    state_unlock();
}

uint64_t blood_crypt_kc_policy(void) {
    state_lock();
    uint64_t p = g_policy;
    state_unlock();
    return p;
}

uint64_t blood_crypt_kc_set_file(const uint8_t *path, uint64_t len) {
    if (len > KC_MAX_PATH || (len > 0 && !path)) return 0;
    for (uint64_t i = 0; i < len; i++) {
        if (path[i] == 0) return 0;
    }
    state_lock();
    if (len == 0) {
        g_secret_file[0] = '\0';
        g_secret_file_len = 0;
    } else {
        memcpy(g_secret_file, path, (size_t)len);
        g_secret_file[len] = '\0';
        g_secret_file_len = (size_t)len;
    }
    state_unlock();
    return 1;
}

uint64_t blood_crypt_kc_secret_file(uint8_t *out, uint64_t cap) {
    char local[KC_MAX_PATH + 1];
    size_t len = 0;
    state_lock();
    len = g_secret_file_len;
    if (len > 0) memcpy(local, g_secret_file, len + 1);
    state_unlock();

    if (len == 0) {
        const char *env = getenv("CRYPT_SECRET_FILE");
        if (!env || env[0] == '\0') return 0;
        len = strlen(env);
        if (len > KC_MAX_PATH) return 0;
        memcpy(local, env, len + 1);
    }
    if (out && len > 0 && len <= cap) {
        memcpy(out, local, len);
    }
    return (uint64_t)len;
}

static int copy_cpath(const uint8_t *path, uint64_t path_len, char *dst, size_t dst_cap) {
    if (!path || path_len == 0 || path_len >= dst_cap) return 0;
    for (uint64_t i = 0; i < path_len; i++) {
        if (path[i] == 0) return 0;
    }
    memcpy(dst, path, (size_t)path_len);
    dst[path_len] = '\0';
    return 1;
}

static int has_disallowed_colon(const uint8_t *path, uint64_t len) {
    for (uint64_t i = 0; i < len; i++) {
        if (path[i] == ':') {
            if (i == 1 && len >= 3 &&
                ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) &&
                (path[2] == '\\' || path[2] == '/')) {
                continue;
            }
            return 1;
        }
    }
    return 0;
}

#ifndef _WIN32

static int open_parent_dir(const char *path) {
    const char *slash = strrchr(path, '/');
    if (!slash) return open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (slash == path) return open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    size_t dlen = (size_t)(slash - path);
    if (dlen >= KC_MAX_PATH) return -1;
    char dir[KC_MAX_PATH];
    memcpy(dir, path, dlen);
    dir[dlen] = '\0';
    return open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
}

static int lock_fd(int fd, int op) {
    while (flock(fd, op) != 0) {
        if (errno != EINTR) return 0;
    }
    return 1;
}

static int write_all_fd(int fd, const uint8_t *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) return 0;
        off += (size_t)n;
    }
    return 1;
}

uint64_t blood_crypt_kc_file_read(const uint8_t *path, uint64_t path_len,
                                  uint8_t *out, uint64_t cap, uint32_t *status) {
    if (!status) return 0;
    *status = BLOOD_CRYPT_KC_ERROR;
    char cpath[KC_MAX_PATH + 1];
    if (!copy_cpath(path, path_len, cpath, sizeof cpath)) return 0;

    int dfd = open_parent_dir(cpath);
    if (dfd >= 0) (void)lock_fd(dfd, LOCK_SH);

    int fd = open(cpath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        int err = errno;
        if (dfd >= 0) close(dfd);
        if (err == ENOENT) *status = BLOOD_CRYPT_KC_MISSING;
        else if (err == ELOOP || err == EACCES || err == EPERM) *status = BLOOD_CRYPT_KC_DENIED;
        else *status = BLOOD_CRYPT_KC_ERROR;
        return 0;
    }

    struct stat st;
    if (fstat(fd, &st) != 0) {
        close(fd);
        if (dfd >= 0) close(dfd);
        *status = BLOOD_CRYPT_KC_ERROR;
        return 0;
    }
    if (!S_ISREG(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 0777) != 0600) {
        close(fd);
        if (dfd >= 0) close(dfd);
        *status = BLOOD_CRYPT_KC_DENIED;
        return 0;
    }
    if (st.st_size < 0 || (uint64_t)st.st_size > KC_MAX_FILE) {
        close(fd);
        if (dfd >= 0) close(dfd);
        *status = BLOOD_CRYPT_KC_TOO_LARGE;
        return 0;
    }
    uint64_t want = (uint64_t)st.st_size;
    if (want > cap) {
        close(fd);
        if (dfd >= 0) close(dfd);
        *status = BLOOD_CRYPT_KC_TOO_LARGE;
        return want;
    }

    uint64_t got = 0;
    while (got < want) {
        if (!out) {
            close(fd);
            if (dfd >= 0) close(dfd);
            return 0;
        }
        ssize_t n = read(fd, out + got, (size_t)(want - got));
        if (n < 0) {
            if (errno == EINTR) continue;
            kc_wipe(out, (size_t)got);
            close(fd);
            if (dfd >= 0) close(dfd);
            *status = BLOOD_CRYPT_KC_ERROR;
            return 0;
        }
        if (n == 0) break;
        got += (uint64_t)n;
    }
    uint8_t extra = 0;
    ssize_t tail = read(fd, &extra, 1);
    kc_wipe(&extra, 1);
    close(fd);
    if (dfd >= 0) close(dfd);
    if (tail > 0) {
        if (out) kc_wipe(out, (size_t)got);
        *status = BLOOD_CRYPT_KC_TOO_LARGE;
        return want + 1024;
    }
    *status = BLOOD_CRYPT_KC_OK;
    return got;
}

uint32_t blood_crypt_kc_file_write(const uint8_t *path, uint64_t path_len,
                                   const uint8_t *data, uint64_t data_len) {
    char cpath[KC_MAX_PATH + 1];
    if (!copy_cpath(path, path_len, cpath, sizeof cpath)) return BLOOD_CRYPT_KC_ERROR;
    if (data_len > KC_MAX_FILE || (data_len > 0 && !data)) {
        return data_len > KC_MAX_FILE ? BLOOD_CRYPT_KC_TOO_LARGE : BLOOD_CRYPT_KC_ERROR;
    }

    int dfd = open_parent_dir(cpath);
    if (dfd < 0) return errno == ENOENT ? BLOOD_CRYPT_KC_UNAVAILABLE : BLOOD_CRYPT_KC_ERROR;
    if (!lock_fd(dfd, LOCK_EX)) {
        close(dfd);
        return BLOOD_CRYPT_KC_ERROR;
    }

    // Refuse symlinks, non-regular files, wrong owners, or loose permissions.
    struct stat st;
    if (lstat(cpath, &st) == 0) {
        if (!S_ISREG(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 0777) != 0600) {
            close(dfd);
            return BLOOD_CRYPT_KC_DENIED;
        }
    } else if (errno != ENOENT) {
        int err = errno;
        close(dfd);
        return (err == EACCES || err == EPERM || err == ELOOP) ? BLOOD_CRYPT_KC_DENIED : BLOOD_CRYPT_KC_ERROR;
    }

    char tmp[KC_MAX_PATH + 64];
    int tfd = -1;
    for (int attempt = 0; attempt < 32; attempt++) {
        state_lock();
        uint64_t seq = ++g_tmp_seq;
        state_unlock();
        int n = snprintf(tmp, sizeof tmp, "%s.tmp.%lu.%llu", cpath,
                         (unsigned long)getpid(), (unsigned long long)seq);
        if (n <= 0 || (size_t)n >= sizeof tmp) {
            close(dfd);
            return BLOOD_CRYPT_KC_ERROR;
        }
        tfd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (tfd >= 0) break;
        if (errno != EEXIST) {
            int err = errno;
            close(dfd);
            return (err == EACCES || err == EPERM || err == ELOOP) ? BLOOD_CRYPT_KC_DENIED : BLOOD_CRYPT_KC_ERROR;
        }
    }
    if (tfd < 0) {
        close(dfd);
        return BLOOD_CRYPT_KC_ERROR;
    }

    int ok = (data_len == 0 || write_all_fd(tfd, data, (size_t)data_len)) && fsync(tfd) == 0;
    if (close(tfd) != 0) ok = 0;
    if (!ok || rename(tmp, cpath) != 0) {
        (void)unlink(tmp);
        close(dfd);
        return BLOOD_CRYPT_KC_ERROR;
    }
    (void)fsync(dfd);
    close(dfd);
    return BLOOD_CRYPT_KC_OK;
}

#else

static WCHAR *to_wide(const char *s, size_t len) {
    int need = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, (int)len, NULL, 0);
    if (need <= 0) return NULL;
    WCHAR *w = (WCHAR *)malloc(((size_t)need + 1) * sizeof(WCHAR));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, (int)len, w, need) != need) {
        free(w);
        return NULL;
    }
    w[need] = 0;
    return w;
}

static int is_any_sep(uint8_t c) {
    return c == '/' || c == '\\';
}

static int is_win_trailing_trim(uint8_t c) {
    return c == '.' || c == ' ' || c == '\t';
}

// Rejects UNC, device (\\.\, \\?\) and NT-namespace (\??\, /??/) prefixes before Win32
// path resolution so untrusted paths cannot trigger SMB/NTLM lookups or open devices.
static int has_win_remote_or_ns_prefix(const uint8_t *path, uint64_t len) {
    if (len >= 2 && is_any_sep(path[0]) && is_any_sep(path[1])) return 1;
    if (len >= 4 && is_any_sep(path[0]) && path[1] == '?' && path[2] == '?' && is_any_sep(path[3])) return 1;
    return 0;
}

static int is_win_reserved_device(const uint8_t *base, uint64_t blen) {
    uint64_t stem_end = blen;
    for (uint64_t i = 0; i < blen; i++) {
        if (base[i] == '.') { stem_end = i; break; }
    }
    while (stem_end > 0 && (base[stem_end - 1] == ' ' || base[stem_end - 1] == '\t')) {
        stem_end--;
    }
    if (stem_end != 3 && stem_end != 4) return 0;
    char s[5];
    for (uint64_t i = 0; i < stem_end; i++) {
        uint8_t c = base[i];
        if (c >= 'A' && c <= 'Z') c = (uint8_t)(c + 32);
        s[i] = (char)c;
    }
    s[stem_end] = '\0';
    if (stem_end == 3) {
        return strcmp(s, "con") == 0 || strcmp(s, "prn") == 0 ||
               strcmp(s, "aux") == 0 || strcmp(s, "nul") == 0;
    }
    return (strncmp(s, "com", 3) == 0 || strncmp(s, "lpt", 3) == 0) &&
           s[3] >= '0' && s[3] <= '9';
}

// Pre-Win32 guard shared by secret-file, download-marking, and open-allowlist paths.
// Rejects ADS/drive-relative colons, UNC/device/NT-namespace prefixes, trailing
// dot/space/tab on any non-dot segment (including the leaf), empty/dot basenames,
// and Windows reserved device names before invoking any Win32 path API.
static int win_path_safe(const uint8_t *path, uint64_t len) {
    if (!path || len == 0 || len > 32767) return 0;
    if (has_disallowed_colon(path, len) || has_win_remote_or_ns_prefix(path, len)) return 0;
    if (is_win_trailing_trim(path[len - 1])) return 0;
    uint64_t start = 0;
    uint64_t base = 0;
    for (uint64_t i = 0; i <= len; i++) {
        if (i == len || is_any_sep(path[i])) {
            uint64_t slen = i - start;
            if (slen > 0) {
                int is_dot = (slen == 1 && path[start] == '.') ||
                             (slen == 2 && path[start] == '.' && path[start + 1] == '.');
                if (!is_dot && is_win_trailing_trim(path[i - 1])) return 0;
            }
            if (i < len) {
                start = i + 1;
                base = i + 1;
            }
        }
    }
    if (base >= len) return 0;
    uint64_t blen = len - base;
    if ((blen == 1 && path[base] == '.') || (blen == 2 && path[base] == '.' && path[base + 1] == '.')) {
        return 0;
    }
    return !is_win_reserved_device(path + base, blen);
}

static int is_reparse_handle(HANDLE h) {
    if (GetFileType(h) != FILE_TYPE_DISK) return 1;
    BY_HANDLE_FILE_INFORMATION info;
    if (!GetFileInformationByHandle(h, &info)) return 1;
    if (info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) return 1;
    return 0;
}

static PSECURITY_DESCRIPTOR owner_only_sd(void) {
    HANDLE token = NULL;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return NULL;
    union {
        TOKEN_USER token;
        BYTE storage[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
    } user;
    DWORD size = 0;
    BOOL ok = GetTokenInformation(token, TokenUser, &user, sizeof(user), &size);
    CloseHandle(token);
    if (!ok) return NULL;
    WCHAR *sid = NULL;
    if (!ConvertSidToStringSidW(user.token.User.Sid, &sid)) return NULL;
    WCHAR dacl[256];
    int n = swprintf(dacl, 256, L"D:P(A;;GA;;;%ls)", sid);
    LocalFree(sid);
    if (n <= 0 || n >= 256) return NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(dacl, SDDL_REVISION_1, &sd, NULL)) return NULL;
    return sd;
}

uint64_t blood_crypt_kc_file_read(const uint8_t *path, uint64_t path_len,
                                  uint8_t *out, uint64_t cap, uint32_t *status) {
    if (!status) return 0;
    *status = BLOOD_CRYPT_KC_ERROR;
    char cpath[KC_MAX_PATH + 1];
    if (!copy_cpath(path, path_len, cpath, sizeof cpath)) return 0;
    if (!win_path_safe(path, path_len)) {
        *status = BLOOD_CRYPT_KC_DENIED;
        return 0;
    }
    WCHAR *wpath = to_wide(cpath, (size_t)path_len);
    if (!wpath) return 0;

    HANDLE h = CreateFileW(wpath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING,
                           FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    free(wpath);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD err = GetLastError();
        if (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) *status = BLOOD_CRYPT_KC_MISSING;
        else if (err == ERROR_ACCESS_DENIED) *status = BLOOD_CRYPT_KC_DENIED;
        return 0;
    }
    if (is_reparse_handle(h)) {
        CloseHandle(h);
        *status = BLOOD_CRYPT_KC_DENIED;
        return 0;
    }
    LARGE_INTEGER sz;
    if (!GetFileSizeEx(h, &sz) || sz.QuadPart < 0 || (uint64_t)sz.QuadPart > KC_MAX_FILE) {
        CloseHandle(h);
        *status = BLOOD_CRYPT_KC_TOO_LARGE;
        return 0;
    }
    uint64_t want = (uint64_t)sz.QuadPart;
    if (want > cap) {
        CloseHandle(h);
        *status = BLOOD_CRYPT_KC_TOO_LARGE;
        return want;
    }
    uint64_t got = 0;
    while (got < want) {
        DWORD chunk = 0;
        if (!out || !ReadFile(h, out + got, (DWORD)(want - got), &chunk, NULL) || chunk == 0) {
            if (out) kc_wipe(out, (size_t)got);
            CloseHandle(h);
            return 0;
        }
        got += chunk;
    }
    CloseHandle(h);
    *status = BLOOD_CRYPT_KC_OK;
    return got;
}

uint32_t blood_crypt_kc_file_write(const uint8_t *path, uint64_t path_len,
                                   const uint8_t *data, uint64_t data_len) {
    char cpath[KC_MAX_PATH + 1];
    if (!copy_cpath(path, path_len, cpath, sizeof cpath)) return BLOOD_CRYPT_KC_ERROR;
    if (!win_path_safe(path, path_len)) return BLOOD_CRYPT_KC_DENIED;
    if (data_len > KC_MAX_FILE || (data_len > 0 && !data)) {
        return data_len > KC_MAX_FILE ? BLOOD_CRYPT_KC_TOO_LARGE : BLOOD_CRYPT_KC_ERROR;
    }
    WCHAR *wpath = to_wide(cpath, (size_t)path_len);
    if (!wpath) return BLOOD_CRYPT_KC_ERROR;

    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs != INVALID_FILE_ATTRIBUTES &&
        (attrs & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY))) {
        free(wpath);
        return BLOOD_CRYPT_KC_DENIED;
    }

    char tmp[KC_MAX_PATH + 64];
    state_lock();
    uint64_t seq = ++g_tmp_seq;
    state_unlock();
    int n = snprintf(tmp, sizeof tmp, "%s.tmp.%lu.%llu", cpath,
                     (unsigned long)GetCurrentProcessId(), (unsigned long long)seq);
    if (n <= 0 || (size_t)n >= sizeof tmp) {
        free(wpath);
        return BLOOD_CRYPT_KC_ERROR;
    }
    WCHAR *wtmp = to_wide(tmp, (size_t)n);
    if (!wtmp) {
        free(wpath);
        return BLOOD_CRYPT_KC_ERROR;
    }

    PSECURITY_DESCRIPTOR sd = owner_only_sd();
    if (!sd) {
        free(wtmp);
        free(wpath);
        return BLOOD_CRYPT_KC_ERROR;
    }
    SECURITY_ATTRIBUTES sa = { sizeof(sa), sd, FALSE };
    HANDLE h = CreateFileW(wtmp, GENERIC_WRITE, 0, &sa, CREATE_NEW,
                           FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    LocalFree(sd);
    if (h == INVALID_HANDLE_VALUE) {
        free(wtmp);
        free(wpath);
        return BLOOD_CRYPT_KC_ERROR;
    }
    if (GetFileType(h) != FILE_TYPE_DISK) {
        CloseHandle(h);
        free(wtmp);
        free(wpath);
        return BLOOD_CRYPT_KC_DENIED;
    }
    int ok = 1;
    uint64_t off = 0;
    while (off < data_len) {
        DWORD wrote = 0;
        if (!WriteFile(h, data + off, (DWORD)(data_len - off), &wrote, NULL) || wrote == 0) {
            ok = 0;
            break;
        }
        off += wrote;
    }
    if (ok && !FlushFileBuffers(h)) ok = 0;
    CloseHandle(h);
    if (!ok || !MoveFileExW(wtmp, wpath, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(wtmp);
        free(wtmp);
        free(wpath);
        return BLOOD_CRYPT_KC_ERROR;
    }
    free(wtmp);
    free(wpath);
    return BLOOD_CRYPT_KC_OK;
}

#endif

static int is_allowed_open_ext(const char *ext) {
    static const char *const allowed[] = {
        "pdf", "txt", "text", "md", "markdown", "csv", "tsv", "json", "log",
        "rtf", "ics", "vcf",
        "docx", "xlsx", "pptx", "odt", "ods", "odp", "pages", "numbers", "key",
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "avif",
        "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff",
        "mp4", "m4v", "mov", "webm",
        NULL
    };
    for (size_t i = 0; allowed[i] != NULL; i++) {
        if (strcmp(ext, allowed[i]) == 0) return 1;
    }
    return 0;
}

// Strict filename-extension allowlist shared by all platforms before handing a file to the OS.
// Strips trailing dots and spaces so platform-normalized names (such as Windows "x.cmd.") are
// checked against the effective extension. Rejects alternate data stream colons.
int blood_crypt_open_allowed_path(const uint8_t *path, uint64_t len, int allow_sanitized_html) {
    if (!path || len == 0 || len > 32767) return 0;
    for (uint64_t i = 0; i < len; i++) {
        if (path[i] == 0) return 0;
    }
#ifdef _WIN32
    if (!win_path_safe(path, len)) return 0;
#else
    if (has_disallowed_colon(path, len)) return 0;
#endif

    uint64_t base = 0;
    for (uint64_t i = 0; i < len; i++) {
        if (path[i] == '/' || path[i] == '\\') base = i + 1;
    }
    uint64_t end = len;
    while (end > base && (path[end - 1] == '.' || path[end - 1] == ' ' || path[end - 1] == '\t')) {
        end--;
    }
    if (end <= base) return 0;
    uint64_t blen = end - base;
    if ((blen == 1 && path[base] == '.') || (blen == 2 && path[base] == '.' && path[base + 1] == '.')) {
        return 0;
    }
    uint64_t dot = end;
    for (uint64_t i = base; i < end; i++) {
        if (path[i] == '.') dot = i;
    }
    if (dot <= base || dot + 1 >= end) return 0;
    uint64_t elen = end - (dot + 1);
    if (elen == 0 || elen > 12) return 0;

    char ext[16];
    for (uint64_t i = 0; i < elen; i++) {
        uint8_t c = path[dot + 1 + i];
        if (c >= 'A' && c <= 'Z') c = (uint8_t)(c + 32);
        else if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) return 0;
        ext[i] = (char)c;
    }
    ext[elen] = '\0';

    if (allow_sanitized_html) {
        static const char suffix[] = "-message.html";
        size_t slen = sizeof(suffix) - 1;
        if (blen <= slen || strcmp(ext, "html") != 0) return 0;
        for (size_t i = 0; i < slen; i++) {
            uint8_t c = path[end - slen + i];
            if (c >= 'A' && c <= 'Z') c = (uint8_t)(c + 32);
            if (c != (uint8_t)suffix[i]) return 0;
        }
        return 1;
    }
    return is_allowed_open_ext(ext);
}

// Marks a regular file written from mail as downloaded:
// - macOS: clears execute/special bits and sets com.apple.quarantine (flag 0081, via O_NOFOLLOW fd).
// - Windows: writes Zone.Identifier alternate data stream with ZoneId=3.
// - Linux/other POSIX: clears execute/special bits (mode & 0666).
// Returns 1 on success, 0 on failure.
uint8_t blood_crypt_mark_downloaded(const uint8_t *path, uint64_t len) {
#ifdef _WIN32
    if (!path || len == 0 || len > 32767) return 0;
    for (uint64_t i = 0; i < len; i++) {
        if (path[i] == 0) return 0;
    }
    if (!win_path_safe(path, len)) return 0;
    WCHAR *wpath = to_wide((const char *)path, (size_t)len);
    if (!wpath) return 0;
    DWORD need = GetFullPathNameW(wpath, 0, NULL, NULL);
    if (need == 0 || need > 32700) {
        free(wpath);
        return 0;
    }
    WCHAR *full = (WCHAR *)malloc((size_t)need * sizeof(WCHAR));
    if (!full) {
        free(wpath);
        return 0;
    }
    DWORD got = GetFullPathNameW(wpath, need, full, NULL);
    free(wpath);
    if (got == 0 || got >= need) {
        free(full);
        return 0;
    }
    size_t flen = (size_t)got;
    int is_drive = (flen >= 4 && ((full[0] >= L'A' && full[0] <= L'Z') || (full[0] >= L'a' && full[0] <= L'z')) &&
                    full[1] == L':' && full[2] == L'\\');
    if (!is_drive) {
        free(full);
        return 0;
    }
    DWORD attrs = GetFileAttributesW(full);
    if (attrs == INVALID_FILE_ATTRIBUTES ||
        (attrs & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
        free(full);
        return 0;
    }
    static const WCHAR suffix[] = L":Zone.Identifier";
    size_t slen = (sizeof(suffix) / sizeof(WCHAR)) - 1;
    size_t plen = 4;
    WCHAR *ads = (WCHAR *)malloc((plen + flen + slen + 1) * sizeof(WCHAR));
    if (!ads) {
        free(full);
        return 0;
    }
    if (plen == 4) {
        ads[0] = L'\\'; ads[1] = L'\\'; ads[2] = L'?'; ads[3] = L'\\';
    }
    memcpy(ads + plen, full, flen * sizeof(WCHAR));
    memcpy(ads + plen + flen, suffix, (slen + 1) * sizeof(WCHAR));
    free(full);

    HANDLE h = CreateFileW(ads, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    free(ads);
    if (h == INVALID_HANDLE_VALUE) return 0;
    static const char motw[] = "[ZoneTransfer]\r\nZoneId=3\r\n";
    DWORD want = (DWORD)(sizeof(motw) - 1);
    DWORD wrote = 0;
    BOOL ok = WriteFile(h, motw, want, &wrote, NULL) && wrote == want;
    CloseHandle(h);
    return ok ? 1 : 0;
#else
    char cpath[KC_MAX_PATH + 1];
    if (!copy_cpath(path, len, cpath, sizeof cpath)) return 0;
    int fd = open(cpath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()) {
        close(fd);
        return 0;
    }
    mode_t safe_mode = st.st_mode & (mode_t)0666;
    if ((st.st_mode & (mode_t)07777) != safe_mode) {
        (void)fchmod(fd, safe_mode);
    }
#ifdef __APPLE__
    time_t now = time(NULL);
    unsigned long long stamp = now > 0 ? (unsigned long long)now : 0ULL;
    char qval[64];
    int qn = snprintf(qval, sizeof qval, "0081;%llx;Crypt;", stamp);
    int ok = (qn > 0 && (size_t)qn < sizeof qval &&
              fsetxattr(fd, "com.apple.quarantine", qval, (size_t)qn, 0, 0) == 0);
    close(fd);
    return ok ? 1 : 0;
#else
    close(fd);
    return 1;
#endif
#endif
}

// Validates path + extension allowlist, marks the file as downloaded (failing closed), and
// sets owner read-only (0400) on POSIX before delegating to the OS open handler.
uint8_t blood_crypt_prepare_open(const uint8_t *path, uint64_t len, int allow_sanitized_html) {
    if (!blood_crypt_open_allowed_path(path, len, allow_sanitized_html)) return 0;
#ifdef _WIN32
    if (path[len - 1] == '.' || path[len - 1] == ' ' || path[len - 1] == '\t') return 0;
    return blood_crypt_mark_downloaded(path, len);
#else
    char cpath[KC_MAX_PATH + 1];
    if (!copy_cpath(path, len, cpath, sizeof cpath)) return 0;
    if (cpath[0] != '/' || cpath[1] == '/') return 0;
    if (!blood_crypt_mark_downloaded(path, len)) return 0;
    int fd = open(cpath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()) {
        close(fd);
        return 0;
    }
    int ok = (fchmod(fd, (mode_t)0400) == 0);
    close(fd);
    return ok ? 1 : 0;
#endif
}