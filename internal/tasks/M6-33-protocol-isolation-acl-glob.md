# Task M6-33: Pre-M7 Critical Security & Perf — ProtocolRouter, Isolation, ACL, Glob, and CSP hardening

- **Status**: `review`
- **Issue**: #90
- **Branch**: `feature/m6-33-protocol-isolation-acl-glob`
- **Author**: M6-33 Builder
- **Reviewer**: M6-33 Cross-Reviewer
- **Scope**: `src/core/glob.zig`, `src/core/csp.zig`, `src/tauri/isolation.zig`, `src/tauri/js_bootstrap.zig`, `src/tauri/acl.zig`, `src/tauri/acl_scope.zig`, `src/tauri/acl_hardening_test.zig`, `src/tauri/protocol.zig`, `src/tauri/protocol_asset.zig`, `src/tauri/protocol_test.zig`, `scripts/baselines/file-size.json`, `internal/tasks/M6-33-protocol-isolation-acl-glob.md`
- **Upstream Reference**: `vendor/tauri/crates/tauri/src/ipc/`, `vendor/tauri/crates/tauri/src/protocol/`, `vendor/tauri/crates/tauri-utils/src/acl/`
- **Next Step**: Final Cross-Review sign-off on `git diff` after addressing all 6 findings, then commit/push/PR into `--base develop`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `src/core/glob.zig`: Fix `matchCharClass` non-match NFA state-0 reset via `CharClassResult` tagged union (`.matched` / `.no_match` / `.unclosed`), limit bitset scanning to `active_words` with `@ctz` bit iteration, add `matchCaseInsensitive` & prefix-bypass regression tests.
- [x] `src/core/csp.zig`: Reject `;`/`,`/`\r`/`\n`/control chars in directives, sources, policies, and nonces (`CspError.InvalidCspToken`); scope `replaceNoncePlaceholders` strictly to `nonce` attributes on `<script>`/`<style>`/`<link>` start tags and skip full non-target tags respecting quoted attributes.
- [x] `src/tauri/isolation.zig`: Per-launch CSPRNG keys (`generateKey`/`keyFor` via `io.randomSecure`, no deterministic fallback), bind `(window_id, seq, cmd)` into AES-GCM AAD with zero-allocation sliding-window `ReplayGuard`, eliminate redundant heap copies in `seal`/`open` (in-place decrypt).
- [x] `src/tauri/js_bootstrap.zig`: Persistent `MessagePort` for isolation iframe, guard `getComputedStyle` behind cached stylesheet detection + inline check, hoist `_uidBuf` and `_td`.
- [x] `src/tauri/acl.zig` (+ `acl_scope.zig`, `acl_hardening_test.zig`): Component-parsed `urlPatternMatch` with DNS label wildcard isolation, ASCII case-folding on Windows/macOS in `scopeVerdict`, preserve `deny` scopes alongside unscoped allows, restrict `isLocalOrigin`, expand `requiresExplicitPermission` (including `plugin:fs|ftruncate`), pre-parse scopes at `Policy.init` into zero-DOM packed format, collapse `authorizeCall` to a single pass (0 allocs on single-scope fast path).
- [x] `src/tauri/protocol.zig` (+ `protocol_asset.zig`, `protocol_test.zig`): Route `handlePostMessage` through shared Invoke-Key/Origin/ACL/Isolation pipeline (never trusting page JSON `origin`), canonicalize `asset://` paths with symlink containment + scope re-check & safe positional `pread` `Range` serving (safe `realloc` failure handling & clamped `Content-Range`), block `.`/`..` traversal & disable `spa_fallback` on `isolation://`, guard `__tauriPort` re-init, lazy HTML-only bootstrap rendering (`0` allocs on non-HTML static assets), require `localhost` in `classifyUri`, fail closed on `io.randomSecure`, use `std.crypto.timing_safe.eql`.
- [x] Rebased onto `origin/develop` (`091ee2b`) and verified `bash scripts/gate.sh` prints `ALL GATES PASSED`.

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - Implemented all Issue #90 security & performance fixes across `glob.zig`, `csp.zig`, `isolation.zig`, `js_bootstrap.zig`, `acl.zig` (+ `acl_scope.zig`, `acl_hardening_test.zig`), and `protocol.zig` (+ `protocol_asset.zig`, `protocol_test.zig`).
  - Retired both `src/tauri/acl.zig` and `src/tauri/protocol.zig` below the 800-line ceiling and ratcheted `scripts/baselines/file-size.json`.
  - Added targeted adversarial security & zero-allocation regression tests covering every vulnerability and perf issue in #90.
- **作業中・直前の状態**:
  - Ready for independent Cross-Review (`Status: review`).

---

## 3. 設計判断・技術メモ・ハマりどころ

- `src/app_runtime.zig:113` calls `ProtocolRouter.generateInvokeKeyHex(io)` without `try` and is outside Issue #90's exclusive scope; `generateInvokeKeyHex` fails closed (`@panic` rather than falling back to non-cryptographic `io.random`), while `tryGenerateInvokeKeyHex` exposes `Io.RandomSecureError![64]u8`.
- `src/tauri/acl_test.zig` calls `Policy.authorizeCtx` with default empty `ctx.origin` (headerless in-process RPC); `isLocalOrigin("")`, `Policy.allows(..., "")`, and `authorizeCall` with empty `ctx.origin` all fail closed, while `authorizeCtx` maps headerless in-process calls (`ctx.origin.len == 0 and ctx.raw_headers.len == 0`) to `"tauri://localhost"`.
- Isolation `ReplayGuard` uses a fixed 64-slot atomic-spinlock sliding window (64-message out-of-order tolerance, zero heap allocations, checks before decrypt and atomically re-checks + commits only after AES-GCM authentication succeeds to prevent forged-`seq` DoS and TOCTOU races).
