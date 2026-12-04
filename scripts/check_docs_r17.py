"""Rule 17: Native window-state wiring across four backends and three OSes (M5-22)."""

from __future__ import annotations

import glob
import os
import re

R17_STATE_KINDS = (
    "minimized", "maximized", "fullscreen", "focused", "visible",
    "decorated", "resizable", "always_on_top", "moved", "resized",
)
R17_BACKENDS = {
    "src/webview/mock.zig": (
        "state_handler", "emitState", "simulateWindowStateEvent",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
    ),
    "src/webview/linux.zig": (
        "state_handler", "emitState", "onGdkWindowState", "onGdkConfigure",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
    ),
    "src/webview/macos.zig": (
        "state_handler", "emitState", "onWindowState",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
        "zts_macos_apply_extras", "zts_macos_apply_creation_options",
    ),
    "src/webview/windows.zig": (
        "state_handler", "emitState", "emitWin32Geometry", "WM_ACTIVATE",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
    ),
}
R17_HOSTS = (
    "src/core/host.zig", "src/webview_host.zig", "src/bridge_host.zig", "src/wasm/host.zig",
)


def _r17_read(path: str, errors: list[str]) -> str | None:
    if not os.path.isfile(path):
        errors.append(f"{path}: missing (rule 17)")
        return None
    return open(path, encoding="utf-8").read()


def _r17_require(path: str, errors: list[str], *tokens: str) -> str | None:
    text = _r17_read(path, errors)
    if text is None:
        return None
    for token in tokens:
        if token not in text:
            errors.append(f"{path}: missing {token!r} (rule 17)")
    return text


def _r17_backend_files(entry: str) -> list[str]:
    """The backend entry facade plus its `<os>_*.zig` siblings."""
    prefix = entry[:-len(".zig")] + "_"
    return [p for p in sorted(glob.glob("src/webview/*.zig")) if p == entry or p.startswith(prefix)]


def _r17_backend_text(entry: str, errors: list[str]) -> str:
    return "\n".join(text for text in (_r17_read(p, errors) for p in _r17_backend_files(entry)) if text is not None)


def _r17_require_backend(entry: str, errors: list[str], *tokens: str) -> str:
    text = _r17_backend_text(entry, errors)
    for token in tokens:
        if token not in text:
            errors.append(f"{entry}: missing {token!r} (rule 17)")
    return text


def _r17_enum_names(path: str, name: str, errors: list[str]) -> list[str]:
    text = _r17_read(path, errors)
    if text is None:
        return []
    m = re.search(r"pub const " + name + r"\s*=\s*enum(?:\([^)]*\))?\s*\{([^}]*)\}", text, re.S)
    if not m:
        errors.append(f"{path}: cannot find enum {name} (rule 17)")
        return []
    return re.findall(r"^\s*([a-z_]+)\s*,", m.group(1), re.M)


