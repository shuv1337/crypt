#import <AppKit/AppKit.h>
#import <execinfo.h>
#import <fcntl.h>
#import <limits.h>
#import <math.h>
#import <objc/runtime.h>
#import <signal.h>
#import <stdatomic.h>
#import <stdint.h>
#import <string.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

@interface UiWinDelegate : NSObject <NSWindowDelegate>
@property(nonatomic, assign) uint64_t shellHandle;
@end

enum {
    kPolishAppearanceEvent = 210,
    kPolishWakeEvent = 211,
    kPolishMailLinksEvent = 212,
    kPolishMouseNavEvent = 213,
};

static _Atomic(uint64_t) gPolishHost;
static _Atomic(uint64_t) gAppearanceHost;
static _Atomic(uint64_t) gWakeHost;
static _Atomic(uint64_t) gMouseNavHost;
static _Atomic(uint64_t) gTopBandBits;
static _Atomic(BOOL) gFirstClickInstalled;
static _Atomic(BOOL) gCursorHookInstalled;
static _Atomic(BOOL) gCursorQueued;
static _Atomic(int) gLastSystemDark = -1;
static _Atomic(int) gCrashing;

static Class gUiMetalViewClass;

typedef void (*PolishInvalidateIMP)(id, SEL, id);
static PolishInvalidateIMP gOrigInvalidateCursorRects;

static char gCrashPath[PATH_MAX];
static _Atomic(BOOL) gCrashPathReady;

static void polishSetTopBand(double top_band_pt) {
    if (!isfinite(top_band_pt) || top_band_pt < 0.0) top_band_pt = 0.0;
    uint64_t bits = 0;
    memcpy(&bits, &top_band_pt, sizeof(bits));
    atomic_store_explicit(&gTopBandBits, bits, memory_order_relaxed);
}

static double polishGetTopBand(void) {
    uint64_t bits = atomic_load_explicit(&gTopBandBits, memory_order_relaxed);
    double value = 0.0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

// Prevent first-click-through on unfocused standard windows while still allowing
// a plain left drag inside the top title-bar band to move the window.
static BOOL polishAcceptsFirstMouse(id self, SEL _cmd, NSEvent *event) {
    (void)_cmd;
    if (!event || event.type != NSEventTypeLeftMouseDown) return NO;
    const NSEventModifierFlags mods = NSEventModifierFlagCommand | NSEventModifierFlagControl |
                                      NSEventModifierFlagOption | NSEventModifierFlagShift;
    if ((event.modifierFlags & mods) != 0) return NO;
    if (![self isKindOfClass:NSView.class]) return NO;
    NSWindow *window = ((NSView *)self).window;
    if (!window || [window isKindOfClass:NSPanel.class]) return NO;
    const double strip = polishGetTopBand();
    if (!(strip > 0.0)) return NO;
    NSView *content = window.contentView;
    if (!content) return NO;
    const NSPoint at = event.locationInWindow;
    const NSRect frame = content.frame;
    const double fromTop = (double)frame.size.height - (double)at.y;
    if (fromTop >= 0.0 && fromTop < strip) {
        [window performWindowDragWithEvent:event];
    }
    return NO;
}

static void polishPostCursorMove(NSWindow *window) {
    if (!window || !NSApp || !window.isKeyWindow || NSEvent.pressedMouseButtons != 0) return;
    NSView *content = window.contentView;
    if (!content) return;
    const NSPoint at = window.mouseLocationOutsideOfEventStream;
    const NSRect frame = content.frame;
    if (at.x < 0.0 || at.y < 0.0 || at.x > frame.size.width || at.y > frame.size.height) return;
    if (atomic_exchange_explicit(&gCursorQueued, YES, memory_order_acq_rel)) return;
    __weak NSWindow *weakWin = window;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store_explicit(&gCursorQueued, NO, memory_order_release);
        NSWindow *win = weakWin;
        if (!win || !NSApp || !win.isKeyWindow || NSEvent.pressedMouseButtons != 0) return;
        NSView *cv = win.contentView;
        if (!cv) return;
        const NSPoint pt = win.mouseLocationOutsideOfEventStream;
        const NSRect cf = cv.frame;
        if (pt.x < 0.0 || pt.y < 0.0 || pt.x > cf.size.width || pt.y > cf.size.height) return;
        NSEvent *ev = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                         location:pt
                                    modifierFlags:0
                                        timestamp:NSProcessInfo.processInfo.systemUptime
                                     windowNumber:win.windowNumber
                                          context:nil
                                      eventNumber:0
                                       clickCount:0
                                         pressure:0.0f];
        if (ev) [NSApp postEvent:ev atStart:NO];
    });
}

