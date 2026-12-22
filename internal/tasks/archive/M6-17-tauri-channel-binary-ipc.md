# Task M6-17: `plugin:__TAURI_CHANNEL__|fetch` binary queue + raw IPC request headers/body on `rpc.Ctx` (Issue #45)

- **Status**: `done`
- **Issue**: `#45`
- **Branch**: `feature/tauri-channel-binary-ipc`
- **PR Head**: `feature/tauri-channel-binary-ipc`
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/rpc/ctx.zig`, `src/rpc/mod.zig`, `src/tauri/channel.zig`, `src/tauri/protocol.zig`, `src/tauri/acl.zig`, `src/tauri/js_bootstrap.zig`, `src/tauri/mod.zig`, `src/bridge/server.zig`, `src/app_runtime.zig`, `src/wasm/runtime.zig`, `examples/counter/src/app.zig`, `tests/e2e/ssg/wasm_app.zig`, `tests/e2e/tauri/e2e_live.zig`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/ipc/channel.rs`, `vendor/tauri/packages/api/src/core.ts`
- **Next Step**: AGY Gemini4Hydrogen による独立クロスレビュー。

---

## 1. 目的と完了条件（Definition of Done）

- [x] `rpc.HeaderView` と `rpc.Ctx.raw_headers` / `raw_body: ?[]const u8` / `withRawRequest` / 大文字小文字非依存の `header(name)` を追加（ゼロアロケーション借用）
- [x] `Handler.dispatch` はトランスポートが未設定の場合のみ `raw_body` を補完（isolation 復号後もエンベロープ原文を保持）
- [x] `protocol.HeaderPair` を `rpc.HeaderView` の別名にし、`ipc://` リクエストの body/headers を `rpc.Ctx` へコピーなしで受け渡し
- [x] `ChannelFetchQueue`（`push` / `pushOwned` / `take` / `pending` / `fetch`）と `Channel.sendWithQueue` / `sendBytes`（+ `*Ctx` 版）を実装。小さい JSON はインライン、大きい JSON とバイナリはキュー経由で `plugin:__TAURI_CHANNEL__|fetch`（`Tauri-Channel-Id` ヘッダ）から一度だけ取得
- [x] ACL / JS ブートストラップ / bridge server / app runtime / wasm runtime へ配線
- [x] 回帰テスト追加と全必須検証のパス

## 2. 現在の進捗チェックポイント

- **完了したこと**: 実装・テスト・全ゲート検証完了。
- **作業中・直前の状態**: クロスレビュー待ち（コミット・Push 前）。

## 3. 設計判断・技術メモ

- `HeaderPair` と `HeaderView` を同一型にすることで、WebView コールバック由来のヘッダ配列をそのまま `Ctx` に借用させる。スライスは呼び出し中のみ有効。
- フェッチキューの `take` は単一ショット（取得後に所有権を呼び出し元へ移す）。`deinit` は未取得ペイロードを解放。

## 4. テスト

- `src/rpc/ctx.zig`: `withRawRequest` / 大小文字非依存ヘッダ参照、`Handler.dispatch` の `raw_body` 補完規則
- `src/tauri/protocol.zig`: `ipc://` で raw body / headers が `rpc.Ctx` に露出すること
- `src/tauri/channel.zig`: 小 JSON インライン・大 JSON キュー単回取得、`sendBytes` バイナリの `Tauri-Channel-Id` 取得、`deinit` 解放と `take` 単一ショット

## 5. 検証

- `./zigw quick-test`
- `python3 scripts/checks/check-docs.py`
- `python3 scripts/checks/check-os-boundary.py`
- `bash scripts/gitflow.sh --self-test`
- `./zigw fmt --check src/ tests/ examples/ build.zig build.zig.zon`
- `./zigw build docs --summary all`（`api_undoc=0`）
- `./zigw build -Dtarget=x86_64-windows-gnu --summary all`
