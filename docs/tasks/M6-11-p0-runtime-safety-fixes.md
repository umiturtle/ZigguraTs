# Task M6-11: P0/P1 ランタイム安全性・メモリ安全性・境界バグ一括修正 (Issue #38)

- **Status**: `review`
- **Issue**: `#38`
- **Branch**: `feature/fix-p0-runtime-safety`
- **PR Head**: `feature/fix-p0-runtime-safety`
- **Author**: AGY Gemini4Hydrogen
- **Reviewer**: Claude Code (ArenaAPI)
- **Scope**: `src/tauri/fs/scope.zig`, `src/cli/check_server.zig`, `src/rpc/codec.zig`, `src/tauri/window.zig`, `src/tauri/path.zig`, `src/bridge/server.zig`, `src/webview/c_api.zig`, `src/webview/pending.zig`, `src/app_runtime.zig`, `src/cli/devserver.zig`, `zigw`
- **Upstream Reference**: `vendor/tauri/packages/api/src/path.ts`, `vendor/tauri/crates/tauri/src/window/`, `vendor/tauri/crates/tauri-plugin-fs/`
- **Next Step**: Claude Code (ArenaAPI) による独立クロスレビューおよび PR 作成・マージ前最終検証。

---

## 1. 目的と完了条件（Definition of Done）

- [x] P0 Double-Free (`src/tauri/fs/scope.zig`): `canonicalizeAlloc` の `SymLinkLoop` 返却前手動解放を削除し、POSIX symlink loop 回帰テストを追加
- [x] P0 Double-Free + Zig 0.17.x handshake (`src/cli/check_server.zig`): `Server.deinitFields` と `close` を分離し、`0.17.x` major.minor 一致判定とエラーパス解放テストを追加
- [x] P0 Remote DoS Panic & Two Double-Frees (`src/rpc/codec.zig`): `parseJsonInt` / `SafeInt` の `2^63`・`2^64` 浮動小数境界修正、`decodeSlice` の `errdefer` スコープ修正、`findTagFieldInObject` の `found_tag = null` クリアと各回帰テストを追加
- [x] P0 Wrong-Window Mutation + P1 Stale Getters + Unlocked Read (`src/tauri/window.zig`): `findLocked` / `resolveTarget` の明示ラベルフォールバック禁止、`theme` / `is_enabled` getter を `e.extras.*` に同期、`current_monitor` に `reg.mu` ロックを追加し回帰テストを追加
- [x] P0 Windows UNC Corruption + P2 Leak (`src/tauri/path.zig`): `normalizeWithStyle` で Windows UNC (`\\server\share`) ルートを保持、`resolveWithStyle` で `acc` を `defer` 解放し回帰テストを追加
- [x] P1 Keep-Alive Desync (`src/bridge/server.zig`): `NoRpcHandler` 404 で `.keep_alive = false` / `return false` とし回帰テストを追加
- [x] P1 Dead `errdefer` + Split OOM Ownership (`src/webview/c_api.zig`, `src/webview/pending.zig`, `src/app_runtime.zig`): `CompletionQueue.push` の OOM 所有権を caller 保持に統一し、`zts_webview_complete_request` の無効 `errdefer` を明示 `defer` 解放へ置換、各 OOM 回帰テストを追加
- [x] P1 Clean URL MIME (`src/cli/devserver.zig`) + Zig 0.17.* 許容 (`zigw`): `readAsset` が解決済みパスを返し `/docs` → `docs/index.html` に `text/html` + live-reload 注入、`zigw` で `0.17.*` を許容、回帰テストを追加
- [x] 全必須検証コマンド（`quick-test` / `check-docs.py` / `check-os-boundary.py` / `gitflow.sh --self-test` / `fmt --check` / `docsite` test / Windows クロスコンパイル）のパス

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Issue #38 に列挙された全 8 件の P0/P1/P2 欠陥を修正し、各欠陥に対して `std.testing.allocator`（および必要箇所で `FailingAllocator`）を用いた回帰テストを追加。
  - ローカル全ゲート検証を実行してすべてグリーンを確認。
- **作業中・直前の状態**:
  - 独立クロスレビュー待ち（コミット・Push 前）。

---

## 3. 設計判断・技術メモ・ハマりどころ

- **`parseJsonInt` の IEEE 754 上界**: `i64` / `u64`（ビット幅 >= 54）では `@as(f64, @floatFromInt(std.math.maxInt(T)))` が `2^63` / `2^64` へ丸め上げられるため、厳密な 2 のべき乗 `pow2F64(exp)` を排他的上界 (`f >= max_exclusive`) として検査することで `@intFromFloat` パニックを全ビット幅で根絶。
- **`CompletionQueue.push` の OOM 所有権**: `Host.completeRequest` がエラー時に `owned.deinit()` を呼ぶ契約に合わせ、`CompletionQueue.push` は失敗時に `cloned.body = .empty` としてメタデータのみ解放し、`resp.body` の所有権を常に呼び出し元へ残す単一所有権モデルに統一。`c_api.zig` と `app_runtime.zig` もエラー時に確実に `body.deinit()` する。
- **Windows UNC 正規化**: `\\server\share`（および `//server/share`）をルートプレフィックスとして抽出し `rooted = true` とすることで、`..` による共有ルート外への脱出も防止。