static void polishInvalidateCursorRects(id self, SEL cmd, id view) {
    PolishInvalidateIMP orig = gOrigInvalidateCursorRects;
    if (orig) orig(self, cmd, view);
    Class metalCls = gUiMetalViewClass;
    if (!metalCls || ![view isKindOfClass:metalCls]) return;
    if (![self isKindOfClass:NSWindow.class] || [self isKindOfClass:NSPanel.class]) return;
    polishPostCursorMove((NSWindow *)self);
}

static void polishInstallCursorHook(void) {
    if (atomic_load_explicit(&gCursorHookInstalled, memory_order_acquire)) return;
    Class metalCls = objc_getClass("UiMetalView");
    if (!metalCls) return;
    gUiMetalViewClass = metalCls;
    Method m = class_getInstanceMethod(NSWindow.class, @selector(invalidateCursorRectsForView:));
    if (!m) return;
    if (atomic_exchange_explicit(&gCursorHookInstalled, YES, memory_order_acq_rel)) return;
    gOrigInvalidateCursorRects = (PolishInvalidateIMP)method_getImplementation(m);
    method_setImplementation(m, (IMP)polishInvalidateCursorRects);
}

uint64_t blood_crypt_install_first_click(double top_band_pt) {
    @autoreleasepool {
        polishSetTopBand(top_band_pt);
        polishInstallCursorHook();
        if (atomic_load_explicit(&gFirstClickInstalled, memory_order_acquire)) return 1;
        Class cls = objc_getClass("UiMetalView");
        if (!cls) return 0;
        if (!atomic_exchange_explicit(&gFirstClickInstalled, YES, memory_order_acq_rel)) {
            class_replaceMethod(cls, @selector(acceptsFirstMouse:), (IMP)polishAcceptsFirstMouse, "B@:@");
        }
        return 1;
    }
}

uint64_t blood_crypt_refresh_cursor(void) {
    @autoreleasepool {
        if (!NSApp || !NSThread.isMainThread) return 0;
        polishInstallCursorHook();
        NSWindow *win = NSApp.keyWindow ?: NSApp.mainWindow;
        if (!win || [win isKindOfClass:NSPanel.class] || !win.contentView) return 0;
        if (NSEvent.pressedMouseButtons != 0) return 0;
        NSView *content = win.contentView;
        [win invalidateCursorRectsForView:content];
        for (NSView *sub in content.subviews) {
            [win invalidateCursorRectsForView:sub];
        }
        [win resetCursorRects];
        polishPostCursorMove(win);
        return 1;
    }
}

static uint8_t polishReadDark(void) {
    NSAppearance *appearance = NSApp ? NSApp.effectiveAppearance : nil;
    if (!appearance) {
        NSString *style = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"];
        return [style isEqualToString:@"Dark"] ? 1u : 0u;
    }
    NSAppearanceName match = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua,
        NSAppearanceNameDarkAqua,
    ]];
    return [match isEqualToString:NSAppearanceNameDarkAqua] ? 1u : 0u;
}

uint8_t blood_crypt_system_dark(void) {
    @autoreleasepool {
        return polishReadDark();
    }
}

static void *kPolishAppearanceCtx = &kPolishAppearanceCtx;

@interface CryptAppearanceObserver : NSObject
@end

@implementation CryptAppearanceObserver
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    (void)keyPath;
    (void)object;
    (void)change;
    if (context != kPolishAppearanceCtx) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    const uint8_t dark = polishReadDark();
    const int prev = atomic_exchange_explicit(&gLastSystemDark, (int)dark, memory_order_acq_rel);
    if (prev == (int)dark) return;
    const uint64_t host = atomic_load_explicit(&gAppearanceHost, memory_order_acquire);
    if (host) (void)blood_ui_post_event(host, kPolishAppearanceEvent, 0, (int64_t)dark, 0);
}
@end

static CryptAppearanceObserver *gAppearanceObserver;

