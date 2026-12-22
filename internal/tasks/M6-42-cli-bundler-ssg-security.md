# Task M6-42: Pre-M7 Security (CLI, Bundler, SSG, BuildTools)

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #99
- **Branch**: `feature/m6-42-cli-bundler-ssg-security`
- **Author**: `Antigravity Execution Orchestrator + 3 Parallel Implementer Subagents (Bundler, CLI, SSG/BuildTools)`
- **Reviewer**: `Antigravity Independent Security Reviewer Subagent (VERDICT: APPROVE, 2026-12-14)` + `Antigravity Independent PR #138 Review-Fix Auditor (VERDICT: APPROVE, 2026-12-14)` + `Antigravity Independent Re-Review Fix Auditor (VERDICT: APPROVE, 2026-12-14)`
- **Scope**: `src/bundler/, src/cli/, src/ssg/, src/build_tools/, scripts/doc-sync.json, docs/contributing/doc-sync{,.en}.md, internal/tasks/M6-42-cli-bundler-ssg-security.md`
- **Upstream Reference**: `N/A (ZigguraTs CLI, Bundler, SSG, and BuildTools Pure Zig modules)`
- **Next Step**: PR #138 上の 3-OS GitHub Actions CI の完了を確認し、人間または独立レビューアによる PR 承認・マージへ進む。

---

## 1. 目的と完了条件（Definition of Done）

- [x] Issue #99 の全 16 セキュリティ指摘（CRITICAL 1 / HIGH 10 / MEDIUM 5）の修正とリグレッションテスト追加
- [x] PR #136 / #137 申し送り 5 項目（`plan.zig` 重複 `mode` 不一致エラー化、`assets.zig`/`template.zig` シンボル同期テスト、`404.html` インライン bootstrap、読み取り専用アセット再エクスポート、`manifest_gen.zig` 互換維持＆ハードニング）の対応
- [x] PR #138 レビュー指摘 15 項目および再レビュー指摘 4 項目の対応と独立セキュリティレビューアの再監査承認（`VERDICT: APPROVE`）
- [x] `std.testing.allocator` リークゼロ・全ファイルサイズ上限内・`bash scripts/gate.sh`（`ALL GATES PASSED`）と `python3 scripts/checks/check-os-boundary.py --strict` の通過
- [ ] `--base develop` PR #138 の 3-OS CI グリーン確認およびマージ承認待ち

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - 初回 3 並列ワーカーで Issue #99 全 16 項目と PR #136/#137 申し送り 5 項目を修正し、`cae13f2` で初回 3-OS CI 調整を実施。
  - PR #138 レビュー（`REQUEST_CHANGES`）に対し、3 並列ワーカーで M1〜M4、S5〜S9、Nit 6 件を修正（`df49eed`）。
  - PR #138 再レビュー（`df49eedd` への `REQUEST_CHANGES`）に対し、2 並列ワーカー＋独立レビューア再監査で以下 4 点を修正：
    - **Re-review #1 (`src-tauri` 直接指定時の M2 リグレッション)**: [`safe_fs.zig`](../../src/cli/safe_fs.zig) `readTauriConfigSafe` の直下 `tauri.conf.json` 分岐を `pathSliceEql(basename(canonical_src), "src-tauri")` 判定へ修正し、`zts migrate` / `zts migrate path/to/src-tauri` / `zts migrate .`（`src-tauri/` 内）の `../dist` を復旧しつつ `flat_app/tauri.conf.json` からの `../` 脱出は継続拒否（[`safe_fs_test.zig`](../../src/cli/safe_fs_test.zig) に回帰テスト追加）。
    - **Re-review #2 (`writeDepFileSafe` 親パスの中間 symlink 拒否)**: [`embed_main.zig`](../../src/build_tools/embed_main.zig) `writeDepFileSafe` の `createDirPath` / 一括 `openDir` を廃止し、相対・絶対（Windows `\\?\X:\`・macOS `/tmp`,`/var`,`/etc`→`/private/*`・先頭 `.`/`..`）ともセグメント単位で `statFile`/`openDir(.follow_symlinks=false)`＋`opened.stat()` 検証・段階作成する実装へ刷新。セキュリティテストを [`embed_main_security_test.zig`](../../src/build_tools/embed_main_security_test.zig) に分離し、`sym_parent/sub/embed.d` の相対・絶対テストを追加。
    - **Re-review #3 (`writeFileInDirSafe` の経路統一)**: [`safe_fs.zig`](../../src/cli/safe_fs.zig) に所有ハンドルを返す `openScaffoldDirNoSymlinks` を抽出し、`dirIsScaffoldable` と `writeFileInDirSafe` の双方を `openScaffoldPrefix` 経由へ統一（[`safe_fs_test.zig`](../../src/cli/safe_fs_test.zig) に回帰テスト追加）。
    - **Re-review #4 (Windows `FILE_ATTRIBUTE_READONLY` 実行時テスト)**: [`exporter.zig`](../../src/ssg/exporter.zig)・[`manifest_gen.zig`](../../src/ssg/manifest_gen.zig)・[`embed_main.zig`](../../src/build_tools/embed_main.zig) に Windows `FILE.ATTRIBUTE{ .READONLY = true }` 付与・直接解除・上書き・symlink 保護テストを追加し、`NtQueryInformationFile(..., .Basic)` でディスク上の実属性を検証。
  - 独立レビューア（`VERDICT: APPROVE`）による再監査・`bash scripts/gate.sh`（`ALL GATES PASSED`）・`check-os-boundary.py --strict`（0 件）・`check-file-sizes.py`・`embed_main`（27/27）・`./zigw build`・`zts_docsite`（`api_undoc=0`）・Windows/macOS クロスコンパイル検証を通過。
