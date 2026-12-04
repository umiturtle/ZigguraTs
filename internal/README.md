# Internal Maintainer & Agent Documentation

> **対象読者**: ziggurats 本体のコントリビュータおよび AI エージェント（新規セッション・並列作業時）。
> **ziggurats を使ってアプリを作りたい方へ**: 利用者向けドキュメントは [`../docs/INDEX.md`](../docs/INDEX.md)（英語: [`../docs/INDEX.en.md`](../docs/INDEX.en.md)）にあります。この `internal/` ツリーは GitHub 上のメンテナンス記憶であり、公開ドキュメントサイト（`zig build docs`）や検索索引には含まれません。

---

## エントリーポイント

| ディレクトリ / ファイル | 役割 | 更新ルール |
|---|---|---|
| [`../AGENTS.md`](../AGENTS.md) | 開発憲法・環境制約・マルチエージェント並列実行プレイブック | 新規セッション開始時に最優先で読む |
| [`architecture/00-overview.md`](architecture/00-overview.md) | パッケージ依存 DAG・`link_libc = false` 境界・全体構造 | サブシステム設計変更時に更新 |
| [`roadmap/milestones.md`](roadmap/milestones.md) | マイルストーン定義と依存マップ | チェックボックス直接編集は禁止（分散衝突防止） |
| [`tasks/TEMPLATE.md`](tasks/TEMPLATE.md) | タスクシート雛形（`internal/tasks/<ID>-<slug>.md`） | 1 タスク = 1 ファイル。完了後は [`tasks/archive/`](tasks/archive/) へ移動 |
| [`decisions/0001-zig-017-and-sharded-agent-workflow.md`](decisions/0001-zig-017-and-sharded-agent-workflow.md) | Architecture Decision Records（ADR） | **追記専用（Add-only）**。新規番号ファイルを追加 |
| [`environment/arena-and-caching.md`](environment/arena-and-caching.md) | キャッシュ揮発環境での `./zigw`・ツールチェーン運用 | 環境更新時のみ |
| [`environment/github-actions.md`](environment/github-actions.md) | 3 OS CI マトリクス・Check Run Summary・Pages 運用 | CI 構成変更時のみ |

## ディレクトリ構成

```text
internal/
├── README.md          # このハブ（内部資料の入口）
├── architecture/      # サブシステム設計書・OS 境界監査・機能ギャップ分析・Tauri 内部解剖
├── decisions/         # ADR（0001〜。追記専用）
├── environment/       # サンドボックス・キャッシュ・GitHub Actions 運用ナレッジ
├── roadmap/           # マイルストーン・Wave 別仕様書
└── tasks/             # 進行中のタスクシート（archive/ に完了済みシャードを格納）
```