uint64_t blood_crypt_watch_appearance(uint64_t host) {
    @autoreleasepool {
        atomic_store_explicit(&gAppearanceHost, host, memory_order_release);
        if (host) atomic_store_explicit(&gPolishHost, host, memory_order_release);
        if (!host || !NSApp) return 0;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            atomic_store_explicit(&gLastSystemDark, (int)polishReadDark(), memory_order_release);
            gAppearanceObserver = [CryptAppearanceObserver new];
            void (^attach)(void) = ^{
                if (NSApp) {
                    [NSApp addObserver:gAppearanceObserver
                            forKeyPath:@"effectiveAppearance"
                               options:NSKeyValueObservingOptionNew
                               context:kPolishAppearanceCtx];
                }
            };
            if (NSThread.isMainThread) attach();
            else dispatch_async(dispatch_get_main_queue(), attach);
        });
        return 1;
    }
}

static BOOL polishIsBundled(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    return bundle.bundleIdentifier.length > 0 &&
           [bundle.bundlePath.pathExtension isEqualToString:@"app"];
}

// 0 = another app, 1 = this app, 2 = unknown (not bundled or system returned none).
uint8_t blood_crypt_default_mail_status(void) {
    @autoreleasepool {
        if (!polishIsBundled()) return 2u;
        NSURL *link = [NSURL URLWithString:@"mailto:someone@example.com"];
        if (!link) return 2u;
        NSURL *handler = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:link];
        NSString *handlerPath = handler.path;
        NSString *oursPath = NSBundle.mainBundle.bundlePath;
        if (!handlerPath.length || !oursPath.length) return 2u;
        NSString *resolvedHandler = handlerPath.stringByResolvingSymlinksInPath;
        NSString *resolvedOurs = oursPath.stringByResolvingSymlinksInPath;
        if (!resolvedHandler.length || !resolvedOurs.length) return 2u;
        return [resolvedHandler isEqualToString:resolvedOurs] ? 1u : 0u;
    }
}

uint8_t blood_crypt_request_default_mail(void) {
    @autoreleasepool {
        if (!polishIsBundled()) return 0u;
        NSURL *appURL = NSBundle.mainBundle.bundleURL;
        if (!appURL) return 0u;
        NSWorkspace *ws = NSWorkspace.sharedWorkspace;
        if (@available(macOS 12.0, *)) {
            if (![ws respondsToSelector:@selector(setDefaultApplicationAtURL:toOpenURLsWithScheme:completionHandler:)]) {
                return 0u;
            }
            [ws setDefaultApplicationAtURL:appURL
                      toOpenURLsWithScheme:@"mailto"
                         completionHandler:^(NSError * _Nullable error) {
                             (void)error;
                             const uint8_t status = blood_crypt_default_mail_status();
                             const uint64_t host = atomic_load_explicit(&gPolishHost, memory_order_acquire);
                             if (host) (void)blood_ui_post_event(host, kPolishMailLinksEvent, 0, (int64_t)status, 0);
                         }];
            return 1u;
        }
        return 0u;
    }
}

static id gWakeObserver;

uint64_t blood_crypt_install_wake_monitor(uint64_t host) {
    @autoreleasepool {
        atomic_store_explicit(&gWakeHost, host, memory_order_release);
        if (host) atomic_store_explicit(&gPolishHost, host, memory_order_release);
        if (!host) return 0;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            gWakeObserver = [NSWorkspace.sharedWorkspace.notificationCenter
                addObserverForName:NSWorkspaceDidWakeNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
                            (void)note;
                            const uint64_t h = atomic_load_explicit(&gWakeHost, memory_order_acquire);
                            if (h) (void)blood_ui_post_event(h, kPolishWakeEvent, 0, 0, 0);
                        }];
        });
        return 1;
    }
}

static id gMouseNavMonitor;

// The mouse's side buttons (3 is Back, 4 is Forward). The UI has no event for them, so AppKit's
// own dispatch is where they are seen. Every other press goes on as it came.
uint64_t blood_crypt_install_mouse_nav(uint64_t host) {
    @autoreleasepool {
        if (!host || !NSApp || !NSThread.isMainThread) return 0;
        atomic_store_explicit(&gMouseNavHost, host, memory_order_release);
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            gMouseNavMonitor = [NSEvent
                addLocalMonitorForEventsMatchingMask:NSEventMaskOtherMouseDown
                                             handler:^NSEvent *(NSEvent *event) {
                const NSInteger button = event.buttonNumber;
                if (button != 3 && button != 4) return event;
                NSWindow *window = event.window;
                if (!window.isKeyWindow || window.attachedSheet || NSApp.modalWindow) return event;
                // Not in the middle of a drag or a text selection.
                if ((NSEvent.pressedMouseButtons & 1) != 0) return event;
                const uint64_t h = atomic_load_explicit(&gMouseNavHost, memory_order_acquire);
                id<NSWindowDelegate> delegate = window.delegate;
                if (!h || ![delegate respondsToSelector:@selector(shellHandle)] ||
                    ((UiWinDelegate *)delegate).shellHandle != h) return event;
                return blood_ui_post_event(h, kPolishMouseNavEvent, 0, (int64_t)button, 0) ? nil : event;
            }];
        });
        return gMouseNavMonitor ? 1 : 0;
    }
}

