# Task M6-21: オプトイン `plugin:sql` とモバイル薄型シェル ADR

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Branch**: `feature/opt-in-sql-and-mobile-adr`
- **PR Head**: `feature/opt-in-sql-and-mobile-adr`（base: `develop`）
- **Issue**: #51
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/tauri/sql.zig`, `src/tauri/mod.zig`, `docs/decisions/0021-mobile-thin-shell-and-opt-in-plugins.md`
- **Upstream Reference**: `@tauri-apps/plugin-sql` v2（`load` / `execute` / `select` / `close`）
- **Next Step**: Reviewer が差分を確認し、3 OS CI がグリーンであることを確かめてから `develop` へマージする。

---

## 1. 目的と完了条件（Definition of Done）

- [x] `src/tauri/sql.zig`（600 行以下・Pure Zig・SQLite 非依存）: `SqlCommands` / `SqlState` / `SqlDriver` / `SqlScope` / `InMemorySqlDriver`
- [x] `SqlScope`: 相対 `sqlite:` パスのみ既定許可、`..`・絶対パス・未知スキーム・許可リスト外を拒否
- [x] 位置パラメータ（`?` / `$N`）の個数不一致 `BindMismatch`、上限超過 `TooManyParameters`
- [x] `close` / `deinit` で接続を解放（`std.testing.allocator` でリーク 0）
- [x] `src/tauri/mod.zig` から再エクスポートのみ（`CorePluginsSchema` / `CorePluginStates` には入れない）
- [x] ADR-0021（モバイル延期・薄型シェル・オプトイン重量プラグイン）
- [x] `./zigw quick-test` / `check-docs.py` / `check-os-boundary.py` / `gitflow.sh --self-test` / `fmt --check` / `build docs`（`api_undoc=0`）/ Windows クロスビルド
- [ ] GitHub Actions（Linux Xvfb / macOS / Windows）でのグリーン確認

## 2. メモ

- `InMemorySqlDriver` は `CREATE TABLE` / `INSERT ... VALUES` / `SELECT * FROM` / `DELETE FROM` のみ解釈するテスト用エンジン。
- 実 SQLite はアプリ側で `SqlDriver` を実装して差し込む（ADR-0021 §2.3）。
