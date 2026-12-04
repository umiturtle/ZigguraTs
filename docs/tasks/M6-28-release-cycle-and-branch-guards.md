# Task M6-28: Formalize pure-Gitflow guards and automated release cycle

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #74
- **Branch**: `feature/release-cycle-and-branch-guards`
- **Author**: ZigguraTs Release Builder
- **Reviewer**: Independent Research Subagent
- **Scope**: `scripts/gitflow.sh`, `scripts/release.sh`, `.github/release.yml`, `.github/workflows/ci.yml`, `.github/workflows/release.yml`, `CHANGELOG.md`, `docs/contributing/gitflow.md`, `docs/contributing/gitflow.en.md`, `.github/PULL_REQUEST_TEMPLATE.md`, `docs/contributing/doc-sync.md`, `docs/contributing/doc-sync.en.md`, `scripts/doc-sync.json`, `docs/tasks/M6-28-release-cycle-and-branch-guards.md`
- **Upstream Reference**: none (repository governance / pure-Gitflow release cycle)
- **Next Step**: Independent reviewer inspects the staged diff in `/tmp/wt-zts-release-cycle`, verifies all mechanical gates, and approves PR creation to `develop` (`Closes #74`).

---

## 1. 目的と完了条件（Definition of Done）

- [x] [`scripts/gitflow.sh`](../../scripts/gitflow.sh) を読み取り専用のまま拡張し、`--check-release-version <head>` と `--check-tag <tag>`（`build.zig.zon`, `src/root.zig`, `src/cli/args.zig`, `CHANGELOG.md` の整合性検査）および動的 `self_test()` を追加
- [x] [`scripts/release.sh`](../../scripts/release.sh)（250 行以下）を新規作成し、`--status`, `--verify`, `--prepare [--hotfix]`, `--tag`, `--back-merge`, `--self-test` を実装
- [x] [`.github/release.yml`](../../.github/release.yml)（リリースノートカテゴリ＋`ignore-for-release` 除外）を追加
- [x] [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml) の `ci-static` に `release.sh --self-test` を追加し、`gitflow-pr-base` に `--check-release-version` と `release/*` / `hotfix/*` → `main` 向け PR の `origin/main` 祖先検査を追加
- [x] [`.github/workflows/release.yml`](../../.github/workflows/release.yml) を厳格なタグトリガ（`"v[0-9]+.[0-9]+.[0-9]+*"`、`workflow_dispatch` 廃止）へ更新し、`verify` ジョブ、`publish` の `CHANGELOG.md` 抽出、`back-merge` ジョブ（`main -> develop` 自動 PR）を追加
- [x] `CHANGELOG.md`（Keep-a-Changelog 形式、`[Unreleased]` M6-25〜M6-28、`[0.2.0]`、`[0.1.1]`）を作成
- [x] [`docs/contributing/gitflow.md`](../contributing/gitflow.md) / [`gitflow.en.md`](../contributing/gitflow.en.md) と `.github/PULL_REQUEST_TEMPLATE.md` を `default branch = main`・3 アクティブルールセット・PR-only バイパス・自動リリース運用に合わせて更新し、`python3 scripts/check-docs.py --sync` で同期台帳を更新
- [x] 全ローカル検証ゲート（`quick-test`, `check-docs`, `check-file-sizes`, `check-os-boundary --strict`, `gitflow.sh --self-test`, `release.sh --self-test`, `fmt --check`, `build docs`）通過

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `scripts/gitflow.sh`: `--check-release-version` / `--check-tag` に厳格な SemVer 2.0.0 検証と `src/root.zig` / `src/cli/args.zig` の `.pre` フィールド検証を追加し、動的 `self_test()` を拡張（禁止文字列ゼロ・読み取り専用を維持）。
  - `scripts/release.sh`: `--status`（detached HEAD フォールバック修正）・`--verify`・`--prepare [--hotfix]`（ブランチ作成/書込前のメモリ上検証、空行維持、`args.zig` `+build` 対応）・`--tag`（`origin/main` の 4 ファイル全検証）・`--back-merge`・`--self-test` を 250 行以下で実装。
  - `.github/workflows/ci.yml`: `gitflow-pr-base` の `run:` から生 `${{ ... }}` 展開を排除し、`env:` 経由（`PR_BASE_REF` / `PR_HEAD_REF` / `PR_HEAD_SHA` / `PR_NUMBER` / `PR_BODY`）と `refs/pull/$PR_NUMBER/head` フォールバックへ修正。
  - `.github/workflows/release.yml`: トップレベル `permissions: contents: read`、ジョブ別権限昇格、`binary` ステップでの `VERSION` `env:` 束縛、`publish` の `--notes-file notes.md --generate-notes` ＋ `--prerelease` 自動付与、`back-merge` の `set -euo pipefail` 化を適用。
  - `.github/release.yml`・`CHANGELOG.md`（`...develop` 比較リンク）・`docs/contributing/gitflow*.md`・`.github/PULL_REQUEST_TEMPLATE.md` を更新し、`--sync` 済み。
- **作業中・直前の状態**:
  - 独立レビュー指摘対応完了・全ローカル検証再通過・`/tmp/wt-zts-release-cycle` に `git add -A` 済み（未コミット・未プッシュ）。

---

## 3. 設計判断・技術メモ・ハマりどころ

- **Bash `set -e` と `if` 条件**: `if verify_version "99.99.99"; then` の条件内では Bash の `errexit` が無効になるため、`verify_version` 内部の外部コマンド呼び出しには明示的に `|| return 1` を付与した。
- **GitHub Actions スクリプトインジェクション対策**: `gitflow-pr-base` および `release.yml` の `run:` ブロックでは `${{ github.* }}` や `${{ needs.* }}` を直接展開せず、すべて `env:` 経由で渡す。
- **`origin/main` 4 ファイル検証と原子性**: `release.sh --tag` は `GITFLOW_REPO_ROOT` に一時展開した `origin/main` の 4 ファイルに対して `gitflow.sh --check-tag` を呼び出し、検証ロジックを単一実装に統一。`--prepare` はブランチ作成・ファイル書き込みの前にメモリ上で置換と検証を完了する。
- **規約 14 / 規約 19**: `ziggurats`（小文字）表記を徹底し、`scripts/gitflow.sh` にはブランチ作成・push 系文字列を一切含めず、日英 `gitflow*.md` と PR テンプレートの必須トークンを保持した。
