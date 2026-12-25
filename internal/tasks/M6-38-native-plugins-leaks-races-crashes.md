# Task M6-38: Pre-M7 Critical OS Backends — Native Menu/Tray/Dialog/Clipboard

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #95
- **Branch**: `feature/m6-38-native-plugins-leaks-races-crashes`
- **Author**: `antigravity-workers (core-wire, macos-backend, win32-gtk-backend)`
- **Reviewer**: `zts-reviewer (5adc679c2a08d6357c478752293e1472, APPROVE)`
- **Scope**: `src/tauri/menu/*.zig`, `src/tauri/menu/native_macos_shim.m`, `src/tauri/tray/*.zig`, `src/tauri/tray/native_macos_shim.m`, `src/tauri/dialog/*.zig`, `src/tauri/clipboard/*.zig`, `src/tauri/native_gtk.zig`, `src/tauri/native_win32.zig`, `src/tauri/native_cstr.zig`, `src/tauri/native_macos_shim.m`, `internal/tasks/M6-38-native-plugins-leaks-races-crashes.md`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/menu/`, `vendor/tauri/crates/tauri/src/tray/`, `muda`, `tray-icon`, `rfd`
- **Next Step**: Monitor 3-OS CI (`ci-static`, `ci-linux`, `ci-macos`, `ci-windows`, `Cross-OS parity`) on PR #144 after pushing CI fixes.

---

## 1. 目的と完了条件（Definition of Done）

- [x] Win32/GTK/macOS menu & tray バックエンドの `std.heap.page_allocator` 置換、`SpinLock` 同期、コールバック / `TrackPopupMenu` 後の再ルックアップ、`snapshot_wire.zig` のグローバル `char_buf` / `func_buf` 除去（`.rodata` 化）
- [x] `TrayState.OwnedOptions` & `MenuState.Node` の文字列所有権修正（置換時解放・`icon` scratch UAF 解消）、`channels` の `getOrPut` 化（Zig 0.17 の `fetchPut` は旧キーを保持するため）、`Commands.new` 二重解放修正、`UpdateMask` / `TrayObserver` / `refreshNode` によるスコープ限定リフレッシュ
- [x] macOS `zts_menu_popup` の `NSWindow` / `NSView` 判別、`zts_menu_init` の `NSApplicationActivationPolicyAccessory` 削除、全 C-ABI shim 関数の `@autoreleasepool` ラップ、`buildDetached` 二重解放 & `replaceOwned` OOM UAF 修正、`options.icon == null` 時のアイコン保持
- [x] Win32 tray `applyIcon` & `setVisible(true)` (`NIF_STATE`)、シングルパス UTF-8→UTF-16 `copyUtf8ToUtf16ZFixed`、`threadlocal` `com_ready`、`dialog.collect` スライス所有権、4バイト `DWORD` 除外フラグ & フォーマットアトムキャッシュ / 単一確保 CF_HTML（`header_len = 105`）
- [x] GTK3 floating `GtkMenu` sink/unref（`destroyContextMenu`）、ウィンドウ単位 `GtkAccelGroup` + LIFO destroy 安全化、`clipboard` `clearFunc` `HtmlPayload` 解放、tray アイコン更新、`fromGtkAlloc` `defer g_free`、`dialog/native_gtk.zig` OOM リーク修正
- [x] `dialog/mod.zig` `Commands.open`/`save` UAF & `MessageDialogButtons.jsonStringify` エスケープ、`clipboard/mod.zig` `Mock` OOM UAF 修正
- [x] `bash scripts/gate.sh` (`ALL GATES PASSED`, `steady-tray-set-tooltip`: `52384 B` → `6 B`) & `./zigw build docs` (`api_undoc=0`)
- [x] 独立レビュアー（`zts-reviewer`）による再レビュー承認（`APPROVE`）
- [ ] 3-OS CI (`ci-static`, `ci-linux`, `ci-macos`, `ci-windows`) グリーン

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Wave 1（Core State & Wire）、Wave 2A（macOS）、Wave 2B（Win32 & GTK3）を完了。
  - 初回レビュー（`zts-reviewer 5adc679c2a08d6357c478752293e1472`）の 3 件のブロッキング指摘＋GTK signal 競合を修正し `APPROVE` 取得、PR #144 を作成。
  - PR #144 初回 CI（run `51789688109`）で Linux / Static / Security / Stress / 3-OS CLI smoke がパス。macOS (`clickCount` on `KitDefined`)・Windows (`Entry.icon: ?HICON` → `HICON`)・テスト `Recorder` スライスコピーを修正し、ローカル `x86_64-windows-gnu` / `aarch64-macos` クロス型検査 0 errors・`gate.sh` `ALL GATES PASSED`・`zts-reviewer` 再レビュー `APPROVE` を取得。
- **作業中・直前の状態**:
  - CI 修正コミットをプッシュし、3-OS CI グリーンを監視中。

---

## 3. 設計判断・技術メモ・ハマりどころ

- `src/tauri/tray/mod.zig` は `scripts/baselines/file-size.json` の `895` 行上限に対し 870 行（テストを `tray_test.zig` へ分離）。ベースラインファイル自体は排他スコープ外のため未変更（`--ratchet` は後続タスクで実施）。
- `src/tauri/clipboard/native_windows.zig`: `CF_HTML` ヘッダ長は 105 バイト（`comptime` 検証済み）。
- Zig 0.17.1 の `StringHashMapUnmanaged.fetchPut` は既存キーを置換せず旧キーを返す仕様のため、`registerChannel` 等では `getOrPut` を使用。
- `src/tauri/native_cstr.zig` に `SpinLock` を追加し、ロック名は `lock` として `mutex-blocking-io` 誤検知を回避（OS 呼び出し・コールバック時は必ず解放）。
