# Task M6-14: P1 実用 CLI UX とランタイムのエッジケース修正

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Branch**: `feature/fix-p1-cli-and-runtime-ux`
- **PR Head**: `feature/fix-p1-cli-and-runtime-ux`（base: `develop`）
- **Issue**: #42
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/cli/main.zig`, `src/cli/project.zig`, `src/bridge/server.zig`, `src/tauri/window.zig`
- **Upstream Reference**: Tauri v2 `@tauri-apps/api/window`（`getAllWindows` / `setSizeConstraints` / `availableMonitors`）
- **Next Step**: Reviewer が差分を確認し、3 OS CI がグリーンであることを確かめてから `develop` へマージする。

---

## 1. 目的と完了条件（Definition of Done）

- [x] `zts init`（ディレクトリ省略 = `.`）が実パスを解決し、カレントディレクトリ名からパッケージ名を導出（`project.initNameSource` + テスト）
- [x] `zts migrate` が `zts init` と同じ `project.releaseSource` を使い、リリースバイナリでは `.url`/`.hash` を書く（テスト）
- [x] `zts dev` の CSS ホットスワップ: 置換した全 `<link>` を読み込み完了時に削除し、`new URL()` + `searchParams.set('zts', …)` でクエリを更新（テスト）
- [x] `zts package --binary /abs/path` を `project.binaryPath`（`isAbsolute` 判定）で破壊しない（テスト）
- [x] `zts doctor`: `dependencyPath`/`dependencyUrl` を `.z_ts = .{ … }` の均衡ブロック内に限定（後続 `.other` の `.url` 回帰テスト）、`zig version` を実行し `< 0.17` を失敗として報告（`project.checkZigVersion` + テスト）
- [x] `BridgeServer`: 待ち受けアドレスファミリで `accept()` を起こす（`::1` / `127.0.0.1`）、IPv6 の `baseUrl()` は `http://[::1]:port`、一時的な `accept()` エラーでループを止めない（`acceptAction` + テスト）
- [x] `plugin:window`: `get_all_windows` は 0 枚で `[]`、`set_size_constraints` は `null` 側を解除、`available_monitors` は `MonitorsUnavailable` を返す（テスト）
- [x] `./zigw quick-test` / `check-docs.py` / `check-os-boundary.py` / `gitflow.sh --self-test` / `fmt --check` / `build docs`（`api_undoc=0`）/ Windows クロスビルド
- [ ] GitHub Actions（Linux Xvfb / macOS / Windows）でのグリーン確認

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**: 上記 7 項目の実装とローカル検証。
- **作業中・直前の状態**: レビュー待ち。

---

## 3. 設計判断・技術メモ・ハマりどころ

- `main.zig` は `zts_cli_options` に依存し `src/cli/mod.zig` のテストルートに入らないため、判定ロジックは純粋関数として `project.zig` に置き、`main.zig` は IO だけを行う。
- `std.Io.net.Server.AcceptError` に `ConnectionResetByPeer` は存在しない。`ConnectionAborted` / `ProtocolFailure` / `BlockedByFirewall` / `WouldBlock` は即リトライ、fd/リソース枯渇は 50 ms バックオフ、`SocketNotListening` / `NetworkDown` / `Unexpected` / `Canceled` で停止する。
- `set_size_constraints` は JSON 上「省略」と「明示的な `null`」を区別できないため、Tauri と同じく「指定されなかった側は解除」として常に min/max の両方を Host に送る。
- `dependencyBlock` は文字列リテラル内の `{`/`}` を無視し、`.z_ts_extra` のような接頭一致を除外する。
