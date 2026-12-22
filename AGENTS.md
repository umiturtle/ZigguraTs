# AGENTS.md — ziggurats（Tauri in Zig）開発憲法・エージェント運用ハブ

> **このファイルは、すべての AI エージェント（新規チャット開始時・コンテキスト圧縮による記憶リセット直後・並列稼働中）が最初に読むエントリーポイントです。**
> **注意**: 並列エージェント間のマージコンフリクトを防ぐため、**このファイルに個別タスクの進捗ログを書き込んではいけません。**

---

## 0. 最初の 30 秒ルーチン（新チャット開始時 / 記憶リセット直後）

記憶がない状態・新しいチャット環境に入ったら、**推測で動く前に必ず以下の順で現状を復元すること**：

```bash
# Step 1: 現在ブランチ・自分が触っていたタスク・他の並列エージェントの稼働状況を一括把握（0.3秒）
bash scripts/status.sh

# Step 2: ゼロ設定ラッパーで全単体テストを高速実行（キャッシュ0バイトの新チャット初回でも約5秒、2回目以降 0.02秒！）
./zigw quick-test

# Step 3: コミット・Push 前の必須チェック（ドキュメント構造検査 + Zig フォーマット検査）
python3 scripts/checks/check-docs.py && ./zigw fmt --check src/ build.zig build.zig.zon
python3 scripts/checks/check-file-sizes.py   # 1 ファイル 800 行上限（§2.3-5）
```

---

## 1. 記憶喪失対策 ＆ 並列マルチエージェント協調プロトコル（最重要）

このプロジェクトでは **① 1 エージェント内でも一定間隔でコンテキスト（記憶）が飛ぶ** こと、かつ **② 複数のエージェントが別ブランチで同時に並列稼働する** ことを前提にリポジトリ構造を設計しています。

### 1.1 絶対禁止事項（マージコンフリクト防止）

- ❌ **ルート直下に単一の `memory.md` / `PROGRESS.md` / `TODO.md` を作らない・追記しない**（`scripts/checks/check-docs.py` と CI で機械的にブロックされます）。
- ❌ **`AGENTS.md` や `internal/roadmap/milestones.md` のチェックボックスをタスク完了のたびに書き換えない**（全並列ブランチが同じ行を編集して PR マージ時に衝突するため）。

### 1.2 分割ファイル（Sharded Files）による状態・記憶管理ルール

アプリ作者向けの公開ドキュメントは [`docs/`](docs/INDEX.md)、コントリビュータ・AI エージェント向けの内部記憶（設計書・ADR・ロードマップ・タスク・環境）は [`internal/`](internal/README.md) に完全分離しています。すべての作業状態・引き継ぎメモ・設計書は **「1 タスク / 1 モジュール / 1 意思決定 ＝ 1 独立ファイル」** として `internal/` 配下に配置します（公開ドキュメントサイトや検索索引には含まれません）：

| 種類 | 配置パス | 更新ルール（コンフリクト回避） |
|---|---|---|
| **タスク進捗 & 作業記憶（チェックポイント帳）** | [`internal/tasks/TEMPLATE.md`](internal/tasks/TEMPLATE.md) をコピーして<br>`internal/tasks/<ID>-<slug>.md` を作成 | **自分の担当タスクファイル 1 つだけ**を作成・更新する。他人のタスクファイルは触らない。完了後は `archive/` へ移動。 |
| **サブシステム設計書** | `internal/architecture/<module>.md`<br>（全体図は [`internal/architecture/00-overview.md`](internal/architecture/00-overview.md)） | 担当サブシステム専用ファイルを新規作成・編集する。 |
| **技術的判断・知見（ADR）** | `internal/decisions/<NNNN>-<slug>.md`<br>（例: [`0001`](internal/decisions/0001-zig-017-and-sharded-agent-workflow.md)） | **追記専用（Add-only）** で新しい番号のファイルを追加する。 |
| **環境・CI ナレッジ** | [`internal/environment/arena-and-caching.md`](internal/environment/arena-and-caching.md)<br>[`internal/environment/github-actions.md`](internal/environment/github-actions.md) | ツールチェーン・CI 構成変更時のみ更新する。 |

### 1.3 並列エージェントのタスク着手（分散ロック）フロー

