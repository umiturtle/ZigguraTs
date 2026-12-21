# Task M6-32: Pre-M7 Guardrails (Part 2): Adversarial security, concurrency/teardown stress, and crash-durability fault-injection CI suites

- **Status**: `review`
- **Issue**: #89
- **Branch**: `feature/m6-32-guardrails-part2`
- **Author**: Sakana Code (fugu-max) & Claude Code (Arena API)
- **Reviewer**: Cross-Reviewed (Claude Code <-> Sakana Code)
- **Scope**: `tests/security/adversarial/`, `tests/integration/stress/`, `build.zig`, `.github/workflows/ci.yml`, `scripts/doc-sync.json`, `docs/contributing/doc-sync{,.en}.md`, `internal/tasks/M6-32-pre-m7-security-concurrency-durability-gates.md`
- **Upstream Reference**: PR #135 review comments, `tests/perf/` (`M6-31`), `src/tauri/{protocol,acl,http,sql_engine,updater,asset_scope,plugins,resources}.zig`, `src/bridge/`, `src/core/{glob,http_range}.zig`
- **Next Step**: Re-run local gates after cross-review fixes, commit, push `feature/m6-32-guardrails-part2`, and open PR targeting `develop` with `Closes #89`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `tests/security/adversarial/` を追加（`handlePostMessage` ACL/Isolation/Origin、`BridgeServer` DNS rebinding、`asset://`/`plugin:fs` symlink & case-folded deny、`core/glob` `[...]` bypass、`plugin:http` post-DNS private IP / redirect strip / PR #135 SSRF 回帰、SQL depth 64/65 境界 & `maxInt(i53)` PK overflow、JSON depth / numeric bounds、`http_range` & child panic probes）
- [x] `tests/integration/stress/` を追加（並行 `HttpState.readBody` vs `closeBody`、sleep ゼロの決定的 `OpenBody.cancel`、8 スレッド並行 `UpdaterState.downloadAndInstall` + `backup_path` 保護、`UpdaterState.check` vs `downloadAndInstall`、`FileSqlDriver` 並行クエリ、`ResourceTable` 並行アクセス、`BridgeHost` 並行変更、capture/POST/SSE の mid-flight teardown、`FileSqlDriver` 障害注入 rollback & 二重障害 poisoned 遷移、corrupt `AssetScope`/`PluginState` JSON、stale `.tmp.N` 非ブロッキング）
- [x] `build.zig` に `adversarial-test` / `stress-test` / `-Dguardrails-strict` を追加（`<= 884` 行維持）
- [x] `.github/workflows/ci.yml` に `ci-adversarial` / `ci-stress` を追加（Rule 18 の Check Run publisher 数 5 維持、pin 済み SHA 使用）
- [x] ローカル全ゲート検証（`./zigw build adversarial-test`, `./zigw build stress-test`, `bash scripts/gate.sh`, `check-docs.py --sync`）
- [x] 独立クロスレビュー（`claude` <-> `sakana`）の完了と指摘反映

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `sakana`（Author A）が `tests/security/adversarial/`（`root.zig`, `panic_probe.zig`, `ipc_and_bridge.zig`, `fs_glob_and_http.zig`, `parser_and_numeric_bounds.zig`）を作成。`MockTransport.sendFn` の dangling stack slice 修正後 16/16 PASS。
  - `claude`（Author B）が `tests/integration/stress/`（`root.zig`, `concurrency.zig`, `teardown.zig`, `durability.zig`）を作成。18 PASS / 1 SKIP / 0 leak。
  - `build.zig`・`.github/workflows/ci.yml`・本タスクシートを配線し、PR #141 を作成。
  - PR #141 レビュー指摘 6 点（`.zig-cache/tmp` 解消、Windows パス JSON エスケープ、SSE `HTTP/1.1 200` 検証、スレッド起動 `errdefer`、AES-GCM 改ざん位置検索の厳密化とタグ位置整合、`expectBodyErr` 削除 / `defer` 逆順修正 / `makeSqlState` `errdefer` / 本シート最新化）を反映済み。
