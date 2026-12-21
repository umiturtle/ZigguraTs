# Task M6-45: Pre-M7 Security Architecture — Capability-passing & safe builders

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #108
- **Branch**: `feature/m6-45-capability-types-and-safe-builders`
- **Author**: `sakana (fugu-max)` (Workers 1, 2, 4) + `claude (Arena API claude-sonnet-5-5)` (Worker 3, Phase 2 integration, review fixes) + Coordinator
- **Reviewer**: `claude (Arena API gpt-6.3-astra)` — `VERDICT: PASS` (after 2 review rounds fixing B1–B4, `check-docs.py`, and updater 8 KiB URL limit)
- **Scope**: `src/core/{safe_cast,escape,foundation,mod}.zig`, `src/rpc/codec_decode.zig`, `src/cli/{migrate,template}.zig`, `src/wasm/io_stub.zig`, `src/bundler/app.zig`, `src/docsite/{escape,main_render}.zig`, `src/tauri/{ingress,acl,acl_scope,acl_test,isolation,protocol,protocol_asset,protocol_asset_test,protocol_test,mod,plugins,opener_os,sql_engine,sql_engine_test,sql_parser}.zig`, `src/tauri/fs/{pinned,scope,commands,mod}.zig`, `src/tauri/http/{target,scope,mod,std_transport,std_transport_test,tests}.zig`, `src/tauri/updater/{std_transport,std_live_test}.zig`, `src/app_runtime.zig`, `examples/counter/src/desktop.zig`, `tests/e2e/tauri/e2e_live.zig`, `build.zig`, `zigw`, `scripts/checks/check-docs.py`, `scripts/checks/check-static-hygiene.py`, `scripts/lib/capability-hygiene.py`, `scripts/{file-size-baseline,static-hygiene-baseline,doc-sync}.json`, `docs/contributing/doc-sync{,.en}.md`, `AGENTS.md`
- **Upstream Reference**: Issue #108 body & comments 0–8
- **Next Step**: Push branch, open PR `--base develop` (`Closes #108`), and confirm 3-OS GitHub Actions CI green.

---

## 1. 目的と完了条件（Definition of Done）

