# Task M6-35: Pre-M7 Critical Security & Durability — plugin:fs symlink TOCTOU, path/scope optimization, and AssetScope hardening

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #92
- **Branch**: `feature/m6-35-fs-toctou-asset-scope-path`
- **Author**: Antigravity (Worker A + Worker B)
- **Reviewer**: Antigravity Independent Reviewer Subagent (`zts-reviewer`, `3b91272f`)
- **Scope**: `src/tauri/fs/scope.zig`, `src/tauri/fs/commands.zig`, `src/tauri/asset_scope.zig`, `src/tauri/path.zig`, `internal/tasks/M6-35-fs-toctou-asset-scope-path.md`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/scope/fs.rs`, `vendor/tauri-plugins-workspace/plugins/fs/src/commands.rs`, `vendor/tauri/crates/tauri-utils/src/assets/`
- **Next Step**: Push `feature/m6-35-fs-toctou-asset-scope-path`, open PR `--base develop` (`Closes #92`), and confirm 3-OS GitHub Actions CI green.

---

## 1. 目的と完了条件（Definition of Done）

- [x] Replace raw path-string re-opening in `src/tauri/fs/scope.zig` + `src/tauri/fs/commands.zig` with FD-pinned component walks (`O_NOFOLLOW` on POSIX; reparse-point check + `file.realPath` / `dir.realPath` final-path verification + deferred truncate on Windows) and enforce case-insensitive scope comparison on macOS APFS as well as Windows.
- [x] Deduplicate `Scope.addRoot` / `init` / `initCanonical`, eliminate double `normalizeWithStyle` and O(K·D) root-restart symlink walks via `canonicalizeNormalizedAlloc`, convert `dirSize` to an iterative worklist (`max_dir_depth = 64`) using relative `dir.statFile`, fast-path `read_dir` under recursive roots (`hasRecursiveRootCovering`), and remove unused `FileHandle.path`.
- [x] In `src/tauri/asset_scope.zig`, serialize JSON without per-glob allocations (`serializeGlobsAlloc`), split `persist_mu` from `mu` (unlocking `mu` before disk I/O with rollback on persist failure), write atomically via unique temp + `file.sync` + rename + best-effort POSIX parent-dir sync, and distinguish `FileNotFound` from `CorruptPersistFile` on `init`/`restore`.
- [x] Refactor `src/tauri/path.zig` `resolveBaseAlloc` to compute only the requested base directory lazily and optimize `resolveWithStyle` to O(K).
- [x] `bash scripts/gate.sh`, `python3 scripts/check-os-boundary.py --strict`, and Windows/macOS cross-target checks (`--test-no-exec`) pass with 0 leaks (`std.testing.allocator`) and file sizes within limits (`<= 800`, `commands.zig` `1128 <= 1148`).
- [x] Independent pre-PR cross-review (`Author != Reviewer`) returned `VERDICT: PASS`.
- [ ] 3-OS GitHub Actions CI green.

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `src/tauri/fs/scope.zig` (799行): `defaultCaseInsensitive` / `pathEqlCase` / `allowsPathCase` (Windows + macOS APFS)、O(K+D) `canonicalizeNormalizedAlloc`、`insertOrUpgradeRoot` 重複排除、`PinnedParent` / `openPinnedParent` / `openPinnedDir` / `createDirPathPinned` / `openDirComponentNoFollow`（POSIX `O_NOFOLLOW`・`openat(..., .NOFOLLOW = true)`、Windows reparse check + final-path verification + deferred truncate）、TOCTOU/APFS/dedup/loop 単体テスト追加。
  - `src/tauri/fs/commands.zig` (1128行、旧1148行): `FileHandle.path` / `allocator` 削除、全 `plugin:fs|*` コマンドを FD-pinned 経路へ統一、`read_dir` の `hasRecursiveRootCovering` 高速化、`dirSize` の反復スタック化（`max_dir_depth = 64` + 相対 `statFile` + `openDirComponentNoFollow`）、各種テスト追加。
  - `src/tauri/asset_scope.zig` (570行): `serializeGlobsAlloc` (`std.json.Stringify.encodeJsonString`)、`persist_mu` -> `mu` ロック分離と失敗時ロールバック、`writeAtomic`（`next_tmp_seq` + 64回リトライ `.exclusive` + `file.sync` + atomic rename + POSIX `syncParentDir`）、`CorruptPersistFile` 区別（元ファイル非破壊）、5 件のテスト追加。
  - `src/tauri/path.zig` (669行): `resolveBaseAlloc` 遅延単一解決、`resolveWithStyle` O(K) 逆順絶対パス走査 + 単一バッファ正規化、3 件のテスト追加。
  - `x86_64-windows-gnu` および `aarch64-macos` クロスコンパイル検査（`--test-no-exec`）通過、`check-os-boundary.py --strict` および `check-static-hygiene.py` 通過。
  - 独立クロスレビュー (`zts-reviewer`) がコミット `dc489cb` の全差分・`scripts/gate.sh` (`ALL GATES PASSED`)・`check-os-boundary.py --strict`・クロスコンパイルを再検証し `VERDICT: PASS`。
- **作業中・直前の状態**:
  - PR 作成 (`--base develop`) と 3 OS CI 監視へ進む。

---

## 3. 設計判断・技術メモ・ハマりどころ

- Zig 0.17.1 の `Io.Dir.createFile` には `.follow_symlinks` フィールドがないため、POSIX (`exclusive == false`) では `std.posix.openat` に `.NOFOLLOW = true` を指定して `Io.File` へラップし、Windows では事前 `statFile(.follow_symlinks = false)` + `.truncate = false` で作成後に `file.realPath` でスコープ内検証してから `setLength(0)` を行う。
- `asset_scope.zig` の `syncParentDir` は Linux の `O_PATH` 回避のため `.iterate = true` で親ディレクトリを開いて `fsync` を行う。また `renamePath` 成功後はすでにディスク上のファイルが更新されているため、後続の親ディレクトリ同期は best-effort として RAM とディスクの乖離を防ぐ。
- `scripts/file-size-baseline.json` 等の共通ベースラインは他 issue との衝突防止とスコープ厳守のため本タスクでは編集しない（`commands.zig` は 1148→1128 行でゲート通過）。
