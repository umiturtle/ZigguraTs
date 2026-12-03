# Task M6-10: リポジトリ衛生と `Engine` ディスパッチの重複削減

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Branch**: `feature/repo-hygiene-cleanup`
- **PR Head**: `feature/repo-hygiene-cleanup`（base: `develop`）
- **Issue**: #36
- **Author**: Claude Code / ArenaAPI
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `.gitignore`, `scripts/__pycache__/`, `src/webview/mod.zig`, `src/root.zig`, `src/app_runtime.zig`, `src/webview_host.zig`, `build.zig`, `zigw`, `.github/ISSUE_TEMPLATE/`, `.github/PULL_REQUEST_TEMPLATE.md`, `scripts/doc-sync.json` + `docs/contributing/doc-sync{,.en}.md`（`build.zig` 変更に伴う `--sync`）
- **Upstream Reference**: なし（内部リファクタリング）
- **Next Step**: Reviewer が差分を確認し、3 OS CI がグリーンであることを確かめてから `develop` へマージする。

---

## 1. 目的と完了条件（Definition of Done）

- [x] 追跡されていた `scripts/__pycache__/*.pyc` を削除し、`.gitignore` に `**/__pycache__/` と `*.pyc` を追加
- [x] `Engine` の同一呼び出し 4 分岐を `inline else => |b| b.<method>(...)` に集約（公開シグネチャ・`///` は不変）
- [x] `src/root.zig` の重複 `test {}` を 1 つに統合し、古い「GTK のみ / future macOS/Windows」コメントを更新
- [x] `build.zig` の `linkWebviewNativeDeps` から未使用の `b_inner` を削除し、`zts_webview` 本体もこれを使ってリンクライブラリ一覧を 1 箇所に集約
- [x] `./zigw quick-test` に `src/build_tools/assets.zig` を追加
- [x] `.github/ISSUE_TEMPLATE/`（`config.yml` / `task.yml` / `bug_report.yml`）と PR テンプレートの Issue リンク・Author/Reviewer 欄
- [x] `./zigw quick-test` / `python3 scripts/check-docs.py` / `python3 scripts/check-os-boundary.py` / `bash scripts/gitflow.sh --self-test` / `./zigw fmt --check` がパス
- [ ] GitHub Actions（Linux Xvfb / macOS / Windows）でのグリーン確認

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - 上記 6 項目の実装とローカル検証。
  - `Engine` の全公開メソッドを `x86_64-windows-gnu`（WebView2）/ `aarch64-macos`（WKWebView）/ `x86_64-linux-gnu`（GTK）で `build-obj -fno-emit-bin` により解析し、エラーなしを確認。
- **作業中・直前の状態**:
  - レビュー待ち。

---

## 3. 設計判断・技術メモ・ハマりどころ

- 無効化されたバックエンドのフィールド型は `noreturn` だが、Zig 0.17 の `inline else` は `noreturn` ペイロードの分岐を生成しないため、旧来の `if (comptime has_native_*) ... else unreachable` は不要。
- `deinit`（mock の解放）、`setMessageHandler` / `setWindowStateHandler` / `setCloseHandler`（フィールド代入）、`preflightCount` / `runtimeVersion`（バックエンド固有の既定値）、`nativeHandle`（mock は親ハンドルを返す）はバックエンドごとの処理が異なるため明示的な分岐のまま残した。
- `macos_shim.m` の `addCSourceFile` は `zts_webview` モジュールにのみ付ける（消費側モジュールはライブラリ一覧だけを共有）。
