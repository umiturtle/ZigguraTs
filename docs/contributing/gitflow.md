# ブランチ運用（gitflow）

> **対象読者**: このリポジトリに変更を出す人・リリースを切る人。

このリポジトリは純粋な **gitflow** のブランチモデルに従います。GitHub 上の **default branch は `main`** に設定されているため、機能・修正ブランチ（`feature/*`）から PR を出すときは**必ず `--base develop`** を明示します。長期ブランチの作成・リリース管理はオーナー（人間）が行い、並列で動く Arena エージェントはセッションの `arena/<session>` から `feature/<slug>` を 1 本だけ切って `develop` へ PR を出します。

命名・PR base・Issue 紐付け・リリースバージョン整合性は [`scripts/gitflow.sh`](../../scripts/gitflow.sh) が検証し、CI が毎回 `--self-test`、`--check-pr-base`、`--check-pr-issue`、`--check-release-version` を実行します（規約 19）。

## ブランチの役割

| ブランチ | 役割 | マージ先 | タグ |
|---|---|---|---|
| `main` | 公開済み・GitHub default branch。常にリリース可能な状態 | — | `vX.Y.Z` をここに打つ |
| `develop` | 次期リリースの統合 | `release/<x.y.z>` 経由で `main` | 打たない |
| `feature/<slug>` | 1 つの変更単位 | **`--base develop`** で PR | 打たない |
| `release/<x.y.z>` | バージョン固定・最終調整 | `main`（merge commit のみ。後で `develop` へ back-merge） | `main` に `v<x.y.z>` |
| `hotfix/<x.y.z>` | 公開済みバージョンの緊急修正 | `main`（merge commit のみ。後で `develop` へ back-merge） | `main` に `v<x.y.z>` |
| `arena/<agent>` | Arena エージェントのセッション作業ブランチ | PR の head にはしない（`feature/<slug>` を切って出す） | 打たない |

`<slug>` は小文字英数字と `._-`、`<x.y.z>` は SemVer（`1.0.0-beta.1` のような pre-release も可）。
`beta-1.0` のような文字列は Zig の `build.zig.zon` に書けないので使いません。

現在の配置は `main` = リリース済み（`origin/main`・GitHub default branch）、`develop` = 次期リリースの統合先です。
`develop` は常に `main` より先を進み、リリース時に `release/*` 経由で `main` へ入ります。

## リポジトリルールセット（GitHub Rulesets）

GitHub 上では次の 3 つのアクティブなルールセットがブランチとタグを保護しています。

| ルールセット | 対象 | 強制ルール |
|---|---|---|
| `protect-main` | `main` | **merge commit のみ許可**（squash / rebase 不可・direct push 不可・PR と CI 必須）。`release/*` / `hotfix/*` の履歴と祖先関係を保持する |
| `protect-develop` | `develop` | merge / squash を許可（direct push 不可・PR と CI 必須） |
| `protect-release-tags` | `v*`（`vX.Y.Z` タグ） | 公開済みリリースタグを **immutable** として保護（上書き・削除を拒否） |

緊急時の管理者バイパスは **PR-only（Pull Request 経由のみ）** に制限されており、管理者であっても `main` や `develop` への直接 push はできません。

## ツール設定

`git flow` 本体を導入すると `git flow feature start <slug>` などが使えます。ブランチ名の正本は
このリポジトリの [`scripts/gitflow.sh`](../../scripts/gitflow.sh) で、CI は同じ表を実行します
（規約 19）。`git flow` に同じ名前を教えるには、リポジトリのローカル設定を 1 回だけ書きます:

```bash
bash scripts/gitflow.sh --init
```

書き込まれるキーは `gitflow.branch.master=main`、`gitflow.branch.develop=develop`、
`gitflow.prefix.feature=feature/`、`gitflow.prefix.release=release/`、
`gitflow.prefix.hotfix=hotfix/`、`gitflow.prefix.support=support/`、
`gitflow.prefix.versiontag=v` です。`--init` は設定を書くだけで、ブランチは作りません。

## 命名・整合性を検証する

```bash
bash scripts/gitflow.sh --check feature/window-state
bash scripts/gitflow.sh --check release/0.2.0
bash scripts/gitflow.sh --check-release-version release/0.2.0
bash scripts/gitflow.sh --check-tag v0.2.0
bash scripts/gitflow.sh                              # 現在のブランチと推奨 base を表示
bash scripts/gitflow.sh --self-test                  # CI が実行する命名・base・Issue・バージョン検証テーブル
```

