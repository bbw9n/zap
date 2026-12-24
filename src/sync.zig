//! Zig 0.17 moved `Mutex` into `std.Io`, where every call needs an `Io`.
//! Threading one through every store isn't worth it for an in-memory model,
//! so this is a plain lock with the old `lock`/`unlock` shape.

const std = @import("std");

// ponytail: spin-then-yield lock, fine for short critical sections; switch to std.Io.Mutex if threads ever block under contention.
pub const Mutex = struct {
    locked: std.atomic.Value(bool) = .init(false),

    pub fn lock(m: *Mutex) void {
        while (m.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(m: *Mutex) void {
        m.locked.store(false, .release);
    }
};

test "lock excludes other threads" {
    const Ctx = struct {
        m: Mutex = .{},
        n: usize = 0,
        fn run(c: *@This()) void {
            for (0..10_000) |_| {
                c.m.lock();
                defer c.m.unlock();
                c.n += 1;
            }
        }
    };
    var ctx: Ctx = .{};
    var ts: [4]std.Thread = undefined;
    for (&ts) |*t| t.* = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
    for (ts) |t| t.join();
    try std.testing.expectEqual(@as(usize, 40_000), ctx.n);
}
