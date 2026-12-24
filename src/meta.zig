//! The metadata store (the post uses Spanner): the append-only changeset log
//! and the refs table.
//!
//! Appending a changeset touches no ref and needs no coordination beyond the
//! append itself. Moving a ref is a separate compare-and-swap on one row,
//! guarded by its own lock, so commits never wait on ref updates.

const std = @import("std");
const Mutex = @import("sync.zig").Mutex;
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const changeset = @import("changeset.zig");
const Changeset = changeset.Changeset;
const Change = changeset.Change;
const Disk = @import("persist.zig").Disk;

pub const MetaStore = struct {
    /// Thread-safe allocator whose memory lives as long as the store.
    arena: Allocator,

    log_mutex: Mutex = .{},
    log: std.ArrayList(*const Changeset) = .empty,
    by_id: std.AutoHashMapUnmanaged(Hash, *const Changeset) = .empty,

    ref_mutex: Mutex = .{},
    refs: std.StringHashMapUnmanaged(Hash) = .empty,
    cas_ok: std.atomic.Value(u64) = .init(0),
    cas_failed: std.atomic.Value(u64) = .init(0),

    pub const Appended = struct { cs: *const Changeset, new: bool };

    /// Append to the write-ahead log. Idempotent: the same id returns the existing entry.
    /// The entry reaches `disk` before anyone can see it; null if it is there already.
    pub fn append(self: *MetaStore, cs: Changeset, disk: ?*Disk) !Appended {
        const a = self.arena;
        self.log_mutex.lock();
        defer self.log_mutex.unlock();
        if (self.by_id.get(cs.id)) |existing| return .{ .cs = existing, .new = false };
        if (disk) |d| try d.append(.{ .changeset = cs });

        const changes = try a.alloc(Change, cs.changes.len);
        for (cs.changes, changes) |src, *dst| {
            dst.* = .{ .path = try a.dupe(u8, src.path), .op = src.op, .blob = src.blob };
        }
        const stored = try a.create(Changeset);
        stored.* = .{
            .id = cs.id,
            .parents = try a.dupe(Hash, cs.parents),
            .author = try a.dupe(u8, cs.author),
            .message = try a.dupe(u8, cs.message),
            .changes = changes,
        };
        try self.log.append(a, stored);
        try self.by_id.put(a, cs.id, stored);
        return .{ .cs = stored, .new = true };
    }

    pub fn get(self: *MetaStore, id: Hash) ?*const Changeset {
        self.log_mutex.lock();
        defer self.log_mutex.unlock();
        return self.by_id.get(id);
    }

    pub fn count(self: *MetaStore) usize {
        self.log_mutex.lock();
        defer self.log_mutex.unlock();
        return self.log.items.len;
    }

    pub fn readRef(self: *MetaStore, name: []const u8) ?Hash {
        self.ref_mutex.lock();
        defer self.ref_mutex.unlock();
        return self.refs.get(name);
    }

    pub fn hasRefs(self: *MetaStore) bool {
        self.ref_mutex.lock();
        defer self.ref_mutex.unlock();
        return self.refs.count() > 0;
    }

    /// Point `name` at `new` only if it still points at `expected`
    /// (null means the ref must not exist yet). Returns false when someone
    /// else moved the ref first.
    pub fn casRef(self: *MetaStore, name: []const u8, expected: ?Hash, new: Hash, disk: ?*Disk) !bool {
        self.ref_mutex.lock();
        defer self.ref_mutex.unlock();
        const current = self.refs.get(name);
        if (!hash.optEql(current, expected)) {
            _ = self.cas_failed.fetchAdd(1, .monotonic);
            return false;
        }
        if (disk) |d| try d.append(.{ .ref = .{ .name = name, .id = new } });
        if (self.refs.getPtr(name)) |slot| {
            slot.* = new;
        } else {
            try self.refs.put(self.arena, try self.arena.dupe(u8, name), new);
        }
        _ = self.cas_ok.fetchAdd(1, .monotonic);
        return true;
    }
};

test "compare-and-swap only succeeds from the expected value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var meta: MetaStore = .{ .arena = arena.allocator() };
    const a = hash.of(.changeset, "a");
    const b = hash.of(.changeset, "b");
    try std.testing.expect(try meta.casRef("main", null, a, null));
    try std.testing.expect(!try meta.casRef("main", null, b, null));
    try std.testing.expect(try meta.casRef("main", a, b, null));
    try std.testing.expect(!try meta.casRef("main", a, b, null));
    try std.testing.expect(hash.eql(meta.readRef("main").?, b));
}
