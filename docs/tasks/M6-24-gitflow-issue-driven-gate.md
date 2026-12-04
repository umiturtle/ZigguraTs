# Task M6-24: Enforce Issue-Driven PR gate (`--check-pr-issue`) and archive Wave 2 shards

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #58
- **Branch**: `feature/gitflow-issue-driven-gate`
- **PR Head**: `feature/gitflow-issue-driven-gate`
- **Author**: AGY Gemini4Hydrogen
- **Reviewer**: Claude Code (ArenaAPI)
- **Scope**: `scripts/gitflow.sh`, `.github/workflows/ci.yml`, `scripts/status.sh`, `.github/PULL_REQUEST_TEMPLATE.md`, `docs/tasks/TEMPLATE.md`, `docs/tasks/archive/`, `docs/decisions/0021-mobile-thin-shell-and-opt-in-plugins.md`, `AGENTS.md`, `docs/contributing/gitflow.md`, `docs/contributing/gitflow.en.md`
- **Upstream Reference**: none (repository governance / parity with `umiturtle/Agora` & `umiturtle/Zelos`)
- **Next Step**: Independent Reviewer validates the diff and 3-OS CI passes (including `gitflow PR base` issue check), then merge into `develop`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `scripts/gitflow.sh` に `--check-pr-issue HEAD [BODY]`（`pr_issue_ok` / `print_pr_issue`）と `self_test` の Issue 検証ケースを追加
- [x] `.github/workflows/ci.yml` で `pull_request` の `edited` トリガを有効化し、`gitflow-pr-base` に `PR_BODY` 検査ステップを追加
- [x] `scripts/status.sh` から `origin/develop` を並列エージェント一覧から除外
- [x] `docs/tasks/TEMPLATE.md` / `.github/PULL_REQUEST_TEMPLATE.md` / `AGENTS.md` / `docs/contributing/gitflow.{md,en.md}` を更新
- [x] マージ済み Wave 2 タスク（`M6-18`〜`M6-23`）を `Status: done` にして `docs/tasks/archive/` へ移動し、ADR 0021 のリンクを更新
- [ ] 独立クロスレビューおよび全ローカル・3-OS CI ゲートの通過

---

## 2. 現在の進捗チェックポイント

- **完了したこと**:
  - `Agora` / `Zelos` と同等の `--check-pr-issue` ゲートおよび PR 本文 `Closes #<n>` / `Fixes #<n>` / `Resolves #<n>` / `Refs #<n>` 検証を `ZigguraTs` へ統一。
  - 独立レビュー指摘を受け、`#[1-9][0-9]*`（`#0` 拒否）および `status.sh` の `origin` フィルタを修正。
  - Wave 2 の完了済みタスクシート `M6-18`〜`M6-23` をアーカイブ。
- **作業中・直前の状態**:
  - 修正後のローカル全チェック・再レビュー・3 OS CI 検証中。

---

## 3. 設計判断・技術メモ

- `release/*` / `main` / `develop`（リリース PR・バックマージ）は `--check-pr-issue` の対象外。
- `ci.yml` は `pull_request.types: [opened, synchronize, reopened, edited]` を指定し、PR 本文への Issue 番号追記だけで再チェックが走るようにする。
