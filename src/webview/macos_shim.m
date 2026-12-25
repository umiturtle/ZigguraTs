// ziggurats macOS Native Backend Shim — Cocoa (`NSApplication` / `NSWindow`) + `WKWebView` (`M3-01`).
//
// This file is the ENTIRE Objective-C surface of ziggurats. Everything it exposes is a flat C ABI
// (`zts_macos_*`) so the Zig side (`src/webview/macos.zig`) never needs `@cImport`, `addTranslateC`,
// or Objective-C runtime knowledge — keeping cold-compile time at ~2s and the boundary auditable.
//
// Design guarantees (mirrors `src/webview/linux.zig`):
// 1. **Step-driven event loop**: `zts_macos_step(h, block)` pumps exactly one AppKit run-loop
//    iteration (`nextEventMatchingMask:untilDate:inMode:dequeue:`) so the caller keeps main-thread
//    control, `defer` scopes, and 60/120fps render loops (`step(.poll)`).
// 2. **Raw `WKURLSchemeTask` NEVER escapes the main thread**: the shim retains the task in a
//    token table and hands Zig only `(window_id, token)` + copied bytes.
// 3. **`stopURLSchemeTask:` race immunity**: tokens are removed from the table the moment WebKit
//    stops the task, so a late completion finds `nil` and is dropped. Zig additionally validates a
//    generational `RequestId`, giving two independent layers of ABA protection.
// 4. **CSS top-left ⇔ Cocoa bottom-left**: only `zts_macos_window_set_position` takes native Cocoa
//    coordinates; the Zig wrapper performs the Y-axis conversion (unit-tested on any OS).

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <CoreGraphics/CoreGraphics.h>

#include <stdlib.h>
#include <string.h>

#pragma mark - C ABI types

typedef void (*zts_macos_scheme_cb)(
    void *userdata,
    unsigned long long win,
    unsigned long long token,
    const char *scheme,
    const char *method,
    const char *uri,
    const char *const *names,
    const char *const *values,
    unsigned long count,
    const void *body,
    unsigned long body_len);

typedef void (*zts_macos_message_cb)(void *userdata, unsigned long long win, const char *json);
/// Screenshot completion (`M5-04`): `bytes == NULL` means the render failed.
typedef void (*zts_macos_capture_cb)(void *userdata, unsigned long long win, const void *bytes, unsigned long len);
typedef void (*zts_macos_close_cb)(void *userdata, unsigned long long win);
/// M5-22 ① — OS-originated window-state change. `kind` is the ordinal of
/// `zts_webview.WindowStateKind`; x/y/w/h are CSS logical pixels (top-left origin), already
/// converted from Cocoa's bottom-left points.
typedef void (*zts_macos_state_cb)(void *userdata, unsigned long long win, int kind, int value,
                                   double x, double y, double w, double h);

/// Ordinals kept in lockstep with `src/webview/types.zig` (rule 17 checks the Zig side).
enum {
    ZTS_STATE_MINIMIZED = 0,
    ZTS_STATE_MAXIMIZED = 1,
    ZTS_STATE_FULLSCREEN = 2,
    ZTS_STATE_FOCUSED = 3,
    ZTS_STATE_VISIBLE = 4,
    ZTS_STATE_DECORATED = 5,
    ZTS_STATE_RESIZABLE = 6,
    ZTS_STATE_ALWAYS_ON_TOP = 7,
    ZTS_STATE_MOVED = 8,
    ZTS_STATE_RESIZED = 9,
};

@class ZtsBackend;
@class ZtsSchemeHandler;

#pragma mark - Window delegate

@interface ZtsWindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) void *backend;
@property (nonatomic, assign) unsigned long long ident;
@property (nonatomic, weak) NSWindow *windowRef;
@end

#pragma mark - JS -> Zig message bridge (`window.webkit.messageHandlers.__zts`)

@interface ZtsMessageHandler : NSObject <WKScriptMessageHandler>
@property (nonatomic, assign) void *backend;
@property (nonatomic, assign) unsigned long long ident;
@end

#pragma mark - In-flight scheme task token

@interface ZtsSchemeTask : NSObject <NSStreamDelegate>
@property (nonatomic, strong) id<WKURLSchemeTask> task;
@property (nonatomic, assign) unsigned long long token;
@property (nonatomic, assign) unsigned long long ident;
@property (nonatomic, weak) ZtsSchemeHandler *handler;
@property (nonatomic, weak) ZtsBackend *backendRef;
@property (nonatomic, strong) NSInputStream *bodyStream;
@property (nonatomic, strong) NSMutableData *bodyBuf;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *uri;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@end

#pragma mark - Window record

@interface ZtsWindow : NSObject
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) WKWebView *webview;
@property (nonatomic, strong) WKUserContentController *ucc;
@property (nonatomic, strong) ZtsMessageHandler *msgHandler;
@property (nonatomic, strong) ZtsWindowDelegate *delegate;
@property (nonatomic, assign) unsigned long long ident;
@property (nonatomic, assign) BOOL closed;
@property (nonatomic, weak) NSView *parentView;
@property (nonatomic, assign) BOOL transparent;
@property (nonatomic, strong) NSView *effectView;
@property (nonatomic, assign) BOOL has_min, has_max;
@property (nonatomic, assign) double min_w, min_h, max_w, max_h;
@end

#pragma mark - `WKWebView` subclass remembering the last mouse-down (for `performWindowDragWithEvent:`)

@interface ZtsWebView : WKWebView
@property (nonatomic, strong) NSEvent *ztsLastMouseDown;
/// Explicit `set_cursor_icon` override; `nil` lets WebKit manage cursor rects (`.default`).
@property (nonatomic, strong) NSCursor *ztsOverrideCursor;
@end

#pragma mark - Backend

@interface ZtsBackend : NSObject
@property (nonatomic, strong) WKWebViewConfiguration *config;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id<WKURLSchemeHandler>> *schemeHandlers;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, ZtsSchemeTask *> *tasks;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, ZtsWindow *> *windows;
@property (nonatomic, assign) unsigned long long nextToken;
@property (nonatomic, assign) unsigned long long nextWindow;
@property (atomic, assign) BOOL quit;
@property (atomic, assign) BOOL had_windows;
@property (atomic, assign) unsigned long long preflights;
@property (nonatomic, assign) BOOL regular;
@property (nonatomic, assign) void *msgUserdata;
@property (nonatomic, assign) zts_macos_message_cb msgCb;
@property (nonatomic, assign) void *closeUserdata;
@property (nonatomic, assign) zts_macos_close_cb closeCb;
@property (nonatomic, assign) void *stateUserdata;
@property (nonatomic, assign) zts_macos_state_cb stateCb;
/// `CGDisplayHideCursor` state, paired with exactly one `CGDisplayShowCursor`.
@property (nonatomic, assign) BOOL cursorHidden;
/// App-wide Dock-tile progress indicator created by `zts_macos_set_progress`.
@property (nonatomic, strong) NSProgressIndicator *dockProgress;
/// Dock tile content view that existed before we replaced it (restored on `none`).
@property (nonatomic, strong) NSView *dockOriginalContentView;
/// We created an `NSImageView` because the Dock tile had no content view; restore `nil`.
@property (nonatomic, assign) BOOL dockTileOwnedByUs;
@end

#pragma mark - Scheme handler

@interface ZtsSchemeHandler : NSObject <WKURLSchemeHandler>
@property (nonatomic, assign) void *backend;
@property (nonatomic, assign) void *userdata;
@property (nonatomic, assign) zts_macos_scheme_cb cb;
@property (nonatomic, copy) NSString *scheme;
@end

#pragma mark - Helpers

static inline ZtsBackend *ZtsB(void *h) { return (__bridge ZtsBackend *)h; }

/// Defined with the Dock-progress implementation below; declared here so backend teardown can
/// restore `NSAPP.dockTile.contentView` even if a progress bar is still installed.
static void ZtsClearDockProgress(ZtsBackend *b, NSDockTile *tile);

static inline NSString *ZtsStr(const char *s) {
    if (s == NULL) return nil;
    return [NSString stringWithUTF8String:s];
}

static inline const char *ZtsCStr(NSString *s) {
    if (s == nil) return NULL;
    return [s UTF8String];
}

static const NSUInteger ZTS_MAX_BODY_BYTES = 64u * 1024u * 1024u;

