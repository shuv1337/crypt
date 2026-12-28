#define WIN32_LEAN_AND_MEAN
#define UNICODE
#define _UNICODE
#include <windows.h>
#include <commdlg.h>
#include <cderr.h>
#include <shellapi.h>
#include <shlobj.h>
#include <stdint.h>
#include <limits.h>
#include <wchar.h>
#include <string.h>

static WCHAR *wide(const uint8_t *data, uint64_t len) {
    if (!data || !len || len > 32767) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)data, (int)len, NULL, 0);
    if (!n) return NULL;
    WCHAR *s = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, (n + 1) * sizeof(WCHAR));
    if (!s) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)data, (int)len, s, n) != n ||
        lstrlenW(s) != n) {
        HeapFree(GetProcessHeap(), 0, s);
        return NULL;
    }
    return s;
}

// File paste means CF_HDROP, never a string that happens to look like a
// path. Disallow network shares, device paths and alternate data streams.
static int collect_path(const WCHAR *path, uint8_t *bytes, uint64_t capacity, uint64_t *used) {
    if (!path || !((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z')) ||
        path[1] != L':' || path[2] != L'\\' || !path[3] || wcschr(path + 2, L':')) return 0;
    WCHAR drive[] = {path[0], L':', L'\\', 0};
    UINT kind = GetDriveTypeW(drive);
    if (kind != DRIVE_FIXED && kind != DRIVE_REMOVABLE && kind != DRIVE_RAMDISK && kind != DRIVE_CDROM) return 0;
    if (*used >= capacity || capacity > INT_MAX) return 0;
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path, -1,
                                (char *)bytes + *used, (int)(capacity - *used), NULL, NULL);
    if (n <= 1) return 0;
    *used += (uint64_t)n;
    return 1;
}

static uint64_t paste_paths(uint8_t *bytes, uint64_t capacity) {
    if (!IsClipboardFormatAvailable(CF_HDROP) || !OpenClipboard(GetActiveWindow())) return 0;
    HDROP drop = (HDROP)GetClipboardData(CF_HDROP);
    UINT count = drop ? DragQueryFileW(drop, 0xffffffff, NULL, 0) : 0;
    uint64_t used = 0;
    if (count > 100) used = UINT64_MAX;
    for (UINT i = 0; i < count && used != UINT64_MAX; i++) {
        UINT n = DragQueryFileW(drop, i, NULL, 0);
        if (!n || n >= 32768) { used = UINT64_MAX; break; }
        WCHAR *path = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, (n + 1) * sizeof(WCHAR));
        if (!path || DragQueryFileW(drop, i, path, n + 1) != n ||
            !collect_path(path, bytes, capacity, &used)) used = UINT64_MAX;
        if (path) HeapFree(GetProcessHeap(), 0, path);
    }
    CloseClipboard();
    return used;
}

// Explorer returns either one full path, or a directory followed by
// individual basenames. The two trailing zeroes are in our allocation.
static uint64_t chosen_paths(const WCHAR *file, uint8_t *bytes, uint64_t capacity) {
    uint64_t used = 0;
    size_t dir = wcslen(file);
    const WCHAR *leaf = file + dir + 1;
    if (!*leaf) return collect_path(file, bytes, capacity, &used) ? used : UINT64_MAX;
    if (!dir || dir >= 32767) return UINT64_MAX;
    WCHAR *path = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, 32768 * sizeof(WCHAR));
    if (!path) return UINT64_MAX;
    memcpy(path, file, dir * sizeof(WCHAR));
    if (file[dir - 1] != L'\\') path[dir++] = L'\\';
    for (int count = 0; *leaf; count++) {
        size_t n = wcslen(leaf);
        if (count >= 100 || dir + n >= 32768 || wcspbrk(leaf, L"\\/:") ||
            !wcscmp(leaf, L".") || !wcscmp(leaf, L"..")) { used = UINT64_MAX; break; }
        memcpy(path + dir, leaf, (n + 1) * sizeof(WCHAR));
        if (!collect_path(path, bytes, capacity, &used)) { used = UINT64_MAX; break; }
        leaf += n + 1;
    }
    HeapFree(GetProcessHeap(), 0, path);
    return used;
}

