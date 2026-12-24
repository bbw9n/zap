//! The content lane's cache tiers.
//!
//! zap-daemon (per machine), zap-cache (per region) and zap-server all
//! answer the same request: "give me the object with this hash". A client
//! never says what it already has, only what it wants. Since objects never
//! change, any tier can keep a copy without checking with anyone, and the
//! client doesn't need to know the topology.
//!
//! Tiering is fixed at construction: each tier has exactly one upstream. A
//! daemon talks only to its regional cache, so a failing cache can't send its
//! whole load straight to the servers.

const std = @import("std");
const Mutex = @import("sync.zig").Mutex;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const Object = @import("store.zig").Object;

/// The one RPC every tier implements.
pub const ObjectSource = struct {
    ptr: *anyopaque,
    getFn: *const fn (ptr: *anyopaque, h: Hash) anyerror!?Object,

    pub fn get(self: ObjectSource, h: Hash) anyerror!?Object {
        return self.getFn(self.ptr, h);
    }
};

pub const Tier = struct {
    name: []const u8,
    upstream: ObjectSource,
    arena_state: std.heap.ArenaAllocator,
    mutex: Mutex = .{},
    objects: std.AutoHashMapUnmanaged(Hash, Object) = .empty,
    hits: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),

    pub fn create(backing: std.mem.Allocator, name: []const u8, upstream: ObjectSource) !*Tier {
        const self = try backing.create(Tier);
        self.* = .{
            .name = name,
            .upstream = upstream,
            .arena_state = std.heap.ArenaAllocator.init(backing),
        };
        return self;
    }

    pub fn destroy(self: *Tier) void {
        const backing = self.arena_state.child_allocator;
        self.arena_state.deinit();
        backing.destroy(self);
    }

    pub fn source(self: *Tier) ObjectSource {
        return .{ .ptr = self, .getFn = getImpl };
    }

    fn getImpl(ptr: *anyopaque, h: Hash) anyerror!?Object {
        const self: *Tier = @ptrCast(@alignCast(ptr));
        if (self.lookup(h)) |obj| {
            _ = self.hits.fetchAdd(1, .monotonic);
            return obj;
        }
        _ = self.misses.fetchAdd(1, .monotonic);
        const obj = (try self.upstream.get(h)) orelse return null;
        return try self.insert(h, obj);
    }

    fn lookup(self: *Tier, h: Hash) ?Object {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.objects.get(h);
    }

    /// Keep a copy. The hash is checked first, so a tier never stores or
    /// serves bytes that don't match their name.
    pub fn insert(self: *Tier, h: Hash, obj: Object) !Object {
        if (!hash.eql(hash.of(obj.kind, obj.bytes), h)) return error.CorruptObject;
        const gpa = self.arena_state.allocator();
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = try self.objects.getOrPut(gpa, h);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .kind = obj.kind, .bytes = try gpa.dupe(u8, obj.bytes) };
        }
        return gop.value_ptr.*;
    }

    pub fn count(self: *Tier) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.objects.count();
    }

    pub fn resetStats(self: *Tier) void {
        self.hits.store(0, .monotonic);
        self.misses.store(0, .monotonic);
    }
};

const TestOrigin = struct {
    objects: std.AutoHashMapUnmanaged(Hash, Object) = .empty,
    calls: usize = 0,

    fn get(ptr: *anyopaque, h: Hash) anyerror!?Object {
        const self: *TestOrigin = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        return self.objects.get(h);
    }
};

test "a miss is fetched once, then served locally" {
    const gpa = std.testing.allocator;
    var origin: TestOrigin = .{};
    defer origin.objects.deinit(gpa);
    const h = hash.of(.blob, "data");
    try origin.objects.put(gpa, h, .{ .kind = .blob, .bytes = "data" });

    const regional = try Tier.create(gpa, "zap-cache", .{ .ptr = &origin, .getFn = TestOrigin.get });
    defer regional.destroy();
    const daemon = try Tier.create(gpa, "zap-daemon", regional.source());
    defer daemon.destroy();

    _ = try daemon.source().get(h);
    _ = try daemon.source().get(h);
    try std.testing.expectEqual(@as(usize, 1), origin.calls);
    try std.testing.expectEqual(@as(u64, 1), daemon.hits.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), regional.misses.load(.monotonic));
}

test "objects whose bytes don't match their hash are rejected" {
    const gpa = std.testing.allocator;
    var origin: TestOrigin = .{};
    defer origin.objects.deinit(gpa);
    const h = hash.of(.blob, "real");
    try origin.objects.put(gpa, h, .{ .kind = .blob, .bytes = "tampered" });
    const tier = try Tier.create(gpa, "zap-cache", .{ .ptr = &origin, .getFn = TestOrigin.get });
    defer tier.destroy();
    try std.testing.expectError(error.CorruptObject, tier.source().get(h));
}