static void ZtsCancelSchemeTaskStream(ZtsSchemeTask *holder) {
    if (holder == nil) return;
    NSInputStream *stream = holder.bodyStream;
    if (stream != nil) {
        stream.delegate = nil;
        [stream removeFromRunLoop:[NSRunLoop mainRunLoop] forMode:NSDefaultRunLoopMode];
        [stream close];
        holder.bodyStream = nil;
    }
    holder.bodyBuf = nil;
    holder.handler = nil;
}

static void ZtsDetachWindow(ZtsBackend *b, ZtsWindow *rec) {
    if (rec == nil) return;
    if (b != nil) {
        for (NSNumber *tk in [b.tasks allKeys]) {
            ZtsSchemeTask *holder = b.tasks[tk];
            if (holder != nil && holder.ident == rec.ident) {
                ZtsCancelSchemeTaskStream(holder);
                [b.tasks removeObjectForKey:tk];
            }
        }
    }
    rec.msgHandler.backend = NULL;
    rec.msgHandler = nil;
    [rec.ucc removeScriptMessageHandlerForName:@"__zts"];
    [rec.ucc removeAllUserScripts];
    rec.delegate.backend = NULL;
    rec.window.delegate = nil;
    rec.delegate = nil;
    if (rec.parentView != nil) [rec.webview removeFromSuperview];
}

static void ZtsDispatchSchemeRequest(ZtsSchemeHandler *handler, unsigned long long ident,
    unsigned long long token, NSString *method, NSString *uri,
    NSDictionary<NSString *, NSString *> *headers, const void *body, NSUInteger body_len) {
    if (handler == nil || handler.cb == NULL) return;
    NSUInteger count = headers.count;
    const char *sn[32], *sv[32];
    const char **names = count <= 32 ? sn : (const char **)malloc(count * sizeof(const char *));
    const char **values = count <= 32 ? sv : (const char **)malloc(count * sizeof(const char *));
    if (names == NULL || values == NULL) {
        if (names != sn) free(names);
        if (values != sv) free(values);
        ZtsBackend *b = ZtsB(handler.backend);
        if (b != nil) {
            ZtsSchemeTask *h = b.tasks[@(token)];
            if (h != nil) {
                id<WKURLSchemeTask> task = h.task;
                ZtsCancelSchemeTaskStream(h);
                [b.tasks removeObjectForKey:@(token)];
                @try {
                    [task didFailWithError:[NSError errorWithDomain:@"jp.zts.webview" code:-6 userInfo:nil]];
                } @catch (NSException *exception) { (void)exception; }
            }
        }
        return;
    }
    NSUInteger idx = 0;
    for (NSString *key in headers) {
        names[idx] = [key UTF8String];
        values[idx] = [headers[key] UTF8String];
        idx += 1;
    }
    handler.cb(handler.userdata, ident, token, ZtsCStr(handler.scheme),
               [method UTF8String], [uri UTF8String], names, values,
               (unsigned long)idx, body_len > 0 ? body : NULL, (unsigned long)body_len);
    if (names != sn) free(names);
    if (values != sv) free(values);
}

static inline NSString *ZtsHeader(NSDictionary<NSString *, NSString *> *headers, NSString *name) {
    for (NSString *key in headers) {
        if ([key caseInsensitiveCompare:name] == NSOrderedSame) return headers[key];
    }
    return nil;
}

/// WKWebView applies CORS to `fetch()` across custom schemes. Without these headers the unmodified
/// `@tauri-apps/api` v2 client cannot read the body or the `Tauri-Response` header at all.
static void ZtsApplyCorsHeaders(NSMutableDictionary<NSString *, NSString *> *headers) {
    if (headers[@"Access-Control-Allow-Origin"] == nil) {
        headers[@"Access-Control-Allow-Origin"] = @"*";
    }
    if (headers[@"Access-Control-Expose-Headers"] == nil) {
        // `@tauri-apps/api` needs `Tauri-Response`; the `Access-Control-*` names are listed too so
        // integration tests (and JS diagnostics) can observe the negotiated CORS state — WebKit
        // hides non-safelisted response headers from `fetch()` without this.
        headers[@"Access-Control-Expose-Headers"] =
            @"Tauri-Response,Tauri-Callback,Tauri-Error,Content-Type,Content-Length,Content-Range,"
            @"Accept-Ranges,Access-Control-Allow-Origin,Access-Control-Allow-Methods,"
            @"Access-Control-Allow-Headers,Access-Control-Max-Age";
    }
}

/// Answers a `CORS` preflight (`OPTIONS`) without ever crossing the C ABI: application handlers in
/// `zts_tauri` only implement real verbs, and `@tauri-apps/api` v2 issues `application/json` /
/// binary-body requests that WebKit preflights on custom schemes.
///
static void ZtsAnswerPreflight(ZtsBackend *b, id<WKURLSchemeTask> task,
                               NSDictionary<NSString *, NSString *> *headers) {
    b.preflights += 1;
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary new];
    ZtsApplyCorsHeaders(out);
    out[@"Access-Control-Allow-Methods"] = @"GET,POST,PUT,PATCH,DELETE,HEAD,OPTIONS";
    out[@"Access-Control-Max-Age"] = @"86400";
    NSString *requested = ZtsHeader(headers, @"Access-Control-Request-Headers");
    out[@"Access-Control-Allow-Headers"] = requested.length > 0 ? requested : @"*";
    out[@"Content-Length"] = @"0";

    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:task.request.URL
                                                          statusCode:204
                                                         HTTPVersion:@"HTTP/1.1"
                                                        headerFields:out];
    if (resp == nil) return;
    @try {
        [task didReceiveResponse:resp];
        [task didFinish];
    } @catch (NSException *exception) {
        (void)exception;
    }
}

@implementation ZtsSchemeTask
- (void)stream:(NSStream *)aStream handleEvent:(NSStreamEvent)eventCode {
    @autoreleasepool {
        ZtsBackend *b = self.backendRef;
        if (b == nil || b.tasks[@(self.token)] != self) { ZtsCancelSchemeTaskStream(self); return; }
        if (eventCode == NSStreamEventHasBytesAvailable) {
            uint8_t buf[16 * 1024];
            NSInteger n = [(NSInputStream *)aStream read:buf maxLength:(NSInteger)sizeof(buf)];
            if (n < 0) {
                id<WKURLSchemeTask> task = self.task;
                ZtsCancelSchemeTaskStream(self);
                [b.tasks removeObjectForKey:@(self.token)];
                @try { [task didFailWithError:[NSError errorWithDomain:@"jp.zts.webview" code:-5 userInfo:@{NSLocalizedDescriptionKey: @"Body stream read error"}]]; }
                @catch (NSException *exception) { (void)exception; }
                return;
            }
            if (n > 0) {
                if (self.bodyBuf.length > ZTS_MAX_BODY_BYTES || (NSUInteger)n > ZTS_MAX_BODY_BYTES - self.bodyBuf.length) {
                    id<WKURLSchemeTask> task = self.task;
                    ZtsCancelSchemeTaskStream(self);
                    [b.tasks removeObjectForKey:@(self.token)];
                    @try { [task didFailWithError:[NSError errorWithDomain:@"jp.zts.webview" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"Body too large"}]]; }
                    @catch (NSException *exception) { (void)exception; }
                    return;
                }
                [self.bodyBuf appendBytes:buf length:(NSUInteger)n];
            }
            return;
        }
        if (eventCode == NSStreamEventEndEncountered) {
            ZtsSchemeHandler *handler = self.handler;
            NSData *body = self.bodyBuf;
            NSString *method = self.method, *uri = self.uri;
            NSDictionary<NSString *, NSString *> *headers = self.headers;
            unsigned long long ident = self.ident, token = self.token;
            ZtsCancelSchemeTaskStream(self);
            ZtsDispatchSchemeRequest(handler, ident, token, method, uri, headers, body.bytes, body.length);
            return;
        }
        if (eventCode == NSStreamEventErrorOccurred) {
            id<WKURLSchemeTask> task = self.task;
            ZtsCancelSchemeTaskStream(self);
            [b.tasks removeObjectForKey:@(self.token)];
            @try { [task didFailWithError:[NSError errorWithDomain:@"jp.zts.webview" code:-5 userInfo:@{NSLocalizedDescriptionKey: @"Body stream error"}]]; }
            @catch (NSException *exception) { (void)exception; }
        }
    }
}
@end