uint64_t blood_crypt_panel(uint64_t kind, const uint8_t *name, uint64_t length,
                           uint8_t *bytes, uint64_t capacity) {
    if (kind == 5) return paste_paths(bytes, capacity);
    if (kind > 2 && kind != 7) return 0;
    WCHAR *file = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, 32770 * sizeof(WCHAR));
    if (!file) return 0;
    if (kind == 2) {
        WCHAR *initial = wide(name, length);
        if (initial) {
            lstrcpynW(file, initial, 32768);
            HeapFree(GetProcessHeap(), 0, initial);
        }
    }
    OPENFILENAMEW dialog = {0};
    dialog.lStructSize = sizeof(dialog);
    dialog.hwndOwner = GetActiveWindow();
    dialog.lpstrFile = file;
    dialog.nMaxFile = 32768;
    dialog.lpstrFilter = kind == 0 ? L"Email messages\0*.eml\0" : kind == 7 ? L"vCard files\0*.vcf\0All files\0*.*\0" : L"All files\0*.*\0";
    dialog.lpstrTitle = kind == 0 ? L"Import message" : kind == 7 ? L"Import contacts" : kind == 1 ? L"Attach file" : L"Save file";
    dialog.Flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST |
                   (kind == 2 ? OFN_OVERWRITEPROMPT : OFN_FILEMUSTEXIST);
    if (kind == 1) dialog.Flags |= OFN_ALLOWMULTISELECT | OFN_DONTADDTORECENT;
    BOOL ok = kind == 2 ? GetSaveFileNameW(&dialog) : GetOpenFileNameW(&dialog);
    if (kind == 1) {
        uint64_t size = ok ? chosen_paths(file, bytes, capacity) :
                             (CommDlgExtendedError() == FNERR_BUFFERTOOSMALL ? UINT64_MAX : 0);
        HeapFree(GetProcessHeap(), 0, file);
        return size;
    }
    int count = (ok && bytes && capacity <= INT_MAX)
        ? WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, file, lstrlenW(file),
                              (char *)bytes, (int)capacity, NULL, NULL) : 0;
    HeapFree(GetProcessHeap(), 0, file);
    return count;
}

static int is_web_url(const uint8_t *data, uint64_t len) {
    if (!data || len < 8 || len > 32767) return 0;
    static const char http_p[] = "http://";
    static const char https_p[] = "https://";
    uint64_t start = 0;
    if (len > 8) {
        int ok = 1;
        for (uint64_t i = 0; i < 8; i++) {
            uint8_t c = data[i];
            if (c >= 'A' && c <= 'Z') c = (uint8_t)(c + 32);
            if (c != (uint8_t)https_p[i]) { ok = 0; break; }
        }
        if (ok) start = 8;
    }
    if (!start) {
        for (uint64_t i = 0; i < 7; i++) {
            uint8_t c = data[i];
            if (c >= 'A' && c <= 'Z') c = (uint8_t)(c + 32);
            if (c != (uint8_t)http_p[i]) return 0;
        }
        start = 7;
    }
    if (start >= len || data[start] == '/' || data[start] == '?' || data[start] == '#') return 0;
    int authority = 1;
    for (uint64_t i = start; i < len; i++) {
        uint8_t c = data[i];
        if (c <= 32 || c == 127 || c == '\\' || c == '"') return 0;
        if (c == '/' || c == '?' || c == '#') authority = 0;
        if (authority && c == '@') return 0;
    }
    return 1;
}

uint64_t blood_crypt_open_link(const uint8_t *data, uint64_t len) {
    if (!is_web_url(data, len)) return 0;
    WCHAR *url = wide(data, len);
    if (!url) return 0;
    INT_PTR code = (INT_PTR)ShellExecuteW(GetActiveWindow(), L"open", url, NULL, NULL, SW_SHOWNORMAL);
    HeapFree(GetProcessHeap(), 0, url);
    return code > 32;
}

