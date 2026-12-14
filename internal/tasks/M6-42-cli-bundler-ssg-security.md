# Task M6-42: Pre-M7 Security (CLI, Bundler, SSG, BuildTools)

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #99
- **Branch**: `feature/m6-42-cli-bundler-ssg-security`
- **Author**: `Antigravity Execution Orchestrator + 3 Parallel Implementer Subagents (Bundler, CLI, SSG/BuildTools)`
- **Reviewer**: `Antigravity Independent Security Reviewer Subagent (VERDICT: APPROVE, 2026-12-14)`
- **Scope**: `src/bundler/, src/cli/, src/ssg/, src/build_tools/, scripts/doc-sync.json, docs/contributing/doc-sync{,.en}.md, internal/tasks/M6-42-cli-bundler-ssg-security.md`
- **Upstream Reference**: `N/A (ZigguraTs CLI, Bundler, SSG, and BuildTools Pure Zig modules)`
- **Next Step**: PR 上の 3-OS GitHub Actions CI の完了を確認し、人間または独立レビューアによる PR 承認・マージへ進む。

---

## 1. 目的と完了条件（Definition of Done）

- [x] Issue #99 の全 16 セキュリティ指摘（CRITICAL 1 / HIGH 10 / MEDIUM 5）の修正とリグレッションテスト追加
- [x] PR #136 / #137 申し送り 5 項目（`plan.zig` 重複 `mode` 不一致エラー化、`assets.zig`/`template.zig` シンボル同期テスト、`404.html` インライン bootstrap、読み取り専用アセット再エクスポート、`manifest_gen.zig` 互換維持＆ハードニング）の対応
- [x] `std.testing.allocator` リークゼロ・全ファイルサイズ上限内・`bash scripts/gate.sh`（`ALL GATES PASSED`）と `python3 scripts/check-os-boundary.py --strict` の通過
- [x] 作成者と独立したレビューアによるプッシュ前コードレビュー完了・承認（Author != Reviewer、`VERDICT: APPROVE`）
- [ ] `--base develop` PR 作成および 3-OS CI グリーン確認

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - 3 つの並列ワーカー（`src/bundler/`, `src/cli/`, `src/ssg/ + src/build_tools/`）で Issue #99 全 16 項目と PR #136/#137 申し送り 5 項目を修正。
  - 独立セキュリティレビューア（`VERDICT: REQUEST_CHANGES` → B1 `x86_64-windows-gnu` `Io.File.Permissions.setReadOnly`/`readOnly` 修正および `safe_fs.zig` open-fd `.stat()` TOCTOU 対策反映 → 再レビューで `VERDICT: APPROVE`）。
  - `bash scripts/gate.sh`（`ALL GATES PASSED`）、`python3 scripts/check-os-boundary.py --strict`、`./zigw test -Mroot=src/build_tools/embed_main.zig`（22/22）、`./zigw build`、および Linux/macOS/Windows 全 12 ターゲットのクロスコンパイル検証通過。
- **作業中・直前の状態**:
  - コミット・プッシュおよび `--base develop` PR 作成・3-OS CI 監視を実行中。

---

## 3. 設計判断・技術メモ・ハマりどころ

- **ファイルサイズ上限維持と責務分離**:
  - `src/cli/devserver.zig`（796 行 <= 800）と `src/cli/main.zig`（1141 行 <= 1202 ベースライン）の上限を守るため、シンボリックリンク安全 I/O ヘルパを [`src/cli/safe_fs.zig`](../../src/cli/safe_fs.zig)、`DevServer` の `Host`/正規パス検証・Pure Zig ソケットタイムアウトを [`src/cli/devserver_security.zig`](../../src/cli/devserver_security.zig) に抽出した。
  - テスト肥大化を防ぐため [`src/bundler/security_test.zig`](../../src/bundler/security_test.zig) と [`src/build_tools/assets_security_test.zig`](../../src/build_tools/assets_security_test.zig) を同ディレクトリの `test {}` に配線した。
- **`.gz` ステージング衝突回避（Item #15）**:
  - `embed_main.zig` と `assets.zig` で生成 gzip ツインを `<out>/files/<rel>.gz` ではなく専用名前空間 `<out>/gzip/<rel>.gz` へ分離し、既存の事前圧縮 `.gz` アセットとの衝突を根絶した。
- **SSG `404.html`・読み取り専用アセット・`manifest_gen.zig`（PR #137 申し送り）**:
  - `404.html` はネストされた未知パス配信時に `./_zts/bootstrap.js` が 404 にならないよう `writeInlineHtmlTag` を維持した。
  - `src/ssg/exporter.zig` は `copyFile` による読み取り専用パーミッション引き継ぎを排し、シンボリックリンク拒否の上で書き込み可能ファイルへストリームコピーする実装へ置き換えた。
  - `src/ssg/manifest_gen.zig` は `src/ssg/mod.zig` からの後方互換のため保持し、パス検証・シンボリックリンク拒否・`0x7F`/不正 UTF-8 エスケープをハードニングした。
- **Zig 0.17.1 Windows 標準ライブラリ制約**:
  - `std.Io.File.Permissions.setReadOnly` / `readOnly` は Windows ビルドで未定義の `windows.FILE_ATTRIBUTE_READONLY` を参照するため、`comptime builtin.os.tag != .windows` でガードした。
  - `DevServer` の Slowloris タイムアウトは POSIX で `io.operateTimeout` による 5000ms 単調期限を強制し、Windows（`std.Io.Threaded` が `.net_read`/`.net_write` タイムアウトで `ConcurrencyUnavailable` を返す）では `io.operate` 間の期限チェックでフォールバックする。
