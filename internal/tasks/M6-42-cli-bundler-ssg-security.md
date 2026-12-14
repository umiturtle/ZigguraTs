# Task M6-42: Pre-M7 Security (CLI, Bundler, SSG, BuildTools)

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #99
- **Branch**: `feature/m6-42-cli-bundler-ssg-security`
- **Author**: `Antigravity Execution Orchestrator + 3 Parallel Implementer Subagents (Bundler, CLI, SSG/BuildTools)`
- **Reviewer**: `Antigravity Independent Security Reviewer Subagent (VERDICT: APPROVE, 2026-12-14)` + `Antigravity Independent PR #138 Review-Fix Auditor (VERDICT: APPROVE, 2026-12-14)`
- **Scope**: `src/bundler/, src/cli/, src/ssg/, src/build_tools/, scripts/doc-sync.json, docs/contributing/doc-sync{,.en}.md, internal/tasks/M6-42-cli-bundler-ssg-security.md`
- **Upstream Reference**: `N/A (ZigguraTs CLI, Bundler, SSG, and BuildTools Pure Zig modules)`
- **Next Step**: PR #138 上の 3-OS GitHub Actions CI の完了を確認し、人間または独立レビューアによる PR 承認・マージへ進む。

---

## 1. 目的と完了条件（Definition of Done）

- [x] Issue #99 の全 16 セキュリティ指摘（CRITICAL 1 / HIGH 10 / MEDIUM 5）の修正とリグレッションテスト追加
- [x] PR #136 / #137 申し送り 5 項目（`plan.zig` 重複 `mode` 不一致エラー化、`assets.zig`/`template.zig` シンボル同期テスト、`404.html` インライン bootstrap、読み取り専用アセット再エクスポート、`manifest_gen.zig` 互換維持＆ハードニング）の対応
- [x] PR #138 レビュー指摘 15 項目（Must Fix 4・Should Fix 5・Nit 6）の対応と独立セキュリティレビューアの再監査承認（`VERDICT: APPROVE`）
- [x] `std.testing.allocator` リークゼロ・全ファイルサイズ上限内・`bash scripts/gate.sh`（`ALL GATES PASSED`）と `python3 scripts/check-os-boundary.py --strict` の通過
- [ ] `--base develop` PR #138 の 3-OS CI グリーン確認およびマージ承認待ち

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - 初回 3 並列ワーカーで Issue #99 全 16 項目と PR #136/#137 申し送り 5 項目を修正し、`cae13f2` で初回 3-OS CI 調整を実施。
  - PR #138 レビュー（`REQUEST_CHANGES`）に対し、3 並列ワーカー（Bundler / CLI / SSG & BuildTools）で M1〜M4、S5〜S9、および Nit 6 件をすべて修正：
    - **M1**: `safe_fs.zig` `writeFileNoSymlink` の `setLength(io, 0)` を `realPath` + `isWithinRoot` 検証の後に移動。
    - **M2**: `TauriConfigLoad.config_in_src_tauri` 導入、直下配置時は `canonical_src` を信頼ルートとして `..` 脱出を拒否。
    - **M3**: `assets.zig` `findTagEnd` を HTML5 属性ステートマシン化し、`inlineCspHashes` で未閉じ `<script>`/`<style>` の打ち切り・RCDATA/RAWTEXT/PLAINTEXT スキップ・`null` 時 `lt + 1` フォールバックを実装。
    - **M4**: `bundler/app.zig` `controlFile` でスペース/タブのみの継続行を `" .\n"` へ正規化。
    - **S5**: `devserver_security.zig` で `dest.len == 0` 早期リターン、POSIX `ConcurrencyUnavailable` フェイルクローズ化、Windows ゼロポーリング `WindowsDeadlineWatchdog`（`Io.Mutex` + `Io.Condition.waitTimeout` + AFD `PARTIAL_DISCONNECT` `ABORTIVE`）を導入し、`cli/mod.zig` の Slowloris テストを Windows でも有効化。
    - **S6**: `safe_fs.zig` `checkScaffoldTarget` / `writeScaffoldFilesSafe` / `dirIsScaffoldable` で未存在末尾を含む中間パス symlink をセグメント単位で拒否（macOS `/tmp`,`/var`,`/etc` -> `/private/*` 対応）。
    - **S7**: `manifest_gen.zig` / `embed_main.zig` に `openDir` 後 `stat` チェックと Windows `clearWindowsReadOnlyNoSymlink`（`NtCreateFile` `.OPEN_REPARSE_POINT` + `NtQueryInformationFile`/`NtSetInformationFile` `.Basic`）を追加。
    - **S8**: `template.zig` `writeZigStringEscaped` / `writeDependency` で不正 UTF-8 を `error.UnsafeString` として拒否。
    - **S9**: `bundler/tree.zig` を純 `std.Io`（`createFile(.exclusive=true)` / `openFile(.follow_symlinks=false)` + `stat` 種別確認後の `setLength(0)`）へ統一し、`std.posix.openat` を撤去。
    - **Nits (1)–(6)**: `App.withDepends` の `RenderError!App` 化・呼び出し側対応、`safe_fs_test.zig` 分離（`devserver.zig` 775 行）、`args.zig` `--host` ループバック限定表記、`pe.zig` `imageEnd` の `size_of_headers` 下限、`template.zig` シンボル同期テストの `renderManifest` 本体限定、`embed_main.zig` `--depfile` の `writeDepFileSafe` 経由化。
  - 独立レビューア（`VERDICT: APPROVE`）による全 15 項目のコード監査・`bash scripts/gate.sh`（`ALL GATES PASSED`）・`check-os-boundary.py --strict`（0 件）・`embed_main`（25/25）・`./zigw build`・`zts_docsite`（`api_undoc=0`）・Windows/macOS クロスコンパイル検証を通過。