extern uint8_t blood_crypt_prepare_open(const uint8_t *path, uint64_t len, int allow_sanitized_html);

static uint8_t crypt_open_checked(const uint8_t *path, uint64_t len, int allow_sanitized_html) {
    if (!path || len == 0 || len > 32767 || memchr(path, 0, (size_t)len)) return 0;
    WCHAR *wpath = wide(path, len);
    if (!wpath) return 0;
    WCHAR c0 = wpath[0];
    BOOL abs_drive = ((c0 >= L'A' && c0 <= L'Z') || (c0 >= L'a' && c0 <= L'z')) &&
                     wpath[1] == L':' && (wpath[2] == L'\\' || wpath[2] == L'/');
    if (!abs_drive || !blood_crypt_prepare_open(path, len, allow_sanitized_html)) {
        HeapFree(GetProcessHeap(), 0, wpath);
        return 0;
    }
    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs == INVALID_FILE_ATTRIBUTES ||
        (attrs & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
        HeapFree(GetProcessHeap(), 0, wpath);
        return 0;
    }
    INT_PTR code = (INT_PTR)ShellExecuteW(GetActiveWindow(), L"open", wpath, NULL, NULL, SW_SHOWNORMAL);
    HeapFree(GetProcessHeap(), 0, wpath);
    return code > 32 ? 1 : 0;
}

uint8_t blood_crypt_open_file(const uint8_t *path, uint64_t len) {
    return crypt_open_checked(path, len, 0);
}

uint8_t blood_crypt_open_html(const uint8_t *path, uint64_t len) {
    return crypt_open_checked(path, len, 1);
}

uint64_t blood_crypt_reduce_motion(void) {
    BOOL enabled = TRUE;
    return SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &enabled, 0) && !enabled;
}

// One password, typed by the person into the system's own edit control with its
// text hidden, in a modal dialog that shows the server, port and user it is
// for. The typed text is read once into room that is overwritten before it is
// freed and, as UTF-8, straight into the caller's buffer; the control is
// overwritten and emptied. Nothing here keeps, logs, shows or sends it, reads
// the clipboard or asks the Credential Manager.
enum { SECRET_HOST = 100, SECRET_PORT, SECRET_USER, SECRET_FIELD };
enum { SECRET_PLAN = 512 }; // words of room for the dialog's template, which takes 379

// What the dialog is given: what it shows, and where what is typed goes.
struct secret_form {
    const WCHAR *host, *user;
    UINT port;
    WCHAR *typed; // room for `most` UTF-16 units and their end
    int most;     // one unit more than a password that fits can have
    uint8_t *bytes;
    uint64_t capacity, count;
};

// Whether a name can be shown as it is: no control byte among its bytes.
static int shown(const uint8_t *name, uint64_t length) {
    for (uint64_t i = 0; i < length; i++) {
        if (name[i] < 32 || name[i] == 127) return 0;
    }
    return 1;
}

// Appends text and its end to a template. Answers where the next word goes.
static int secret_text(WORD *words, int at, const WCHAR *text) {
    while (*text) words[at++] = *text++;
    words[at++] = 0;
    return at;
}

// Appends one control of a system class, named by its atom.
static int secret_item(WORD *words, int at, WORD atom, WORD id, DWORD style,
                       WORD x, WORD y, WORD cx, WORD cy, const WCHAR *title) {
    if (at & 1) words[at++] = 0;
    style |= WS_CHILD | WS_VISIBLE;
    words[at++] = LOWORD(style);
    words[at++] = HIWORD(style);
    words[at++] = 0; // extended style
    words[at++] = 0;
    words[at++] = x;
    words[at++] = y;
    words[at++] = cx;
    words[at++] = cy;
    words[at++] = id;
    words[at++] = 0xFFFF;
    words[at++] = atom;
    at = secret_text(words, at, title);
    words[at++] = 0; // no creation data
    return at;
}