1. **`bash scripts/status.sh` を実行**し、`[4] Parallel Agents Radar` に表示される **リモートブランチ** と **Open PR** を確認する。他エージェントが既に触っている `internal/tasks/<ID>-*.md` や `src/<module>/` には手を出さない。
2. 自分が担当するタスクの `internal/tasks/<ID>-<slug>.md` を作成し、ヘッダを `- **Status**: in_progress` / `- **Branch**: feature/<slug>`（または作業ブランチ）にして早期に共有する（これにより他エージェントの `status.sh` 上で即座にロックが可視化される）。
3. **記憶飛び（コンテキストリセット）に備えるチェックポイント習慣**:
   - 調査完了時・設計確定時・サブテスト通過時・ハマり原因特定時の区切りごとに、担当 `internal/tasks/<ID>-<slug>.md` の **`Current State` / `Decisions & Notes` / `Next Step` を具体的に更新してこまめにコミット**する。
   - これにより、いつ記憶が飛んでも次のターンで `bash scripts/status.sh` を 1 回叩くだけで直前の思考と次の 1 手が 100% 復元される。
4. **コード側の衝突最小化ルール**:
   - 各モジュールは `src/<module>/mod.zig` 以下に自己完結させ、単体テストもモジュール内から走らせるように書く。
   - 共有ファイル（`build.zig` / `src/root.zig`）への変更は最小限の 1 エントリ追加に留め、アルファベット順を維持する。
5. **gitflow + Issue 駆動 + リリースサイクルに沿った PR**:
   - GitHub 上のデフォルトブランチは **`main`** であり、`protect-main`（merge commit のみ）・`protect-develop`・`protect-release-tags`（`v*` 不変）のルールセットが有効です。
   - すべての機能・修正変更は GitHub Issue から着手し、`internal/tasks/<ID>-<slug>.md` に `- **Issue**: #<number>`、`- **Author**:`、および **別のエージェント/人による** `- **Reviewer**:` を記録する（作成者自身は承認・マージしない）。
   - `feature/*` の PR は **必ず `--base develop` を明示** し、PR 本文に `Closes #<issue>` / `Fixes #<issue>` / `Resolves #<issue>` / `Refs #<issue>` を含める。`bash scripts/gitflow.sh --check-pr-base develop feature/<slug>` と `bash scripts/gitflow.sh --check-pr-issue feature/<slug>`、および CI の `gitflow-pr-base` が検証する。詳細は [`docs/contributing/gitflow.md`](docs/contributing/gitflow.md)。
   - バージョン更新・タグ付け・back-merge は [`scripts/release.sh`](scripts/release.sh)（`--prepare` / `--verify` / `--tag` / `--back-merge` / `--self-test`）を使用する。

---

## 2. 毎チャット環境リセット（キャッシュ揮発）への最適運用

Arena サンドボックスでは **新しいチャット（ブランチ）ごとにコンテナが新規作成され、`/usr/local`・`~/.local`・`~/.cache/zig`・`.zig-cache`・`target` が毎回リセットされます**。無駄な待ち時間を出さないため、以下の仕組みを徹底してください（詳細計測データは [`internal/environment/arena-and-caching.md`](internal/environment/arena-and-caching.md) 参照）。

### 2.1 LLVM / コンパイラ仕様の事実確認（検証済み）

- **PyPI 版 `ziglang==0.17.1` には `LLVM 22.1.8` / `Clang 22.1.8` / `LLD` / `llvm-ar` が完全同梱（静的リンク）されています。**
  - `-O ReleaseFast` / `-O ReleaseSmall` / `-fllvm`、C/C++ コンパイル（`./zigw cc` / `./zigw c++`）、クロスコンパイル（`x86_64-windows-gnu`, `aarch64-macos`, `wasm32`）すべて単体で動作します。

### 2.2 必要なプロファイルだけをオンデマンド導入する（毎回フル導入しない！）

