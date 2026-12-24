//! The authoritative object store (the post's "cloud storage"): trees and
//! compressed file blobs, keyed by hash. Write-once, never modified, never
//! repacked, so there is no repository maintenance.

const std = @import("std");
const Mutex = @import("sync.zig").Mutex;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const Disk = @import("persist.zig").Disk;

pub const Object = struct {
    kind: hash.Kind,
    bytes: []const u8,
};

pub const ObjectStore = struct {
    /// Thread-safe allocator whose memory lives as long as the store.
    arena: std.mem.Allocator,
    /// File versions are written through to disk. Trees are derived, so they aren't.
    disk: ?*Disk = null,
    mutex: Mutex = .{},
    // ponytail: everything read stays in memory for the life of the process;
    // evict blobs when a server's working set outgrows RAM.
    objects: std.AutoHashMapUnmanaged(Hash, Object) = .empty,
    reads: std.atomic.Value(u64) = .init(0),
    writes: std.atomic.Value(u64) = .init(0),

    /// Store an object and return its name. Storing the same bytes twice is a no-op.
    pub fn put(self: *ObjectStore, kind: hash.Kind, bytes: []const u8) !Hash {
        const h = hash.of(kind, bytes);
        if (self.contains(h)) return h;
        if (kind == .blob) if (self.disk) |d| try d.putBlob(h, bytes);
        const copy = try self.arena.dupe(u8, bytes);
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = try self.objects.getOrPut(self.arena, h);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .kind = kind, .bytes = copy };
            _ = self.writes.fetchAdd(1, .monotonic);
        }
        return h;
    }

    pub fn get(self: *ObjectStore, h: Hash) !?Object {
        _ = self.reads.fetchAdd(1, .monotonic);
        if (self.lookup(h)) |obj| return obj;
        const d = self.disk orelse return null;
        const bytes = (try d.getBlob(self.arena, h)) orelse return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = try self.objects.getOrPut(self.arena, h);
        if (!gop.found_existing) gop.value_ptr.* = .{ .kind = .blob, .bytes = bytes };
        return gop.value_ptr.*;
    }

    fn lookup(self: *ObjectStore, h: Hash) ?Object {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.objects.get(h);
    }

    /// A file's length, without reading the file.
    pub fn size(self: *ObjectStore, h: Hash) !?u64 {
        if (self.lookup(h)) |obj| return obj.bytes.len;
        return if (self.disk) |d| d.blobSize(h) else null;
    }

    pub fn contains(self: *ObjectStore, h: Hash) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.objects.contains(h);
    }

    pub fn count(self: *ObjectStore) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.objects.count();
    }
};

test "put is idempotent and content addressed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var store: ObjectStore = .{ .arena = arena.allocator() };
    const a = try store.put(.blob, "x");
    const b = try store.put(.blob, "x");
    try std.testing.expect(hash.eql(a, b));
    try std.testing.expectEqual(@as(usize, 1), store.count());
    try std.testing.expectEqualStrings("x", (try store.get(a)).?.bytes);
}
