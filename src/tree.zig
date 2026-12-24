//! Tree objects: one directory listing per object, entries sorted by name.
//!
//! Encoding, one line per entry:  "<b|t> <64 hex chars> <name>\n"

const std = @import("std");
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const ObjectStore = @import("store.zig").ObjectStore;

pub const EntryKind = enum { blob, tree };

pub const Entry = struct {
    name: []const u8,
    kind: EntryKind,
    hash: Hash,
};

fn entryLess(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

pub fn encode(gpa: Allocator, entries: []Entry) ![]u8 {
    std.mem.sort(Entry, entries, {}, entryLess);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (entries) |e| {
        const kind_char: u8 = if (e.kind == .blob) 'b' else 't';
        const h = hash.hex(e.hash);
        try out.print(gpa, "{c} {s} {s}\n", .{ kind_char, &h, e.name });
    }
    return out.toOwnedSlice(gpa);
}

/// Entry names point into `bytes`, so `bytes` must outlive the result.
pub fn decode(gpa: Allocator, bytes: []const u8) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line.len < 68 or line[1] != ' ' or line[66] != ' ') return error.CorruptTree;
        const kind: EntryKind = switch (line[0]) {
            'b' => .blob,
            't' => .tree,
            else => return error.CorruptTree,
        };
        try list.append(gpa, .{ .name = line[67..], .kind = kind, .hash = try hash.parseHex(line[2..66]) });
    }
    return list.toOwnedSlice(gpa);
}

fn decodeStored(gpa: Allocator, store: *ObjectStore, h: ?Hash) ![]const Entry {
    const t = h orelse return &.{};
    const obj = (try store.get(t)) orelse return error.MissingObject;
    if (obj.kind != .tree) return error.NotATree;
    return try decode(gpa, obj.bytes);
}

fn find(entries: []const Entry, name: []const u8) ?usize {
    for (entries, 0..) |e, i| {
        if (std.mem.eql(u8, e.name, name)) return i;
    }
    return null;
}

fn firstComponent(path: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, path, '/')) |s| path[0..s] else path;
}

/// Find the entry at `path` (e.g. "svc/router/handler.go") under `root`.
pub fn lookup(gpa: Allocator, store: *ObjectStore, root: ?Hash, path: []const u8) !?Entry {
    var cur = root orelse return null;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |name| {
        const entries = try decodeStored(gpa, store, cur);
        defer gpa.free(entries);
        const idx = find(entries, name) orelse return null;
        const e = entries[idx];
        if (it.peek() == null) return e;
        if (e.kind != .tree) return null;
        cur = e.hash;
    }
    return null;
}

/// One file-level edit. `blob == null` deletes the path.
pub const Leaf = struct {
    path: []const u8,
    blob: ?Hash,
};

/// Build a new tree from `base` by applying `edits`.
///
/// Only the directories on the changed paths are read and rewritten; every
/// untouched subtree keeps its existing hash. So the cost of a commit scales
/// with the size of the change, not the size of the repo.
/// Returns null when the resulting directory is empty.
pub fn apply(gpa: Allocator, store: *ObjectStore, base: ?Hash, edits: []const Leaf) anyerror!?Hash {
    const decoded = try decodeStored(gpa, store, base);
    defer gpa.free(decoded);
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);
    try entries.appendSlice(gpa, decoded);

    const done = try gpa.alloc(bool, edits.len);
    defer gpa.free(done);
    @memset(done, false);
    var nested: std.ArrayList(Leaf) = .empty;
    defer nested.deinit(gpa);

    for (edits, 0..) |first, i| {
        if (done[i]) continue;
        const name = firstComponent(first.path);

        // Gather every edit under this name: a direct edit to `name` itself,
        // and nested edits that belong to the subtree `name/`.
        var direct: ?Leaf = null;
        nested.clearRetainingCapacity();
        for (edits[i..], i..) |e, k| {
            if (done[k] or !std.mem.eql(u8, firstComponent(e.path), name)) continue;
            done[k] = true;
            if (e.path.len == name.len) {
                direct = e;
            } else {
                try nested.append(gpa, .{ .path = e.path[name.len + 1 ..], .blob = e.blob });
            }
        }

        // Remove or replace a file first, so `name` can become a directory.
        if (direct != null) {
            if (find(entries.items, name)) |k| {
                if (entries.items[k].kind == .blob) _ = entries.orderedRemove(k);
            }
        }
        if (nested.items.len > 0) {
            var sub_base: ?Hash = null;
            if (find(entries.items, name)) |k| {
                if (entries.items[k].kind == .blob) return error.PathConflict;
                sub_base = entries.items[k].hash;
                _ = entries.orderedRemove(k);
            }
            const sub_edits = try gpa.dupe(Leaf, nested.items);
            defer gpa.free(sub_edits);
            if (try apply(gpa, store, sub_base, sub_edits)) |sub| {
                try entries.append(gpa, .{ .name = name, .kind = .tree, .hash = sub });
            }
        }
        // Add a file last: whatever directory is still there has files in it.
        if (direct) |d| if (d.blob) |bh| {
            if (find(entries.items, name) != null) return error.PathConflict;
            try entries.append(gpa, .{ .name = name, .kind = .blob, .hash = bh });
        };
    }

    if (entries.items.len == 0) return null;
    const bytes = try encode(gpa, entries.items);
    defer gpa.free(bytes);
    return try store.put(.tree, bytes);
}