static NSWindow *polishMainWindow(void) {
    if (!NSApp) return nil;
    const uint64_t host = atomic_load_explicit(&gPolishHost, memory_order_acquire);
    if (host) {
        for (NSWindow *candidate in NSApp.windows) {
            if ([candidate isKindOfClass:NSPanel.class]) continue;
            id<NSWindowDelegate> delegate = candidate.delegate;
            if ([delegate respondsToSelector:@selector(shellHandle)] &&
                ((UiWinDelegate *)delegate).shellHandle == host) {
                return candidate;
            }
        }
    }
    NSWindow *win = NSApp.mainWindow ?: NSApp.keyWindow;
    if (win && ![win isKindOfClass:NSPanel.class]) return win;
    for (NSWindow *candidate in NSApp.windows) {
        if (![candidate isKindOfClass:NSPanel.class] && candidate.canBecomeMainWindow) return candidate;
    }
    return nil;
}

uint64_t blood_crypt_window_frame_get(double *out4, uint64_t len) {
    @autoreleasepool {
        if (!out4 || len < 4 || !NSApp || !NSThread.isMainThread) return 0;
        NSWindow *win = polishMainWindow();
        if (!win) return 0;
        if ((win.styleMask & NSWindowStyleMaskFullScreen) != 0) return 0;
        const NSRect f = win.frame;
        if (f.size.width < 1.0 || f.size.height < 1.0) return 0;
        out4[0] = (double)f.origin.x;
        out4[1] = (double)f.origin.y;
        out4[2] = (double)f.size.width;
        out4[3] = (double)f.size.height;
        return 1;
    }
}

uint64_t blood_crypt_window_frame_set(double x, double y, double w, double h) {
    @autoreleasepool {
        if (!NSApp || !NSThread.isMainThread) return 0;
        if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h)) return 0;
        if (w < 320.0 || h < 240.0 || w > 16384.0 || h > 16384.0) return 0;
        NSWindow *win = polishMainWindow();
        if (!win || (win.styleMask & NSWindowStyleMaskFullScreen) != 0) return 0;

        NSRect desired = NSMakeRect((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h);
        NSScreen *best = nil;
        CGFloat bestArea = 0.0;
        for (NSScreen *screen in NSScreen.screens) {
            const NSRect inter = NSIntersectionRect(desired, screen.visibleFrame);
            const CGFloat area = inter.size.width * inter.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = screen;
            }
        }
        if (!best) best = win.screen ?: NSScreen.mainScreen ?: NSScreen.screens.firstObject;
        if (!best) return 0;

        const NSRect vis = best.visibleFrame;
        if (vis.size.width < 100.0 || vis.size.height < 100.0) return 0;

        const NSSize minSz = win.minSize;
        const CGFloat minW = (CGFloat)fmax(420.0, (double)minSz.width);
        const CGFloat minH = (CGFloat)fmax(380.0, (double)minSz.height);
        if (desired.size.width > vis.size.width) desired.size.width = vis.size.width;
        if (desired.size.height > vis.size.height) desired.size.height = vis.size.height;
        if (desired.size.width < minW && minW <= vis.size.width) desired.size.width = minW;
        if (desired.size.height < minH && minH <= vis.size.height) desired.size.height = minH;

        if (desired.origin.x < vis.origin.x) desired.origin.x = vis.origin.x;
        if (desired.origin.y < vis.origin.y) desired.origin.y = vis.origin.y;
        if (desired.origin.x + desired.size.width > vis.origin.x + vis.size.width) {
            desired.origin.x = vis.origin.x + vis.size.width - desired.size.width;
        }
        if (desired.origin.y + desired.size.height > vis.origin.y + vis.size.height) {
            desired.origin.y = vis.origin.y + vis.size.height - desired.size.height;
        }

        [win setFrame:desired display:YES animate:NO];
        return 1;
    }
}

static void crashWriteStr(int fd, const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    while (n > 0) {
        ssize_t w = write(fd, s, n);
        if (w <= 0) break;
        s += (size_t)w;
        n -= (size_t)w;
    }
}

