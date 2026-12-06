//! Steady-state allocation & performance budget helpers (`tests/perf/perf_alloc.zig`).
//!
//! Wraps `agora_core.ZeroAllocGuard` and a thread-safe `TrackingAllocator` so steady-state
//! memory-growth and boundary-size checks can measure live heap deltas and peak read/alloc
//! amplification without losing `std.testing.allocator`'s leak detection at `deinit()`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const ZeroAllocGuard = @import("agora_core").ZeroAllocGuard;
pub const perf_options = @import("perf_options");

/// Thread-safe tracking allocator for measuring live heap delta and peak allocation
/// across steady-state iterations and multi-threaded server paths (`BridgeServer`).
pub const TrackingAllocator = struct {
    backing: Allocator,
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    total_alloc_bytes: std.atomic.Value(usize) = .init(0),
    alloc_count: std.atomic.Value(usize) = .init(0),

    pub fn init(backing: Allocator) TrackingAllocator {
        return .{ .backing = backing };
    }

    pub fn allocator(self: *TrackingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    pub fn liveBytes(self: *const TrackingAllocator) usize {
        return self.live_bytes.load(.monotonic);
    }

    pub fn peakBytes(self: *const TrackingAllocator) usize {
        return self.peak_bytes.load(.monotonic);
    }

    pub fn totalAllocBytes(self: *const TrackingAllocator) usize {
        return self.total_alloc_bytes.load(.monotonic);
    }

    pub fn allocCount(self: *const TrackingAllocator) usize {
        return self.alloc_count.load(.monotonic);
    }

    /// Resets the measurement window while preserving current `live_bytes`.
    pub fn resetWindow(self: *TrackingAllocator) void {
        const cur = self.live_bytes.load(.monotonic);
        self.peak_bytes.store(cur, .monotonic);
        self.total_alloc_bytes.store(0, .monotonic);
        self.alloc_count.store(0, .monotonic);
    }

    fn recordPeak(self: *TrackingAllocator, candidate: usize) void {
        var cur = self.peak_bytes.load(.monotonic);
        while (candidate > cur) {
            if (self.peak_bytes.cmpxchgWeak(cur, candidate, .monotonic, .monotonic)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
    }

    fn addLive(self: *TrackingAllocator, delta: usize) void {
        const prev = self.live_bytes.fetchAdd(delta, .monotonic);
        self.recordPeak(prev + delta);
        _ = self.total_alloc_bytes.fetchAdd(delta, .monotonic);
    }

    fn subLive(self: *TrackingAllocator, delta: usize) void {
        var cur = self.live_bytes.load(.monotonic);
        while (true) {
            const next = cur -| delta;
            if (self.live_bytes.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.alloc_count.fetchAdd(1, .monotonic);
        self.addLive(len);
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            _ = self.alloc_count.fetchAdd(1, .monotonic);
            self.addLive(new_len - memory.len);
        } else if (memory.len > new_len) {
            self.subLive(memory.len - new_len);
        }
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            _ = self.alloc_count.fetchAdd(1, .monotonic);
            self.addLive(new_len - memory.len);
        } else if (memory.len > new_len) {
            self.subLive(memory.len - new_len);
        }
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.subLive(memory.len);
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

/// Emits a machine-readable `PERF` telemetry line consumed by `tests/perf/run.py`.
/// When `perf_options.strict` is true, fails the Zig test immediately on budget violation.
pub fn reportBudget(
    id: []const u8,
    passed: bool,
    metric: []const u8,
    value: u64,
    limit: u64,
    detail: []const u8,
) !void {
    std.debug.print(
        "\nPERF {s} status={s} {s}={d} limit={d} detail={s}\n",
        .{ id, if (passed) "PASS" else "FAIL", metric, value, limit, detail },
    );
    if (perf_options.strict and !passed) {
        return error.PerfBudgetExceeded;
    }
}
