# Task M6-46: Guardrails & Cleanup（OOM 網羅テスト・静的衛生 3 規則・scripts/tests/build 整理）

- **Status**: `review`
- **Issue**: #106
- **Branch**: `feature/m6-46-guardrails-and-repo-cleanup`
- **Author**: `Sakana Code (fugu-max) & Claude Code (claude-sonnet-5-5 via Arena API)`
- **Reviewer**: `Cross-Reviewed (Claude Code <-> Sakana Code)`
- **Scope**: `tests/integration/oom_alloc_test.zig, src/{tauri,rpc,core,bridge,build_tools}/, scripts/{baselines,checks,gen,ci,lib}/, scripts/gate.sh, build.zig, build/, zigw, .github/, examples/counter/, docs/, internal/`
- **Upstream Reference**: Issue #106 本文 §1–§3 + オーナー補足 §1–§5
- **Next Step**: `bash scripts/gate.sh`・`oom-test` 再通過を確認済み。コミット・push・`develop` 向け PR 作成。

---

## 1. 目的と完了条件（Definition of Done）

- [x] `std.testing.checkAllAllocationFailures` 網羅スイート（`tests/integration/oom_alloc_test.zig`）を 6 コンポーネント＋上書き OOM 保持テスト＋状態適用テスト（計 8 テスト）で実装し、発見した実バグ 2 件を修正
- [x] `src/` の断片エッジテスト 5 ファイルを既存テストファイルへ統合（`src/rpc/codec_test.zig`, `src/core/http_range.zig`, `src/tauri/acl_test.zig`）
- [x] `scripts/checks/check-file-sizes.py` を実装部（`test` ブロック除外、`<= 800` 行）とテスト専用ファイル（`<= 1,000` 行）で分離判定に改修し、`file-size.json` から 5 件を卒業（10 件 -> 5 件）
- [x] `scripts/lib/guardrail-hygiene.py` + `scripts/checks/check-static-hygiene.py` に新規 3 規則（`mutex-blocking-io`, `duplicate-security-header`, `scattered-target-mode-branch`）を追加
- [x] ベースライン 4 ファイルを `scripts/baselines/`（`file-size.json`, `static-hygiene.json`, `perf.json`, `os-boundary.txt`）に統合し、`tests/perf/run.py` の参照先修正＋`scripts/gate.sh` に `DEBT SUMMARY:` 1 行出力を追加
- [x] `scripts/`（`checks/`, `gen/`, `ci/`, `lib/`, `baselines/`）と `tests/`（`integration/`, `e2e/`, `security/`, `perf/`）を役割別整理、`check-docs.py` を 3 分割（`check-docs.py`, `check-docs-sync.py`, `check-docs-gates.py`）
- [x] `build.zig` を `build.zig`（724 行）+ `build/support.zig`（98 行）+ `build/steps.zig`（90 行）に分割し `oom-test` を `test` ステップ依存に配線
- [x] `bash scripts/gate.sh`・`./zigw build oom-test`・`adversarial-test`・`stress-test` の全パス確認
- [x] 作成者とは別の子エージェントによる相互クロスレビュー（`claude` <-> `sakana`）と指摘反映

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `tests/integration/oom_alloc_test.zig`: `EventBus.listen`（JS `runCallback(11,)`/`runCallback(12,)` 発火・`once`・`unlisten` 後非発火確認付き）, `PluginState`（notification/log/store + 上書き OOM 旧値 `"dark"` 保持）, `acl.Policy.init`, `isolation`（seal/open）, `bundler/pe.injectAlloc`, `window_registry` に対する `checkAllAllocationFailures` と `applyNativeState` を追加（8/8 pass、リーク 0）。
  - 断片エッジテスト統合:
    - `codec_edge_test.zig` + `codec_regression_test.zig` + `codec_boundary_test.zig` -> `src/rpc/codec_test.zig`（588 行）
    - `http_range_edge_test.zig` -> `src/core/http_range.zig`（175 行）
    - `acl_edge_test.zig` -> `src/tauri/acl_test.zig`（334 行）
  - `scripts/baselines/file-size.json`: **10 件 -> 5 件**に縮小。卒業 5 件: `build.zig`, `scripts/check-docs.py`, `src/rpc/tsgen.zig`, `src/tauri/dialog/mod.zig`, `src/tauri/plugins.zig`。残 5 件: `src/cli/main.zig` (1146), `src/tauri/config_import.zig` (1001), `src/tauri/fs/commands.zig` (969), `src/tauri/tray/mod.zig` (895), `src/webview/macos_shim.m` (1659)。
  - `scripts/baselines/static-hygiene.json`: 既存規則の悪化 0 件、解消済み 9 件を除去し、新規規則のみ登録（`mutex-blocking-io`: 2 ファイル, `duplicate-security-header`: 1 ファイル (`src/tauri/protocol.zig`), `scattered-target-mode-branch`: 21 ファイル）。全体 **92 entries / 136 findings**（既存 `objc-autoreleasepool`: 56, `page-allocator`: 7, `tauri-raw-cwd-fs`: 5）。
  - `scripts/baselines/perf.json`: `tests/perf/run.py` の `BASELINE_REL` 未更新を修正し `--ratchet` 実行。解消済み 5 件（`boundary-check-server-128k`, `boundary-file-sql-1000-row-update`, `boundary-incremental-string-import`, `steady-file-sql-conn-reuse`, `steady-wasm-host-eval-js`）を除去し、**8 件 -> 3 件**（`12/15 PASS`, 既知負債 3 件）。
  - `scripts/baselines/os-boundary.txt`: **0 件**（`--strict` パス）。
