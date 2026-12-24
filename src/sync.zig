//! Zig 0.17 moved `Mutex` into `std.Io`, where every call needs an `Io`.
//! Locks here only need its futex, so this binds one and keeps the old
//! `lock`/`unlock` shape. Waiters sleep, because a ref swap holds its lock
//! while the log reaches the disk.

const std = @import("std");

pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    const io = std.Io.Threaded.global_single_threaded.io();

    pub fn lock(m: *Mutex) void {
        m.inner.lockUncancelable(io);
    }

    pub fn unlock(m: *Mutex) void {
        m.inner.unlock(io);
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