@implementation ZtsWindow
@end

@implementation ZtsBackend
@end

@implementation ZtsWebView
- (void)resetCursorRects {
    [super resetCursorRects];
    if (self.ztsOverrideCursor != nil) [self addCursorRect:self.bounds cursor:self.ztsOverrideCursor];
}
- (void)mouseDown:(NSEvent *)event { self.ztsLastMouseDown = event; [super mouseDown:event]; }
- (void)mouseUp:(NSEvent *)event { self.ztsLastMouseDown = nil; [super mouseUp:event]; }
@end

#pragma mark - Message handler

@implementation ZtsMessageHandler
- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)controller;
    @autoreleasepool {
        ZtsBackend *b = ZtsB(self.backend);
        if (b == nil || b.msgCb == NULL) return;
        NSString *text = nil;
        if ([message.body isKindOfClass:[NSString class]]) {
            text = (NSString *)message.body;
        } else if (message.body != nil) {
            NSData *json = [NSJSONSerialization dataWithJSONObject:message.body options:0 error:NULL];
            if (json != nil) text = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
        }
        if (text != nil) b.msgCb(b.msgUserdata, self.ident, [text UTF8String]);
    }
}
@end

#pragma mark - Window delegate

static void ZtsEmitState(ZtsWindowDelegate *delegate, int kind, int value, double x, double y, double w, double h) {
    ZtsBackend *b = ZtsB(delegate.backend);
    if (b == nil || b.stateCb == NULL) return;
    b.stateCb(b.stateUserdata, delegate.ident, kind, value, x, y, w, h);
}

static void ZtsEmitFrame(ZtsWindowDelegate *delegate, int kind) {
    NSWindow *win = delegate.windowRef;
    if (win == nil) return;
    NSRect f = win.frame;
    double screen_h = [NSScreen mainScreen].frame.size.height;
    ZtsEmitState(delegate, kind, 0, f.origin.x, screen_h - (f.origin.y + f.size.height), f.size.width, f.size.height);
}

@implementation ZtsWindowDelegate
- (BOOL)windowShouldClose:(NSWindow *)sender { (void)sender; return YES; }
- (void)windowDidMiniaturize:(NSNotification *)n { (void)n; @autoreleasepool { ZtsEmitState(self, ZTS_STATE_MINIMIZED, 1, 0, 0, 0, 0); } }
- (void)windowDidDeminiaturize:(NSNotification *)n { (void)n; @autoreleasepool { ZtsEmitState(self, ZTS_STATE_MINIMIZED, 0, 0, 0, 0, 0); } }
- (void)windowDidEnterFullScreen:(NSNotification *)n { (void)n; @autoreleasepool { ZtsEmitState(self, ZTS_STATE_FULLSCREEN, 1, 0, 0, 0, 0); } }
- (void)windowDidExitFullScreen:(NSNotification *)n { (void)n; @autoreleasepool { ZtsEmitState(self, ZTS_STATE_FULLSCREEN, 0, 0, 0, 0, 0); } }
- (void)windowDidBecomeKey:(NSNotification *)n { (void)n; @autoreleasepool { ZtsEmitState(self, ZTS_STATE_FOCUSED, 1, 0, 0, 0, 0); } }
- (void)windowDidResignKey:(NSNotification *)n { (void)n; @autoreleasepool { ZtsEmitState(self, ZTS_STATE_FOCUSED, 0, 0, 0, 0, 0); } }
- (void)windowDidMove:(NSNotification *)n { (void)n; @autoreleasepool { ZtsEmitFrame(self, ZTS_STATE_MOVED); } }
- (void)windowDidResize:(NSNotification *)n {
    (void)n;
    @autoreleasepool {
        ZtsEmitFrame(self, ZTS_STATE_RESIZED);
        NSWindow *win = self.windowRef;
        ZtsEmitState(self, ZTS_STATE_MAXIMIZED, (win != nil && [win isZoomed]) ? 1 : 0, 0, 0, 0, 0);
    }
}
- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    @autoreleasepool {
        ZtsBackend *b = ZtsB(self.backend);
        if (b == nil) return;
        ZtsWindow *rec = b.windows[@(self.ident)];
        if (rec == nil || rec.closed) return;
        unsigned long long ident = self.ident;
        rec.closed = YES;
        [b.windows removeObjectForKey:@(ident)];
        ZtsDetachWindow(b, rec);
        if (b.closeCb != NULL) b.closeCb(b.closeUserdata, ident);
    }
}
@end

#pragma mark - URL scheme handler

@implementation ZtsSchemeHandler
- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)task {
    @autoreleasepool {
        ZtsBackend *b = ZtsB(self.backend);
        if (b == nil) return;
        NSURLRequest *req = task.request;
        NSString *uri = req.URL.absoluteString ?: @"";
        unsigned long long ident = 0;
        for (NSNumber *key in b.windows) {
            ZtsWindow *cand = b.windows[key];
            if (cand.webview == webView) { ident = cand.ident; break; }
        }
        if (ident == 0) {
            @try { [task didFailWithError:[NSError errorWithDomain:@"jp.zts.webview" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"No Z-Ts window owns this WKWebView"}]]; }
            @catch (NSException *exception) { (void)exception; }
            return;
        }
        NSString *method = req.HTTPMethod ?: @"GET";
        NSDictionary<NSString *, NSString *> *headers = req.allHTTPHeaderFields ?: @{};
        if ([method caseInsensitiveCompare:@"OPTIONS"] == NSOrderedSame) {
            ZtsAnswerPreflight(b, task, headers);
            return;
        }
        unsigned long long token = b.nextToken++;
        ZtsSchemeTask *holder = [ZtsSchemeTask new];
        holder.task = task;
        holder.token = token;
        holder.ident = ident;
        b.tasks[@(token)] = holder;

        NSData *body = req.HTTPBody;
        if (body == nil && req.HTTPBodyStream != nil) {
            NSString *clStr = ZtsHeader(headers, @"Content-Length");
            long long cl = clStr != nil ? [clStr longLongValue] : 0;
            NSUInteger cap = 16384u;
            if (cl > 0) cap = cl > (long long)(1024u * 1024u) ? (1024u * 1024u) : (NSUInteger)cl;
            holder.handler = self;
            holder.backendRef = b;
            holder.method = method;
            holder.uri = uri;
            holder.headers = headers;
            holder.bodyBuf = [NSMutableData dataWithCapacity:cap];
            holder.bodyStream = req.HTTPBodyStream;
            holder.bodyStream.delegate = holder;
            [holder.bodyStream scheduleInRunLoop:[NSRunLoop mainRunLoop] forMode:NSDefaultRunLoopMode];
            [holder.bodyStream open];
            return;
        }
        if (body == nil) body = [NSData data];
        ZtsDispatchSchemeRequest(self, ident, token, method, uri, headers, body.bytes, body.length);
    }
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)task {
    (void)webView;
    @autoreleasepool {
        ZtsBackend *b = ZtsB(self.backend);
        if (b == nil) return;
        NSNumber *matched = nil;
        for (NSNumber *key in b.tasks) {
            if (b.tasks[key].task == task) { matched = key; break; }
        }
        if (matched != nil) {
            ZtsCancelSchemeTaskStream(b.tasks[matched]);
            b.tasks[matched] = nil;
        }
    }
}
@end

static ZtsSchemeHandler *ZtsHandlerFor(ZtsBackend *b, NSString *scheme) {
    id<WKURLSchemeHandler> h = b.schemeHandlers[scheme];
    if (h == nil || ![h isKindOfClass:[ZtsSchemeHandler class]]) return nil;
    return (ZtsSchemeHandler *)h;
}

#pragma mark - Lifecycle

void *zts_macos_backend_new(int regular) {
    @autoreleasepool {
        if (![NSThread isMainThread]) return NULL;

        NSApplication *app = [NSApplication sharedApplication];
        if (app == nil) return NULL;
        [app setActivationPolicy:(regular ? NSApplicationActivationPolicyRegular
                                          : NSApplicationActivationPolicyAccessory)];
        [app finishLaunching];

        ZtsBackend *b = [ZtsBackend new];
        b.config = [WKWebViewConfiguration new];
        b.schemeHandlers = [NSMutableDictionary new];
        b.tasks = [NSMutableDictionary new];
        b.windows = [NSMutableDictionary new];
        b.nextToken = 1;
        b.nextWindow = 1;
        b.quit = NO;
        b.regular = regular != 0;

        // `dispatch_get_main_queue` is unused on purpose: no blocks, no libBlocksRuntime dependency.
        return (__bridge_retained void *)b;
    }
}

