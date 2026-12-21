# Task M6-23: Split the webview backends and the menu plugin into focused files

- **Status**: `done`
- **Issue**: `#53`
- **Branch**: `feature/split-webview-and-menu-god-files`
- **PR Head**: `feature/split-webview-and-menu-god-files`
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/webview/`, `src/tauri/menu/`, `src/docsite/apidoc.zig`, `scripts/checks/check-docs.py`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/menu/` and the platform webview crates (`wry`)
- **Next Step**: Review the facade aliases in `src/webview/{windows,linux,macos}.zig` and `src/tauri/menu/mod.zig`, then smoke-test one native window and one menu on each desktop OS.

## Implementation

Each OS backend keeps its public entry file (`windows.zig`, `linux.zig`, `macos.zig`) as a thin
facade: the backend struct, lifecycle, and `pub const` aliases that bind every public method to the
sibling that now owns it. Sibling files are grouped by concern (FFI bindings, window creation and
extras, webview engine, scheme handling, captures, tests).

`zts_tauri.menu` keeps `mod.zig` as the same re-export surface: `item.zig` owns the wire option
types, `backend.zig` the flattened snapshot and backend table, `state.zig` the node/registry
operations, `commands.zig` the RPC namespace, and `menu_test.zig` the test graph.

Public APIs are unchanged: every `pub fn`/`pub const` on `WindowsWebView2Backend`,
`LinuxGtkBackend`, `MacOsBackend`, and the `zts_tauri.menu` namespace keeps its name and signature.
All test blocks stay wired from the facades through `test { _ = ...; }`.

### Line counts (before → after)

| File | Before | After |
| --- | ---: | ---: |
| `src/webview/windows.zig` | 2,810 | 406 |
| `src/webview/windows_window.zig` | — | 725 |
| `src/webview/windows_window_extras.zig` | — | 640 |
| `src/webview/webview2_com.zig` | 606 | 606 |
| `src/webview/windows_webview2.zig` | — | 523 |
| `src/webview/windows_scheme.zig` | — | 489 |
| `src/webview/windows_capture.zig` | — | 197 |
| `src/webview/win32.zig` | 859 | 703 |
| `src/webview/win32_appearance.zig` | — | 466 |
| `src/webview/linux.zig` | 1,579 | 597 |
| `src/webview/linux_window_state.zig` | — | 409 |
| `src/webview/linux_window.zig` | — | 373 |
| `src/webview/linux_scheme.zig` | — | 314 |
| `src/webview/macos.zig` | 1,438 | 582 |
| `src/webview/macos_window.zig` | — | 566 |
| `src/webview/macos_bindings.zig` | — | 180 |
| `src/tauri/menu/mod.zig` | 1,714 | 112 |
| `src/tauri/menu/item.zig` | — | 482 |
| `src/tauri/menu/state.zig` | — | 313 |
| `src/tauri/menu/commands.zig` | — | 310 |
| `src/tauri/menu/backend.zig` | — | 262 |
| `src/tauri/menu/menu_test.zig` | — | 349 |

Every file under `src/webview/` and `src/tauri/menu/` is at most 750 lines. The split was a pure
move plus facade aliases; no behaviour changed.

### Checker updates

`scripts/checks/check-os-boundary.py` now follows a backend facade's `pub const applyWindowExtras = …`
alias to the sibling that implements it, and scans the backend's own `<os>_*.zig` family for
`dead-public-fn`. This keeps the silent-noop and dead-code rules meaningful after the split, and
the new self-test cases pin both behaviours (an unbound sibling must not mask a missing field read).

`scripts/checks/check-docs.py` rule 17 reads each backend entry together with its `<os>_*.zig` siblings,
so the window-state wiring, the GTK embedded-webview guard, and the Cocoa C ABI entry points are
still verified wherever they now live.