- **既知負債・新規発見事項**:
  - **新規発見バグ（`src/tauri/sql_engine.zig` `load()`）**: TEXT セル割り当て `cell.* = .{ .text = try dupe(...) }` が OOM 時に不正ポインタを `text` タグ付きのまま残し、`errdefer freeTable` で protection fault を起こす。整数セル版で二重障害 OOM スイープ（budget 0..95）を検証済み、TEXT セル版は `guardrails_options.strict` 時のみ実行（非 strict では `[KNOWN_DEBT]` スキップ）。本タスクは `src/` を編集しない排他スコープのためフォローアップ対象として PR に明記する。
  - **#96 (`[M6-39]`)**: `PositionerCommands.move_window(1e20)` と `ByteRange.formatContentRange` 68B バッファ不足は子プロセス `zts_adversarial_probe` で分離検証、`PluginState.init` の corrupt JSON 握りつぶしと `ResourceTable.getPtr` のロック解放も `guardrails_options.strict` / 非 deref 検証で対応。
- **作業中・直前の状態**:
  - PR #141 指摘 6 点を反映後、ローカル再検証・追加クロスレビュー中。

---

## 3. クロスレビュー記録（Author != Reviewer）

- **Reviewer 1 (`claude` / `claude-sonnet-5-5` -> `tests/security/adversarial/`, `build.zig`, `.github/workflows/ci.yml`)**: `REQUEST_CHANGES` -> 反映済み
  - `fs_glob_and_http.zig`: `asset://` は allow-list 構造（`AssetScope` に `deny` なし、case-folded `deny` は `plugin:fs` 側で検証済み）。SSRF テストに positive control（`https://example.com/`）と追加回帰（`LOCALHOST`, `foo.localhost`, `0.0.0.0`, `[::]`, `100.64.0.1`, `[64:ff9b::7f00:1]`, `http://a@127.0.0.1/`）を追加。
  - `ipc_and_bridge.zig`: `lastEval` に空配列ガードを追加。
  - `parser_and_numeric_bounds.zig` / `panic_probe.zig`: `i53` 厳密境界（`4503599627370496` / `-4503599627370496` / `-4503599627370497`）、`http_range` の inverted/empty/multi-range ケース、プローブ正常終了時の `OK:` マーカー検査を追加。
  - 備考: `ci.yml` の action SHA pin 維持・Rule 18（`publish-check-run-summary.js` 不使用）を確認済み。`adversarial-test` / `stress-test` は `ci-adversarial` / `ci-stress` で Debug + ReleaseSafe 実行。
- **Reviewer 2 (`sakana` / `fugu-max` -> `tests/integration/stress/`)**: `REQUEST_CHANGES` -> 反映済み
  - P2 `concurrency.zig` `StallServer.deinit`: listener `deinit` を `join` より前に移動し、早期失敗時の `accept` ハングを解消。
  - P2 `teardown.zig`: `stopping` atomic フラグを追加し、`stopAndDeinit` 開始前の早期 EOF/reset を `error.PrematureDisconnect` として失敗化。
  - P3 `durability.zig`: `abort()` 後の再 `beginStaged` → `write` → `commit` と target/backup 検証を追加。
  - 排他スコープ制約により未変更（フォローアップ記録）: P1 `concurrency.zig` の syscall 内 hook（`src/tauri/http/std_transport.zig` 変更不可）および P2 `teardown.zig` のサーバー側 mid-body バリア（`src/bridge/server.zig` 変更不可）。どちらも `tests/integration/stress/` 内のコメントと PR 本文に明記。
- **PR #141 フォローアップ クロスレビュー（差分レビュー）**:
  - **Reviewer 1 (`claude-sonnet-5-5` -> `tests/security/adversarial/` diff)**: **`APPROVE`**（residual 3 点も `SqlState.deinit` 非 ownership・呼び出し側 `defer` 位置・`ct` レイアウトとも確認済み）。
  - **Reviewer 2 (`sakana` / `fugu-max` -> `tests/integration/stress/` diff)**: `REQUEST_CHANGES` -> 3 件とも反映済み（① `concurrency.zig` 全 6 ループで `join()` 後 `spawned = 0;` を設定し二重 join を防止、② `durability.zig` Case A で `0o600` と `0o700` の `defer` を各 `chmod` 直後に個別登録して LIFO 復元を保証、③ `teardown.zig` `Client.run` で異常系でも `ready` を進め `spinUntil` ハングを防止）。
