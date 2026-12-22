# Task M6-30: ドキュメントの Agent/人間分離・サイト刷新・AGENTS.md 並列プレイブック整備

- **Status**: `review`
- **Issue**: #76, #77
- **Branch**: `feature/docs-split-site-revamp`
- **Author**: Antigravity Execution Agent
- **Reviewer**: Antigravity Planning Model + CI Gates
- **Scope**: `AGENTS.md`, `README*.md`, `docs/`, `internal/`, `.github/`, `scripts/`, `src/docsite/`
- **Upstream Reference**: N/A（ziggurats 独自ドキュメント・サイト基盤）
- **Next Step**: 全ローカルゲート（`check-docs.py`, `quick-test`, `zig build docs`, `check-file-sizes.py`, `check-os-boundary.py --strict`, `gitflow.sh`, `release.sh`, `fmt`）のパスを確認し、`--base develop` で PR 作成・3 OS CI 検証後にマージする。

---

## 1. 目的と完了条件（Definition of Done）

- [x] AI エージェント向け内部資料（`tasks/`, `architecture/`, `decisions/`, `environment/`, `roadmap/`, `tauri-internals*`）を `internal/` へ分離し、完了済み 21 シャードを `internal/tasks/archive/` へ整理
- [x] [`AGENTS.md`](../../AGENTS.md) を `internal/` パスと純粋 gitflow・ツール非依存のマルチエージェント並列実行プレイブックへ更新
- [x] [`src/docsite/`](../../src/docsite/main.zig) から `AGENTS.md` / `internal/` / `docs/internals/` を完全除外し、人間向けサイトのデザイン（Topnav・折りたたみサイドバー・Stone/Amber テーマ・Hero + 3 成果物 Bento）を刷新
- [ ] `python3 scripts/checks/check-docs.py --sync`、`./zigw quick-test`、`./zigw build docs`、静的検査・フォーマット検査・3 OS CI の全通過

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `docs/{tasks,architecture,decisions,environment,roadmap}` および `docs/reference/tauri-internals*.md` を `internal/` 配下へ `git mv` 済み
  - 完了済み 21 タスクシャードを `Status: done` へ統一し `internal/tasks/archive/` へアーカイブ済み
  - 移動に伴う Markdown 相対リンクを全走査で更新済み
  - [`src/docsite/`](../../src/docsite/main.zig) から `AGENTS.md` / `internal/` を完全除外し、除外されたリポジトリ内 Markdown リンクは GitHub `blob/` URL へ自動書換するフォールバックを追加
- **作業中・直前の状態**:
  - 全ローカルゲート再検証・PR (`--base develop`) 作成・3 OS CI 検証の完了待ち