| 作業内容 | 実行コマンド | 実測所要時間（コールド時） | 導入・実行されるもの |
|---|---|---|---|
| **通常の Zig 実装・全単体テスト（全体の 8 割）** | `./zigw quick-test` | **初回 約 8.5 秒**（Zig 導入 3.5s + テスト 5.0s）<br>**2回目以降 `0.02 秒`（19ms）** | Zig `0.17.1` 自動導入 + `src/root.zig` テストスイート直接実行（94秒かかる `std.Build` ランナーのビルドをバイパス！） |
| **上流 `vendor/` コード参照** | `bash scripts/setup-toolchains.sh --submodules` | 約 3 秒（未展開時のみ） | `vendor/{tauri,wry,tao}` 浅い展開 |
| **Linux GTK3 / WebKit2GTK ネイティブリンク** | `bash scripts/setup-toolchains.sh --sysroot` | 約 8 秒（ビルド実行は **+4.8 秒**） | Debian 12 `gtk+-3.0` (`3.24`), `webkit2gtk-4.1` (`2.50`), `pkg-config` |
| **Rust リファレンスビルド / FFI 差分テスト** | `bash scripts/setup-toolchains.sh --rust` | 約 8 秒 | Rust `1.99.0` (`rustc`, `cargo`, `rustfmt`, `clippy`, `wasm32` std) |
| **全環境フル検証** | `bash scripts/setup-toolchains.sh --verify` | 初回 約 20 秒 | 上記すべて + GTK3/WebKit2GTK/Rust FFI 実リンク実行検証 |

### 2.3 高速ビルドを維持する Zig 0.17 必須コーディング規約

1. **ローカルチャットでは `./zigw quick-test` / `./zigw build-exe` を主軸にし、`zig build test` は `build.zig` 変更時または GitHub Actions で検証する**
   - 空キャッシュから `zig build` を叩くと、本体のコンパイル前に巨大な `std.Build` ランナー自身のビルドだけで **約 94 秒** かかります。
   - 一方、`./zigw quick-test`（`zig test src/root.zig`）や `./zigw build-exe` はキャッシュ完全ゼロの状態からでも **4.8〜5.0 秒、2回目以降は 0.02 秒** で完了します（`src/root.zig` から全サブモジュールのテストが辿れるよう `test { _ = @import("..."); }` を維持すること）。
   - `build.zig` 自体のビルド検証は、永続 `actions/cache@v4` が効く GitHub Actions（macOS 19秒〜）が Push ごとに自動検証します。
2. **`@cImport` は廃止済み & 巨大ヘッダの `addTranslateC` も原則禁止**
   - Zig `0.17.1` では `@cImport` は文法廃止済みです。
   - さらに `gtk/gtk.h` や `webkit2/webkit2.h` を `b.addTranslateC` で毎回パースさせると、キャッシュ揮発環境では **毎回 +50 秒** のペナルティが発生します。
   - **鉄則**: コア層は **`link_libc = false`（Pure Zig）** を厳守し、OS ネイティブ C ライブラリ（GTK3 / WebKit2GTK 等）の境界は **必要な C 関数・構造体のみを `extern fn ... callconv(.c)` で明示した Pure Zig バインディングファイル** として `src/` にコミットすること（コールドリンクが **2 秒** で完了します）。
3. **明示的 `Allocator` ＆ メモリリークゼロ**
   - すべてのテストで `std.testing.allocator` を使用し、1 バイトのリークも残さない。
4. **Rust `staticlib` リンク時は `mod.linkSystemLibrary("gcc_s", .{})` を付与する**。
5. **1 ファイル 800 行まで（機械ゲート）**
   - `src/` と `scripts/` 配下の `.zig` / `.m` / `.py` / `.sh`、およびルート `build.zig` は **800 行以下** に保つ。超えそうなら同ディレクトリの責務別ファイルに分割し、公開 API は元のファイルから re-export する（テストは `test { _ = @import("..."); }` で配線。例: `src/rpc/codec.zig`, `src/tauri/window.zig`）。
   - `python3 scripts/checks/check-file-sizes.py` が CI（`ci-static`）で検査する。800 行超の既存ファイルは [`scripts/baselines/file-size.json`](scripts/baselines/file-size.json) に記録され、**記録値より増やすと失敗**（縮小のみ許可）。縮めたら `--ratchet` で記録値を下げ、800 行以下になったエントリは削除する。新規ファイルをベースラインに追加して逃がしてはいけない。
6. **M7 以降の特権プラグインは封印済み Capability トークンを受け取る（Forward Convention）**
   - `opener` / `sql` / `updater` / `autostart` / `global-shortcut` など、OS・ネットワーク sink に到達する新規プラグインは、生の `[]const u8` ではなく **`AuthorizedCall`（IPC 入口: `src/tauri/ingress.zig`）、`PinnedDir` / `PinnedTarget`（ファイル: `src/tauri/fs/pinned.zig`）、`ValidatedUrl` / `AuthorizedHttpTarget`（HTTP: `src/tauri/http/target.zig`）** を引数に取ること。
   - トークンを `undefined` / `@ptrFromInt` で偽造しない・`src/tauri/` で生の `Io.Dir.cwd().openFile` / `readFileAlloc` を呼ばない。`python3 scripts/checks/check-static-hygiene.py`（`capability-token-forge` / `tauri-raw-cwd-fs`、実装は `scripts/lib/capability-hygiene.py`）が機械的に拒否する。

