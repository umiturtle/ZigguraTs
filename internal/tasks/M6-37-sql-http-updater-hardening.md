# Task M6-37: Pre-M7 Critical Concurrency, Security & Perf Hardening (`sql`, `http`, `updater`)

- **Status**: `review`
- **Issue**: #94
- **Branch**: `feature/m6-37-sql-http-updater-hardening`
- **Author**: `Antigravity (zts-worker SQL/Updater + HTTP)`
- **Reviewer**: `pending`
- **Scope**: `src/tauri/sql*.zig`, `src/tauri/http/*.zig`, `src/tauri/updater/*.zig`
- **Upstream Reference**: `vendor/tauri` (`plugin-sql`, `plugin-http`, `plugin-updater`)
- **Next Step**: Run independent pre-PR cross-review via `zts-reviewer` against `origin/develop..HEAD`, address any findings, record reviewer sign-off, push and open PR targeting `develop`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `FileSqlDriver` / `SqlState` / `sql_parser` / `sql_eval`: `Io.Mutex` 同期、`conns` スロット再利用（`steady-file-sql-conn-reuse` `4296B -> 0B`）、`dirty` フラグ＋ストリーミング `persist`＋ユニーク一時ファイル＋`file.sync`＋親ディレクトリ `fsync`＋`persist` 失敗時ロールバック、`rowid_index`＋高速 `UPDATE`（`boundary-file-sql-1000-row-update` `219ms -> 0ms`）、事前バインド列解決＋`LIMIT` 短絡、`std.math.cast`＋再帰深度上限（64）、`InMemorySqlDriver` テスト限定化
- [x] `plugin:http`: `HttpState.readBody`/`closeBody` 終了処理整理＋`Body.VTable.cancel`＋`active_ops` 参照カウント、接続前 Post-DNS IP 検証＋IPv4 ピン留め SSRF 対策、`HttpCommands.fetch` およびリダイレクトでの `acl.scopeAllowsUrl` 強制、クロスオリジンリダイレクトでの `Authorization`/`Proxy-Authorization`/`Cookie` 除去、`isPrivateHost` fail-closed 化＆混在 Hex/Octal IPv4 遮断、`OpenBody.arena` 冗長コピー除去
- [x] `plugin:updater`: `UpdaterState` `pending_arena` UAF 解消（`UpdateInfo.clone`/`deinit`＋`pending_gen`＋ロック下スナップショット）、ユニーク一時ファイルへの直接ストリーミングダウンロード＋単一パス逐次ハッシュ/署名検証（`StreamVerifier`）、`AtomicFileInstaller` の `moveAside` 欠損ウィンドウ排除＋ユニーク一時ファイル衝突リトライ＋親ディレクトリ `fsync`、`testMinisign*` テスト限定化
- [x] 単体テスト・並行性テスト・OOM テスト・クロスコンパイル（`x86_64-windows-gnu`, `aarch64-macos`）・非テスト `ReleaseSafe` `build-obj` パス
- [x] `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh`（`ALL GATES PASSED`）＆ `python3 scripts/check-os-boundary.py --strict` パス
- [ ] 独立レビューア（`zts-reviewer`）による `VERDICT: PASS` と 3-OS CI グリーン

---

## 2. 現在の進捗チェックポイント

- **完了したこと**:
  - 3 サブシステム（`sql`, `http`, `updater`）の実装・テスト・ファイルサイズ 800 行以下維持（`sql_eval.zig` 分離により全ファイル <= 774 行）完了。
  - ローカルゲート確認済み:
    - `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh`: `ALL GATES PASSED`（`boundary-file-sql-1000-row-update status=PASS elapsed_ms=0 limit=25`, `steady-file-sql-conn-reuse status=PASS live_delta_bytes=0 limit=1024`）
    - `python3 scripts/check-os-boundary.py --strict`: `OK os-boundary findings=0 known=0`
    - `x86_64-windows-gnu` / `aarch64-macos` `--test-no-exec` および非テスト `-OReleaseSafe build-obj` パス
    - `updater.std_live_test` / `http.std_transport_test` 5 回連続ストレス実行パス
- **作業中・直前の状態**:
  - コミット完了後、`zts-reviewer` による独立クロスレビューを実施する。

---

## 3. 設計判断・技術メモ

- `src/tauri/sql_engine.zig` は 919 行に達したため、式バインド・評価・`LIKE`・ソート比較ロジックを循環参照のない兄弟ファイル `src/tauri/sql_eval.zig`（288 行）へ抽出し、全 SQL ファイルを 711 行以下に収めた。
- `HttpState.closeBody` でブロッキング中の `b.read` へ `b.cancel()` を送る際、`BodyEntry.active_ops` 参照カウントにより `cancel()` 完了前に `b.close()` が走らないよう UAF を構造的に防止した。
- `AtomicFileInstaller` は旧ターゲットを移動せず一時バックアップへコピー＋原子リネームしてから新バイナリをターゲットへ原子リネームするため、クラッシュ時もターゲット欠損ウィンドウが生じない。