void zts_macos_backend_free(void *h) {
    @autoreleasepool {
        if (h == NULL) return;
        ZtsBackend *b = (__bridge_transfer ZtsBackend *)h;
        b.msgCb = NULL; b.msgUserdata = NULL;
        b.closeCb = NULL; b.closeUserdata = NULL;
        b.stateCb = NULL; b.stateUserdata = NULL;
        for (id<WKURLSchemeHandler> obj in [b.schemeHandlers allValues]) {
            if ([obj isKindOfClass:[ZtsSchemeHandler class]]) {
                ZtsSchemeHandler *sh = (ZtsSchemeHandler *)obj;
                sh.backend = NULL; sh.userdata = NULL; sh.cb = NULL;
            }
        }
        for (ZtsSchemeTask *holder in [b.tasks allValues]) ZtsCancelSchemeTaskStream(holder);
        [b.tasks removeAllObjects];
        for (NSNumber *key in [b.windows allKeys]) {
            ZtsWindow *rec = b.windows[key];
            rec.closed = YES;
            ZtsDetachWindow(b, rec);
            [rec.webview stopLoading];
            [rec.window orderOut:nil];
            [rec.window close];
        }
        [b.windows removeAllObjects];
        [b.schemeHandlers removeAllObjects];
        b.config = nil;
        if (b.cursorHidden) { CGDisplayShowCursor(CGMainDisplayID()); b.cursorHidden = NO; }
        if (b.dockProgress != nil || b.dockOriginalContentView != nil || b.dockTileOwnedByUs) {
            NSDockTile *tile = [NSApp dockTile];
            if (tile != nil) ZtsClearDockProgress(b, tile);
        }
        b = nil;
    }
}

int zts_macos_step(void *h, int block) {
    @autoreleasepool {
        ZtsBackend *b = ZtsB(h);
        if (b == nil || b.quit) return 0;
        NSApplication *app = [NSApplication sharedApplication];
        NSDate *until = block ? [NSDate distantFuture] : [NSDate distantPast];
        NSEvent *event = [app nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event != nil) {
            [app sendEvent:event];
            [app updateWindows];
        }
        if (b.quit) return 0;
        if (b.windows.count > 0) b.had_windows = YES;
        else if (b.had_windows) return 0;
        return 1;
    }
}

void zts_macos_drain_ms(void *h, int ms) {
    @autoreleasepool {
        if (ZtsB(h) == nil || ms < 0) return;
        NSApplication *app = [NSApplication sharedApplication];
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:(double)ms / 1000.0];
        NSEvent *event = [app nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event != nil) [app sendEvent:event];
    }
}

void zts_macos_wakeup(void *h) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return;
    @autoreleasepool {
        NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                         location:NSZeroPoint
                                    modifierFlags:0
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:0
                                            data1:0
                                            data2:0];
        [NSApp postEvent:ev atStart:NO];
    }
}

void zts_macos_request_quit(void *h) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return;
    b.quit = YES;
    zts_macos_wakeup(h);
}

unsigned long long zts_macos_preflight_count(void *h) {
    ZtsBackend *b = ZtsB(h);
    return b != nil ? b.preflights : 0;
}

int zts_macos_quit_requested(void *h) {
    ZtsBackend *b = ZtsB(h);
    return (b != nil && b.quit) ? 1 : 0;
}

void zts_macos_set_callbacks(
    void *h,
    void *msg_userdata,
    zts_macos_message_cb msg_cb,
    void *close_userdata,
    zts_macos_close_cb close_cb,
    void *state_userdata,
    zts_macos_state_cb state_cb) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return;
    b.msgUserdata = msg_userdata;
    b.msgCb = msg_cb;
    b.closeUserdata = close_userdata;
    b.closeCb = close_cb;
    b.stateUserdata = state_userdata;
    b.stateCb = state_cb;
}

void zts_macos_screen_visible_frame(void *h, double *out_x, double *out_y, double *out_w, double *out_h) {
    (void)h;
    @autoreleasepool {
        NSScreen *screen = [NSScreen mainScreen];
        NSRect f = screen != nil ? screen.visibleFrame : NSMakeRect(0, 0, 1280, 800);
        if (out_x != NULL) *out_x = f.origin.x;
        if (out_y != NULL) *out_y = f.origin.y;
        if (out_w != NULL) *out_w = f.size.width;
        if (out_h != NULL) *out_h = f.size.height;
    }
}

#pragma mark - Scheme registration

void zts_macos_register_scheme(void *h, const char *scheme, void *userdata, zts_macos_scheme_cb cb) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil || scheme == NULL || cb == NULL) return;
    @autoreleasepool {
        NSString *name = ZtsStr(scheme);
        if (name == nil || name.length == 0) return;
        if (ZtsHandlerFor(b, name) != nil) return; // already registered

        ZtsSchemeHandler *handler = [ZtsSchemeHandler new];
        handler.backend = h;
        handler.userdata = userdata;
        handler.cb = cb;
        handler.scheme = name;
        b.schemeHandlers[name] = handler;
        [b.config setURLSchemeHandler:handler forURLScheme:name];
    }
}

void zts_macos_scheme_respond(
    void *h, unsigned long long token, int status, const char *content_type,
    const char *const *names, const char *const *values, unsigned long count,
    const void *body, unsigned long body_len, void (*release_cb)(void *), void *release_ctx) {
    @autoreleasepool {
        ZtsBackend *b = ZtsB(h);
        ZtsSchemeTask *holder = b != nil ? b.tasks[@(token)] : nil;
        if (b == nil || holder == nil) {
            if (release_cb != NULL) release_cb(release_ctx);
            return;
        }
        id<WKURLSchemeTask> task = holder.task;
        ZtsCancelSchemeTaskStream(holder);
        [b.tasks removeObjectForKey:@(token)];
        NSURL *url = task.request.URL;
        if (url == nil) {
            if (release_cb != NULL) release_cb(release_ctx);
            return;
        }
        NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary new];
        for (unsigned long i = 0; names != NULL && values != NULL && i < count; i += 1) {
            if (names[i] == NULL) continue;
            NSString *name = ZtsStr(names[i]);
            NSString *value = values[i] != NULL ? ZtsStr(values[i]) : @"";
            if (name != nil && name.length > 0) headers[name] = value ?: @"";
        }
        if (content_type != NULL) {
            NSString *ct = ZtsStr(content_type);
            if (ct != nil && ct.length > 0) headers[@"Content-Type"] = ct;
        }
        if (headers[@"Content-Type"] == nil) headers[@"Content-Type"] = @"application/octet-stream";
        ZtsApplyCorsHeaders(headers);

        NSData *data = nil;
        if (body != NULL && body_len > 0) {
            if (release_cb != NULL) {
                void (*rcb)(void *) = release_cb;
                void *rctx = release_ctx;
                data = [[NSData alloc] initWithBytesNoCopy:(void *)body length:(NSUInteger)body_len
                    deallocator:^(void *bytes, NSUInteger length) { (void)bytes; (void)length; rcb(rctx); }];
                if (data != nil) release_cb = NULL;
            } else {
                data = [[NSData alloc] initWithBytesNoCopy:(void *)body length:(NSUInteger)body_len freeWhenDone:NO];
            }
        }
        if (data == nil) data = [NSData data];
        headers[@"Content-Length"] = [NSString stringWithFormat:@"%lu", (unsigned long)data.length];

        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url
            statusCode:(NSInteger)status HTTPVersion:@"HTTP/1.1" headerFields:headers];
        if (resp == nil) {
            data = nil;
            if (release_cb != NULL) release_cb(release_ctx);
            @try { [task didFailWithError:[NSError errorWithDomain:@"jp.zts.webview" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"Bad response"}]]; }
            @catch (NSException *exception) { (void)exception; }
            return;
        }
        @try {
            [task didReceiveResponse:resp];
            if (data.length > 0) [task didReceiveData:data];
            [task didFinish];
        } @catch (NSException *exception) { (void)exception; }
        data = nil;
        if (release_cb != NULL) release_cb(release_ctx);
    }
}

