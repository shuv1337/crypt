#define WIN32_LEAN_AND_MEAN
#define UNICODE
#define _UNICODE
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#include <windows.h>
#include <stdint.h>
#include <wchar.h>

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

enum { MOUSE_NAV_EVENT = 213, MOUSE_BACK = 3, MOUSE_FORWARD = 4 };

static uint64_t nav_host;
static WNDPROC nav_next;

// The UI's own window procedure ignores the side buttons. They are answered here, all of
// them, so that DefWindowProc does not also send a WM_APPCOMMAND for the same press.
static LRESULT CALLBACK nav_proc(HWND window, UINT message, WPARAM what, LPARAM with) {
    WNDPROC next = nav_next;
    switch (message) {
        case WM_XBUTTONDOWN:
        case WM_XBUTTONDBLCLK:
            // Not in the middle of a drag or a text selection.
            if (!(GET_KEYSTATE_WPARAM(what) & MK_LBUTTON)) {
                const WORD button = GET_XBUTTON_WPARAM(what);
                if (button == XBUTTON1) blood_ui_post_event(nav_host, MOUSE_NAV_EVENT, 0, MOUSE_BACK, 0);
                if (button == XBUTTON2) blood_ui_post_event(nav_host, MOUSE_NAV_EVENT, 0, MOUSE_FORWARD, 0);
            }
            return TRUE;
        case WM_XBUTTONUP:
            return TRUE;
        case WM_NCDESTROY:
            nav_next = NULL;
            break;    }
    return CallWindowProcW(next, window, message, what, with);
}

static BOOL CALLBACK nav_candidate(HWND window, LPARAM data) {
    WCHAR name[64];
    if (!GetClassNameW(window, name, 64) || wcscmp(name, L"BloodUiWindowClass") ||
        GetWindow(window, GW_OWNER) || (GetWindowLongPtrW(window, GWL_EXSTYLE) & WS_EX_TOOLWINDOW)) return TRUE;
    *(HWND *)data = window;
    return FALSE;
}

// Called on the thread that opened the window, which is the one that answers its messages.
uint64_t blood_crypt_install_mouse_nav(uint64_t host) {
    if (!host || nav_next) return 0;
    HWND window = NULL;
    EnumThreadWindows(GetCurrentThreadId(), nav_candidate, (LPARAM)&window);
    if (!window) return 0;
    nav_host = host;
    nav_next = (WNDPROC)GetWindowLongPtrW(window, GWLP_WNDPROC);
    if (!nav_next) return 0;
    if (!SetWindowLongPtrW(window, GWLP_WNDPROC, (LONG_PTR)nav_proc)) {
        nav_next = NULL;
        return 0;
    }
    return 1;
}

uint64_t blood_crypt_install_first_click(double top_band_pt) {
    (void)top_band_pt;
    return 0;
}

uint8_t blood_crypt_system_dark(void) {
    return 0;
}

uint64_t blood_crypt_watch_appearance(uint64_t host) {
    (void)host;
    return 0;
}

uint8_t blood_crypt_default_mail_status(void) {
    return 2u;
}

uint8_t blood_crypt_request_default_mail(void) {
    return 0u;
}

uint64_t blood_crypt_refresh_cursor(void) {
    return 0;
}

uint64_t blood_crypt_install_wake_monitor(uint64_t host) {
    (void)host;
    return 0;
}

uint64_t blood_crypt_window_frame_get(double *out4, uint64_t len) {
    (void)out4;
    (void)len;
    return 0;
}

uint64_t blood_crypt_window_frame_set(double x, double y, double w, double h) {
    (void)x;
    (void)y;
    (void)w;
    (void)h;
    return 0;
}

uint64_t blood_crypt_install_crash_log(const uint8_t *dir, uint64_t len) {
    (void)dir;
    (void)len;
    return 0;
}
