# Task M6-19: オプトインの PureZig プラグイン（`plugin:http` / `plugin:updater` / `plugin:deep-link`）

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Branch**: `feature/opt-in-http-updater-deeplink`
- **PR Head**: `feature/opt-in-http-updater-deeplink`（base: `develop`）
- **Issue**: #48
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/tauri/http/`, `src/tauri/updater/`, `src/tauri/deep_link.zig`, `src/tauri/mod.zig`
- **Upstream Reference**: `@tauri-apps/plugin-http` / `plugin-updater` / `plugin-deep-link`（v2）
- **Next Step**: Reviewer が差分を確認し、3 OS CI がグリーンであることを確かめてから `develop` へマージする。

---

## 1. 目的と完了条件（Definition of Done）

- [x] 3 プラグインを `src/tauri/mod.zig` から `HttpCommands` / `HttpState` / `HttpScope` / `UpdaterCommands` / `UpdaterState` / `DeepLinkCommands` / `DeepLinkState` として公開（`tauri.mergeSchema` = `rpc.merge`）。`CorePluginsSchema` / `CorePluginStates` には**追加しない**（オプトイン）
- [x] `plugin:http`: `fetch` / `fetch_send` / `fetch_cancel` / `fetch_read_body` / `fetch_cancel_body`。リクエストとボディは `HandlePool` の世代付きハンドル
- [x] `HttpScope`: allow/deny glob（deny 優先・allow 空は全拒否）、SSRF ガード（loopback / private / link-local / IPv4-mapped / NAT64 / 10 進・16 進ホスト）、リダイレクト方針（`deny` / `same_origin` / `in_scope`、各ホップで再検査）、ホップ上限、応答サイズ上限、メソッド・ヘッダ検証
- [x] `plugin:updater`: `check` / `download_and_install`。Tauri v2 静的 JSON マニフェスト、`std.SemanticVersion`、任意の `sha256`、Ed25519（生 base64 64 byte / minisign `Ed`・`ED` / base64 包み、key id・trusted comment 検証）。改ざん・別鍵・ダウングレードは fail closed
- [x] `plugin:deep-link`: スキーム allowlist、CR/LF・制御文字・空白・非 ASCII・`%00`/`%0A`/`%0D`・`javascript:`/`file:` 等を拒否。`get_current` / `is_registered`、`receiveUrl` が `deep-link://new-url` を `EventBus` へ発行
- [x] 送受信は差し替え可能な `Transport` VTable。テストはモックのみ（ネットワーク・OS 依存なし）、`std.testing.allocator` + `checkAllAllocationFailures` でリーク 0
- [x] 変更・新規 `.zig` はすべて 600 行以下
- [x] `./zigw quick-test` / `check-docs.py` / `check-os-boundary.py` / `gitflow.sh --self-test` / `fmt --check` / `build docs`（`api_undoc=0`）/ Windows クロスビルド
- [ ] GitHub Actions（Linux Xvfb / macOS / Windows）でのグリーン確認

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - 実装とテスト一式。ローカルゲートはすべてパス。
- **作業中・直前の状態**:
  - レビュー待ち。

---

## 3. 設計判断・技術メモ・ハマりどころ

- TLS / ソケットは持たない。`Transport` をアプリが注入する（ネイティブ HTTP クライアント、ホスト経由のプロキシ、テストではモック）。トランスポートはリダイレクトを自分で辿ってはいけない（スコープ検査を各ホップで行うため）。
- DNS rebinding はホスト名だけでは防げないため、名前解決するトランスポートは解決後のアドレスに `http.scope.isPrivateHost` を適用すること。
- `fetch_read_body` は JSON で返すため本文チャンクは base64（`data`）＋ `done`。
- `EventBus.emit` の scratch はアリーナ前提（個別 free しない）なので、`receiveUrl` は一時アリーナを使う。
- minisign の trusted comment 検索は `"\ntrusted comment: "` で行う（`untrusted comment:` 内の部分一致を避ける）。
- `plugins.zig` は 600 行超のため変更しない（`SingleInstanceCommands` は既存のまま）。
