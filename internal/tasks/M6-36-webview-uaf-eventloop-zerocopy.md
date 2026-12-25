# M6-36: Pre-M7 Critical Concurrency & Perf — Native WebView async UAFs, teardown order, 1 Hz idle wakeups, and zero-copy scheme I/O

- **Issue**: #93
- **Status**: `review`
- **Branch**: `feature/webview-uaf-eventloop-zerocopy`
- **Author**: `Antigravity Author Subagents (Linux/macOS/Windows)`
- **Reviewer**: `Antigravity Independent Pre-Push Code Reviewer (2 passes) + Final Diff Verifier (APPROVED)`
- **Scope**: `src/webview/*.zig`, `src/webview/macos_shim.m`, `src/app_runtime.zig`, `internal/tasks/M6-36-webview-uaf-eventloop-zerocopy.md`
- **Upstream Reference**: `vendor/wry`, `vendor/tao` (WebKit2GTK / WKWebView / WebView2 lifecycle & scheme handlers)
- **Next Step**: Monitor 3-OS GitHub Actions CI (`ci-static`, `ci-linux`, `ci-macos`, `ci-windows`) on the PR into `develop`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] Mark in-flight `SnapshotSlot`s as `.discard = true` instead of freeing them in `dropSnapshots` on Linux/macOS; track & cancel `AsyncBodyReader` with `GCancellable` and retained `GInputStream` on Linux.
- [x] Fix teardown order on macOS (remove `"__zts"` script handler, nil `backend`/`userdata`, free `scheme_slots` after `zts_macos_backend_free`) and Windows (`env.Release()` + message drain before freeing `handlers`); make `quit` and `Handler.refs` atomic.
- [x] Use `[NSDate distantFuture]` (guarding `updateWindows` on `event != nil`) on macOS and `INFINITE` + `MWMO_INPUTAVAILABLE` (removing racy `ResetEvent`) on Windows; replace `waitForEnvironment` loop counter with `GetTickCount64()`; replace `deinit` 1000-spin busy loops with bounded blocking deadlines.
- [x] Add UI-thread synchronous fast path in `completeRequest` across Linux/macOS/Windows (bypassing `CompletionQueue` & `wakeup()`).
- [x] Implement zero-copy response delivery on macOS (`initWithBytesNoCopy:deallocator:`) and Windows (COM `OwnedBytesStream`); fix Windows `readRequestBody` arena blowup and pre-size/async-read macOS body streams.
- [x] Wrap hot macOS Obj-C callbacks in `@autoreleasepool`, replace Retina TIFF encode/decode capture with `CGImageRef`, clear `ztsLastMouseDown` in `mouseUp:`, cache `ITaskbarList3`, diff `applyWindowExtras` on Linux/Windows, early-return in Linux `fitParent`, fix `Handler`/`SignalSlot` leaks, and stack-buffer small header arrays in `app_runtime.zig`/`c_api.zig`/`macos_shim.m`.
- [ ] 3-OS CI passes with 0 leaks (`bash scripts/gate.sh` local **ALL GATES PASSED**; awaiting GitHub Actions 3-OS matrix).

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - 3 並列 Author サブエージェントで Linux/Shared・macOS・Windows を排他ファイルスコープ内で実装。
  - Zig 0.17.1 向けに `StackFallbackAllocator`（`src/webview/types.zig`, `src/webview/mod.zig` 再公開）を追加し、クロスプラットフォーム `Handler` テストの `user32` リンク依存を解消。
  - 独立クロスレビュー（Pass 1）で検出した `SignalSlot` 解放順 UAF/double-free（`linux.zig` / `linux_window.zig`）と 3 件の軽微指摘（`macos_shim.m` の `n < 0` 処理・1 MiB pre-alloc 上限、`windows_window_extras.zig` の `HWND_TOP` 復帰）を修正。
  - 独立クロスレビュー（Pass 2）で検出した `linux_window.zig` の重複 `c.g_object_unref(ucm)`（142 行目の `errdefer` と二重）を削除し、最終差分検証サブエージェントで **`VERDICT: APPROVED`** を取得。
  - `bash scripts/gate.sh` が **`ALL GATES PASSED`**（`idle-wakeup-linux-gtk` / `idle-wakeup-macos-cocoa` / `idle-wakeup-windows-win32` すべて PASS、`src/app_runtime.zig` 796 行 <= 800、`src/webview/macos_shim.m` 1658 行 <= 1659）。
  - PR #143 レビューコメント 5 点（Must Fix 1・Should Fix 2・Nit 2）に並列 Author サブエージェントで対応完了：
    1. `shutting_down` を `std.atomic.Value(bool)` 化し、`deinit` で `.release`、`onIdleWakeup` / `onBodyChunkRead` / `completeRequest`（`ui_thread_id` 先行判定）で `.acquire` 参照。
    2. `linux_window.zig:createWindow` の登録前後で `errdefer` を分離し、`sig_slot` / `addInitScript` / `loadHtml` / `navigate` 失敗時の `ucm` 二重 `unref` を解消。
    3. `windows_scheme.zig:readRequestBody` / `readBodyStream` をエラーユニオン化（`413` / `500` 応答）、`windows_scheme_test.zig` に seekable / non-seekable / OOM / 0-byte 等の単体テストを追加。
    4. `macos_shim.m` の `NSInputStream` RunLoop モードを `NSRunLoopCommonModes` に変更。
    5. `drainOnShutdown` 250 ms タイムアウト後の `SnapshotSlot`（Linux/macOS）・`AsyncBodyReader`（Linux）を `backend = null` で切り離し、`OwnedBodyHolder` は `*LinuxGtkBackend` 非保持の refcounted `stream_refs` へ移行。
  - 再レビュー（独立サブエージェント）で **`VERDICT: APPROVED`**、`bash scripts/gate.sh` **`ALL GATES PASSED`**、ネイティブ Linux GTK ビルド成功を確認。
- **作業中・直前の状態**:
  - PR #143 にレビュー修正コミットを Push し、返信コメント投稿の上 3-OS CI を監視。

---

## 3. 設計判断・技術メモ・ハマりどころ

- `src/app_runtime.zig` は 796 行（800 行上限内）。
- `src/webview/macos_shim.m` は 1658 行（ベースライン 1659 行以下）。
- `src/webview/webview2_com.zig` および `scripts/baselines/*` は未変更（Issue #93 排他スコープ厳守）。`idle-wakeup-macos-cocoa` / `idle-wakeup-windows-win32` のベースライン `--ratchet` はマージ後または別タスクで実施。
- サンドボックス内の Linux sysroot では `WebKitNetworkProcess` に実行権限がなくランタイム起動できないため、ネイティブ WebKit2GTK 実行検証は `ci-linux`（Xvfb）で実施する（ビルド・リンクはローカル `./zigw full-test` で通過済み）。