static void crashWriteI64(int fd, int64_t v) {
    char buf[32];
    size_t i = sizeof(buf);
    uint64_t u;
    if (v < 0) {
        u = (uint64_t)(-(v + 1)) + 1u;
    } else {
        u = (uint64_t)v;
    }
    do {
        buf[--i] = (char)('0' + (u % 10u));
        u /= 10u;
    } while (u > 0 && i > 1);
    if (v < 0) buf[--i] = '-';
    size_t n = sizeof(buf) - i;
    const char *p = buf + i;
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w <= 0) break;
        p += (size_t)w;
        n -= (size_t)w;
    }
}

static const char *crashSigName(int sig) {
    switch (sig) {
        case SIGSEGV: return "SIGSEGV";
        case SIGABRT: return "SIGABRT";
        case SIGBUS: return "SIGBUS";
        case SIGILL: return "SIGILL";
        default: return "SIGNAL";
    }
}

// Async-signal-safe crash handler: writes timestamp, signal, pid and backtrace,
// then re-raises the default handler so macOS CrashReporter also records it.
static void polishCrashHandler(int sig) {
    if (atomic_exchange_explicit(&gCrashing, 1, memory_order_acq_rel) != 0) {
        _exit(128 + (sig & 0x7f));
    }
    if (atomic_load_explicit(&gCrashPathReady, memory_order_acquire)) {
        const int fd = open(gCrashPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
        if (fd >= 0) {
            crashWriteStr(fd, "Crypt crash\nsignal=");
            crashWriteStr(fd, crashSigName(sig));
            crashWriteStr(fd, " (");
            crashWriteI64(fd, (int64_t)sig);
            crashWriteStr(fd, ")\npid=");
            crashWriteI64(fd, (int64_t)getpid());
            crashWriteStr(fd, "\ntimestamp_epoch=");
            crashWriteI64(fd, (int64_t)time(NULL));
            crashWriteStr(fd, "\nbacktrace:\n");
            void *frames[128];
            const int n = backtrace(frames, 128);
            if (n > 0) backtrace_symbols_fd(frames, n, fd);
            (void)close(fd);
        }
    }
    struct sigaction dfl;
    memset(&dfl, 0, sizeof(dfl));
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    (void)sigaction(sig, &dfl, NULL);
    (void)raise(sig);
    _exit(128 + (sig & 0x7f));
}

uint64_t blood_crypt_install_crash_log(const uint8_t *dir, uint64_t len) {
    @autoreleasepool {
        if (atomic_load_explicit(&gCrashPathReady, memory_order_acquire)) return 1;
        NSString *folder = nil;
        if (dir && len > 0) {
            if (len > PATH_MAX - 64 || memchr(dir, 0, (size_t)len) != NULL) return 0;
            folder = [[NSString alloc] initWithBytes:dir length:(NSUInteger)len encoding:NSUTF8StringEncoding];
        } else {
            NSString *home = NSHomeDirectory();
            if (home.length && home.isAbsolutePath) {
                folder = [home stringByAppendingPathComponent:@"Library/Logs/Crypt"];
            }
        }
        if (!folder.length || !folder.isAbsolutePath) return 0;
        while (folder.length > 1 && [folder hasSuffix:@"/"]) {
            folder = [folder substringToIndex:folder.length - 1];
        }
        NSError *err = nil;
        if (![NSFileManager.defaultManager createDirectoryAtPath:folder
                                     withIntermediateDirectories:YES
                                                      attributes:@{NSFilePosixPermissions: @0700}
                                                           error:&err]) {
            return 0;
        }
        NSString *full = [folder stringByAppendingPathComponent:
            [NSString stringWithFormat:@"crash-%ld.log", (long)getpid()]];
        const char *utf8 = full.fileSystemRepresentation;
        if (!utf8) return 0;
        const size_t n = strlen(utf8);
        if (n == 0 || n >= sizeof(gCrashPath)) return 0;
        memcpy(gCrashPath, utf8, n + 1);

        // Pre-warm libunwind once outside signal context.
        void *warm[1];
        (void)backtrace(warm, 1);

        atomic_store_explicit(&gCrashPathReady, YES, memory_order_release);

        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = polishCrashHandler;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_RESETHAND;
        const int sigs[4] = { SIGSEGV, SIGABRT, SIGBUS, SIGILL };
        for (size_t i = 0; i < 4; i++) {
            (void)sigaction(sigs[i], &sa, NULL);
        }
        return 1;
    }
}
