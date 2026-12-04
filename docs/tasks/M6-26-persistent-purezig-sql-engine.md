# Task M6-26: Real Persistent PureZig Relational SQL Driver (`FileSqlDriver`)

- **Status**: `review`
- **Issue**: #68
- **Branch**: `feature/persistent-purezig-sql-engine`
- **PR Head**: `feature/persistent-purezig-sql-engine`
- **Author**: Claude Code (ArenaAPI) + AGY Gemini4Hydrogen
- **Reviewer**: AGY Gemini4Hydrogen / Claude Code (ArenaAPI)
- **Scope**: `src/tauri/sql_engine.zig`, `src/tauri/sql_parser.zig`, `src/tauri/sql_engine_test.zig`, `src/tauri/sql.zig`, `src/tauri/mod.zig`
- **Upstream Reference**: `@tauri-apps/plugin-sql` v2 (`load` / `execute` / `select` / `close`)
- **Next Step**: Rebase onto `develop` (post-`v0.2.0`), verify 3-OS CI passes green, and merge.

---

## 1. 目的と完了条件（Definition of Done）

- [x] PureZig (`link_libc = false`) SQL パーサ (`src/tauri/sql_parser.zig`) と永続リレーショナルエンジン (`src/tauri/sql_engine.zig`, `FileSqlDriver`) を実装
- [x] `CREATE TABLE [IF NOT EXISTS]`, `DROP TABLE [IF EXISTS]`, `INSERT`, `SELECT`, `WHERE` (`AND`/`OR`/`NOT`/`IS [NOT] NULL`/`LIKE`/比較), `ORDER BY`, `LIMIT`/`OFFSET`, `UPDATE`, `DELETE`, `?`/`$1` バインドに対応
- [x] 相対パス DB の原子ファイル永続化（temp+rename、`close` → 再 `open` で復元）と `:memory:` 分離
- [x] `quick-test`, `check-docs`, `check-file-sizes`, `check-os-boundary --strict`, `fmt`, `build docs` (`api_undoc=0`), Windows/macOS クロスビルド通過

---

## 2. 現在の進捗チェックポイント

- **完了したこと**:
  - `sql_parser.zig` / `sql_engine.zig` / `sql_engine_test.zig` を実装し、`sql.zig` と `src/tauri/mod.zig` から re-export。
- **作業中・直前の状態**:
  - ローカル検証完了後、`develop` への PR 作成・3 OS CI 検証待ち。

---

## 3. 設計判断・技術メモ

- `ZTSSQL1\n` 決定性バイナリフォーマットで原子永続化し、同一パスの複数接続は参照カウントで共有する。
- `LIKE` マッチャには `like_step_limit` を設け、バックトラック爆発を防止。
