# Task M6-15: Tauri image resources and native window icons

- **Status**: `done`
- **Issue**: `#43`
- **Branch**: `feature/tauri-plugin-image-and-icon`
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY
- **Scope**: `src/tauri/`, `src/core/`, `src/webview/`, runtime bindings, and `scripts/baselines/os-boundary.txt`
- **Upstream Reference**: Tauri v2 `packages/api/src/image.ts` and `packages/api/src/window.ts`
- **Next Step**: Review the image wire contract and smoke-test a transparent rectangular icon on each desktop OS.

## Implementation

`plugin:image` supports `new`, `from_bytes`, `rgba`, `size`, and `close`. A generational pool owns the RGBA pixels. The shared JS resource table lets the upstream `Image.close()` release them through `plugin:resources|close`; stale IDs cannot access a reused slot. `from_bytes` accepts raw RGBA with explicit dimensions or non-interlaced 8-bit PNG (grayscale, grayscale-alpha, RGB, and RGBA). Palette, `tRNS`, interlaced PNG, ICO, and image paths are not decoded.

`plugin:window|set_icon` accepts an image resource ID, an explicit RGBA object, PNG bytes, a legacy square RGBA byte array, or `null` (restore default). Path strings retain their legacy bookkeeping behavior without changing the native icon. The snapshot separates an icon update from an unrelated window setting. Native backends consume borrowed pixels synchronously; the headless backend retains its own copy.

- GTK: copy to a GdkPixbuf respecting its row stride and install with `gtk_window_set_icon`.
- macOS: copy to `NSBitmapImageRep`, then set the **app-wide** icon via `NSApplication`.
- Windows: build an `HICON` with `CreateIconIndirect`, set both `WM_SETICON` slots, and release the old handle when replaced or the window closes.

The three resolved `icon_hash` findings are removed from the OS-boundary baseline.
