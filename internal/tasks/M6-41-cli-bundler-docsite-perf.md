# Task M6-41: Pre-M7 CLI, Bundler & Docsite Perf

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #98
- **Branch**: `feature/m6-41-cli-bundler-docsite-perf`
- **Author**: `antigravity-workers (cli, bundler, docsite)`
- **Reviewer**: `antigravity-reviewer` (`3c38ad2f2e612df4d1eff584c25b7013`, APPROVE), `zts-reviewer` (`5c795158`, VERDICT: PASS — PR #136 fixes)
- **Scope**: `build.zig`, `src/cli/{main,devserver,incremental,check_server,template}.zig`, `src/bundler/{plan,deb,pe,app}.zig`, `src/docsite/*.zig`, `scripts/doc-sync.json`, `docs/contributing/doc-sync{,.en}.md`, `internal/tasks/M6-41-cli-bundler-docsite-perf.md`
- **Upstream Reference**: `N/A (ZigguraTs CLI, Bundler, Docsite)`
- **Next Step**: Push PR #136 fix commits, verify 3-OS GitHub Actions CI passes cleanly, reply on PR #136, and await maintainer review/merge.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `incremental.zig`: `@embedFile` ターゲットを `ImportScanner` に投入せず、`gpa` でファイルバッファ解放、文字列/文字/複数行リテラル・`@"..."` スキップ、`@` ゲート、非エスケープパスのゼロコピー化
- [x] `check_server.zig`: 無視タグのペイロードを `discardAll`、`>64 KiB` `.error_bundle` 動的受信、`Server.start` のローカル一時 arena 化
- [x] `zts dev` (`main.zig` / `devserver.zig` / `template.zig`): リセット可能 arena、キャッシュ済み `zig_path` 再利用、`web/` のみ変更時に `Graph.build` スキップ、`Snapshot` ダブルバッファ化、`template.zig` `embed_exe` の `.safe` 化と `check` ステップ分離
- [x] `bundler/`: `plan.zig` の `addOwned`/借用バイナリ・`StringHashMapUnmanaged` 重複排除、`deb.zig` 事前容量確保、`pe.zig` OOM `try` 維持・ギャップ限定 `@memset`・64-bit チェックサム積算、`app.zig` `runtimeDependencies` の ELF 限定 + `main.zig` 側の `.deb` + ELF ガード
- [x] `docsite/`: `zts_docsite` `.safe` 化、`demos.zig`・HTML/JS エスケーパのチャンクスキャン化、`site_links` の `StringHashMap` 化、`main_assets` の `statFile` キャッシュと出力済み HTML 再利用、`apidoc_html` の `compute_plain = false`、`main_corpus` の `statFile` 化
- [x] `bash scripts/gate.sh`, `./zigw build docs`, `doc-tests.py`, `./zigw full-test` 通過（リーク 0）
- [x] 独立レビュアーによるプッシュ前コードレビュー完了・承認（`APPROVE`）

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - CLI / Bundler / Docsite 3 並列ワーカー実装完了 + レビュー前バグ修正（`template.zig` `.safe`、[`incremental.zig`](../../src/cli/incremental.zig) `HashMap` 事前容量確保による OOM リーク防止）
  - `python3 scripts/checks/check-docs.py --sync` 実行済み（`build.zig`, `src/cli/{main,template}.zig`, `src/docsite/main.zig` 変更に伴う台帳同期）
  - 検証実績:
    - `bash scripts/gate.sh` -> `ALL GATES PASSED`（`boundary-check-server-128k` / `boundary-incremental-string-import` が `status=PASS`）
    - `./zigw build docs` -> `OK docsite pages=271 links=1493 assets=28120 api_undoc=0`
    - `doc-tests.py` -> `OK doctest blocks=20`
    - `./zigw full-test` -> `59/59 steps succeeded; 635/639 tests passed (4 skipped)`
    - `zts init` + `zig build check` / `zig build` スモークテストパス
  - 独立コードレビュー (`antigravity-reviewer`): `APPROVE`（全スコープ・安全性・ファイルサイズ・`bash scripts/gate.sh` 再実行確認済み）
  - PR #136 レビュー指摘 4 件対応（`1d4742a`）および独立レビューア（`zts-reviewer 5c795158`）`VERDICT: PASS`:
    - `incremental.zig` (`Graph.build` の `scanned` 分離による `@embedFile` + `@import` 推移探索対応、`ImportScanner.next` の `Allocator.Error!?Spec` OOM 伝播＋`\n` 終端停止)、`devserver.zig` (`Snapshot.owns_keys`＋統合 `deinit`＋`deinitMap` 削除＋`64 KiB` 上限リセット)、`cli/main.zig` (`!graph.complete` 再構築回復＋`for (changed)` 簡素化＋`64 KiB` 上限リセット)、`bundler/plan.zig` (`Payload` / ビルダー群のゼロコピー借用寿命契約 doc 追記)。
    - ゲート再検証済み: `gate.sh`（`ALL GATES PASSED`, `cli` 78/78, `bundler` 44/44, `docsite` 114/114）、`check-os-boundary.py --strict`（`findings=0`）、`doc-tests.py`（`20` blocks）、Windows/macOS クロスチェック、`zts_docsite`（`api_undoc=0`）、行数上限内（`incremental.zig` 738 / `devserver.zig` 800 / `main.zig` 1200 / `plan.zig` 535）。
- **作業中・直前の状態**:
  - PR #136（`feature/m6-41-cli-bundler-docsite-perf` → `develop`）へプッシュし、3-OS GitHub Actions CI の完了を待つ。

---

## 3. 設計判断・技術メモ・ハマりどころ

- Zig 0.17.1 の `std.builtin.OptimizeMode` は `.debug`, `.safe`, `.fast`, `.small`（`.release_safe` は不可）のため、[`build.zig`](../../build.zig) L761 および [`template.zig`](../../src/cli/template.zig) L258 は `.optimize = .safe` を使用。
- `scripts/baselines/file-size.json` の上限（`build.zig` <= 888、`src/cli/main.zig` <= 1202、`src/cli/devserver.zig` <= 800）を維持。
- `scripts/baselines/perf.json` と `scripts/baselines/static-hygiene.json` は並列 PR とのコンフリクト回避のため未変更。
- `tests/perf/check_server_probe.zig` 互換のため `check_server.Server.start` の 5 引数シグネチャを維持し、第 3 引数を無視してローカル `ArenaAllocator` を使用。
