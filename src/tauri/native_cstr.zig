//! NUL-terminated heap copies shared by every native backend.
//!
//! Zig 0.17 removed `Allocator.dupeZ`, and each backend (GTK `char*`, Cocoa `NSString*`,
//! Win32 `LPCWSTR`/`LPCSTR`) needs the same three-line dance, so it lives here once.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Copies `s` into a fresh `[:0]u8` sentinel-terminated buffer owned by `allocator`.
pub fn allocZ(allocator: Allocator, s: []const u8) Allocator.Error![:0]u8 {
    const buf = try allocator.allocSentinel(u8, s.len, 0);
    @memcpy(buf[0..s.len], s);
    return buf;
}

/// Lightweight atomic test-and-set spinlock for tiny, non-blocking critical sections.
pub const SpinLock = struct {
    /// Lock flag (`0` = unlocked, `1` = held).
    state: std.atomic.Value(u8) = .init(0),

    /// Spins until the lock is acquired with acquire memory ordering.
    pub fn acquire(self: *SpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    /// Releases the lock with release memory ordering.
    pub fn release(self: *SpinLock) void {
        self.state.store(0, .release);
    }
};

test "allocZ appends exactly one NUL and copies the payload verbatim" {
    const z = try allocZ(std.testing.allocator, "ダイアログ");
    defer std.testing.allocator.free(z);
    try std.testing.expectEqualStrings("ダイアログ", z);
    try std.testing.expectEqual(@as(u8, 0), z.ptr[z.len]);
    try std.testing.expectEqual(@as(usize, 15), z.len);
}

test "allocZ accepts the empty string" {
    const z = try allocZ(std.testing.allocator, "");
    defer std.testing.allocator.free(z);
    try std.testing.expectEqual(@as(usize, 0), z.len);
    try std.testing.expectEqual(@as(u8, 0), z.ptr[0]);
}

test "SpinLock acquire and release update lock state" {
    var lock: SpinLock = .{};
    try std.testing.expectEqual(@as(u8, 0), lock.state.load(.monotonic));
    lock.acquire();
    try std.testing.expectEqual(@as(u8, 1), lock.state.load(.monotonic));
    lock.release();
    try std.testing.expectEqual(@as(u8, 0), lock.state.load(.monotonic));
}

test "SpinLock serializes concurrent increments without lost updates" {
    const Shared = struct {
        lock: SpinLock = .{},
        counter: usize = 0,

        fn worker(self: *@This(), iterations: usize) void {
            for (0..iterations) |_| {
                self.lock.acquire();
                self.counter += 1;
                self.lock.release();
            }
        }
    };

    var shared: Shared = .{};
    const thread_count = 4;
    const iterations = 5_000;
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Shared.worker, .{ &shared, iterations });
    }
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, thread_count * iterations), shared.counter);
}