pub const FileDelta = struct {
    path: []u8,
    before: ?Hash,
    after: ?Hash,
};

/// List files that differ between two trees. Subtrees with equal hashes are
/// skipped without being read, which is what makes server-side diffs cheap.
pub fn diffTrees(
    gpa: Allocator,
    store: *ObjectStore,
    a: ?Hash,
    b: ?Hash,
    prefix: []const u8,
    out: *std.ArrayList(FileDelta),
) anyerror!void {
    if (hash.optEql(a, b)) return;
    const ea = try decodeStored(gpa, store, a);
    defer gpa.free(ea);
    const eb = try decodeStored(gpa, store, b);
    defer gpa.free(eb);

    var i: usize = 0;
    var j: usize = 0;
    while (i < ea.len or j < eb.len) {
        const order: std.math.Order = if (i >= ea.len)
            .gt
        else if (j >= eb.len)
            .lt
        else
            std.mem.order(u8, ea[i].name, eb[j].name);
        switch (order) {
            .lt => {
                try oneSide(gpa, store, ea[i], prefix, true, out);
                i += 1;
            },
            .gt => {
                try oneSide(gpa, store, eb[j], prefix, false, out);
                j += 1;
            },
            .eq => {
                const x = ea[i];
                const y = eb[j];
                i += 1;
                j += 1;
                if (x.kind == y.kind and hash.eql(x.hash, y.hash)) continue;
                if (x.kind == .blob and y.kind == .blob) {
                    const path = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, x.name });
                    try out.append(gpa, .{ .path = path, .before = x.hash, .after = y.hash });
                } else if (x.kind == .tree and y.kind == .tree) {
                    const sub = try std.fmt.allocPrint(gpa, "{s}{s}/", .{ prefix, x.name });
                    defer gpa.free(sub);
                    try diffTrees(gpa, store, x.hash, y.hash, sub, out);
                } else {
                    try oneSide(gpa, store, x, prefix, true, out);
                    try oneSide(gpa, store, y, prefix, false, out);
                }
            },
        }
    }
}

fn oneSide(
    gpa: Allocator,
    store: *ObjectStore,
    e: Entry,
    prefix: []const u8,
    removed: bool,
    out: *std.ArrayList(FileDelta),
) anyerror!void {
    if (e.kind == .blob) {
        const path = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, e.name });
        try out.append(gpa, .{
            .path = path,
            .before = if (removed) e.hash else null,
            .after = if (removed) null else e.hash,
        });
        return;
    }
    const sub = try std.fmt.allocPrint(gpa, "{s}{s}/", .{ prefix, e.name });
    defer gpa.free(sub);
    if (removed) {
        try diffTrees(gpa, store, e.hash, null, sub, out);
    } else {
        try diffTrees(gpa, store, null, e.hash, sub, out);
    }
}

test "apply rewrites only the changed path" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var store: ObjectStore = .{ .arena = arena.allocator() };

    const b1 = try store.put(.blob, "one\n");
    const b2 = try store.put(.blob, "two\n");
    const root1 = (try apply(gpa, &store, null, &.{
        .{ .path = "a/x.txt", .blob = b1 },
        .{ .path = "b/y.txt", .blob = b1 },
    })).?;
    const root2 = (try apply(gpa, &store, root1, &.{
        .{ .path = "a/x.txt", .blob = b2 },
    })).?;

    // b/ was not touched, so its subtree hash is identical in both roots.
    const b_before = (try lookup(gpa, &store, root1, "b")).?;
    const b_after = (try lookup(gpa, &store, root2, "b")).?;
    try std.testing.expect(hash.eql(b_before.hash, b_after.hash));
    try std.testing.expect(hash.eql((try lookup(gpa, &store, root2, "a/x.txt")).?.hash, b2));

    // Deleting the last file removes the directory.
    const root3 = (try apply(gpa, &store, root2, &.{.{ .path = "a/x.txt", .blob = null }})).?;
    try std.testing.expect((try lookup(gpa, &store, root3, "a")) == null);

    var deltas: std.ArrayList(FileDelta) = .empty;
    defer {
        for (deltas.items) |d| gpa.free(d.path);
        deltas.deinit(gpa);
    }
    try diffTrees(gpa, &store, root1, root2, "", &deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.items.len);
    try std.testing.expectEqualStrings("a/x.txt", deltas.items[0].path);
}

test "a file never silently replaces a directory" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var store: ObjectStore = .{ .arena = arena.allocator() };
    const b = try store.put(.blob, "x\n");
    const root = try apply(gpa, &store, null, &.{.{ .path = "a/x", .blob = b }});
    try std.testing.expectError(error.PathConflict, apply(gpa, &store, root, &.{.{ .path = "a", .blob = b }}));

    // Emptying the directory in the same change makes room, and so does the reverse.
    const file = try apply(gpa, &store, root, &.{ .{ .path = "a", .blob = b }, .{ .path = "a/x", .blob = null } });
    try std.testing.expectEqual(EntryKind.blob, (try lookup(gpa, &store, file, "a")).?.kind);
    const dir = try apply(gpa, &store, file, &.{ .{ .path = "a", .blob = null }, .{ .path = "a/x", .blob = b } });
    try std.testing.expect(hash.eql(dir.?, root.?));
}
