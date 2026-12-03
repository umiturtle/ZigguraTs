# Task M6-16: Tauri isolation pattern iframe, freezePrototype, capability ACL

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #44
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY
- **Branch**: `feature/tauri-isolation-and-acl`
- **Scope**: `src/tauri/isolation.zig, src/tauri/js_bootstrap.zig, src/tauri/protocol.zig, src/tauri/acl.zig, src/app_runtime.zig`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/ipc/`, `vendor/tauri/crates/tauri/scripts/isolation.js`, `vendor/tauri/crates/tauri-utils/src/acl/`
- **Next Step**: AGY review; on approval set Status to `done`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] Isolation pattern: the AES key lives only in the sandboxed `isolation://localhost/` iframe; the app realm talks to it via `MessageChannel` and never sees the key or WebCrypto envelope code.
- [x] `isolation.Config.init` keeps a supplied key or generates a per-launch key with `io.randomSecure`.
- [x] `freezePrototype` (`DesktopConfig.freeze_prototype`) freezes built-in prototypes before any bootstrap/app code runs.
- [x] Capability ACL (`DesktopConfig.acl_policy`) enforced in `ProtocolRouter` per window label; fails closed (403 `ForbiddenAclWindow`) when the label cannot be resolved, 403 `Forbidden` when denied. Matching scope is attached to `rpc.Ctx.acl_scope_json`.
- [x] Unit tests (allow/deny, window match, scope, freezePrototype injection, isolation key handling/iframe injection) with `std.testing.allocator`, 0 leaks.
- [x] `./zigw quick-test`, `check-docs.py`, `check-os-boundary.py`, gitflow self-test, fmt, docs build, Windows cross-build.

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Implementation + tests in all files listed in Scope.
- **作業中・直前の状態**:
  - Awaiting review.

---

## 3. 設計判断・技術メモ・ハマりどころ

- Deny always wins over allow (Tauri semantics); a policy without a window-label resolver denies everything.
- Brownfield (`isolation_key == null`) still ships the iframe branch guarded by `ISOLATION=false`, so it is inert.
- The iframe script is injected only into `isolation://` responses, never into the outer app HTML.
