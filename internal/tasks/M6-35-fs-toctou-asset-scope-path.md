# Task M6-35: Pre-M7 Critical Security & Durability — plugin:fs symlink TOCTOU, path/scope optimization, and AssetScope hardening

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #92
- **Branch**: `feature/m6-35-fs-toctou-asset-scope-path`
- **Author**: Antigravity (Worker A + Worker B)
- **Reviewer**: Antigravity Independent Reviewer Subagent (`zts-reviewer`, `3b91272f`)
- **Scope**: `src/tauri/fs/scope.zig`, `src/tauri/fs/commands.zig`, `src/tauri/asset_scope.zig`, `src/tauri/path.zig`, `internal/tasks/M6-35-fs-toctou-asset-scope-path.md`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/scope/fs.rs`, `vendor/tauri-plugins-workspace/plugins/fs/src/commands.rs`, `vendor/tauri/crates/tauri-utils/src/assets/`
- **Next Step**: Re-review commit via independent `zts-reviewer` (`3b91272f`), push updated branch to PR #110, reply on PR #110, and confirm 3-OS GitHub Actions CI green.

---

## 1. 目的と完了条件（Definition of Done）

- [x] Replace raw path-string re-opening in `src/tauri/fs/scope.zig` + `src/tauri/fs/commands.zig` with FD-pinned component walks (`O_NOFOLLOW` on POSIX; reparse-point check + `file.realPath` / `dir.realPath` final-path verification + deferred truncate on Windows) and enforce case-insensitive scope comparison on macOS APFS as well as Windows.
- [x] Deduplicate `Scope.addRoot` / `init` / `initCanonical`, eliminate double `normalizeWithStyle` and O(K·D) root-restart symlink walks via `canonicalizeNormalizedAlloc`, convert `dirSize` to an iterative worklist (`max_dir_depth = 64`) using relative `dir.statFile`, fast-path `read_dir` under recursive roots (`hasRecursiveRootCovering`), and remove unused `FileHandle.path`.
- [x] In `src/tauri/asset_scope.zig`, serialize JSON without per-glob allocations (`serializeGlobsAlloc` / `serializeGlobsFilteredAlloc`), split `persist_mu` from `mu` (persist-before-mutate under `persist_mu` without exposing uncommitted grants to concurrent readers), write atomically via unique temp + `file.sync` + rename + best-effort POSIX parent-dir sync, deep-copy `list()` results, and reject invalid/non-string JSON items with `CorruptPersistFile`.
- [x] Refactor `src/tauri/path.zig` `resolveBaseAlloc` to compute only the requested base directory lazily and optimize `resolveWithStyle` to O(K).
- [x] `bash scripts/gate.sh`, `python3 scripts/checks/check-os-boundary.py --strict`, and Windows/macOS cross-target checks (`--test-no-exec`) pass with 0 leaks (`std.testing.allocator`) and file sizes within limits (`<= 800`, `commands.zig` `1127 <= 1148`).
- [x] Independent pre-PR cross-review (`Author != Reviewer`) returned `VERDICT: PASS`.
- [ ] Address PR #110 review feedback (9 items), re-verify with `zts-reviewer`, and confirm 3-OS GitHub Actions CI green.

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `src/tauri/fs/scope.zig` (799行): `defaultCaseInsensitive` / `pathEqlCase` / `allowsPathCase` (Windows + macOS APFS)、O(K+D) `canonicalizeNormalizedAlloc`、`insertOrUpgradeRoot` 重複排除、`PinnedParent`（`canonical` 保持 + Windows `winPathMatches` / `verifyWinDirHandle` / `verifyWinFileFinalPath` で capability ACL 回避防止 + dangling symlink 0バイト残留ノート + POSIX `.NOFOLLOW` `opts.permissions.toMode()` 反映とコメント追記）、`createDirPathPinned` の未作成親ディレクトリに対する `self.allowsCanonical(comp_prefix)` 検査追加、TOCTOU/APFS/dedup/loop/`winPathMatches`/スコープ外親ディレクトリ拒否単体テスト追加。
  - `src/tauri/fs/commands.zig` (1127行、旧1148行): `FileHandle.path` / `allocator` / `appendMode` 削除、全 `plugin:fs|*` コマンドを FD-pinned 経路へ統一、`read_dir` の `hasRecursiveRootCovering` 高速化、`dirSize` の非再帰ルート配下 `.file` スコープ検査 + `std.math.add` オーバーフロー保護、`Commands.open()` の `insertFileHandle` 前 `pos` 解決 + `errdefer file.close` による `rid` リーク防止、各種テスト追加。
  - `src/tauri/asset_scope.zig` (619行): `serializeGlobsAlloc` / `serializeGlobsFilteredAlloc`、`add`/`remove` の先行永続化（persist-before-mutate: `mu` 解放で `writeAtomic` 実行し成功後のみ確定）、`clear` で `persist_mu` 保持下メモリクリア、`list` の文字列 deep-copy + `freeList`、`restore` の非文字列/長さ不正要素を `CorruptPersistFile` 拒否（事前バリデーション時は `mu` 非ロック）、並行 `allows`+`list` テスト追加。
  - `src/tauri/path.zig` (669行): `resolveBaseAlloc` 遅延単一解決、`resolveWithStyle` O(K) 逆順絶対パス走査 + 単一バッファ正規化、3 件のテスト追加。
  - PR #110 指摘事項（High #1〜#3, Medium #4〜#6, Low #7〜#9 および `createDirPathPinned` スコープ外親作成防止）対応完了。`x86_64-windows-gnu` および `aarch64-macos` クロスコンパイル検査（`--test-no-exec`）、`scripts/gate.sh`（`ALL GATES PASSED`）、`python3 scripts/checks/check-os-boundary.py --strict`（`OK os-boundary findings=0 known=0`）すべて通過。
- **作業中・直前の状態**:
  - `createDirPathPinned` 修正コミットを作成し、独立クロスレビュー（`zts-reviewer`）再実施後に Push / PR コメント / 3 OS CI 監視へ進む。

---

## 3. 設計判断・技術メモ・ハマりどころ

- Zig 0.17.1 の `Io.Dir.createFile` には `.follow_symlinks` フィールドがないため、POSIX (`exclusive == false`) では `std.posix.openat` に `.NOFOLLOW = true` と `opts.permissions.toMode()` を指定して `Io.File` へラップし、Windows では事前 `statFile(.follow_symlinks = false)` + `.truncate = false` で作成後に `verifyWinFileFinalPath` でスコープ内かつ期待パス一致を検証してから `setLength(0)` を行う（Windows dangling symlink 時のみ空ファイルが残り得る旨を `TODO: NtCreateFile` としてコメント明記）。
- `asset_scope.zig` の `syncParentDir` は Linux の `O_PATH` 回避のため `.iterate = true` で親ディレクトリを開いて `fsync` を行う。また `renamePath` 成功後はすでにディスク上のファイルが更新されているため、後続の親ディレクトリ同期は best-effort として RAM とディスクの乖離を防ぐ。
- `scripts/baselines/file-size.json` 等の共通ベースラインは他 issue との衝突防止とスコープ厳守のため本タスクでは編集しない（`commands.zig` は 1148→1127 行でゲート通過）。