// The dialog as a template in memory: its head, then each control on a 32-bit
// boundary. Places and sizes are in dialog units.
static void secret_plan(WORD *words) {
    const DWORD style = DS_SETFONT | DS_MODALFRAME | DS_CENTER | WS_POPUP | WS_CAPTION | WS_SYSMENU;
    int at = 0;
    words[at++] = LOWORD(style);
    words[at++] = HIWORD(style);
    words[at++] = 0; // extended style
    words[at++] = 0;
    words[at++] = 12; // controls
    words[at++] = 0;
    words[at++] = 0;
    words[at++] = 252; // wide
    words[at++] = 138; // high
    words[at++] = 0; // no menu
    words[at++] = 0; // default class
    at = secret_text(words, at, L"Crypt");
    words[at++] = 9; // points
    at = secret_text(words, at, L"Segoe UI");

    enum { button = 0x0080, edit = 0x0081, label = 0x0082 };
    const DWORD left = SS_LEFT | WS_GROUP;
    const DWORD field = ES_AUTOHSCROLL | WS_BORDER | WS_TABSTOP;
    at = secret_item(words, at, label, 0xFFFF, left | SS_NOPREFIX, 7, 7, 238, 8,
                     L"Enter the password for this account.");
    at = secret_item(words, at, label, 0xFFFF, left | SS_NOPREFIX, 7, 19, 238, 16,
                     L"Crypt sends it only to this server, with TLS. It stays in memory "
                     L"until you quit Crypt and isn’t saved.");
    at = secret_item(words, at, label, 0xFFFF, left, 7, 44, 54, 8, L"IMAP server:");
    at = secret_item(words, at, edit, SECRET_HOST, field | ES_READONLY, 64, 42, 181, 14, L"");
    at = secret_item(words, at, label, 0xFFFF, left, 7, 62, 54, 8, L"Port:");
    at = secret_item(words, at, edit, SECRET_PORT, field | ES_READONLY, 64, 60, 40, 14, L"");
    at = secret_item(words, at, label, 0xFFFF, left, 7, 80, 54, 8, L"Username:");
    at = secret_item(words, at, edit, SECRET_USER, field | ES_READONLY, 64, 78, 181, 14, L"");
    at = secret_item(words, at, label, 0xFFFF, left, 7, 98, 54, 8, L"&Password:");
    at = secret_item(words, at, edit, SECRET_FIELD, field | ES_PASSWORD, 64, 96, 181, 14, L"");
    at = secret_item(words, at, button, IDOK, BS_DEFPUSHBUTTON | WS_GROUP | WS_TABSTOP | WS_DISABLED,
                     141, 117, 50, 14, L"Sign In");
    secret_item(words, at, button, IDCANCEL, BS_PUSHBUTTON | WS_TABSTOP, 195, 117, 50, 14, L"Cancel");
}

// The typed text, `length` UTF-16 units of it, as UTF-8 in the caller's bytes.
// Answers how many bytes that is, or one more than they hold when it is too
// long or is not text (nothing stays written).
static uint64_t secret_take(const struct secret_form *form, int length) {
    if (length >= form->most) return form->capacity + 1;
    int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, form->typed, length, NULL, 0, NULL, NULL);
    if (size <= 0 || (uint64_t)size > form->capacity) return form->capacity + 1;
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, form->typed, length,
                            (char *)form->bytes, size, NULL, NULL) != size) {
        SecureZeroMemory(form->bytes, (size_t)size);
        return form->capacity + 1;
    }
    return (uint64_t)size;
}

// Overwrites what the field holds with as many spaces and empties it, then
// overwrites the room it was read into.
static void secret_scrub(HWND field, const struct secret_form *form) {
    int length = GetWindowTextLengthW(field);
    if (length > form->most) length = form->most;
    for (int i = 0; i < length; i++) form->typed[i] = L' ';
    form->typed[length] = 0;
    SetWindowTextW(field, form->typed);
    SetWindowTextW(field, L"");
    SecureZeroMemory(form->typed, ((size_t)form->most + 1) * sizeof(WCHAR));
}

