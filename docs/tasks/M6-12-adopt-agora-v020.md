# Task M6-12: Agora v0.2.0 採用と Zig 0.17.1 への更新

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Branch**: `feature/adopt-agora-v020`
- **PR Head**: `feature/adopt-agora-v020`
- **Issue**: #40
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `build.zig`, `build.zig.zon`, `zigw`, `.github/workflows/`, `scripts/`, `src/`, `examples/`, `docs/`
- **Upstream Reference**: Agora v0.2.0
- **Next Step**: Reviewer が Issue #40 の差分と CI 結果を確認し、問題がなければ `develop` へマージする。

---

## 1. 目的と完了条件（Definition of Done）

- [x] Agora v0.2.0 の共有プリミティブを採用し、重複していたコア実装を整理
- [x] Zig 0.17.1 に更新し、コード・ビルド定義・開発用ツールを新しい API に対応
- [x] ドキュメント同期台帳の Zig バージョンを `0.17.1` に更新
- [x] `./zigw quick-test` / `./zigw doctest` / `python3 scripts/check-docs.py` / `python3 scripts/check-os-boundary.py` / `bash scripts/gitflow.sh --self-test` を実行
- [x] 指定された `./zigw fmt --check` / `./zigw build docs --summary all`（`api_undoc=0`）/ Windows クロスビルドを確認
- [ ] GitHub Actions（Linux Xvfb / macOS / Windows）でのグリーン確認

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Agora v0.2.0 と Zig 0.17.1 への移行を実装。
  - `quick-test` は Zig 0.17.1 で 100% パス済み。
  - 同期台帳更新および最終検証を実施。
- **作業中・直前の状態**:
  - ローカル検証完了、レビュー待ち。クロス OS CI は PR 上で確認する。

---

## 3. 設計判断・技術メモ・ハマりどころ

- `docs/tasks/TEMPLATE.md` の項目構成に合わせ、Issue・ブランチ・PR head・担当者情報を記録。
