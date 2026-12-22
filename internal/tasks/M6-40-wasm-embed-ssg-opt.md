# Task M6-40: Pre-M7 Build & Wasm: Fix Wasm RecordingHost leak, Wasm .debug module leak, embedFrontend double-storage/cache bypass, and SSG bloat

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #97
- **Branch**: `feature/m6-40-wasm-embed-ssg-opt`
- **Author**: `antigravity-workers (wasm-ssg, build-embed)`
- **Reviewer**: `zts-reviewer (a96d8f03198c12db7fc5158e92fa6a12, APPROVE)`, `zts-reviewer (0b36e7b474f046988fa5846b065b7acf, APPROVE — PR #137 fixes)`
- **Scope**: `build.zig`, `examples/counter/build.zig`, `src/build_tools/{assets,embed_main,mod}.zig`, `src/wasm/{host,runtime,js_bootstrap}.zig`, `src/ssg/{exporter,mod}.zig`, `tests/e2e/ssg/`, `examples/counter/tests/ssg_probe.mjs`, `scripts/doc-sync.json`, `docs/contributing/doc-sync{,.en}.md`, `internal/tasks/M6-40-wasm-embed-ssg-opt.md`
- **Upstream Reference**: `N/A (ZigguraTs Build, Wasm, SSG)`
- **Next Step**: Push PR #137 review fix commits, update PR #137 checklist/reply, and await maintainer merge.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `WasmHost` から `RecordingHost` を除去し、軽量な `HandlePool(void, .window)` 状態管理へ置換（`evalJs` / window 操作ゼロアロケーション化）、`Instance.invokeRaw` に `scratch_arena`（`retain_with_limit = 64 KiB`）導入、`wasm_app_exe.entry = .disabled`、`reportPanic` から `std.fmt` 除去
- [x] `build.zig` と `examples/counter/build.zig` で `wasm_target` / `wasm_optimize` 専用の依存モジュール群を構築し、`.wasm` への `.debug` モジュール混入を解消
- [x] `embed_main.zig` / `tsgen` ランナー / `embedFrontend` 生成モジュールの `.optimize = .debug` を解消（`.safe` 化＋ターゲット/最適化/strip 継承）、`has_side_effects = true` 撤廃（`--depfile` 追跡）、非圧縮拡張子と `.html`/`.htm` の gzip 生成スキップ、`--no-gzip` / 空 `gzip_entries` 対応
- [x] `examples/counter/build.zig` の `selftest_dep` と `build.zig` の `tsgen` ランナー重複生成を解消
- [x] `src/ssg/exporter.zig` でスコープ付きアセットの `Io.Dir.copyFile` 化と `_zts/bootstrap.js` 共通出力化、使われていない `src/ssg/embed_dir_main.zig` の廃止
- [x] `bash scripts/gate.sh` および `./zigw full-test` 通過（リーク 0）
- [x] 独立レビュアーによるプッシュ前コードレビュー完了・承認（`APPROVE`）

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Wave 1 並列 2 ワーカーで Wasm / SSG / `build_tools` / `build.zig` / `examples/counter/build.zig` / E2E テストの改修を完了（`85f329a`）。
  - 独立クロスレビュー（`zts-reviewer a96d8f03198c12db7fc5158e92fa6a12`）によるプッシュ前レビューで `embed_main.zig` の `embed.d` depfile エスケープ不具合（`#`・`$` を `.prereq` 側で不要エスケープすると `DepTokenizer` がリテラル解釈し失敗）および `embed_main_tests` 未配線を検出。
  - 修正コミット `fba6034` にて `writeEscapedDepPath` を `' '` のみエスケープに修正、`std.Build.Cache.DepTokenizer` 往復単体テストを追加し、`build.zig` に `embed_main_tests` を配線（`883` 行 `<= 888`）。再レビューで `VERDICT: APPROVE` を取得し PR #137 を作成。
  - PR #137 レビューコメント対応（`6216545`）および独立再レビュー（`zts-reviewer 0b36e7b474f046988fa5846b065b7acf`, `VERDICT: APPROVE`）:
    - `src/wasm/host.zig`: `formatPanicScript` で `buf.len < prefix.len + close.len` 時に `buf[0..0]` を返し、`prefix` の途中切りを防止（境界テスト追加）。`vCreateWindow` の非 `OutOfMemory` エラーを `error.PlatformFailure` へマッピング。
    - `src/wasm/js_bootstrap.zig`: `writeSharedRuntimeScript` の `__cfg` フォールバックを `||` から `??` へ変更し空文字 `""` を保持（単体テスト追加）。
    - `src/build_tools/mod.zig`: `EmbedOptions.src_dir` の doc コメントに `--depfile` が既存ファイルの変更・削除を追跡する旨と静的 `b.path(...)` 直渡し時の新規ファイル追加制約を明記。
  - 最終検証結果:
    - `bash scripts/gate.sh`: `ALL GATES PASSED`（`steady-wasm-host-eval-js` `live_delta_bytes=0 <= 1024`（旧 39384B）、`check-os-boundary` `findings=0 known=0`、`check-file-sizes` `build.zig=883 <= 888`・他全ファイル `<= 800`、`check-static-hygiene` で M6-40 対象エントリ解消）。
    - `./zigw full-test`: `61/61 steps succeeded`、`zts_wasm` `9/9`・`embed_main` `2/2`・`OK wasm checks=72 streamed=8 once=1 listen=2`。
    - `examples/counter`: `../../zigw build test`（`15/15 steps; 13/13 tests passed`、`OK ssg checks=32 ... wasm=405952B`）＆ `../../zigw build dist`（`gzip=0 gz=0`・`_zts/bootstrap.js` 出力）。
    - `./zigw build docs`: `OK docsite pages=270 ... api_undoc=0`。
    - `python3 scripts/checks/check-static-hygiene.py --check-artifacts`: `.wasm` デバッグセクション 0 / `.html.gz` 埋め込み 0。
- **作業中・直前の状態**:
  - PR #137 修正を Push し、PR 本文チェックリスト更新およびコメント返信を行う。

---

## 3. 設計判断・技術メモ・ハマりどころ

- Zig 0.17.1 の `std.builtin.Optimize` は `.debug`, `.safe`, `.fast`, `.small` のためビルドツールは `.safe` を使用。
- `scripts/checks/check-os-boundary.py` が `build.zig` の公開モジュール定義 `b.addModule("zts_...", ...)` を静的解析するため、ホスト側公開 6 モジュールは `b.addModule` を直接残し、`WasmModules.create`（`b.createModule` のみ）を `wasm_app_mod` 専用として分離した。
- Zig 0.17.1 の `Step.Run` は `addDirectoryArg` の中身ファイルを自動ハッシュしないため、`embed_main.zig` に `--depfile` と `addDepFileOutputArg("embed.d")` を導入。`DepTokenizer` は `.prereq` で `\ ` のみアンエスケープするため、`writeEscapedDepPath` は `' '` のみを `\ ` にエスケープする。
