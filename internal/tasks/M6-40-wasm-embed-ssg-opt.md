# Task M6-40: Pre-M7 Build & Wasm: Fix Wasm RecordingHost leak, Wasm .debug module leak, embedFrontend double-storage/cache bypass, and SSG bloat

- **Status**: `in_progress` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #97
- **Branch**: `feature/m6-40-wasm-embed-ssg-opt`
- **Author**: `antigravity-workers (wasm-ssg, build-embed)`
- **Reviewer**: `pending`
- **Scope**: `build.zig`, `examples/counter/build.zig`, `src/build_tools/{assets,embed_main,mod}.zig`, `src/wasm/{host,runtime,js_bootstrap}.zig`, `src/ssg/{exporter,mod}.zig`, `tests/ssg/`, `examples/counter/tests/ssg_probe.mjs`, `scripts/doc-sync.json`, `docs/contributing/doc-sync{,.en}.md`, `internal/tasks/M6-40-wasm-embed-ssg-opt.md`
- **Upstream Reference**: `N/A (ZigguraTs Build, Wasm, SSG)`
- **Next Step**: Complete independent pre-push cross-review on committed local diff, address any findings, then push and open PR into `develop`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `WasmHost` から `RecordingHost` を除去し、軽量な `HandlePool(void, .window)` 状態管理へ置換（`evalJs` / window 操作ゼロアロケーション化）、`Instance.invokeRaw` に `scratch_arena`（`retain_with_limit = 64 KiB`）導入、`wasm_app_exe.entry = .disabled`、`reportPanic` から `std.fmt` 除去
- [x] `build.zig` と `examples/counter/build.zig` で `wasm_target` / `wasm_optimize` 専用の依存モジュール群を構築し、`.wasm` への `.debug` モジュール混入を解消
- [x] `embed_main.zig` / `tsgen` ランナー / `embedFrontend` 生成モジュールの `.optimize = .debug` を解消（`.safe` 化＋ターゲット/最適化/strip 継承）、`has_side_effects = true` 撤廃（`--depfile` 追跡）、非圧縮拡張子と `.html`/`.htm` の gzip 生成スキップ、`--no-gzip` / 空 `gzip_entries` 対応
- [x] `examples/counter/build.zig` の `selftest_dep` と `build.zig` の `tsgen` ランナー重複生成を解消
- [x] `src/ssg/exporter.zig` でスコープ付きアセットの `Io.Dir.copyFile` 化と `_zts/bootstrap.js` 共通出力化、使われていない `src/ssg/embed_dir_main.zig` の廃止
- [x] `bash scripts/gate.sh` および `./zigw full-test` 通過（リーク 0）
- [ ] 独立レビュアーによるプッシュ前コードレビュー完了・承認（`APPROVE`）

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Wave 1 並列 2 ワーカーで Wasm / SSG / `build_tools` / `build.zig` / `examples/counter/build.zig` / E2E テストの改修を完了。
  - `python3 scripts/check-docs.py --sync` で台帳同期完了。
  - ローカル検証結果:
    - `bash scripts/gate.sh`: `ALL GATES PASSED`（`steady-wasm-host-eval-js` `live_delta_bytes=0 <= 1024`（旧 39384B）、`check-os-boundary` `findings=0 known=0`、`check-file-sizes` `build.zig=876 <= 888`・他全ファイル `<= 800`、`check-static-hygiene` で M6-40 対象 8 エントリ解消）。
    - `./zigw full-test`: `59/59 steps succeeded; 643/647 tests passed (4 skipped)`、`zts_ssg_app.wasm = 414146B`、`OK wasm checks=72 streamed=8 once=1 listen=2`、2 回目実行で `zts_embed_frontend` キャッシュヒット＋`style.css` 変更時のみ再実行を確認。
    - `examples/counter`: `../../zigw build test`（`15/15 steps; 13/13 tests passed`、`OK ssg checks=32 ... wasm=405952B`）＆ `../../zigw build dist`（`gzip=0 gz=0`・`_zts/bootstrap.js` 出力・`.wasm` デバッグセクション 0）。
    - `./zigw build docs`: `OK docsite ... api_undoc=0`。
    - `python3 scripts/check-static-hygiene.py --check-artifacts`: `.wasm` デバッグセクション 0 / `.html.gz` 埋め込み 0。
- **作業中・直前の状態**:
  - 独立クロスレビュアー（`zts_reviewer`）によるプッシュ前コードレビュー待ち。

---

## 3. 設計判断・技術メモ・ハマりどころ

- Zig 0.17.1 の `std.builtin.Optimize` は `.debug`, `.safe`, `.fast`, `.small` のためビルドツールは `.safe` を使用。
- `scripts/check-os-boundary.py` が `build.zig` の公開モジュール定義 `b.addModule("zts_...", ...)` を静的解析するため、ホスト側公開 6 モジュールは `b.addModule` を直接残し、`WasmModules.create`（`b.createModule` のみ）を `wasm_app_mod` 専用として分離した。
- Zig 0.17.1 の `Step.Run` は `addDirectoryArg` の中身ファイルを自動ハッシュしないため、`embed_main.zig` に `--depfile` と `addDepFileOutputArg("embed.d")` を導入して `has_side_effects = true` なしでもソース更新追従とキャッシュヒットを両立させた。
