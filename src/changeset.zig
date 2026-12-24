//! A changeset is Zap's unit of work: an entry in a write-ahead log that
//! lists the files changed relative to its first parent, each pointing at a
//! content-addressed blob. Unlike a git commit, it does not point at a full
//! snapshot of the tree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;

pub const Op = enum { add, modify, delete };

pub const Change = struct {
    path: []const u8,
    op: Op,
    /// Content hash of the new file version. Null for deletes.
    blob: ?Hash = null,
};

pub const Changeset = struct {
    id: Hash,
    parents: []const Hash,
    author: []const u8,
    message: []const u8,
    /// Sorted by path, at most one change per path.
    changes: []const Change,

    pub fn firstParent(self: *const Changeset) ?Hash {
        return if (self.parents.len > 0) self.parents[0] else null;
    }

    pub fn find(self: *const Changeset, path: []const u8) ?Change {
        for (self.changes) |c| {
            if (std.mem.eql(u8, c.path, path)) return c;
        }
        return null;
    }
};

/// The changeset id is the hash of its metadata, so it is content addressed too.
pub fn computeId(
    gpa: Allocator,
    parents: []const Hash,
    author: []const u8,
    message: []const u8,
    changes: []const Change,
) !Hash {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (parents) |p| {
        const h = hash.hex(p);
        try buf.print(gpa, "parent {s}\n", .{&h});
    }
    try buf.print(gpa, "author {s}\nmessage {d}\n{s}\n", .{ author, message.len, message });
    for (changes) |c| {
        if (c.blob) |b| {
            const h = hash.hex(b);
            try buf.print(gpa, "{s} {s} {s}\n", .{ @tagName(c.op), &h, c.path });
        } else {
            try buf.print(gpa, "{s} - {s}\n", .{ @tagName(c.op), c.path });
        }
    }
    return hash.of(.changeset, buf.items);
}

pub fn validate(changes: []const Change) !void {
    for (changes, 0..) |c, i| {
        const p = c.path;
        if (p.len == 0 or p[0] == '/' or p[p.len - 1] == '/' or std.mem.indexOf(u8, p, "//") != null)
            return error.InvalidPath;
        if ((c.op == .delete) != (c.blob == null)) return error.InvalidChange;
        if (i > 0 and !std.mem.lessThan(u8, changes[i - 1].path, p)) return error.ChangesNotSorted;
    }
}

fn changeLess(_: void, a: Change, b: Change) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

pub fn sortChanges(changes: []Change) void {
    std.mem.sort(Change, changes, {}, changeLess);
}

test "validate rejects unsorted and malformed changes" {
    const b = hash.of(.blob, "x");
    try validate(&.{ .{ .path = "a", .op = .add, .blob = b }, .{ .path = "b", .op = .delete } });
    try std.testing.expectError(error.ChangesNotSorted, validate(&.{
        .{ .path = "b", .op = .add, .blob = b },
        .{ .path = "a", .op = .add, .blob = b },
    }));
    try std.testing.expectError(error.InvalidChange, validate(&.{.{ .path = "a", .op = .delete, .blob = b }}));
    try std.testing.expectError(error.InvalidPath, validate(&.{.{ .path = "/a", .op = .add, .blob = b }}));
}
