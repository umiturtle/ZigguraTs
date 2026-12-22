# Task M6-44: Memory Safety — EventBus listen UAF/Double-Free, HttpState readBody/closeBody UAF, PE OOM panic, and notify leak

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #104
- **Branch**: `feature/m6-44-memory-safety-uaf-oom`
- **Author**: Antigravity (Event/Notify Worker + HTTP/PE Worker)
- **Reviewer**: Antigravity Independent Reviewer Subagent (`zts-reviewer`, `e6786cd1`)
- **Scope**: `src/tauri/event.zig`, `src/tauri/plugins.zig`, `src/tauri/http/mod.zig`, `src/tauri/http/tests.zig`, `src/bundler/pe.zig`, `internal/tasks/M6-44-memory-safety-uaf-oom.md`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/event/`, `vendor/tauri-plugins-workspace/plugins/http/`
- **Next Step**: Push `feature/m6-44-memory-safety-uaf-oom`, open PR `--base develop` (`Closes #104`), and verify 3-OS GitHub Actions CI green.

---

## 1. 目的と完了条件（Definition of Done）

- [x] **`EventBus.listen` UAF / Double-Free (`src/tauri/event.zig`)**: `Commands.subscribe` で `evalJs` 完了後に `js_listeners` へ登録するように変更し、`evalJs` や OOM 失敗時に解放済みスライスがリストへ残らないようにする（`EventBus.dispatchRaw` の `scratch` 後処理も整備し、失敗注入・`checkAllAllocationFailures` テストを追加）。
- [x] **`HttpState.readBody` vs `closeBody` 並行 UAF (`src/tauri/http/mod.zig`, `src/tauri/http/tests.zig`)**: `BodyEntry` (`in_flight` / `closing`) + `Io.Condition` により読み取りと解放を排他・遅延解放化し、決定的バリアテストと多スレッド並行テストを追加。
- [x] **`pe.injectAlloc` OOM パニック (`src/bundler/pe.zig`)**: `allocator.dupe(u8, bytes) catch unreachable` を `try` に変更し、空リソース・フルリソース双方の OOM テストを追加。
- [x] **`notification|notify` / `appendLog` OOM リーク (`src/tauri/plugins.zig`)**: スコープ分割・`errdefer`・`ensureUnusedCapacity`/`appendAssumeCapacity` により OOM リークと早期 eviction 破壊を防ぎ、ベースライン行数（`<= 906`）を維持して `checkAllAllocationFailures` テストを追加。
- [x] `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh`, `python3 scripts/checks/check-os-boundary.py --strict`, および Windows/macOS cross-target `--test-no-exec` がすべて通過（0 leaks）。
- [x] 独立クロスレビュー (`zts-reviewer`, `Author != Reviewer`) で `VERDICT: PASS` を取得。
- [ ] 3-OS GitHub Actions CI green.

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `src/tauri/event.zig` (640行): `Commands.subscribe` で `event_id` 予約後に `__ztsRegisterEvent` `evalJs` を先に完了させ、成功後にのみ `bus.js_listeners.append` を実行するよう変更（`evalJs` / OOM 失敗時は `errdefer` のみで全スライス解放、ダングリング登録なし）。`EventBus.dispatchRaw` に `deliveries` / `native_snapshot` の `defer deinit(scratch)` を追加。`Host.evalJs` 失敗テスト + `checkAllAllocationFailures` を追加（3/3 pass）。
  - `src/tauri/plugins.zig` (890行、ベースライン906行以下): `NotificationCommands.notify` と `PluginState.appendLog` にブロックスコープ内の `dupe` + `errdefer` + `ensureUnusedCapacity` / `appendAssumeCapacity` を導入し、OOM 時のリーク・早期ドロップおよび `evalJs` 用 `scratch` 失敗時の `errdefer` 誤爆を解消（`t`/`b` の `defer scratch.free` 追記・`toOwnedSlice` 削除）。`expectBody` テストヘルパ化と `checkAllAllocationFailures` を追加（7/7 pass）。
  - `src/tauri/http/mod.zig` (508行) & `src/tauri/http/tests.zig` (506行): `BodyEntry` に `in_flight` / `closing`、`HttpState` に `Io.Condition` を導入し、`readBody` の直列化および進行中 `closeBody` 時の遅延 `release` + `body.close()` 化、飽和加算 `read_total` を実装。決定的バリアテスト・3スレッド50ボディ競合テストを追加（188/188 `zts_tauri` pass）。
  - `src/bundler/pe.zig` (537行): 空リソース時の `allocator.dupe(u8, bytes) catch unreachable` を `try allocator.dupe(u8, bytes)` に変更し、`testing.failing_allocator` および `checkAllAllocationFailures` テストを追加（38/38 `bundler` pass）。
  - `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh` (`ALL GATES PASSED`)、`python3 scripts/checks/check-os-boundary.py --strict` (`OK os-boundary findings=0 known=0`)、`x86_64-windows-gnu` / `aarch64-macos` cross-target `--test-no-exec` 通過確認済み。
  - 独立クロスレビュー (`zts-reviewer`, `e6786cd1`) がコミット `82f319d` の全差分・行数上限・ゲート・クロスコンパイルを再検証し `VERDICT: PASS`。
- **作業中・直前の状態**:
  - Push して PR (`--base develop`, `Closes #104`) を作成し、3 OS CI 完了を確認する。