// The dialog: it shows what the password is for, starts the keys in the field
// and, on Sign In, takes what was typed.
static INT_PTR CALLBACK secret_proc(HWND dialog, UINT message, WPARAM what, LPARAM with) {
    if (message == WM_INITDIALOG) {
        const struct secret_form *form = (const struct secret_form *)with;
        SetWindowLongPtrW(dialog, DWLP_USER, with);
        SetDlgItemTextW(dialog, SECRET_HOST, form->host);
        SetDlgItemInt(dialog, SECRET_PORT, form->port, FALSE);
        SetDlgItemTextW(dialog, SECRET_USER, form->user);
        SendDlgItemMessageW(dialog, SECRET_FIELD, EM_SETLIMITTEXT, (WPARAM)form->most, 0);
        SetFocus(GetDlgItem(dialog, SECRET_FIELD));
        return FALSE; // the keys stay in the field
    }
    struct secret_form *form = (struct secret_form *)GetWindowLongPtrW(dialog, DWLP_USER);
    if (message != WM_COMMAND || !form) return FALSE;
    HWND field = GetDlgItem(dialog, SECRET_FIELD);
    if (LOWORD(what) == SECRET_FIELD && HIWORD(what) == EN_CHANGE) {
        // Sign In can be pressed once something is typed.
        EnableWindow(GetDlgItem(dialog, IDOK), GetWindowTextLengthW(field) > 0);
    } else if (LOWORD(what) == IDOK) {
        int length = GetWindowTextW(field, form->typed, form->most + 1);
        if (length <= 0) return TRUE;
        form->count = secret_take(form, length);
        secret_scrub(field, form);
        EndDialog(dialog, IDOK);
    } else if (LOWORD(what) == IDCANCEL) {
        secret_scrub(field, form);
        EndDialog(dialog, IDCANCEL);
    } else {
        return FALSE;
    }
    return TRUE;
}

// The dialog's controls in the system's current look. The program names no
// version of the common controls, so the one the shell's own library asks for
// is made current while the dialog is up; where that can't be done the
// controls keep the classic look.
static HANDLE styled(ULONG_PTR *cookie) {
    ACTCTXW look = {0};
    look.cbSize = sizeof(look);
    look.dwFlags = ACTCTX_FLAG_HMODULE_VALID | ACTCTX_FLAG_RESOURCE_NAME_VALID;
    look.hModule = GetModuleHandleW(L"shell32.dll");
    look.lpResourceName = MAKEINTRESOURCEW(124); // its manifest, which asks for version 6
    HANDLE context = look.hModule ? CreateActCtxW(&look) : INVALID_HANDLE_VALUE;
    if (context != INVALID_HANDLE_VALUE && !ActivateActCtx(context, cookie)) {
        ReleaseActCtx(context);
        return INVALID_HANDLE_VALUE;
    }
    return context;
}

