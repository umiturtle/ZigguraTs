# Task M6-20: Deep Adversarial Bug Hunt, Dead-Code Cleanup, & Fuzz/Boundary Hardening

- **Status**: `review`
- **Issue**: #49
- **Branch**: `feature/deep-bug-hunt-and-fuzz-hardening`
- **PR Head**: `feature/deep-bug-hunt-and-fuzz-hardening`
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/core/`, `src/rpc/`, `src/tauri/`, `docs/tasks/`
- **Next Step**: Review the boundary regressions and run the required validation gates.

---

## Confirmed findings and fixes

1. **Reversed byte range incorrectly returned 416** — `src/core/http_range.zig:109-114`.
   - **Root cause:** The evaluator grouped `end < start` with out-of-representation offsets, despite the byte-range-spec being malformed under RFC 9110 §14.1.2.
   - **Fix:** Ignore reversed intervals (normal 200 fallback); retain 416 for a syntactically valid range whose start is outside the representation.
   - **Regression:** `src/core/http_range_edge_test.zig` checks reversed, out-of-bounds, `u64` max, and overflowing decimal endpoints, using `std.testing.allocator` with no leaks.

2. **Narrow float decode could produce infinity** — `src/rpc/codec.zig:762-769`.
   - **Root cause:** Decoding checked that the intermediate `f64` was finite and handled `f32` overflow, but casting a finite large value to `f16` could still produce infinity.
   - **Fix:** Validate finiteness after conversion to the requested float type.
   - **Regression:** `src/rpc/codec_edge_test.zig` rejects `1e100` as `f16` and decodes a valid `f16` with the leak-checking testing allocator.

3. **Host-suffix origin spoof could receive local ACL permissions** — `src/tauri/acl.zig:185-205`.
   - **Root cause:** Local origins used a raw prefix check, so `http://tauri.localhost.attacker.example` matched the trusted `http://tauri.localhost` prefix; custom local schemes had the same overbroad matching.
   - **Fix:** Match trusted local authorities case-insensitively and require an authority boundary after the exact hostname.
   - **Regression:** `src/tauri/acl_edge_test.zig` checks valid local origins and hostile hostname suffixes.

4. **ACL wildcard matching had unbounded backtracking work** — `src/tauri/acl.zig:208-238`.
   - **Root cause:** The single-star retry algorithm can revisit a long pattern for each input byte, yielding quadratic work for hostile window labels or URL patterns.
   - **Fix:** Bound matcher steps and fail closed when the budget is exceeded.
   - **Regression:** `src/tauri/acl_edge_test.zig` exercises a long near-match adversarial pattern and text using `std.testing.allocator`, with all allocations freed.

5. **`grantingCapability` could report an allow despite a later explicit deny** — `src/tauri/acl.zig:445-453`.
   - **Root cause:** Unlike `Policy.allows`, the diagnostic lookup returned on the first grant and never scanned subsequent capabilities for a deny, making its result declaration-order dependent.
   - **Fix:** Retain the first matching grant but continue scanning; any matching deny returns `null`.
   - **Regression:** `src/tauri/acl_edge_test.zig` creates ordered grant/deny capabilities and verifies both policy and grant lookup deny, with `Policy.deinit` leak-checking the allocator.

## Dead code and reference audit

- `src/ssg/embed_dir_main.zig` is **not dead**: it is imported as `src/ssg/mod.zig`'s `main`, and `build.zig` builds it for the `embedFrontendDir` helper. References also remain in architecture/roadmap/task documentation. Kept intact.
- Removed the unused private `ExtensionEntry` type from `src/core/mime.zig` and an unused temporary permission-action value in `src/tauri/acl.zig`.
- New sibling edge-test files are wired through the `test` blocks in `src/core/web.zig`, `src/rpc/mod.zig`, and `src/tauri/mod.zig`.
