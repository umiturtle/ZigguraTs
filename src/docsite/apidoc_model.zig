//! Data model of the API reference: what the scanner extracts (declarations, modules, packages),
//! what the renderer emits (pages) and the fixed list of packages that make up the public surface.

const std = @import("std");
const Allocator = std.mem.Allocator;
const markdown = @import("markdown.zig");

/// Error set of every pure helper: allocation, and the `WriteFailed` an `Allocating` writer reports
/// for the same condition.
pub const Error = Allocator.Error || error{WriteFailed};

/// What a scanned declaration is.
pub const Kind = enum {
    /// `pub fn`.
    function,
    /// `pub const` that is not a container type.
    constant,
    /// `pub var`.
    variable,
    /// `pub const X = struct/enum/union/opaque { … }`.
    type_,
    /// `pub usingnamespace`.
    namespace,
    /// A struct/union field or an enum case (members have no `pub`).
    field,
};

/// The short label printed in front of a signature (`fn`, `const`, `type`, …).
pub fn kindGlyph(kind: Kind) []const u8 {
    return switch (kind) {
        .function => "fn",
        .constant => "const",
        .variable => "var",
        .type_ => "type",
        .namespace => "namespace",
        .field => "field",
    };
}

/// One public declaration (or member) found by the scanner.
pub const Decl = struct {
    /// What the declaration is.
    kind: Kind,
    /// Identifier as written (`@"error"` keeps its quotes).
    name: []const u8,
    /// Declaration header with the body removed, whitespace collapsed:
    /// `pub fn setTitle(ctx: *Ctx, args: Args) (HostError || error{MissingContext})!void`.
    signature: []const u8,
    /// Raw `///` text (empty when the declaration is undocumented).
    doc: []const u8,
    /// 1-based line of the declaration in its source file.
    line: usize,
    /// Fields, enum cases and nested `pub` declarations of a container type, one level deep.
    members: []const Decl = &.{},
};

/// Who a module is *for*. The reference lists every file, but a reader learning the library must not
/// have to walk past 42 GTK `extern` declarations to find `Engine`. Internal modules are still
/// published (they are part of the source, and an embedder occasionally needs them) but they are
/// separated in the index, excluded from the coverage figure and kept out of the site search.
pub const Audience = enum { user, internal };

/// File names that are plumbing rather than API: hand-written FFI tables and contract tests.
/// Kept as an explicit list (not a heuristic) so the split is reviewable.
const internal_modules = [_][]const u8{
    // Hand-written FFI tables: every line is a `extern fn` or a `*const fn` signature.
    "gtk_bindings.zig",
    "macos_bindings.zig",
    "win32.zig",
    "win32_appearance.zig",
    "webview2_com.zig",
    "webview2_loader.zig",
    "windows_util.zig",
    // Per-OS backend implementations. They are public so an embedder *can* reach them, but the
    // documented entry point is `mod.zig` (`Engine` + `BackendKind`); their fields are native handles
    // (`*GtkWidget`, `*ICoreWebView2`, …) that no reader sets by hand.
    "linux.zig",
    "linux_scheme.zig",
    "linux_window.zig",
    "linux_window_state.zig",
    "macos.zig",
    "macos_window.zig",
    "windows.zig",
    "windows_capture.zig",
    "windows_scheme.zig",
    "windows_webview2.zig",
    "windows_window.zig",
    "windows_window_extras.zig",
};

/// Classifies a source path: contract tests and the files in `internal_modules` are `.internal`.
pub fn audienceOf(path: []const u8) Audience {
    if (std.mem.endsWith(u8, path, "_test.zig")) return .internal;
    const base = std.fs.path.basename(path);
    for (internal_modules) |name| {
        if (std.mem.eql(u8, base, name)) return .internal;
    }
    return .user;
}

/// One scanned source file.
pub const Module = struct {
    /// Repository path (`src/tauri/fs/mod.zig`).
    path: []const u8,
    /// Basename without `.zig` (`mod`, `codec`, …).
    name: []const u8,
    /// Path relative to the package root, without `.zig` (`fs/mod`, `codec`).
    ///
    /// Several packages have one `mod.zig` per plugin directory, so the *basename* is not unique
    /// inside a package: using it as the page name silently overwrote
    /// `zts_tauri/mod.html` with `zts_tauri/tray/mod.zig`.
    slug: []const u8 = "",
    /// `//!` header text.
    doc: []const u8,
    /// Top-level `pub` declarations in source order.
    decls: []const Decl,
    /// `.internal` for FFI tables and contract tests — see [`audienceOf`].
    audience: Audience = .user,
    /// How an application reaches this file, resolved by following the root's `pub const x =
    /// @import("…")` re-exports: `zts_tauri.window`, `zts_tauri.fs.scope`, or the package name for
    /// the root itself. Empty when no re-export chain reaches the file (an implementation detail
    /// pulled in by a sibling), in which case the page shows no import line.
    access: []const u8 = "",
};

/// One package of the public surface, as declared in `build.zig`.
pub const PackageSpec = struct {
    /// Module name an application imports (`zts_rpc`).
    name: []const u8,
    /// Root source file of the package.
    root: []const u8,
    /// One-line description (inline backticks allowed) shown on the index pages.
    blurb: []const u8,
};