void zts_macos_scheme_fail(void *h, unsigned long long token) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return;
    @autoreleasepool {
        ZtsSchemeTask *holder = b.tasks[@(token)];
        if (holder == nil) return;
        id<WKURLSchemeTask> task = holder.task;
        ZtsCancelSchemeTaskStream(holder);
        [b.tasks removeObjectForKey:@(token)];
        NSError *err = [NSError errorWithDomain:@"jp.zts.webview" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"Request failed"}];
        @try { [task didFailWithError:err]; } @catch (NSException *exception) { (void)exception; }
    }
}

#pragma mark - Window creation

unsigned long long zts_macos_window_new(
    void *h,
    const char *title,
    double width,
    double height,
    int resizable,
    int decorations,
    int transparent,
    int always_on_top,
    int visible,
    int fullscreen,
    int devtools,
    int has_pos,
    double pos_x,
    double pos_y,
    void *parent_nsview,
    const char *url,
    const char *html) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return 0;

    @autoreleasepool {
        double w = width > 1.0 ? width : 1.0;
        double hgt = height > 1.0 ? height : 1.0;

        NSRect frame = NSMakeRect(pos_x, pos_y, w, hgt);
        NSWindowStyleMask style = 0;
        if (decorations) {
            style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
            if (resizable) style |= NSWindowStyleMaskResizable;
        } else {
            style = NSWindowStyleMaskBorderless;
            if (resizable) style |= NSWindowStyleMaskResizable;
        }
        if (transparent) style |= NSWindowStyleMaskFullSizeContentView;

        NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                    styleMask:style
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        if (win == nil) return 0;

        NSString *nsTitle = ZtsStr(title);
        win.title = nsTitle != nil ? nsTitle : @"Z-Ts";
        win.releasedWhenClosed = NO;
        win.level = always_on_top ? NSFloatingWindowLevel : NSNormalWindowLevel;
        if (@available(macOS 11.0, *)) {
            win.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
        }
        if (transparent) {
            win.opaque = NO;
            win.backgroundColor = [NSColor clearColor];
            win.titlebarAppearsTransparent = YES;
            win.titleVisibility = NSWindowTitleHidden;
        }

        WKWebViewConfiguration *config = [b.config copy];
        WKUserContentController *ucc = [WKUserContentController new];

        ZtsMessageHandler *msgHandler = [ZtsMessageHandler new];
        msgHandler.backend = h;
        msgHandler.ident = 0; // patched below once the window id is known
        [ucc addScriptMessageHandler:msgHandler name:@"__zts"];

        NSString *bridgeJS =
            @"window.__ztsPostMessage = (m) => window.webkit.messageHandlers.__zts.postMessage(m);";
        [ucc addUserScript:[[WKUserScript alloc] initWithSource:bridgeJS
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                               forMainFrameOnly:NO]];
        config.userContentController = ucc;

        WKWebView *webview = [[ZtsWebView alloc] initWithFrame:NSMakeRect(0, 0, w, hgt) configuration:config];
        if (webview == nil) return 0;
        webview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        if (transparent) {
            @try {
                [webview setValue:@NO forKey:@"drawsBackground"];
            } @catch (NSException *exception) {
                (void)exception;
            }
        }
        if (devtools) {
            if (@available(macOS 13.3, *)) {
                [webview setInspectable:YES];
            }
        }

        if (!has_pos) {
            [win center];
        }

        unsigned long long ident = b.nextWindow++;

        ZtsWindowDelegate *delegate = [ZtsWindowDelegate new];
        delegate.backend = h;
        delegate.ident = ident;
        delegate.windowRef = win;
        win.delegate = delegate;

        ZtsWindow *rec = [ZtsWindow new];
        rec.window = win;
        rec.webview = webview;
        rec.ucc = ucc;
        rec.msgHandler = msgHandler;
        rec.delegate = delegate;
        rec.ident = ident;
        rec.closed = NO;
        rec.transparent = transparent ? YES : NO;
        b.windows[@(ident)] = rec;
        msgHandler.ident = ident;

        if (parent_nsview != NULL) {
            NSView *parent = (__bridge NSView *)parent_nsview;
            // Overlay mode (`M3-03`): fill the host view instead of the requested size. The
            // autoresizing mask keeps it glued to the host on every host resize.
            webview.frame = parent.bounds;
            [parent addSubview:webview];
            rec.parentView = parent;
        } else {
            win.contentView = webview;
            if (fullscreen) {
                [win toggleFullScreen:nil];
            }
            if (visible) {
                [win orderFrontRegardless];
                if (b.regular) [NSApp activateIgnoringOtherApps:YES];
            }
        }

        if (html != NULL) {
            NSString *htmlStr = ZtsStr(html);
            NSURL *base = url != NULL ? [NSURL URLWithString:ZtsStr(url)] : [NSURL URLWithString:@"about:blank"];
            [webview loadHTMLString:htmlStr ?: @"" baseURL:base];
        } else if (url != NULL) {
            NSString *urlStr = ZtsStr(url);
            NSURL *nsURL = urlStr != nil ? [NSURL URLWithString:urlStr] : nil;
            if (nsURL != nil) {
                [webview loadRequest:[NSURLRequest requestWithURL:nsURL]];
            }
        }

        return ident;
    }
}

static ZtsWindow *ZtsWindowFor(ZtsBackend *b, unsigned long long ident) {
    if (b == nil || ident == 0) return nil;
    ZtsWindow *rec = b.windows[@(ident)];
    if (rec == nil || rec.closed) return nil;
    return rec;
}

int zts_macos_window_close(void *h, unsigned long long ident) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return 0;
    @autoreleasepool {
        ZtsWindow *rec = b.windows[@(ident)];
        if (rec == nil) return 0;
        rec.closed = YES;
        [b.windows removeObjectForKey:@(ident)];
        ZtsDetachWindow(b, rec);
        [rec.webview stopLoading];
        [rec.window orderOut:nil];
        [rec.window close];
        rec.webview = nil;
        rec.window = nil;
        rec.ucc = nil;
        return 1;
    }
}

void zts_macos_window_frame(void *h, unsigned long long ident, double *out_x, double *out_y,
                            double *out_w, double *out_h) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) {
        if (out_x != NULL) *out_x = 0;
        if (out_y != NULL) *out_y = 0;
        if (out_w != NULL) *out_w = 0;
        if (out_h != NULL) *out_h = 0;
        return;
    }
    NSRect f = rec.window.frame;
    if (out_x != NULL) *out_x = f.origin.x;
    if (out_y != NULL) *out_y = f.origin.y;
    if (out_w != NULL) *out_w = f.size.width;
    if (out_h != NULL) *out_h = f.size.height;
}

/// M5-22 ② — one C ABI call applies every Cocoa-supported `plugin:window` P1 #8 flag. Flags an
/// OS cannot express stay in the Zig-side scalar snapshot; nothing is silently dropped.
void zts_macos_apply_extras(void *h, unsigned long long ident, int below, int protect,
                            int all_spaces, int accepts_input) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || rec.window == nil) return;
    NSWindow *win = rec.window;
    [win setLevel:(below ? NSNormalWindowLevel - 1 : NSNormalWindowLevel)];
    [win setSharingType:(protect ? NSWindowSharingNone : NSWindowSharingReadOnly)];
    NSWindowCollectionBehavior behavior = [win collectionBehavior];
    if (all_spaces) {
        behavior |= NSWindowCollectionBehaviorCanJoinAllSpaces;
    } else {
        behavior &= ~NSWindowCollectionBehaviorCanJoinAllSpaces;
    }
    [win setCollectionBehavior:behavior];
    [win setIgnoresMouseEvents:(accepts_input ? NO : YES)];
}

/// M5-22 ③ — Cocoa-only `WindowConfig` options. Strings are copied synchronously by AppKit /
/// WebKit, so they may point into the caller's temporary buffer.
void zts_macos_apply_creation_options(void *h, unsigned long long ident, int hidden_title,
                                      const char *style, const char *user_agent,
                                      const char *tabbing) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || rec.window == nil) return;
    @autoreleasepool {
        NSWindow *win = rec.window;
        [win setTitleVisibility:(hidden_title ? NSWindowTitleHidden : NSWindowTitleVisible)];
        BOOL transparent = (style != NULL &&
                            (strcmp(style, "Transparent") == 0 || strcmp(style, "Overlay") == 0));
        [win setTitlebarAppearsTransparent:transparent];
        if (user_agent != NULL && *user_agent != '\0' && rec.webview != nil) {
            rec.webview.customUserAgent = ZtsStr(user_agent);
        }
        if (tabbing != NULL && *tabbing != '\0') {
            win.tabbingIdentifier = ZtsStr(tabbing);
        }
    }
}