- **作業中・直前の状態**:
  - 相互クロスレビュー指摘の反映と最終検証完了、PR 作成段階。

---

## 3. 設計判断・技術メモ・発見した実バグ

### `checkAllAllocationFailures` で発見・修正した `src/` の実バグ 2 件
1. **`src/tauri/plugins.zig` (`PluginState.setRaw`) — double-free & キーリーク**:
   - 上書き時に `self.store.fetchPut(self.allocator, key_copy, value_copy)` が `StringHashMapUnmanaged` 内に古い key スライスを保持したまま `if (old) |entry| self.allocator.free(entry.key)` でその同じスライスを解放し、`key_copy` もリークしていた。
   - クロスレビュー指摘も反映し、上書き時は `self.store.getPtr(key)` でマップ拡張を回避、新規時は `key_copy` 確保後に `putNoClobber` + `errdefer` へ修正。
2. **`src/tauri/acl.zig` (`parseCapabilityFile`) — `error.OutOfMemory` の握りつぶし**:
   - `parseFromSliceLeaky(...) catch return error.InvalidCapability` が `error.OutOfMemory` を `error.InvalidCapability` に変換していたため、OOM 時に正しいエラーが伝播していなかった。
   - `error.OutOfMemory` をそのまま返すように修正。

### `scripts/lib/guardrail-hygiene.py` のエッジケース修正
- `_critical_section`: `defer` / `errdefer ... unlock()` 行を即時 unlock と誤認していた問題を `_is_defer_unlock` で修正。
- `check_duplicate_security_header`: `test` ブロック内の文字列リテラル `"origin"` を拾わないよう、サニタイズ済みコードのブレース範囲外のヒットをスキップ。

### クロスレビュー記録
- **Sakana Code (`fugu-max`) -> Claude の Zig OOM スイート・`src/` 修正差分**:
  1. `[MED]` `src/tauri/plugins.zig` (`PluginState.setRaw`): `getOrPut` が上書き時にもリサイズを試行する可能性があるため `getPtr` 先行＋新規 `putNoClobber` に修正。
  2. `[MED]` `tests/integration/oom_alloc_test.zig`: `EventBus` の JS ハンドラ発火・`once` 1 回限り・`unlisten` 後非発火を `runCallback(11,)` / `runCallback(12,)` で直接アサート。
  3. `[LOW]` `tests/integration/oom_alloc_test.zig`: `FailingAllocator` で `PluginState` ストア上書き OOM 時の旧値 `"dark"` 保持テストを追加（計 8/8）。