---

## 3. GitHub Actions の積極活用ルール

ローカル環境（Linux ヘッドレスのみ等）の制約は **GitHub Actions ([`.github/workflows/ci.yml`](.github/workflows/ci.yml))** で補完します（詳細は [`internal/environment/github-actions.md`](internal/environment/github-actions.md) 参照）：

1. **永続キャッシュ付き `zig build test` & 3大 OS マトリクス検証 (`ci-linux` / `ci-macos` / `ci-windows`)**:
   - `actions/cache@v4` により `~/.cache/zig` と `.zig-cache` を永続保持するため、CI 上では高速（macOS 実測 **19 秒**）に完了します。
   - **Linux**: `xvfb-run` 下での実 GTK3 ウィンドウ生成・WebKit2GTK レンダリング検証
   - **macOS (`arm64`)**: Cocoa / `WKWebView` ネイティブコードのビルド・実行検証
   - **Windows (`x86_64`)**: Win32 / `WebView2` ネイティブコードのビルド・実行検証
2. **CI ログ確認と Check Run Summary**:
   - **注意**: `gh run view --log` は外部ログホストへのリダイレクトがブロックされる場合があるため、**必ず `bash scripts/ci/ci-logs.sh <run_id>`** を使用して Check Run Summary・コンパイルエラーを取得すること：
   ```bash
   gh pr checks <pr> --watch --interval 15
   bash scripts/ci/ci-logs.sh <run_id>
   ```

---

## 4. アーキテクチャ・開発手法・ドキュメント索引

### 4.1 必読ドキュメントリンク

- 📚 **利用者向けドキュメント全体索引**: [`docs/INDEX.md`](docs/INDEX.md)（[`docs/INDEX.en.md`](docs/INDEX.en.md)）
- 🔧 **内部メンテナ・エージェント資料ハブ**: [`internal/README.md`](internal/README.md)
- 📖 **Tauri v2 使い方リファレンス**: [`docs/reference/tauri-usage.md`](docs/reference/tauri-usage.md)
- 🔬 **Tauri v2 内部実装完全解剖**: [`internal/architecture/tauri-internals.md`](internal/architecture/tauri-internals.md)
- 🏗️ **全体アーキテクチャ & 上流 `vendor/` 対応表**: [`internal/architecture/00-overview.md`](internal/architecture/00-overview.md)
- 🌐 **公開ドキュメントサイト**: `./zigw build docs` で生成（設計は [`internal/architecture/documentation-site.md`](internal/architecture/documentation-site.md)）
- 🗺️ **マイルストーン定義**: [`internal/roadmap/milestones.md`](internal/roadmap/milestones.md)
- 🌿 **ブランチ運用（gitflow）**: [`docs/contributing/gitflow.md`](docs/contributing/gitflow.md)（`main` / `develop` / `feature` / `release` / `hotfix` と PR base）
- 🧪 **Jujutsu（jj）任意運用**: [`docs/contributing/jujutsu.md`](docs/contributing/jujutsu.md)（git が正本。エージェントと CI は git 手順のまま）
- 📝 **タスク・記憶チェックポイント雛形**: [`internal/tasks/TEMPLATE.md`](internal/tasks/TEMPLATE.md)
- ⚡ **Arena 実行環境・キャッシュ最適化詳細**: [`internal/environment/arena-and-caching.md`](internal/environment/arena-and-caching.md)
- 🔄 **GitHub Actions 運用・オフロード詳細**: [`internal/environment/github-actions.md`](internal/environment/github-actions.md)

### 4.2 品質基準と開発姿勢

1. **上流コード精読ファースト**: 推測で仕様を作らず、必ず `vendor/tauri`・`vendor/wry`・`vendor/tao` の該当実装を読んでから設計・実装する。
2. **TDD / 差分テスト / ベンチマーク駆動**:
   - ロジック実装は **TDD（🔴 RED → 🟢 GREEN → 🔵 REFACTOR → 📝 COMMIT）** で進め、公開関数あたり **最低 5〜10 ケース以上**（正常系・異常系・境界値・セキュリティ境界・アロケーション失敗）のテストを書く。
