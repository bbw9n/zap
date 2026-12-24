//! Storage for derived data: anything that is not part of a changeset itself
//! (root trees, commit-graph skip lists, blame). Each type is defined
//! recursively, so its value for a changeset is computed from the values of
//! that changeset's parents. `Server.ensure` drives the computation; this file
//! only holds the memoized results.

const std = @import("std");
const Mutex = @import("sync.zig").Mutex;
const Allocator = std.mem.Allocator;
const Hash = @import("hash.zig").Hash;

pub fn Table(comptime V: type) type {
    return struct {
        const Self = @This();

        mutex: Mutex = .{},
        values: std.AutoHashMapUnmanaged(Hash, V) = .empty,
        computed: std.atomic.Value(u64) = .init(0),

        pub fn get(self: *Self, id: Hash) ?V {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.values.get(id);
        }

        /// Values are deterministic, so if two threads race to compute the
        /// same entry, the first write wins and the second is identical anyway.
        pub fn put(self: *Self, gpa: Allocator, id: Hash, value: V) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const gop = try self.values.getOrPut(gpa, id);
            if (!gop.found_existing) {
                gop.value_ptr.* = value;
                _ = self.computed.fetchAdd(1, .monotonic);
            }
        }
    };
}