#pragma mark - `plugin:window` P1 #8 extras

/// Only toplevel windows are ours to decorate; embedded webviews defer to the host window.
static NSWindow *ZtsOwnedWindowFor(void *h, unsigned long long ident) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || rec.parentView != nil) return nil;
    return rec.window;
}

/// `zts_foundation.Theme` ordinals: system = 0, dark = 1, light = 2. App-wide, like tao.
void zts_macos_set_theme(int theme) {
    @autoreleasepool {
        if (@available(macOS 10.14, *)) {
            NSAppearance *appearance = nil;
            if (theme == 1) {
                appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
            } else if (theme == 2) {
                appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
            }
            // `system` (0) is represented by nil, so AppKit follows the user's setting again.
            [NSApp setAppearance:appearance];
        } else {
            (void)theme;
        }
    }
}

void zts_macos_window_set_background(void *h, unsigned long long ident, int set,
                                     int r, int g, int b, int a) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    NSWindow *win = ZtsOwnedWindowFor(h, ident);
    if (rec == nil || win == nil) return;
    @autoreleasepool {
        NSColor *color;
        if (set) {
            color = [NSColor colorWithSRGBRed:(CGFloat)r / 255.0
                                        green:(CGFloat)g / 255.0
                                         blue:(CGFloat)b / 255.0
                                        alpha:(CGFloat)a / 255.0];
        } else if (rec.transparent) {
            color = [NSColor clearColor];
        } else {
            // `NSWindow.backgroundColor` is non-null; restore the system default rather than nil.
            color = [NSColor windowBackgroundColor];
        }
        [win setBackgroundColor:color];

        // The window colour can only show through when WebKit does not paint its own opaque
        // backdrop. A created-transparent window keeps its transparency after a colour is cleared.
        BOOL transparentWebview = (set != 0) || rec.transparent;
        @try {
            [rec.webview setValue:@(!transparentWebview) forKey:@"drawsBackground"];
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
}

/// App-wide Dock badge. `has_count == 0` clears it (tao passes `None` to `setBadgeLabel:`).
void zts_macos_set_badge_count(void *h, int has_count, unsigned int count) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return;
    @autoreleasepool {
        NSDockTile *tile = [NSApp dockTile];
        if (tile == nil) return;
        tile.badgeLabel = has_count ? [NSString stringWithFormat:@"%u", count] : nil;
    }
}

/// `plugin:window|set_icon` — AppKit has no per-window icon (the Dock/Finder entry belongs to the
/// application), so this is `tao`'s macOS mapping: `NSApplication setApplicationIconImage:`.
///
/// The packed RGBA8 bytes are copied into an `NSBitmapImageRep` (straight, non-premultiplied
/// alpha) before an `NSImage` takes over, so Zig keeps ownership of its snapshot buffer and the
/// call never retains a pointer into it. `rgba == NULL` clears the override, restoring the bundle
/// icon. Returns zero if the payload cannot be installed.
int zts_macos_set_application_icon(void *h, const unsigned char *rgba, unsigned long len,
                                    unsigned width, unsigned height) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return 0;
    @autoreleasepool {
        if (rgba == NULL) {
            [NSApp setApplicationIconImage:nil];
            return 1;
        }
        size_t stride;
        size_t total;
        if (width == 0 || height == 0 || __builtin_mul_overflow((size_t)width, 4, &stride) ||
            __builtin_mul_overflow(stride, (size_t)height, &total) || len != total) return 0;

        NSBitmapImageRep *rep =
            [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                    pixelsWide:(NSInteger)width
                                                    pixelsHigh:(NSInteger)height
                                                 bitsPerSample:8
                                               samplesPerPixel:4
                                                      hasAlpha:YES
                                                      isPlanar:NO
                                                colorSpaceName:NSDeviceRGBColorSpace
                                                  bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
                                                   bytesPerRow:(NSInteger)width * 4
                                                  bitsPerPixel:32];
        if (rep == nil) return 0;
        unsigned char *dst = [rep bitmapData];
        if (dst == NULL) return 0;
        memcpy(dst, rgba, total);

        NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize((CGFloat)width, (CGFloat)height)];
        if (image == nil) return 0;
        [image addRepresentation:rep];
        [NSApp setApplicationIconImage:image];
        return 1;
    }
}

static void ZtsApplyVisualEffectMaterial(NSVisualEffectView *view, int effect) {
    // AppKit has no exact blur/acrylic/mica vocabulary (those are Windows/toolkit names); these
    // are the closest native materials. The caller's `windowEffects` intent is still recorded in
    // `WindowCreationOptions.window_effects_hash`, so no request is silently dropped.
    if (@available(macOS 10.14, *)) {
        switch (effect) {
            case 1: // blur
                view.material = NSVisualEffectMaterialUnderWindowBackground;
                return;
            case 3: // mica — no AppKit equivalent; FullScreenUI is the nearest full-window wash.
                view.material = NSVisualEffectMaterialFullScreenUI;
                return;
            default:
                break;
        }
    }
    switch (effect) {
        case 2: // acrylic — HUD chrome is the nearest translucent material.
            view.material = NSVisualEffectMaterialHUDWindow;
            break;
        case 4: // tabbed
            view.material = NSVisualEffectMaterialTitlebar;
            break;
        default:
            view.material = NSVisualEffectMaterialTitlebar;
            break;
    }
}

/// Inserts (or removes) an `NSVisualEffectView` behind the WebView. `none` restores the WebView
/// as the window's content view, so a later `set_effect`/close cannot leave a dead hierarchy.
void zts_macos_window_set_effect(void *h, unsigned long long ident, int effect) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    NSWindow *win = ZtsOwnedWindowFor(h, ident);
    if (rec == nil || win == nil) return;
    @autoreleasepool {
        if (effect == 0) {
            if (rec.effectView != nil) {
                NSView *effect_view = rec.effectView;
                NSView *webview = rec.webview;
                [webview removeFromSuperview];
                if (win.contentView == effect_view) {
                    win.contentView = webview;
                }
                [effect_view removeFromSuperview];
                rec.effectView = nil;
            }
            return;
        }

        if (rec.effectView == nil) {
            NSView *webview = rec.webview;
            if (webview == nil) return;
            NSView *old_content = win.contentView;
            NSRect bounds = old_content != nil ? old_content.bounds : win.contentLayoutRect;
            [webview removeFromSuperview];
            NSVisualEffectView *effect_view = [[NSVisualEffectView alloc] initWithFrame:bounds];
            effect_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            effect_view.blendingMode = NSVisualEffectBlendingModeBehindWindow;
            effect_view.state = NSVisualEffectStateActive;
            win.contentView = effect_view;
            webview.frame = effect_view.bounds;
            webview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [effect_view addSubview:webview];
            rec.effectView = effect_view;
        }
        ZtsApplyVisualEffectMaterial((NSVisualEffectView *)rec.effectView, effect);
    }
}

/// `zts_foundation.AttentionType`: none = 0, critical = 1, informational = 2. `none` has no
/// AppKit counterpart (tao documents it as a no-op on macOS).
void zts_macos_request_attention(int kind) {
    @autoreleasepool {
        if (kind == 1) {
            (void)[NSApp requestUserAttention:NSCriticalRequest];
        } else if (kind == 2) {
            (void)[NSApp requestUserAttention:NSInformationalRequest];
        }
    }
}

void zts_macos_window_set_shadow(void *h, unsigned long long ident, int has_shadow) {
    NSWindow *win = ZtsOwnedWindowFor(h, ident);
    if (win == nil) return;
    [win setHasShadow:(has_shadow ? YES : NO)];
}