- **作業中・直前の状態**:
  - PR #138 再レビュー修正コミットをプッシュし、GitHub Actions 3-OS CI を監視中。

---

## 3. 設計判断・技術メモ・ハマりどころ

- **ファイルサイズ上限維持と責務分離**:
  - `src/cli/devserver.zig`（775 行 <= 800）・`src/cli/safe_fs.zig`（793 行 <= 800）・`src/cli/main.zig`（1146 行 <= 1202）・`src/build_tools/assets.zig`（798 行 <= 800）・`src/build_tools/embed_main.zig`（780 行 <= 800）・`src/ssg/exporter.zig`（796 行 <= 800）・`src/ssg/manifest_gen.zig`（682 行 <= 800）を維持するため、テストを [`src/cli/safe_fs_test.zig`](../../src/cli/safe_fs_test.zig)・[`src/bundler/security_test.zig`](../../src/bundler/security_test.zig)・[`src/build_tools/assets_security_test.zig`](../../src/build_tools/assets_security_test.zig)・[`src/build_tools/embed_main_security_test.zig`](../../src/build_tools/embed_main_security_test.zig) へ分離した。
- **`.gz` ステージング衝突回避（Item #15）**:
  - `embed_main.zig` と `assets.zig` で生成 gzip ツインを `<out>/files/<rel>.gz` ではなく専用名前空間 `<out>/gzip/<rel>.gz` へ分離し、既存の事前圧縮 `.gz` アセットとの衝突を根絶した。
- **SSG `404.html`・読み取り専用アセット・`manifest_gen.zig`（PR #137 申し送り & S7）**:
  - `404.html` はネストされた未知パス配信時に `./_zts/bootstrap.js` が 404 にならないよう `writeInlineHtmlTag` を維持した。
  - `src/ssg/exporter.zig` は `copyFile` による読み取り専用パーミッション引き継ぎを排し、シンボリックリンク拒否の上で書き込み可能ファイルへストリームコピーする実装へ置き換えた。
  - `src/ssg/manifest_gen.zig` は `src/ssg/mod.zig` からの後方互換のため保持し、パス検証・シンボリックリンク拒否・`0x7F`/不正 UTF-8 エスケープをハードニングした。
- **Zig 0.17.1 Windows 対応（S5 & S7 & Re-review #4）**:
  - `std.Io.File.Permissions.setReadOnly` / `readOnly` は Windows で未定義の `windows.FILE_ATTRIBUTE_READONLY` を参照するため `comptime builtin.os.tag != .windows` でガードしつつ、Windows の `deleteFile` 失敗（`AccessDenied`）時は `clearWindowsReadOnlyNoSymlink`（`NtCreateFile` `.OPEN_REPARSE_POINT` + `NtQueryInformationFile`/`NtSetInformationFile` `.Basic`）で reparse point を辿らず `READONLY` を解除して再試行する。
  - Zig 0.17.1 の Windows 版 `dir.statFile` / `file.stat`（`fileStatWindows`）は `Stat.permissions` を常に `.default_file`（`0`）で返すため、Windows テストの `READONLY` 属性確認は `.mode = .read_only, .follow_symlinks = false` で開いたハンドルに対し `NtQueryInformationFile(..., .Basic)` を直接呼んで検証する。
  - `DevServer` の Slowloris タイムアウトは POSIX で `io.operateTimeout`（`ConcurrencyUnavailable` 時はフェイルクローズ）を強制し、Windows ではゼロポーリングの `WindowsDeadlineWatchdog`（`Io.Mutex` + `Io.Condition.waitTimeout` + `AFD.PARTIAL_DISCONNECT` `ABORTIVE`）で期限超過ソケットを強制切断する。