3. **「言わなきゃいけないことを言う」**:
   - 設計上の矛盾、上流仕様の落とし穴、テスト不足、パフォーマンス悪化を見つけた場合は曖昧にせず明確に指摘・提案する。
4. **コミット規約**:
   - 1 コミット = 1 つの明確でテスト通過済みの変更とし、Conventional Commits（`feat`, `fix`, `docs`, `test`, `perf`, `refactor`, `chore`, `ci`）に従う。

---

## 5. マルチエージェント並列実行プレイブック（標準運用フロー）

外部エージェント・人間コントリビュータを含め、複数タスクを衝突なく並列実行するための実運用プロトコルです。

1. **空きタスク確認 & Issue クレーム**:
   - `bash scripts/status.sh` と `gh issue list --state open` で他エージェントの担当 `internal/tasks/*.md` / Open PR / 排他スコープと衝突しないことを確認する。
   - 担当する GitHub Issue にコメントして着手を宣言し、依存 Issue（Blocked-by）が未マージなら完了を待つ。
2. **隔離ワークツリー作成（`origin/develop` 基点）**:
   - 共有クローンを直接汚さず、タスクごとに独立した Git worktree を `/tmp/` 配下に作成する：
   ```bash
   git fetch origin --prune
   git worktree add -b feature/<slug> /tmp/wt-zts-<slug> origin/develop
   ```
   - `arena/*` セッションブランチ配下で動かす場合も、PR 用に `feature/<slug>` を 1 本だけ切る。
3. **タスクシート作成 & チェックポイント更新**:
   - `internal/tasks/TEMPLATE.md` を `internal/tasks/<ID>-<slug>.md` にコピーし、`- **Issue**: #<n>`・`- **Status**: \`in_progress\``・`- **Branch**: feature/<slug>`・`- **Author**:`・`- **Reviewer**:`（別担当者）・`- **Scope**:`・`- **Next Step**:` を最新化する（完了後は `archive/` へ移し `- **Status**: \`done\`` とする）。
4. **実装 & ローカル全ゲート検証（Push 前必須）**:
   ```bash
   ./zigw quick-test
   python3 scripts/checks/check-docs.py --sync && python3 scripts/checks/check-docs.py   # doc/docsite 変更時
   python3 scripts/checks/check-file-sizes.py --self-test && python3 scripts/checks/check-file-sizes.py
   python3 scripts/checks/check-os-boundary.py --self-test && python3 scripts/checks/check-os-boundary.py --strict
   bash scripts/gitflow.sh --self-test && bash scripts/release.sh --self-test
   ./zigw fmt --check src/ tests/ examples/ build.zig build.zig.zon examples/counter/build.zig.zon
   ```
5. **独立クロスレビュー（Author != Reviewer）**:
   - 作成者（Author）とは別のエージェントまたは人間が差分（`git diff`）と設計整合性・ローカルゲート再実行を確認し、タスクシートと PR 本文の `- **Reviewer**:` に記録する。作成者自身は承認・マージしない。
6. **PR 作成（`--base develop` 明示必須）**:
   - リポジトリのデフォルトブランチは `main` のため、feature PR は必ず `--base develop` を明示し、PR 本文に `Closes #<n>` と検証結果を記載する：
   ```bash
   git push -u origin feature/<slug>
   gh pr create --base develop --head feature/<slug> --title "..." --body "..."
   ```
7. **CI 監視 → Worktree-safe マージ → クリーンアップ**:
   - `gh pr checks <pr> --watch --interval 15` で 3 OS + 静的ゲート完了を待ち、失敗時は `bash scripts/ci/ci-logs.sh <run_id>` で診断する。
   - `mergeStateStatus == "CLEAN"` を確認し、**アクティブ worktree 上では `--delete-branch` を付けずに** `gh pr merge <pr> --merge` を実行する（リモートブランチは GitHub 側の `delete_branch_on_merge` で自動削除される）。
   - マージ後は主クローンを最新化し、ワークツリーを削除する：
   ```bash
   git -C <main-clone> worktree remove /tmp/wt-zts-<slug>
   git -C <main-clone> worktree prune
   git -C <main-clone> branch -d feature/<slug>
   git -C <main-clone> fetch origin --prune && git -C <main-clone> checkout develop && git -C <main-clone> merge --ff-only origin/develop
   ```