`--check-release-version <head>` は `<head>` が `release/<v>` または `hotfix/<v>` のときに
`build.zig.zon` の `.version`、`src/root.zig` と `src/cli/args.zig` の `version`（`major.minor.patch` と `.pre`）、
および `CHANGELOG.md` の `## [v?<v>]` 見出しが厳格な SemVer 2.0.0 として一致しているかを検査します
（それ以外のブランチは免除）。`--check-tag <tag>` は `vX.Y.Z...` 形式と全ファイル＋`CHANGELOG.md` の一致を検査します。

このスクリプトは**ブランチを作りません**（読み取り専用）。作るのは常にオーナーまたは
[`scripts/release.sh`](../../scripts/release.sh) です。エージェントは PR の **base** を
`--base develop` で指定して出します。

## PR の base と祖先関係を検証する

CI の `gitflow-pr-base` ジョブがすべての PR で次を検査します。手元でも同じ判定を再現できます:

```bash
bash scripts/gitflow.sh --check-pr-base develop feature/window-state
bash scripts/gitflow.sh --check-release-version release/0.2.0
```

| PR base | 許可される head | 追加ガード |
|---|---|---|
| `main` | `release/<x.y.z>` / `hotfix/<x.y.z>` のみ | バージョン一致（`--check-release-version`）＋ `origin/main` が PR head の祖先（`git merge-base --is-ancestor origin/main "$PR_HEAD_SHA"`）＋ `protect-main` により merge commit のみ |
| `develop` | `feature/<slug>` / `arena/<agent>` / `release/<x.y.z>` / `hotfix/<x.y.z>` / `main`（リリース後の back-merge） | `protect-develop` により PR 必須（merge / squash） |
| `feature/*` `release/*` `hotfix/*` `arena/*` | 同じ系統の積み上げ（`arena/*` を含む） | — |

`main` が default branch であるため、`gh pr create` で `--base` を省略すると `main` 向きになり
`gitflow-pr-base` で落ちます。機能・バグ修正 PR は**必ず `--base develop`** を付けて作成してください。

## Issue 駆動開発と相互レビュー

- すべての機能・修正 PR（`release/*` / `main` / `develop` のバックマージを除く）は追跡対象 Issue から着手し、PR 本文に `Closes #<issue>`、`Fixes #<issue>`、`Resolves #<issue>`、または `Refs #<issue>` を含めます（`.github/PULL_REQUEST_TEMPLATE.md`）。
- `gitflow-pr-base` ジョブは `opened` / `synchronize` / `reopened` / `edited` の各イベントで `PR_BODY` を検証します:

```bash
PR_BODY="Closes #74" bash scripts/gitflow.sh --check-pr-issue feature/window-state
```

- [`internal/tasks/TEMPLATE.md`](../../internal/tasks/TEMPLATE.md) の `- **Issue**:`、`- **Author**:`、`- **Reviewer**:` を埋め、**作成者（Author）と別のエージェントまたは人間（Reviewer）** がレビュー・CI 確認を行います。作成者自身は自分の PR を承認・マージしません。

## リリース手順（`scripts/release.sh` と自動サイクル）

バージョンの正本は `build.zig.zon` の `.version` です。`src/root.zig`、`src/cli/args.zig`、
`CHANGELOG.md`、配布 URL・アーカイブ名、および同期台帳がすべて同じ値であることは
`scripts/gitflow.sh` と `scripts/checks/check-docs.py` が検査します。自動化スクリプト
[`scripts/release.sh`](../../scripts/release.sh) が一連の手順を担います：

```bash
bash scripts/release.sh --status                # 現在バージョン・最新タグ・back-merge 要否を確認
bash scripts/release.sh --verify 0.2.0          # manifest / CHANGELOG のバージョン整合性を検査
bash scripts/release.sh --self-test             # CI (ci-static) が実行する非破壊セルフテスト
```

1. **リリース準備**: `release/<x.y.z>` を `origin/develop` から切る（緊急修正は `--hotfix` で `origin/main` から `hotfix/<x.y.z>` を切る）:

   ```bash
   bash scripts/release.sh --prepare <x.y.z>            # または --prepare <x.y.z> --hotfix
   ```

   `--prepare` はクリーンな作業ツリーを確認し、ブランチ作成やファイル書き込みの前にメモリ上で更新内容を検証したうえで
   `build.zig.zon`、`src/root.zig`（＋テスト）、`src/cli/args.zig`（＋テスト）、`CHANGELOG.md`
   （`## [<x.y.z>] - YYYY-MM-DD` 挿入）を更新し、`python3 scripts/checks/check-docs.py --sync` を実行します。
