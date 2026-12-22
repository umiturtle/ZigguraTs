//! Root entry point for the `M6-32` adversarial guardrail suite (`tests/security/adversarial/`).

pub const guardrails_options = @import("guardrails_options");

test {
    _ = @import("ipc_and_bridge.zig");
    _ = @import("fs_glob_and_http.zig");
    _ = @import("parser_and_numeric_bounds.zig");
}