/// AppKit cannot hide a single window from the Dock (the app owns one tile, and tao flags
/// `skip_taskbar` as unsupported on macOS). `NSWindowCollectionBehaviorTransient` is the closest
/// behaviour: the window is excluded from Exposé/Mission Control and hides with the app.
void zts_macos_window_set_skip_taskbar(void *h, unsigned long long ident, int skip) {
    NSWindow *win = ZtsOwnedWindowFor(h, ident);
    if (win == nil) return;
    NSWindowCollectionBehavior behavior = win.collectionBehavior;
    if (skip) {
        behavior |= NSWindowCollectionBehaviorTransient;
    } else {
        behavior &= ~NSWindowCollectionBehaviorTransient;
    }
    [win setCollectionBehavior:behavior];
}

/// Removes the Dock progress indicator and restores whatever content view existed before.
static void ZtsClearDockProgress(ZtsBackend *b, NSDockTile *tile) {
    if (b.dockProgress != nil) {
        [b.dockProgress removeFromSuperview];
        b.dockProgress = nil;
    }
    if (b.dockOriginalContentView != nil) {
        tile.contentView = b.dockOriginalContentView;
        b.dockOriginalContentView = nil;
    } else if (b.dockTileOwnedByUs) {
        // The tile had no content view: `nil` means "use the application icon again".
        tile.contentView = nil;
        b.dockTileOwnedByUs = NO;
    }
    [tile display];
}

/// Dock-tile progress (`zts_foundation.ProgressStatus`: none = 0, normal = 1,
/// indeterminate = 2, paused = 3, error = 4). App-wide, like tao's `progress_bar.rs`.
/// `paused`/`error` share the bar shape: `NSProgressIndicator` exposes no public tint, so the
/// colour distinction is not expressible in AppKit (annotated, not silently dropped).
void zts_macos_set_progress(void *h, int status, int has_value, int value) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return;
    @autoreleasepool {
        NSDockTile *tile = [NSApp dockTile];
        if (tile == nil) return;

        if (status == 0) {
            ZtsClearDockProgress(b, tile);
            return;
        }

        if (b.dockProgress == nil) {
            NSView *container = tile.contentView;
            if (container == nil) {
                // `NSDockTile.contentView` is nil until someone replaces the default icon view.
                container = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, tile.size.width,
                                                                          tile.size.height)];
                ((NSImageView *)container).image = [NSApp applicationIconImage];
                tile.contentView = container;
                b.dockTileOwnedByUs = YES;
            } else {
                b.dockOriginalContentView = container;
            }
            NSRect bounds = container.bounds;
            CGFloat bar_width = bounds.size.width > 0 ? bounds.size.width : tile.size.width;
            NSProgressIndicator *indicator =
                [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, bar_width, 12.0)];
            indicator.style = NSProgressIndicatorStyleBar;
            indicator.controlSize = NSControlSizeSmall;
            indicator.minValue = 0.0;
            indicator.maxValue = 100.0;
            indicator.autoresizingMask = NSViewWidthSizable;
            indicator.indeterminate = NO;
            [container addSubview:indicator];
            b.dockProgress = indicator;
        }

        NSProgressIndicator *indicator = b.dockProgress;
        if (status == 2) {
            indicator.indeterminate = YES;
            [indicator startAnimation:nil];
            indicator.hidden = NO;
        } else {
            [indicator stopAnimation:nil];
            indicator.indeterminate = NO;
            indicator.hidden = NO;
            if (has_value) {
                indicator.doubleValue = (double)value;
            }
        }
        [tile display];
    }
}

#pragma mark - Cursor

/// Maps `zts_foundation.CursorIcon` ordinals 0..13 to `NSCursor` selectors (same spirit as
/// tao's `util/cursor.rs`). Private selectors are probed with `respondsToSelector:` and fall back
/// to the arrow cursor instead of throwing.
static NSCursor *ZtsCursorForCode(int code) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    switch (code) {
        case 2:
            return [NSCursor crosshairCursor];
        case 3:
            return [NSCursor pointingHandCursor];
        case 4:
            return [NSCursor IBeamCursor];
        case 5: { // move: AppKit has no public move cursor; tao loads a WebKit resource.
            SEL move_sel = NSSelectorFromString(@"_moveCursor");
            if ([NSCursor respondsToSelector:move_sel]) return [NSCursor performSelector:move_sel];
            return [NSCursor openHandCursor];
        }
        case 6: // wait
        case 8: { // progress: Safari/Chrome use the undocumented busy cursor.
            SEL busy_sel = NSSelectorFromString(@"busyButClickableCursor");
            if ([NSCursor respondsToSelector:busy_sel]) return [NSCursor performSelector:busy_sel];
            return [NSCursor arrowCursor];
        }
        case 7: { // help
            SEL help_sel = NSSelectorFromString(@"_helpCursor");
            if ([NSCursor respondsToSelector:help_sel]) return [NSCursor performSelector:help_sel];
            return [NSCursor arrowCursor];
        }
        case 9:
            return [NSCursor operationNotAllowedCursor];
        case 10:
            return [NSCursor resizeLeftRightCursor];
        case 11:
            return [NSCursor resizeUpDownCursor];
        case 12:
            return [NSCursor openHandCursor];
        case 13:
            return [NSCursor closedHandCursor];
        case 0: // default
        case 1: // arrow
        default:
            return [NSCursor arrowCursor];
    }
#pragma clang diagnostic pop
}

void zts_macos_set_cursor_icon(void *h, unsigned long long ident, int code) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || rec.webview == nil) return;
    @autoreleasepool {
        // `ZtsWindow.webview` is declared as `WKWebView *`; the cursor override lives on our
        // `ZtsWebView` subclass (`-resetCursorRects`).
        ZtsWebView *webview = (ZtsWebView *)rec.webview;
        NSWindow *win = webview.window ?: rec.window;
        if (code == 0) {
            // `.default`: hand cursor management back to WebKit's content cursor rects.
            webview.ztsOverrideCursor = nil;
            [[NSCursor arrowCursor] set];
        } else {
            NSCursor *cursor = ZtsCursorForCode(code);
            webview.ztsOverrideCursor = cursor;
            [cursor set];
        }
        [win invalidateCursorRectsForView:webview];
    }
}

/// `cursor_x`/`cursor_y` are physical pixels from the WebView's CSS top-left (same wire contract
/// as the Tauri plugin). `CGWarpMouseCursorPosition` wants global display points with the primary
/// display's top-left origin, so this converts points and flips the Y axis once.
void zts_macos_set_cursor_position(void *h, unsigned long long ident, double x, double y) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || rec.webview == nil) return;
    @autoreleasepool {
        NSWindow *win = rec.webview.window ?: rec.window;
        if (win == nil) return;
        CGFloat scale = win.backingScaleFactor > 0 ? win.backingScaleFactor : 1.0;
        NSRect webview_in_window = [rec.webview convertRect:rec.webview.bounds toView:nil];
        NSPoint window_point = NSMakePoint(webview_in_window.origin.x + (CGFloat)x / scale,
                                           webview_in_window.origin.y + webview_in_window.size.height -
                                               (CGFloat)y / scale);
        NSPoint screen_point = [win convertPointToScreen:window_point];
        NSArray<NSScreen *> *screens = [NSScreen screens];
        CGFloat primary_height = screens.count > 0 ? screens[0].frame.size.height : 0.0;
        CGPoint cg_point = CGPointMake(screen_point.x, primary_height - screen_point.y);
        CGWarpMouseCursorPosition(cg_point);
        // tao re-associates after a warp so the synthetic move does not suppress the next event.
        CGAssociateMouseAndMouseCursorPosition(true);
    }
}

void zts_macos_set_cursor_grab(int grab) {
    CGAssociateMouseAndMouseCursorPosition(grab ? false : true);
}

/// Pairs exactly one `CGDisplayHideCursor` with one `CGDisplayShowCursor`. AppKit cursor state is
/// process-wide, so the backend tracks it rather than nesting per-window requests.
void zts_macos_set_cursor_visible(void *h, int visible) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil) return;
    BOOL hidden = visible ? NO : YES;
    if (b.cursorHidden == hidden) return;
    b.cursorHidden = hidden;
    CGDirectDisplayID display = CGMainDisplayID();
    if (hidden) {
        CGDisplayHideCursor(display);
    } else {
        CGDisplayShowCursor(display);
    }
}

