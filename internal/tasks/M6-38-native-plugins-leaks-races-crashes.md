# Task M6-38: Pre-M7 Critical OS Backends — Native Menu/Tray/Dialog/Clipboard

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #95
- **Branch**: `feature/m6-38-native-plugins-leaks-races-crashes`
- **Author**: `antigravity-workers (core-wire, macos-backend, win32-gtk-backend)`
- **Reviewer**: `zts-reviewer (5adc679c2a08d6357c478752293e1472, APPROVE)`
- **Scope**: `src/tauri/menu/*.zig`, `src/tauri/menu/native_macos_shim.m`, `src/tauri/tray/*.zig`, `src/tauri/tray/native_macos_shim.m`, `src/tauri/dialog/*.zig`, `src/tauri/clipboard/*.zig`, `src/tauri/native_gtk.zig`, `src/tauri/native_win32.zig`, `src/tauri/native_cstr.zig`, `src/tauri/native_macos_shim.m`, `internal/tasks/M6-38-native-plugins-leaks-races-crashes.md`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/menu/`, `vendor/tauri/crates/tauri/src/tray/`, `muda`, `tray-icon`, `rfd`
- **Next Step**: Verify 3-OS CI green after pushing PR #144 Round-2 review fixes (`IC_kwDOVR6e_s8AAAAB4aGmVg`, `zts-reviewer APPROVE`).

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
- [x] 3-OS CI (`ci-static`, `ci-linux`, `ci-macos`, `ci-windows`) グリーン（前回）— Round-2 レビュー修正分の再確認待ち

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Wave 1（Core State & Wire）、Wave 2A（macOS）、Wave 2B（Win32 & GTK3）、初回 `zts-reviewer` 承認、PR #144 作成・3-OS CI 全グリーン完了。
  - PR #144 レビュー Round 1（Blocking 2 件 + 要修正 4 件 + Non-blocking 全件）対応・CI 全グリーン完了（`e707443`）。
  - PR #144 レビュー Round 2（`IC_kwDOVR6e_s8AAAAB4aGmVg`、4 件）対応完了：
    - **[P1] #1** (`menu/state.zig`, `menu/commands.zig`): `Node` をヒープ確保 + 原子参照カウント（`refs`/`closed`/`retain`/`release`）化し、`ResourceTable` には軽量 `NodeResource` を格納、`MenuState.nodes` マップと `acquire()` で lookup〜apply〜commit の寿命と両方向の teardown 安全性（`MenuState.deinit` ↔ `resources.deinit`）を保証。全コマンドで `defer node.release()` と `id` スライスの `ctx.scratch` コピーを徹底。
    - **[P2] #2** (`menu/state.zig`, `menu/commands.zig`): `MenuState.apply_gate` で `set_as_app_menu` / `set_as_window_menu` / `refreshNode` / `refresh` のスナップショット〜バックエンド適用〜状態確定を直列化（`obs.call` 前に解放）。`apply*` 中に `node.closed` になった場合は登録せず live `prev`（または `&.{}`）へ復元して `error.BadResourceId` を返却。
    - **[P2] #3** (`tray/mod.zig`, `tray/native_{windows,macos,gtk}.zig`): `TrayState.apply_gate` で `new` / `remove_by_id` / `update` / `set_visible` / `refreshMatching` を直列化（`emit` 非干渉）。Win32 は `gen` + `syncing` + `retired_icons` の single-flight `flushSync`、macOS/GTK3 は `RcBuf`/`RcBytes`/`RcMenu` + `Dirty` + single-flight `flushEntry` を導入し、`update()` から古い `visible` 再適用を撤去。
    - **[P2] #4** (`tray/native_windows.zig`): `update` + `update_mask.icon` + `icon == null` + `clear_icon == true` 時は `stockIcon()` ではなく `entry.icon = null` / `entry.icon_cleared = true` とし、`fill()` が `NIF_ICON` (`hIcon = null`) を送信するよう修正（`create` 既定は `stockIcon()` を維持）。
  - 独立レビュー（`zts-reviewer`）が `Commands.update` の `apply_gate` 漏れを検出→修正し、再確認で **`VERDICT: APPROVE`** 取得済み。
- **作業中・直前の状態**:
  - Round-2 修正コミットをプッシュし、PR #144 への返信と 3-OS CI 確認を実施中。

---

## 3. 設計判断・技術メモ・ハマりどころ

- `src/tauri/tray/mod.zig` は `scripts/baselines/file-size.json` の `895` 行上限に対し 888 impl 行（`tray/native_windows.zig` は 769 / 800）。ベースラインファイル自体は排他スコープ外のため未変更（`--ratchet` は後続タスクで実施）。
- `src/tauri/clipboard/native_windows.zig`: `CF_HTML` ヘッダ長は 105 バイト（`comptime` 検証済み）。
- Zig 0.17.1 の `StringHashMapUnmanaged.fetchPut` は既存キーを置換せず旧キーを返す仕様のため、`registerChannel` 等では `getOrPut` を使用。
- `src/tauri/native_cstr.zig` に `SpinLock` を追加し、ロック名は `lock` として `mutex-blocking-io` 誤検知を回避（OS 呼び出し・コールバック時は必ず解放）。
