//! Root test module for `tests/perf/` (`M6-31`, Issue #88).
//! Executed via `python3 tests/perf/run.py` so `build.zig` stays untouched while
//! `#97` (`M6-40`) works in parallel.

test {
    _ = @import("perf_alloc.zig");
    _ = @import("steady_state.zig");
    _ = @import("boundary_and_idle.zig");
}