2. **`main` への PR マージ（merge-only）**: `release/<x.y.z>`（または `hotfix/<x.y.z>`）→ `main` の PR を開き、
   3 OS CI と `gitflow-pr-base`（`--check-release-version` ＋ `origin/main` 祖先検査）が緑のうえで **merge commit** でマージします（`protect-main`）。
3. **署名・注釈付きタグの作成と push**:

   ```bash
   bash scripts/release.sh --tag <x.y.z>
   ```

   `--tag` は `origin/main` 上の 4 ファイル（`build.zig.zon`、`src/root.zig`、`src/cli/args.zig`、`CHANGELOG.md`）すべてが `<x.y.z>` と一致することを確認してから注釈付きタグ `v<x.y.z>` を作成・push します（`protect-release-tags` により `v*` タグは immutable になります）。
4. **自動リリース公開（[`Release`](../../.github/workflows/release.yml)）**:
   タグパターン `"v[0-9]+.[0-9]+.[0-9]+*"` の push のみで発火します（誤発火防止のため `workflow_dispatch` は廃止）。
   - `verify` ジョブ: `gitflow.sh --check-tag "$GITHUB_REF_NAME"` と `origin/main` 祖先検査（`git merge-base --is-ancestor HEAD origin/main`）を実行。
   - `archive` / `binary` ジョブ: ソースアーカイブ → `zig fetch` ハッシュ → 3 OS の `zts` バイナリをビルド＆検証。
   - `publish` ジョブ: `CHANGELOG.md` から該当 `$VERSION` セクションを自動抽出したノート＋インストール手順と `.z_ts` スニペットを先頭に置き、`--notes-file` と `--generate-notes` を併用して [`.github/release.yml`](../../.github/release.yml) のカテゴリ別ノート（`ignore-for-release` 除外）を追記して公開します（pre-release バージョンには自動で `--prerelease` を付与、`SHA256SUMS` 同梱）。
5. **自動 `main -> develop` back-merge PR**:
   `publish` 完了後に `back-merge` ジョブが自動実行され、`origin/main` が `origin/develop` の祖先でなければ `main -> develop` の back-merge PR を自動で開きます（権限や方針で作成がブロックされた場合は警告を出し、オーナーが手動実行できます）:

   ```bash
   bash scripts/release.sh --back-merge <x.y.z>
   ```

   `release/<x.y.z>` / `hotfix/<x.y.z>` は back-merge 完了後に削除します。

## CI が反応するブランチ

[`ci.yml`](../../.github/workflows/ci.yml) の `push.branches` は `main` / `develop` /
`feature/**` / `release/**` / `hotfix/**` / `arena/**`。どのブランチに push しても同じ
3 OS マトリクスが走ります。`ci-static` は `gitflow.sh --self-test` に加えて `release.sh --self-test` も毎回検証します。Pages と Release は `main` と `v*` タグだけです。

## Arena エージェントとの共存

- 各セッションは harness が作る `arena/<session>` ブランチで作業し、そのブランチは
  セッションの作業ログとして残します。
- PR を出すときは、エージェントがその `arena/<session>` から **`feature/<slug>` を 1 本だけ**
  切って push し、**`--base develop`** で PR を出します（`main` が default branch なので省略厳禁。`bash scripts/gitflow.sh --check-pr-base develop feature/<slug>` で検証できます）。
- これにより、エージェント間で共有される `arena/*` は触らずに、レビューとマージの単位だけを
  gitflow の命名に揃えられます。
- [`AGENTS.md`](../../AGENTS.md) と `internal/roadmap/milestones.md` のチェックボックスは
  全ブランチ共有なので編集しません。進捗は `internal/tasks/<ID>-*.md` の 1 タスク 1 ファイルに
  分けます。

## 関連

- [Jujutsu（jj）で作業する（任意）](jujutsu.md) — git ブランチとブックマークを対応させる
- [リポジトリの地図](repository-map.md)
- [ドキュメント同期台帳](doc-sync.md)
- [GitHub Actions の運用](../../internal/environment/github-actions.md)
- 変更履歴: `CHANGELOG.md`
- アプリ作者向けの依存の張り方 → [`../learn/ja/guides/package.md`](../learn/ja/guides/package.md)