// Answers the count of UTF-8 bytes written to `bytes`: 0 when the person
// cancelled or no dialog could be shown, `capacity + 1` (and nothing written)
// when it was longer.
uint64_t blood_crypt_secret(const uint8_t *host, uint64_t host_length,
                            const uint8_t *user, uint64_t user_length, uint64_t port,
                            uint8_t *bytes, uint64_t capacity) {
    if (!host || !user || !bytes || !capacity || !host_length || host_length > 253 ||
        !user_length || user_length > 1024 || !port || port > 65535) return 0;
    if (!shown(host, host_length) || !shown(user, user_length)) return 0;
    // The window that asked stands still under the dialog. Without it, nothing is asked.
    HWND owner = GetActiveWindow();
    if (!owner) return 0;
    struct secret_form form = {0};
    // A longer paste is cut where it is already too long, never to a password that fits.
    form.most = (int)(capacity < 4095 ? capacity : 4095) + 1;
    const size_t room = ((size_t)form.most + 1) * sizeof(WCHAR);
    WCHAR *server = wide(host, host_length);
    WCHAR *name = wide(user, user_length);
    WCHAR *typed = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, room);
    uint64_t count = 0;
    if (server && name && typed) {
        union { WORD words[SECRET_PLAN]; DWORD edge; } plan = {{0}};
        secret_plan(plan.words);
        form.host = server;
        form.user = name;
        form.port = (UINT)port;
        form.typed = typed;
        form.bytes = bytes;
        form.capacity = capacity;
        ULONG_PTR cookie = 0;
        HANDLE look = styled(&cookie);
        if (DialogBoxIndirectParamW(GetModuleHandleW(NULL), (LPCDLGTEMPLATEW)plan.words, owner,
                                    secret_proc, (LPARAM)&form) == IDOK) count = form.count;
        if (look != INVALID_HANDLE_VALUE) {
            DeactivateActCtx(DEACTIVATE_ACTCTX_FLAG_FORCE_EARLY_DEACTIVATION, cookie);
            ReleaseActCtx(look);
        }
    }
    if (typed) {
        SecureZeroMemory(typed, room);
        HeapFree(GetProcessHeap(), 0, typed);
    }
    if (name) HeapFree(GetProcessHeap(), 0, name);
    if (server) HeapFree(GetProcessHeap(), 0, server);
    return count;
}

// The file of a Google Desktop client: one JSON file, picked by the person in
// the system's own Open dialog and read here, from a drive of this computer,
// straight into the caller's bytes. Only a plain file of 1 to 65536 bytes
// whose name ends in .json is read: no folder, shortcut, link, device or
// stream of a file, nothing on a server or still to be brought back from one,
// and no copy the dialog fetched from a web address. Nothing here parses,
// keeps, logs, shows or sends what it reads, or the file's name.
enum { JSON_MOST = 65536, JSON_PATH = 32768 };

// Whether this is a .json name on a drive of this computer, with no stream named.
static int json_named(const WCHAR *path, int length) {
    if (length < 8 || path[1] != L':' || path[2] != L'\\') return 0;
    WCHAR drive = path[0];
    if (!(drive >= L'A' && drive <= L'Z') && !(drive >= L'a' && drive <= L'z')) return 0;
    for (int i = 2; i < length; i++) {
        if (path[i] == L':') return 0;
    }
    for (int i = 0; i < 5; i++) {
        WCHAR c = path[length - 5 + i];
        if (c != L".json"[i] && c != L".JSON"[i]) return 0;
    }
    WCHAR root[] = {drive, L':', L'\\', 0};
    UINT type = GetDriveTypeW(root);
    return type != DRIVE_REMOTE && type != DRIVE_UNKNOWN && type != DRIVE_NO_ROOT_DIR;
}

// Whether the answer is in the Internet cache. For a web address the dialog
// can give the name of a copy it fetched there.
static int json_fetched(const WCHAR *path, int length) {
    WCHAR cache[MAX_PATH];
    if (SHGetFolderPathW(NULL, CSIDL_INTERNET_CACHE, NULL, SHGFP_TYPE_CURRENT, cache) != S_OK) return 0;
    int n = lstrlenW(cache);
    while (n > 0 && cache[n - 1] == L'\\') n--; // a drive's root is named with its backslash
    return n > 0 && length > n && path[n] == L'\\' && CompareStringOrdinal(path, n, cache, n, TRUE) == CSTR_EQUAL;
}

// Whether an open file is the file itself and not a link or another special
// file. A reparse point is one of those, except the copy a cloud folder such
// as OneDrive keeps of a file once all its data is on this disk: Windows shows
// that one to some programs as a plain file, to others as it is, and it is
// read either way.
static int json_plain(HANDLE handle, DWORD attributes) {
    if (!(attributes & FILE_ATTRIBUTE_REPARSE_POINT)) return 1;
    FILE_ATTRIBUTE_TAG_INFO tag = {0};
    return GetFileInformationByHandleEx(handle, FileAttributeTagInfo, &tag, sizeof(tag)) &&
           (tag.ReparseTag & ~(DWORD)IO_REPARSE_TAG_CLOUD_MASK) == (DWORD)IO_REPARSE_TAG_CLOUD;
}