- **Claude Code (`claude-sonnet-5-5` via Arena API) -> Sakana・オーケストレータの Python / build 差分**:
  1. `[MED]` `scripts/lib/guardrail-hygiene.py`: `_LOCK_START_RE` が裸 `mu`/`mutex` を取りこぼしていた問題を `\b\w*mu\w*` に修正し、正例セルフテストを追加。
  2. `[MED]` `scripts/lib/guardrail-hygiene.py`: `ZTS_DEV_` が `sanitize()` で文字列リテラルごと消えていた問題と、case-insensitive ヘッダ検出・素朴な `//` コメント判定を `_strip_comments_keep_strings` で修正（これにより `develop` 既存の `duplicate-security-header|src/tauri/protocol.zig` 1 件と `src/cli/main.zig` の `ZTS_DEV_BUILD` 2 件を正しく検出しベースライン化）。`sanitize` 長不変アサーションもセルフテストに追加。
  3. `[LOW]` `scripts/lib/guardrail-hygiene.py`: `_is_defer_unlock` を `\b(?:err)?defer\b` に拡張。
  4. `[MED]` `scripts/checks/check-file-sizes.py`: `*_tests.zig` 認識、`\\` 複数行文字列スキップ、`.test` フィールドアクセス誤認防止を追加。

### PR #142 オーナーレビュー・CI 修正記録
- **必須修正 3 点**:
  1. `build.zig.zon`: `.paths` に `"build"` を追加（外部 `zig fetch` / リリースアーカイブビルド対応）。
  2. `.github/workflows/ci.yml:887`: `npm ci --prefix tests/tauri` -> `tests/e2e/tauri`（`CLI smoke (ubuntu-24.04)` 修正）。
  3. `.github/workflows/ci.yml`（5 箇所）: `'scripts', 'publish-check-run-summary.js'` -> `'scripts', 'ci', 'publish-check-run-summary.js'`、`scripts/checks/check-docs-gates.py` Rule 18 で 5 箇所すべてを検査。
- **Linux CI (`ReleaseFast`) SIGSEGV 修正**:
  - `build/steps.zig` の `GuardrailArgs` に `strip` / `unwind_tables` を追加し、`oom_tests` / `probe_exe` / `adv_tests` / `stress_tests` へ伝播（`oom-test -Doptimize=ReleaseFast` `8/8 passed` 確認）。
  - 備考: `adversarial-test` の `http-range-68b` プローブは意図的なバッファ境界パニック検証（Issue #96）のため `ci.yml` と同様 `Debug` / `ReleaseSafe` で実行。
- **任意改善 4 点**:
  1. `scripts/lib/guardrail-hygiene.py`: `_test_block_spans` を追加し、`ZTS_DEV_` をトップレベル宣言まで検出（`test` ブロックのみ除外、`static-hygiene` `136/92` 不変）。
  2. `scripts/checks/check-file-sizes.py`: `test Foo { ... }` / `test foo.bar { ... }` の識別子付きテストを許容（`.test` フィールドアクセス誤認防止は維持）。
  3. `build/steps.zig:1`: モジュールコメントを `Guardrail test steps` に更新。
  4. スクリプト・README・コメントの移動前旧パス 33 ファイルを更新、`ci.yml` の Zig キャッシュキー 5 箇所に `'build/**/*.zig'` を追加。
- **フォローアップクロスレビュー（Sakana Code `fugu-max` -> Claude 編集差分、`8,100 in / 1,360 out`）**: 必須 3 点・`strip` 伝播にバグなし。軽微指摘（`struct` 内ネスト `test`、`@"..."` 識別子、Rule 18 のコメント内一致）は今後の改善候補として記録。
