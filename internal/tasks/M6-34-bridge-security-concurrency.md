# Task M6-34: Pre-M7 Critical Security & Concurrency — BridgeServer & BridgeHost

- **Status**: `review`
- **Issue**: #91
- **Branch**: `feature/m6-34-bridge-security-concurrency`
- **Author**: M6-34 Builder
- **Reviewer**: M6-34 Cross-Reviewer
- **Scope**: `src/bridge/*`, `src/bridge_host.zig`, `internal/tasks/M6-34-bridge-security-concurrency.md`, `scripts/baselines/file-size.json`, `scripts/baselines/static-hygiene.json`, `scripts/baselines/perf.json`
- **Upstream Reference**: `src/bridge/auth.zig`, `src/bridge/server.zig`, `src/bridge/sse.zig`, `src/bridge_host.zig`, `tests/perf/steady_state.zig`
- **Next Step**: Independent Cross-Review (`Author != Reviewer`) of `git diff` + `bash scripts/gate.sh`, then commit/push and open PR `--base develop` with `Closes #91`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] 全ルート（`GET /` 含む）で信頼済み `Host` 集合（`127.0.0.1:<port>`, `localhost:<port>`, `[::1]:<port>` + `allowed_hosts`）を検証し、不正/重複 `Host` を HTML 配信・Cookie 発行前に `421` 拒否する
- [x] `io.randomSecure` エラー時にフォールバックせず fail-closed とし、トークン比較を `std.crypto.timing_safe.eql` に置換する
- [x] `max_connections` 上限、非 SSE 接続の read/idle タイムアウト、および `rpc_handler` / `env_ptr` / `env_type_id` の `Io.Mutex` 保護を実装する
- [x] Keep-Alive `scratch_arena.reset(.{ .retain_with_limit = ... })`、POST body 事前確保、レスポンスの `scratch` 確保、`HEAD`/`GET` `Content-Length` 一致、`extractHeaders` 重複確保排除を実装する
- [x] `BridgeHost` から `RecordingHost` を排除して軽量ウィンドウ状態マップに置換し、`vWakeup` / `vRequestQuit` / `vApplyWindowExtras` に `self.mu` を追加する
- [x] `formatSseFrameAlloc` の事前サイズ計算と参照カウント共有 `SharedFrame` により `broadcastRawFrame` のロック内アロケーションを 0 にする
- [x] 単体・敵対・並行テストを追加し、`bash scripts/gate.sh`・`./zigw full-test`・各種チェックをリーク 0 で通過させる

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `src/bridge/auth.zig`: 信頼済み `Host` 検証（`isHostAllowed` / `isOriginAllowedForHosts` / `SecurityState.initForServer`）、`io.randomSecure` fail-closed（`secureZero` 付き）、`std.crypto.timing_safe.eql` 移行
  - `src/bridge/sse.zig`: `formatSseFrameAlloc` 単一パス事前サイズ確保、参照カウント `SharedFrame`、購読時リング事前確保 + 原子カウンタ `hasSubscribers()` による二重ロック解消 + `broadcastSharedFrame` ロック内 0 アロケーション
  - `src/bridge/timeout_reader.zig`: 純 Zig（`link_libc = false`）絶対デッドライン対応 `TimeoutStreamReader`、`conn_mu` 外で呼べる `abortiveDisconnect` ヘルパ
  - `src/bridge/http_util.zig`: 1 パス重複なし `extractHeaders`（`Host`/`Origin`/invoke-key 重複検知付き）、`Content-Length` 事前確保 `readPostBody`、各種 JSON エラーレスポンス・`respondAsset` を分離
  - `src/bridge/server.zig`・`src/bridge/server_tests.zig`: 全ルート `Host` 421 ゲート、重複 `Origin`/invoke-key 403 拒否、`HEAD`/`GET` `Content-Length` 一致、`max_connections` 上限、非 SSE read/idle タイムアウト（`idle_timeout_ms == 0` 時の `read_timeout_ms` フォールバック + POSIX `Io.operateTimeout` + Windows `io_refs`/`closing` 保護付きロック外 `abortiveDisconnect`）、`runtime_mu` 保護、`retain_with_limit = 60 * 1024`
  - `src/bridge_host.zig`: `RecordingHost` を軽量 `WindowStore` に置換し、全 VTable（`vWakeup` / `vRequestQuit` / `vApplyWindowExtras` 含む）で `self.mu` を取得
  - ベースライン 3 件を `--ratchet` 更新（`src/bridge/server.zig`、`recording-host-prod|src/bridge_host.zig`、`steady-bridge-keepalive`、`steady-eval-js-bridge-host`）
- **作業中・直前の状態**:
  - `origin/develop` (`259e97d`) へ rebase + レビュー指摘 5 件の修正・ローカル全ゲート検証完了待ち

---

## 3. 設計判断・技術メモ・ハマりどころ

- `examples/counter/src/live.zig` と `tests/e2e/tauri/e2e_live.zig` は `BridgeServer.start()` 後に `srv.setEnv(&call_ctx)` を呼ぶため、`runtime_mu: Io.Mutex` で `(rpc_handler, env_ptr, env_type_id)` をスナップショット保護。
- `tests/e2e/tauri/e2e_live.zig:258` は `bh.backing.windows.get(main_win).?.title` を参照しているため、`BridgeHost.backing` を軽量 `WindowStore`（`eval_log` / `extras_log` なし）として互換維持。
- `ArenaAllocator.reset(.{ .retain_with_limit = N })` は `@sizeOf(Node) + N` を確保するため `60 * 1024` とし、実測 `retained_bytes=61656 <= 65536`（旧 `1,339,396`）を達成。
- `steady-eval-js-bridge-host` は `live_delta_bytes=0 <= 4096`（旧 `43,384`）を達成。