// Reads one local file into the caller's bytes. Answers how many, or
// `capacity + 1` when it could not be taken whole (nothing stays written).
static uint64_t json_read(const WCHAR *file, uint8_t *bytes, uint64_t capacity) {
    // A link is opened as itself, to be refused below, and no data is brought back from
    // remote storage. No other program can write to the file while it is read.
    HANDLE handle = CreateFileW(file, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING,
                                FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_OPEN_NO_RECALL, NULL);
    if (handle == INVALID_HANDLE_VALUE) return capacity + 1;
    // Never read: a folder, a device, and a file whose data would first be brought back from a server.
    const DWORD skip = FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE | FILE_ATTRIBUTE_OFFLINE |
                       FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS;
    const DWORD most = capacity < JSON_MOST ? (DWORD)capacity : JSON_MOST;
    BY_HANDLE_FILE_INFORMATION info;
    uint64_t count = capacity + 1;
    if (GetFileType(handle) == FILE_TYPE_DISK && GetFileInformationByHandle(handle, &info) &&
        !(info.dwFileAttributes & skip) && json_plain(handle, info.dwFileAttributes) &&
        !info.nFileSizeHigh && info.nFileSizeLow && info.nFileSizeLow <= most) {
        DWORD total = 0;
        while (total < info.nFileSizeLow) {
            DWORD got = 0;
            if (!ReadFile(handle, bytes + total, info.nFileSizeLow - total, &got, NULL) || !got) break;
            total += got;
        }
        // A read that failed may have written more than it counted.
        if (total == info.nFileSizeLow) count = total;
        else SecureZeroMemory(bytes, info.nFileSizeLow);
    }
    CloseHandle(handle);
    return count;
}

// Asks for one Google client file. Answers the count of bytes written to
// `bytes`: 0 when the person cancelled, `capacity + 1` (and nothing of a file
// stays in `bytes`) when the dialog failed or what they chose is not such a file.
uint64_t blood_crypt_google_json(uint8_t *bytes, uint64_t capacity) {
    if (!bytes || !capacity) return capacity + 1;
    const size_t room = JSON_PATH * sizeof(WCHAR);
    WCHAR *buffer = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, room);
    if (!buffer) return capacity + 1;
    WCHAR *path = buffer + 4;
    OPENFILENAMEW dialog = {0};
    dialog.lStructSize = sizeof(dialog);
    dialog.hwndOwner = GetActiveWindow();
    dialog.lpstrFile = path;
    dialog.nMaxFile = JSON_PATH - 4;
    dialog.lpstrFilter = L"JSON files\0*.json\0";
    dialog.lpstrTitle = L"Choose Google client file";
    // Explorer hides the extension, so a name typed from what it shows has none.
    dialog.lpstrDefExt = L"json";
    // A shortcut is answered as itself, never as what it points to, and the choice joins
    // no list of recent documents.
    dialog.Flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST | OFN_FILEMUSTEXIST |
                   OFN_HIDEREADONLY | OFN_NODEREFERENCELINKS | OFN_DONTADDTORECENT;
    uint64_t count = capacity + 1;
    if (!GetOpenFileNameW(&dialog)) {
        if (CommDlgExtendedError() == 0) count = 0;
    } else {
        int length = lstrlenW(path);
        if (json_named(path, length) && !json_fetched(path, length)) {
            // Take the name as written, without trimming it or treating NUL.json as a device.
            CopyMemory(buffer, L"\\\\?\\", 4 * sizeof(WCHAR));
            count = json_read(buffer, bytes, capacity);
        }
    }
    SecureZeroMemory(buffer, room);
    HeapFree(GetProcessHeap(), 0, buffer);
    return count;
}