- **作業中・直前の状態**:
  - PR #138 レビュー修正コミットをプッシュし、GitHub Actions 3-OS CI を監視中。

---

## 3. 設計判断・技術メモ・ハマりどころ

- **ファイルサイズ上限維持と責務分離**:
  - `src/cli/devserver.zig`（775 行 <= 800）と `src/cli/main.zig`（1146 行 <= 1202 ベースライン）の上限を守るため、シンボリックリンク安全 I/O ヘルパを [`src/cli/safe_fs.zig`](../../src/cli/safe_fs.zig)（792 行）、テストを [`src/cli/safe_fs_test.zig`](../../src/cli/safe_fs_test.zig)、`DevServer` の `Host`/正規パス検証・Pure Zig ソケットタイムアウトを [`src/cli/devserver_security.zig`](../../src/cli/devserver_security.zig) に抽出した。
  - テスト肥大化を防ぐため [`src/bundler/security_test.zig`](../../src/bundler/security_test.zig) と [`src/build_tools/assets_security_test.zig`](../../src/build_tools/assets_security_test.zig) を同ディレクトリの `test {}` に配線した。
- **`.gz` ステージング衝突回避（Item #15）**:
  - `embed_main.zig` と `assets.zig` で生成 gzip ツインを `<out>/files/<rel>.gz` ではなく専用名前空間 `<out>/gzip/<rel>.gz` へ分離し、既存の事前圧縮 `.gz` アセットとの衝突を根絶した。
- **SSG `404.html`・読み取り専用アセット・`manifest_gen.zig`（PR #137 申し送り & S7）**:
  - `404.html` はネストされた未知パス配信時に `./_zts/bootstrap.js` が 404 にならないよう `writeInlineHtmlTag` を維持した。
  - `src/ssg/exporter.zig` は `copyFile` による読み取り専用パーミッション引き継ぎを排し、シンボリックリンク拒否の上で書き込み可能ファイルへストリームコピーする実装へ置き換えた。
  - `src/ssg/manifest_gen.zig` は `src/ssg/mod.zig` からの後方互換のため保持し、パス検証・シンボリックリンク拒否・`0x7F`/不正 UTF-8 エスケープをハードニングした。
- **Zig 0.17.1 Windows 対応（S5 & S7）**:
  - `std.Io.File.Permissions.setReadOnly` / `readOnly` は Windows で未定義の `windows.FILE_ATTRIBUTE_READONLY` を参照するため `comptime builtin.os.tag != .windows` でガードしつつ、Windows の `deleteFile` 失敗（`AccessDenied`）時は `clearWindowsReadOnlyNoSymlink`（`NtCreateFile` `.OPEN_REPARSE_POINT` + `NtQueryInformationFile`/`NtSetInformationFile` `.Basic`）で reparse point を辿らず `READONLY` を解除して再試行する。
  - `DevServer` の Slowloris タイムアウトは POSIX で `io.operateTimeout`（`ConcurrencyUnavailable` 時はフェイルクローズ）を強制し、Windows ではゼロポーリングの `WindowsDeadlineWatchdog`（`Io.Mutex` + `Io.Condition.waitTimeout` + `AFD.PARTIAL_DISCONNECT` `ABORTIVE`）で期限超過ソケットを強制切断する。