void *zts_macos_window_native(void *h, unsigned long long ident) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return NULL;
    // Embedded windows live in the HOST's `NSView` tree and own no `NSWindow` — hand back the
    // `WKWebView` itself so host code can prove placement with `[view superview]` (`M3-03`).
    if (rec.parentView != nil) return (__bridge void *)rec.webview;
    return (__bridge void *)rec.window;
}

/// Overlay embedding (`M3-03`): resize the child WebView to the host view's bounds.
/// Returns 1 on success, 0 when the window is not embedded (or no longer alive).
int zts_macos_window_fit_parent(void *h, unsigned long long ident) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || rec.parentView == nil) return 0;
    @autoreleasepool {
        rec.webview.frame = rec.parentView.bounds;
        return 1;
    }
}

void zts_macos_window_set_title(void *h, unsigned long long ident, const char *title) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    @autoreleasepool {
        NSString *s = ZtsStr(title);
        rec.window.title = s != nil ? s : @"";
    }
}

void zts_macos_window_set_size(void *h, unsigned long long ident, double width, double height) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    NSRect frame = rec.window.frame;
    // Keep the top-left corner fixed while resizing in Cocoa's bottom-left space.
    double top = frame.origin.y + frame.size.height;
    double next_h = height > 1.0 ? height : 1.0;
    NSRect next = NSMakeRect(frame.origin.x, top - next_h, width > 1.0 ? width : 1.0, next_h);
    [rec.window setFrame:next display:YES animate:NO];
}

void zts_macos_window_set_min_size(void *h, unsigned long long ident, int enabled, double width, double height) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    rec.has_min = enabled != 0;
    rec.min_w = width;
    rec.min_h = height;
    if (rec.has_min) rec.window.contentMinSize = NSMakeSize(width, height);
}

void zts_macos_window_set_max_size(void *h, unsigned long long ident, int enabled, double width, double height) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    rec.has_max = enabled != 0;
    rec.max_w = width;
    rec.max_h = height;
    if (rec.has_max) rec.window.contentMaxSize = NSMakeSize(width, height);
}

void zts_macos_window_set_position(void *h, unsigned long long ident, double x, double y) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    // `x` / `y` are native Cocoa (bottom-left) coordinates; `macos.zig` converted them from CSS.
    [rec.window setFrameOrigin:NSMakePoint(x, y)];
}

void zts_macos_window_set_resizable(void *h, unsigned long long ident, int value) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    if (value != 0) {
        rec.window.styleMask |= NSWindowStyleMaskResizable;
    } else {
        rec.window.styleMask &= ~NSWindowStyleMaskResizable;
    }
}

void zts_macos_window_set_minimized(void *h, unsigned long long ident, int value) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    if (value != 0) {
        [rec.window miniaturize:nil];
    } else {
        [rec.window deminiaturize:nil];
    }
}

void zts_macos_window_set_maximized(void *h, unsigned long long ident, int value) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    if (value != 0) {
        if (!rec.window.isZoomed) [rec.window zoom:nil];
    } else {
        if (rec.window.isZoomed) [rec.window zoom:nil];
    }
}

void zts_macos_window_set_fullscreen(void *h, unsigned long long ident, int value) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    BOOL want = value != 0;
    BOOL is_full = (rec.window.styleMask & NSWindowStyleMaskFullScreen) != 0;
    if (want != is_full) [rec.window toggleFullScreen:nil];
}

void zts_macos_window_set_visible(void *h, unsigned long long ident, int value) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    if (value != 0) {
        [rec.window orderFrontRegardless];
    } else {
        [rec.window orderOut:nil];
    }
}

void zts_macos_window_set_decorations(void *h, unsigned long long ident, int value) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    if (value != 0) {
        rec.window.styleMask |= NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    } else {
        rec.window.styleMask &= ~(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable);
        rec.window.titlebarAppearsTransparent = YES;
        rec.window.titleVisibility = NSWindowTitleHidden;
    }
}

void zts_macos_window_set_always_on_top(void *h, unsigned long long ident, int value) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    rec.window.level = value != 0 ? NSFloatingWindowLevel : NSNormalWindowLevel;
}

void zts_macos_window_set_focus(void *h, unsigned long long ident) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    [rec.window makeKeyAndOrderFront:nil];
    if (ZtsB(h).regular) [NSApp activateIgnoringOtherApps:YES];
}

void zts_macos_window_start_drag(void *h, unsigned long long ident) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    @autoreleasepool {
        NSEvent *event = nil;
        if ([rec.webview isKindOfClass:[ZtsWebView class]]) {
            event = ((ZtsWebView *)rec.webview).ztsLastMouseDown;
        }
        if (event == nil) event = NSApp.currentEvent;
        if (event != nil) {
            [rec.window performWindowDragWithEvent:event];
        }
    }
}

void zts_macos_window_add_init_script(void *h, unsigned long long ident, const char *script) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || script == NULL) return;
    @autoreleasepool {
        NSString *src = ZtsStr(script);
        if (src == nil || src.length == 0) return;
        [rec.ucc addUserScript:[[WKUserScript alloc] initWithSource:src
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                   forMainFrameOnly:NO]];
    }
}

void zts_macos_window_eval_js(void *h, unsigned long long ident, const char *script) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || script == NULL) return;
    @autoreleasepool {
        NSString *src = ZtsStr(script);
        if (src == nil || src.length == 0) return;
        [rec.webview evaluateJavaScript:src completionHandler:nil];
    }
}

void zts_macos_window_navigate(void *h, unsigned long long ident, const char *url) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil || url == NULL) return;
    @autoreleasepool {
        NSString *s = ZtsStr(url);
        NSURL *nsURL = s != nil ? [NSURL URLWithString:s] : nil;
        if (nsURL != nil) [rec.webview loadRequest:[NSURLRequest requestWithURL:nsURL]];
    }
}

void zts_macos_window_load_html(void *h, unsigned long long ident, const char *html, const char *base_url) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    @autoreleasepool {
        NSString *doc = html != NULL ? ZtsStr(html) : @"";
        NSURL *base = base_url != NULL ? [NSURL URLWithString:ZtsStr(base_url)] : [NSURL URLWithString:@"about:blank"];
        [rec.webview loadHTMLString:doc ?: @"" baseURL:base];
    }
}

void zts_macos_window_open_devtools(void *h, unsigned long long ident) {
    ZtsWindow *rec = ZtsWindowFor(ZtsB(h), ident);
    if (rec == nil) return;
    if (@available(macOS 13.3, *)) {
        [rec.webview setInspectable:YES];
    }
}

#pragma mark - Screenshot capture (`M5-04`)

/// `WKWebView`'s `takeSnapshotWithConfiguration:completionHandler:` renders the page through the
/// WebContent process — no screen recording permission (unlike `screencapture`), no visible window
/// required, and no window chrome in the image. The completion handler runs on the main run loop,
/// i.e. inside `zts_macos_step()`, so the Zig side copies the bytes before returning.
///
/// `bytes == NULL` signals a failed render; the Zig backend turns that into `error.PlatformFailure`.
void zts_macos_window_capture(void *h, unsigned long long ident, void *userdata, zts_macos_capture_cb cb) {
    ZtsBackend *b = ZtsB(h);
    if (b == nil || cb == NULL) return;

    @autoreleasepool {
        ZtsWindow *rec = ZtsWindowFor(b, ident);
        if (rec == nil || rec.webview == nil) {
            cb(userdata, ident, NULL, 0);
            return;
        }

        WKSnapshotConfiguration *cfg = [WKSnapshotConfiguration new];
        cfg.afterScreenUpdates = YES;

        [rec.webview takeSnapshotWithConfiguration:cfg
                                 completionHandler:^(NSImage *image, NSError *error) {
                                   @autoreleasepool {
                                       if (image == nil || error != nil) {
                                           cb(userdata, ident, NULL, 0);
                                           return;
                                       }
                                       CGImageRef cg = [image CGImageForProposedRect:NULL context:nil hints:nil];
                                       NSBitmapImageRep *rep = cg != nil ? [[NSBitmapImageRep alloc] initWithCGImage:cg] : nil;
                                       if (rep != nil) rep.size = image.size;
                                       NSData *png = rep != nil
                                           ? [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
                                           : nil;
                                       if (png == nil || png.length == 0) {
                                           cb(userdata, ident, NULL, 0);
                                           return;
                                       }
                                       cb(userdata, ident, png.bytes, (unsigned long)png.length);
                                   }
                                 }];
    }
}