- [x] Sealed unforgeable capability tokens (`AuthorizedCall`, `ValidatedOrigin`, `PinnedDir`, `PinnedTarget`, `ValidatedUrl`, `AuthorizedHttpTarget`) with private opaque pointer seals and runtime verification
- [x] Static enforcement rules in `scripts/lib/capability-hygiene.py` + `scripts/checks/check-static-hygiene.py` (`capability-token-forge`, `tauri-raw-cwd-fs`) + 12 self-test cases
- [x] Fail-closed ACL default (`AclFallback.deny_all`) in `ProtocolConfig` & `DesktopConfig`; explicit `acl.Policy` configured in `examples/counter/src/desktop.zig`
- [x] `asset://` (`protocol_asset.zig`) routed through `fs.Scope` + sealed `PinnedTarget`
- [x] FS review follow-ups: `remove(recursive=true)` scope check + iterative TOCTOU-free `deleteTreeNoFollow` (with Windows `IsDir` -> `deleteDir` fallback), `open(truncate=true)` on existing files, Windows root-relative symlink resolution, lifetime & POSIX lock doc comments
- [x] HTTP/Updater/SQL follow-ups: `AuthorizedHttpTarget` on `StdHttpTransport`, multi-candidate IPv4 pinning with failover (+ documented Zig 0.17.1 IPv6 fallback), `303` preserves `HEAD`, `StdUpdaterTransport` SSRF / manual RFC 3986 relative+normalized redirect / cancellable fail-closed `timeout_ms` / `accept_encoding=.omit` + gzip refusal / 8192B URL limit, `FileSqlDriver` path normalization, `sql_parser` left-chain depth parity
- [x] `isolation.keyFor` fail-closed (`error.InvalidKeyHex`) on non-empty invalid hex
- [x] `plugin:opener`: `mailto:` scoped ACL support and `open_path` symlink/reparse canonicalization
- [x] Shared `src/core/safe_cast.zig` and `src/core/escape.zig` with caller migrations (zero ad-hoc `@intFromFloat` left in `codec_decode.zig`, `cli/migrate.zig`, `wasm/io_stub.zig`)
- [x] M7 forward convention documented in `AGENTS.md` (§2.3 item 6)
- [x] All modified files within 800-line cap (or ratcheted baseline: `build.zig` 888→884, `plugins.zig` 906→896, `cli/main.zig` 1202→1146), `bash scripts/gate.sh` (`ALL GATES PASSED`), 0 leaks
- [x] Independent cross-review (`claude gpt-6.3-astra`, `Author != Reviewer`) `VERDICT: PASS`
- [ ] 3-OS GitHub Actions CI green on PR

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - 4 並列ワーカーによる実装（`sakana fugu-max` ×3 + `claude-sonnet-5-5` ×1）、Phase 2 統合・静的ゲート・`AGENTS.md` 規約追記（`claude-sonnet-5-5`）、独立レビュー（`gpt-6.3-astra`）による 2 ラウンドの指摘修正（B1–B4, `check-docs.py`, 8 KiB URL 上限, `raced()` fail-closed join, 独立 `/stall-body` サーバー, RFC 3986 §5.2 絶対/スキーム相対 URL ドット正規化）を完了し、最終 `VERDICT: PASS` を取得。
  - PR #140 Windows CI & レビュー全 8 項目（Blocking #1 Windows `.write_only` `openFileNoFollow` / `Commands.open` append 修正、Important #2 `PinnedDir`/`PinnedTarget` move-only doc、#3 `dirSize` `iterate()` 失敗時 FD リーク修正、#4 シール可変性境界 doc、Minor #5 `timeout_ms` doc、#6 `FileSqlDriver.sqlPathsEqual` Windows 大文字小文字非区別、#7 `desktopEntry` `comment.len == 0` ガード復元、#8 `max_url_len = 8192` vs `norm_buf = 2048` 注釈）を `claude-sonnet-5-5` で修正し、独立レビュアーサブエージェント（`Author != Reviewer`, `88d0c094`）で **`VERDICT: PASS`** を取得。
  - `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh` (`ALL GATES PASSED`, perf 12/15, `known_debt=3`), `check-os-boundary.py --strict` (0 findings), `check-file-sizes.py` (`commands.zig` 1147 <= 1148), および `x86_64-windows-gnu` / `aarch64-macos` `--test-no-exec` 通過確認済み。
- **作業中・直前の状態**:
  - PR #140 への Push・返信コメント投稿・3 OS GitHub Actions CI（Windows 含む）のグリーン確認を実行中。

---

## 3. 設計判断・技術メモ・ハマりどころ

- **IPv6 直接ピン留め制約 (Zig 0.17.1 stdlib)**: `Io.net.HostName` が `:` を拒否し、`std.http.Client.Connection.{Plain,Tls}` とその `create` が非公開のため、プレ接続済み IPv6 ストリームをラップできない。IPv4 は最大 16 候補の直接ピン留め＋フェイルオーバーを実装済み。IPv6-only（または IPv4 全滅後の IPv6）経路は名前接続後に `socket.address` を検証し、プライベート IP なら HTTP バイト送信前に切断・`PrivateAddressBlocked` を返すフォールバックを `src/tauri/http/std_transport.zig` に明記した。
- **既存の `tauri-raw-cwd-fs` ベースライン (7 件 / 5 ファイル)**: ユーザー入力パスではない既存内部用途（`asset_scope.zig`: 1, `config_import.zig`: 1, `deep_link_os.zig`: 3, `plugins.zig`: 1, `updater/fs_installer.zig`: 1）のみ `scripts/baselines/static-hygiene.json` にベースライン登録し、新規混入を機械的にブロック。`protocol_asset.zig` は `PinnedTarget` 経由となり 0 件。
- **排他ファイルスコープ**: `src/webview/*`, `src/tauri/menu/*`, `src/tauri/tray/*`, `src/bridge/*` への変更はゼロ。
- **環境注記**: VM 上で `sakana`（`fugu-max`）と `claude`（Arena API: `claude-sonnet-5-5` / `gpt-6.3-astra`）を併用し、後半の統合・修正・独立レビューは Arena API に寄せて `sakana` 残量を温存した。