def check_rule_17() -> list[str]:
    errors: list[str] = []

    # (a) The two enums are the same names in the same order: `DesktopRuntime` converts by ordinal.
    webview_kinds = _r17_enum_names("src/webview/types.zig", "WindowStateKind", errors)
    native_kinds = _r17_enum_names("src/tauri/window_types.zig", "NativeStateKind", errors)
    if tuple(webview_kinds) != R17_STATE_KINDS:
        errors.append("src/webview/types.zig: WindowStateKind order changed (rule 17)")
    if tuple(native_kinds) != R17_STATE_KINDS:
        errors.append("src/tauri/window_types.zig: NativeStateKind order diverged from WindowStateKind (rule 17)")

    # (b) C ABI ordinals in the Cocoa shim match the Zig enum 0..9.
    shim = _r17_read("src/webview/macos_shim.m", errors)
    if shim is not None:
        for i, kind in enumerate(R17_STATE_KINDS):
            token = f"ZTS_STATE_{kind.upper()} = {i}"
            if token not in shim:
                errors.append(f"src/webview/macos_shim.m: missing {token!r} (rule 17)")
        for delegate in (
            "windowDidMiniaturize:", "windowDidDeminiaturize:", "windowDidEnterFullScreen:",
            "windowDidExitFullScreen:", "windowDidBecomeKey:", "windowDidResignKey:",
            "windowDidMove:", "windowDidResize:", "ZtsEmitState", "ZtsEmitFrame",
            "zts_macos_state_cb", "zts_macos_apply_creation_options",
        ):
            if delegate not in shim:
                errors.append(f"src/webview/macos_shim.m: missing {delegate!r} (rule 17)")

    # (c) Four backends + the GDK event structs + the runtime bridge.
    for path, tokens in R17_BACKENDS.items():
        _r17_require_backend(path, errors, *tokens)
    _r17_require(
        "src/webview/gtk_bindings.zig", errors,
        "GdkEventWindowState", "GdkEventConfigure", "GdkRectangle",
        "gtk_window_set_skip_taskbar_hint", "gdk_monitor_get_geometry",
    )
    _r17_require(
        "src/app_runtime.zig", errors, "onWindowState", "setWindowStateHandler", "applyNativeState",
    )
    # `createWindow()` now applies options on EVERY window, including C-ABI overlay embeds which have
    # no `GtkWindow`. GTK must guard toplevel-only calls. Two shapes are accepted: the historical
    # `const top = w.toplevel orelse return;` (toplevel-only early return) and the extras refactor's
    # `const widget = if (w.toplevel) |t| t else @ptrCast(w.webview);` (widget-level ops for embeds).
    linux_text = _r17_backend_text("src/webview/linux.zig", errors)
    if linux_text:
        has_old_guard = "const top = w.toplevel orelse return;" in linux_text
        has_new_guard = "const widget: *c.GtkWidget = if (w.toplevel) |t| t else @ptrCast(w.webview);" in linux_text
        if not (has_old_guard or has_new_guard):
            errors.append("src/webview/linux.zig: missing the embedded-webview guard (rule 17)")
        if "if (w.toplevel) |top| c.gtk_window_present" not in linux_text:
            errors.append(
                "src/webview/linux.zig: missing 'if (w.toplevel) |top| c.gtk_window_present' (rule 17)"
            )
    _r17_require(
        "src/webview/mod.zig", errors, "setWindowStateHandler", "applyWindowExtras",
        "centerWindow", "applyWindowCreationOptions", "cfg.maximized", "cfg.center", "cfg.focus",
    )
    _r17_require(
        "src/core/window_extras.zig", errors, "WindowExtrasSnapshot", "WindowCreationOptions",
    )

    # (d) `core.Host` + all four host implementations carry the one setter contract.
    _r17_require("src/core/host.zig", errors, "applyWindowExtras", "WindowExtrasSnapshot", "extras_log")
    for path in R17_HOSTS[1:]:
        _r17_require(path, errors, "applyWindowExtras")
    # `window.zig` is a re-export facade; the setter plumbing and the registry live in siblings.
    _r17_require("src/tauri/window_support.zig", errors, "extrasSnapshot", "t.host.applyWindowExtras")
    _r17_require("src/tauri/window_registry.zig", errors, "applyNativeState")

    # Zig 0.17 removed `Allocator.dupeZ`; the Linux/macOS backends are only compiled on their own
    # OS CI jobs, so a local Linux run would NOT catch it. Pin the allowed API here.
    for path in ("src/webview/linux.zig", "src/webview/macos.zig", "src/webview/windows.zig"):
        if ".dupeZ(" in _r17_backend_text(path, errors):
            errors.append(f"{path}: Allocator.dupeZ does not exist in Zig 0.17; use dupeSentinel(..., 0) (rule 17)")
    mock_text = _r17_read("src/webview/mock.zig", errors)
    if mock_text is not None and ".dupeZ(" in mock_text:
        errors.append("src/webview/mock.zig: Allocator.dupeZ does not exist in Zig 0.17; use dupeSentinel(..., 0) (rule 17)")

    # (e) E2E state round trips + bilingual reader docs.
    _r17_require(
        "tests/tauri/src/e2e_suite.ts", errors,
        "win.minimize()", "win.unminimize()", "win.maximize()", "win.unmaximize()",
        "win.setFullscreen(true)", "win.isFullscreen()", "win.isMinimized()", "win.isMaximized()",
    )
    _r17_require("docs/learn/ja/guides/plugins.md", errors, "applyWindowExtras", "WindowStateEvent", "isMaximized()")
    _r17_require("docs/learn/en/guides/plugins.md", errors, "applyWindowExtras", "WindowStateEvent", "isMaximized()")
    # The API reference describes the UNMODIFIED upstream package, so it names the public getters
    # instead of an internal `Host` method (rule 3 keeps internal identifiers out of reader pages).
    for path in ("docs/reference/tauri-usage.md", "docs/reference/tauri-usage.en.md"):
        _r17_require(path, errors, "isMinimized()", "isMaximized()", "setFullscreen", "tauri://window-flags-changed")
    _r17_require("internal/architecture/zts-webview-backends.md", errors, "WindowStateEvent", "applyWindowExtras", "WindowCreationOptions")

    return errors
