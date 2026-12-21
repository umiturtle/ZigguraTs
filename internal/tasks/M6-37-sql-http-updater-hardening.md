# Task M6-37: Pre-M7 Critical Concurrency, Security & Perf Hardening (`sql`, `http`, `updater`)

- **Status**: `review`
- **Issue**: #94
- **Branch**: `feature/m6-37-sql-http-updater-hardening`
- **Author**: `Antigravity (zts-worker SQL/Updater + HTTP)`
- **Reviewer**: `zts-reviewer (48ae13c8) — VERDICT: PASS`, `zts-reviewer (85a4439d) — VERDICT: PASS (PR #135 fixes)`
- **Scope**: `src/tauri/sql*.zig`, `src/tauri/http/*.zig`, `src/tauri/updater/*.zig`
- **Upstream Reference**: `vendor/tauri` (`plugin-sql`, `plugin-http`, `plugin-updater`)
- **Next Step**: Push PR #135 fix commits, verify 3-OS GitHub Actions CI passes cleanly, reply on PR #135, and await maintainer review/merge.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `FileSqlDriver` / `SqlState` / `sql_parser` / `sql_eval`: `Io.Mutex` 同期、`conns` スロット再利用（`steady-file-sql-conn-reuse` `4296B -> 0B`）、`dirty` フラグ＋ストリーミング `persist`＋ユニーク一時ファイル＋`file.sync`＋親ディレクトリ `fsync`＋`persist` 失敗時ロールバック、`rowid_index`＋高速 `UPDATE`（`boundary-file-sql-1000-row-update` `219ms -> 0ms`）、事前バインド列解決＋`LIMIT` 短絡、`std.math.cast`＋再帰深度上限（64）、`InMemorySqlDriver` テスト限定化
- [x] `plugin:http`: `HttpState.readBody`/`closeBody` 終了処理整理＋`Body.VTable.cancel`＋`active_ops` 参照カウント、接続前 Post-DNS 非同期解決＋IPv4 ピン留め SSRF 対策、`HttpCommands.fetch` およびリダイレクトでの `acl.scopeAllowsUrl` 強制、クロスオリジンリダイレクトでの `Authorization`/`Proxy-Authorization`/`Cookie` 除去、`isPrivateHost` fail-closed 化＆混在 Hex/Octal IPv4 遮断、`OpenBody.arena` 冗長コピー除去
- [x] `plugin:updater`: `UpdaterState` `pending_arena` UAF 解消（`UpdateInfo.clone`/`deinit`＋`pending_gen`＋ロック下スナップショット）、ユニーク一時ファイルへの直接ストリーミングダウンロード＋単一パス逐次ハッシュ/署名検証（`StreamVerifier`）＋8192B リダイレクトバッファ対応、`AtomicFileInstaller` の `moveAside` 欠損ウィンドウ排除＋ユニーク一時ファイル衝突リトライ＋親ディレクトリ `fsync`、`testMinisign*` テスト限定化
- [x] 単体テスト・並行性テスト・OOM テスト・クロスコンパイル（`x86_64-windows-gnu`, `aarch64-macos`）・非テスト `ReleaseSafe` `build-obj` パス
- [x] `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh`（`ALL GATES PASSED`）＆ `python3 scripts/checks/check-os-boundary.py --strict` パス
- [x] 独立レビューア（`zts-reviewer 48ae13c8`）による `VERDICT: PASS`（初回指摘の `StdHttpTransport` 非同期 DNS キュー満杯デッドロックおよび `StdUpdaterTransport` リダイレクトバッファ修正後、全ゲート再通過）
- [ ] GitHub Actions 3-OS CI グリーン確認

---

## 2. 現在の進捗チェックポイント

- **完了したこと**:
  - 3 サブシステム（`sql`, `http`, `updater`）の実装・テスト・ファイルサイズ 800 行以下維持（`sql_eval.zig` 分離により全ファイル <= 774 行）完了。
  - 独立レビューア指摘 2 件（`StdHttpTransport` 非同期 DNS ドレイン、`StdUpdaterTransport` リダイレクト `8192B` バッファ）修正＋回帰テスト追加（`95eded5`）後、`zts-reviewer` が `VERDICT: PASS` を発行。
  - ローカルゲート最終確認済み（`0fd6047` + `95eded5`）:
    - `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh`: `ALL GATES PASSED`（`zts_tauri` 220/220、`boundary-file-sql-1000-row-update status=PASS elapsed_ms=0 limit=25`、`steady-file-sql-conn-reuse status=PASS live_delta_bytes=0 limit=1024`）
    - `python3 scripts/checks/check-os-boundary.py --strict`: `OK os-boundary findings=0 known=0`
  - PR #135 レビュー指摘 8 件対応（`24042bd`）および独立レビューア（`zts-reviewer 85a4439d`）`VERDICT: PASS`:
    - `FileSqlDriver.rollbackDb` の一時 `Db` ロード＆失敗時 `poisoned` ガード、`UPDATE` `maxInt(i53)` 拒否、`sql_parser.predicate()` 再帰深度カウント統一、`UpdaterState.downloadAndInstall` 同時実行防止（`installing`＋`InstallInProgress`）、`AtomicFileInstaller.copyAtomic` POSIX バックアップ権限継承、`StdUpdaterTransport.Buffer.append` オーバーフロー安全判定、`isPrivateHost` / `isPrivateV6`（RFC 8215 / 6to4 / SIIT / 連続・末尾ドット）補完、`StdHttpTransport.connectResolvedHost` IPv6 注記。
    - ゲート再検証済み: `gate.sh`（`ALL GATES PASSED`, `zts_tauri` 222/222）、`check-os-boundary.py --strict`（`findings=0`）、Windows/macOS `--test-no-exec` & `-OReleaseSafe build-obj`、`zts_docsite`（`api_undoc=0`）、全対象ファイル `<= 774` 行。
- **作業中・直前の状態**:
  - PR #135（`feature/m6-37-sql-http-updater-hardening` → `develop`）へプッシュし、3-OS GitHub Actions CI の完了を待つ。

---

## 3. 設計判断・技術メモ

- `src/tauri/sql_engine.zig` は 919 行に達したため、式バインド・評価・`LIKE`・ソート比較ロジックを循環参照のない兄弟ファイル `src/tauri/sql_eval.zig`（288 行）へ抽出し、全 SQL ファイルを 711 行以下に収めた。
- `HttpState.closeBody` でブロッキング中の `b.read` へ `b.cancel()` を送る際、`BodyEntry.active_ops` 参照カウントにより `cancel()` 完了前に `b.close()` が走らないよう UAF を構造的に防止した。
- `StdHttpTransport.connectResolvedHost` は `io.async(Io.net.HostName.lookup, ...)` を並行駆動し `consumeLookupQueue` で全件ドレインしてから `saw_private` を判定するため、32 エントリ超の DNS 応答でもデッドロックしない。
- `AtomicFileInstaller` は旧ターゲットを移動せず一時バックアップへコピー＋原子リネームしてから新バイナリをターゲットへ原子リネームするため、クラッシュ時もターゲット欠損ウィンドウが生じない。