/// A package and every file reachable from its root through relative imports.
pub const Package = struct {
    /// The package as declared.
    spec: PackageSpec,
    /// Scanned files, sorted by path.
    modules: []const Module,
};

/// One generated API reference page.
pub const Page = struct {
    /// Site-relative path (`docs/api/zts_rpc/mod.html`).
    href: []const u8,
    /// Page title (`zts_rpc/codec`, `API リファレンス`).
    title: []const u8,
    /// Body HTML, wrapped in the site shell by the caller.
    body: []const u8,
    /// Tag-free text for the site search (`decl names + signatures + module doc`).
    plain: []const u8 = "",
    /// Links the Markdown renderer saw in the documentation comments, so the site-wide link check
    /// covers the API pages too.
    links: []const markdown.Link = &.{},
    /// Mirrors the module's audience. The site search reads it: a page whose audience is
    /// `.internal` must not turn up between `Engine` and `WindowConfig`, or the last step out of
    /// the learning path is one anonymous search hit away.
    audience: Audience = .user,
    /// In-page table of contents. Reference pages are long (a module can hold 24 declarations), so
    /// the same `<details>` the Markdown pages get is generated here from the declaration list.
    toc: []const markdown.Heading = &.{},
};

/// The public surface, mirroring the modules declared in `build.zig` (one root file per package).
/// The file lists come from the root's relative `@import("….zig")` graph, not from a hand-written
/// table, so a new file inside `src/rpc/` shows up without editing this list.
pub const packages = [_]PackageSpec{
    .{
        .name = "zts_foundation",
        .root = "src/core/foundation.zig",
        .blurb = "ゼロ依存のランタイム土台 — `OwnedBytes` / `HandlePool` / `RingQueue` / `geometry` / `glob` / `url` / `html_escape` / `OutgoingResponse`",
    },
    .{
        .name = "zts_web",
        .root = "src/core/web.zig",
        .blurb = "埋め込みアセット配信・RFC 9110 `206` Range・MIME・CSP ビルダ（ウィンドウや RPC に依存しない）",
    },
    .{
        .name = "zts_core",
        .root = "src/core/mod.zig",
        .blurb = "デスクトップ `Host` VTable と `zts_foundation` / `zts_web` の再エクスポート",
    },
    .{
        .name = "zts_rpc",
        .root = "src/rpc/mod.zig",
        .blurb = "`comptime` RPC スキーマ・JSON/バイナリ codec・厳格な TypeScript 生成（`tsgen`）",
    },
    .{
        .name = "zts_bridge",
        .root = "src/bridge/mod.zig",
        .blurb = "HTTP/1.1 + SSE の Live Preview サーバ（三重 CSRF・`206` Range）",
    },
    .{
        .name = "zts_webview",
        .root = "src/webview/mod.zig",
        .blurb = "GTK3 / macOS / Win32 のネイティブ WebView、`HeadlessMock`、安定 C ABI",
    },
    .{
        .name = "zts_tauri",
        .root = "src/tauri/mod.zig",
        .blurb = "Tauri v2 ワイヤプロトコル、`Channel(T)`、標準プラグイン（fs / dialog / clipboard / menu / tray）",
    },
    .{
        .name = "zts_wasm",
        .root = "src/wasm/mod.zig",
        .blurb = "`wasm32-freestanding` ランタイム — `WasmHost` / `Instance` / C ABI exports",
    },
    .{
        .name = "zts_ssg",
        .root = "src/ssg/mod.zig",
        .blurb = "双方向の静的サイト生成 — フロントエンド埋め込みとサーバ不要 `dist/` エクスポータ",
    },
    .{
        .name = "z_ts",
        .root = "src/root.zig",
        .blurb = "全レイヤを再エクスポートするアンブレラ（`BridgeHost` / `WebviewHost` / `DesktopRuntime`）",
    },
};

/// GitHub prefix every "open the source" link is built on.
pub const repo_blob_base = "https://github.com/umiturtle/Z-Ts/blob/main/";

const testing = std.testing;

test "audienceOf separates FFI tables and contract tests from the reader-facing API" {
    // Read by a learner.
    try std.testing.expectEqual(Audience.user, audienceOf("src/rpc/mod.zig"));
    try std.testing.expectEqual(Audience.user, audienceOf("src/webview/c_api.zig"));
    try std.testing.expectEqual(Audience.user, audienceOf("src/tauri/fs/scope.zig"));
    // Plumbing: hand-written extern tables and test-only helpers.
    try std.testing.expectEqual(Audience.internal, audienceOf("src/webview/gtk_bindings.zig"));
    try std.testing.expectEqual(Audience.internal, audienceOf("src/webview/win32.zig"));
    try std.testing.expectEqual(Audience.internal, audienceOf("src/webview/webview2_com.zig"));
    try std.testing.expectEqual(Audience.internal, audienceOf("src/webview/capture_test.zig"));
    // Per-OS backends: reachable, but the documented door is `mod.zig`.
    try std.testing.expectEqual(Audience.internal, audienceOf("src/webview/linux.zig"));
    try std.testing.expectEqual(Audience.internal, audienceOf("src/webview/windows.zig"));
}
