//! The zap client. It holds very little: a working copy and a list of
//! changed paths (standing in for a filesystem watcher). Everything heavy
//! (commits, merges, history) happens on the server.
//!
//! Two lanes:
//!   metadata → straight to zap-server (resolve, create changeset, land)
//!   content  → through the local zap-daemon, by hash (trees, blobs)

const std = @import("std");
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const tree = @import("tree.zig");
const Object = @import("store.zig").Object;
const Change = @import("changeset.zig").Change;
const ObjectSource = @import("cache.zig").ObjectSource;
const server_mod = @import("server.zig");
const merge = @import("merge.zig");
const changeset = @import("changeset.zig");

pub const Mode = enum {
    /// Fetch every file under the included directories up front.
    sparse,
    /// Lay out names only; fetch a file's contents the first time it is read.
    virtual,
};

fn inside(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Is `dir` part of a checkout of `include`, or on the way to it? Empty means everything.
pub fn includesDir(include: []const []const u8, dir: []const u8) bool {
    for (include) |p| if (inside(p, dir) or inside(dir, p)) return true;
    return include.len == 0;
}

pub fn includesFile(include: []const []const u8, path: []const u8) bool {
    for (include) |p| if (inside(path, p)) return true;
    return include.len == 0;
}

/// A client in the same process as its server.
pub const Client = ClientOf(server_mod.Server);

/// `S` answers the metadata lane: the server itself, or `rpc.Remote`.
pub fn ClientOf(comptime S: type) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        name: []const u8,
        server: *S,
        objects: ObjectSource,

        base: ?Hash = null,
        mode: Mode = .sparse,
        include: std.ArrayList([]u8) = .empty,
        files: std.StringHashMapUnmanaged([]u8) = .empty,
        placeholders: std.StringHashMapUnmanaged(Hash) = .empty,
        dirty: std.StringHashMapUnmanaged(void) = .empty,
        /// Paths `sync` couldn't merge. Nothing can be committed until each is resolved.
        conflicts: std.StringHashMapUnmanaged(void) = .empty,

        object_requests: u64 = 0,
        skipped_dirs: u64 = 0,

        pub fn init(gpa: Allocator, name: []const u8, server: *S, objects: ObjectSource) Self {
            return .{ .gpa = gpa, .name = name, .server = server, .objects = objects };
        }

        pub fn deinit(self: *Self) void {
            self.clear();
            self.files.deinit(self.gpa);
            self.placeholders.deinit(self.gpa);
            self.dirty.deinit(self.gpa);
            self.conflicts.deinit(self.gpa);
            self.include.deinit(self.gpa);
        }

        fn clear(self: *Self) void {
            var fit = self.files.iterator();
            while (fit.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                self.gpa.free(e.value_ptr.*);
            }
            self.files.clearRetainingCapacity();
            var pit = self.placeholders.keyIterator();
            while (pit.next()) |k| self.gpa.free(k.*);
            self.placeholders.clearRetainingCapacity();
            self.clearDirty();
            var cit = self.conflicts.keyIterator();
            while (cit.next()) |k| self.gpa.free(k.*);
            self.conflicts.clearRetainingCapacity();
            for (self.include.items) |p| self.gpa.free(p);
            self.include.clearRetainingCapacity();
            self.object_requests = 0;
            self.skipped_dirs = 0;
        }

        fn clearDirty(self: *Self) void {
            var dit = self.dirty.keyIterator();
            while (dit.next()) |k| self.gpa.free(k.*);
            self.dirty.clearRetainingCapacity();
        }

        // -------------------------------------------------------------- checkout

        /// Check out `rev`, limited to the `include` directories (empty = everything).
        pub fn checkout(self: *Self, rev: Hash, include: []const []const u8, mode: Mode) !void {
            self.clear();
            for (include) |p| try self.include.append(self.gpa, try self.gpa.dupe(u8, p));
            self.mode = mode;
            self.base = rev;
            // Metadata lane: which root tree does this revision have?
            const root = try self.server.rootTree(rev);
            // Content lane: walk from the root, asking only for what we want.
            if (root) |r| try self.walk(r, "");
        }

        /// Move to `rev`, keeping work that isn't in it. Uncommitted edits and
        /// commits that never landed are merged onto `rev` and end up as
        /// uncommitted edits. Where both sides changed the same lines the file
        /// gets conflict markers and its path goes into `conflicts`.
        /// If this fails the working copy is unchanged.
        pub fn sync(self: *Self, rev: Hash) !void {
            const from: ?Hash = if (self.base) |b| try self.server.mergeBase(b, rev) else null;
            try self.moveTo(rev, from);
        }

        /// Mark a conflicted path as dealt with, whatever the file now says.
        pub fn resolve(self: *Self, path: []const u8) !void {
            const kv = self.conflicts.fetchRemove(path) orelse return error.NotInConflict;
            self.gpa.free(kv.key);
        }

        /// Carry everything that differs from `from` over to `rev`.
        fn moveTo(self: *Self, rev: Hash, from: ?Hash) !void {
            if (self.conflicts.count() > 0) return error.UnresolvedConflicts;
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var mine: std.StringArrayHashMapUnmanaged(void) = .empty;
            if (self.base) |b| {
                for (try self.server.changedSince(arena, from, b)) |p| try mine.put(arena, p, {});
            }
            var dit = self.dirty.keyIterator();
            while (dit.next()) |k| try mine.put(arena, try arena.dupe(u8, k.*), {});

            // Build the new working copy on the side, so a failure loses nothing.
            var next = Self.init(self.gpa, self.name, self.server, self.objects);
            errdefer next.deinit();
            try next.checkout(rev, self.include.items, self.mode);

            const Write = struct { path: []const u8, text: []const u8, conflict: bool };
            var writes: std.ArrayList(Write) = .empty;
            for (mine.keys()) |path| {
                const base = try self.textAt(from, path);
                const theirs = try self.textAt(rev, path);
                const ours = if (self.dirty.contains(path)) self.files.get(path) else try self.textAt(self.base, path);

                if (same(ours, base) or same(ours, theirs)) continue;
                if (same(theirs, base)) {
                    if (ours) |text| {
                        try writes.append(arena, .{ .path = path, .text = text, .conflict = false });
                    } else if (next.has(path)) try next.remove(path);
                    continue;
                }
                // I deleted a file someone else edited: keep their version.
                const my_text = ours orelse {
                    try next.markConflict(path);
                    continue;
                };
                var text = my_text;
                var conflict = true;
                if (theirs) |t| switch (try merge.merge3(arena, base orelse "", t, my_text)) {
                    .clean => |merged| {
                        text = merged;
                        conflict = false;
                    },
                    .conflict => if (!merge.isBinary(t) and !merge.isBinary(my_text)) {
                        text = try merge.mergeMarked(arena, base orelse "", t, my_text);
                    },
                };
                try writes.append(arena, .{ .path = path, .text = text, .conflict = conflict });
            }
            // Writes go after all removals, so a directory I turned into a file is gone by now.
            for (writes.items) |w| {
                const path = try next.freePath(arena, w.path);
                if (!next.wantsFile(path)) {
                    const p = try self.gpa.dupe(u8, path);
                    errdefer self.gpa.free(p);
                    try next.include.append(self.gpa, p);
                }
                try next.write(path, w.text);
                if (w.conflict or path.ptr != w.path.ptr) try next.markConflict(path);
            }
            self.deinit();
            self.* = next;
        }

        fn same(a: ?[]const u8, b: ?[]const u8) bool {
            if (a == null or b == null) return a == null and b == null;
            return std.mem.eql(u8, a.?, b.?);
        }

        /// A file's contents at a revision, without touching the working copy.
        pub fn textAt(self: *Self, rev: ?Hash, path: []const u8) !?[]const u8 {
            const h = (try self.server.fileBlob(rev orelse return null, path)) orelse return null;
            return (try self.fetch(h)).bytes;
        }

        pub fn markConflict(self: *Self, path: []const u8) !void {
            if (self.conflicts.contains(path)) return;
            const p = try self.gpa.dupe(u8, path);
            errdefer self.gpa.free(p);
            try self.conflicts.put(self.gpa, p, {});
        }

        /// `path`, or if a file and a directory would collide there, the same path
        /// with ".mine" added to the part that collides.
        fn freePath(self: *Self, arena: Allocator, path: []const u8) ![]const u8 {
            var p = path;
            while (true) {
                const end = self.blockedAt(p) orelse if (p.ptr != path.ptr and self.has(p)) p.len else return p;
                p = try std.fmt.allocPrint(arena, "{s}.mine{s}", .{ p[0..end], p[end..] });
            }
        }

        fn blockedAt(self: *Self, path: []const u8) ?usize {
            var start: usize = 0;
            while (std.mem.indexOfScalarPos(u8, path, start, '/')) |s| : (start = s + 1) {
                if (self.has(path[0..s])) return s;
            }
            var fit = self.files.keyIterator();
            while (fit.next()) |k| if (k.len > path.len and inside(k.*, path)) return path.len;
            var pit = self.placeholders.keyIterator();
            while (pit.next()) |k| if (k.len > path.len and inside(k.*, path)) return path.len;
            return null;
        }

        fn fetch(self: *Self, h: Hash) !Object {
            self.object_requests += 1;
            return (try self.objects.get(h)) orelse error.MissingObject;
        }

        fn walk(self: *Self, tree_hash: Hash, prefix: []const u8) anyerror!void {
            const obj = try self.fetch(tree_hash);
            const entries = try tree.decode(self.gpa, obj.bytes);
            defer self.gpa.free(entries);
            for (entries) |e| {
                const path = try std.fmt.allocPrint(self.gpa, "{s}{s}", .{ prefix, e.name });
                changeset.validatePath(path) catch |err| {
                    self.gpa.free(path);
                    return err;
                };
                switch (e.kind) {
                    .tree => {
                        defer self.gpa.free(path);
                        // Sparse checkout needs no special protocol: unwanted
                        // directories are simply never requested.
                        if (!self.wantsDir(path)) {
                            self.skipped_dirs += 1;
                            continue;
                        }
                        const sub = try std.fmt.allocPrint(self.gpa, "{s}/", .{path});
                        defer self.gpa.free(sub);
                        try self.walk(e.hash, sub);
                    },
                    .blob => {
                        if (!self.wantsFile(path)) {
                            self.gpa.free(path);
                            continue;
                        }
                        switch (self.mode) {
                            .virtual => try self.placeholders.put(self.gpa, path, e.hash),
                            .sparse => {
                                errdefer self.gpa.free(path);
                                const blob = try self.fetch(e.hash);
                                try self.files.put(self.gpa, path, try self.gpa.dupe(u8, blob.bytes));
                            },
                        }
                    },
                }
            }
        }

        fn wantsDir(self: *Self, dir: []const u8) bool {
            return includesDir(self.include.items, dir);
        }

        pub fn wantsFile(self: *Self, path: []const u8) bool {
            return includesFile(self.include.items, path);
        }

        // -------------------------------------------------------- working copy

        pub fn read(self: *Self, path: []const u8) !?[]const u8 {
            if (self.files.get(path)) |bytes| return bytes;
            if (self.placeholders.fetchRemove(path)) |kv| {
                // Virtualized checkout: materialize on first read.
                const blob = self.fetch(kv.value) catch |err| {
                    self.gpa.free(kv.key);
                    return err;
                };
                const bytes = try self.gpa.dupe(u8, blob.bytes);
                try self.files.put(self.gpa, kv.key, bytes);
                return bytes;
            }
            return null;
        }

        pub fn write(self: *Self, path: []const u8, bytes: []const u8) !void {
            if (!self.wantsFile(path)) return error.OutsideSparseCheckout;
            try self.markDirty(path);
            if (self.placeholders.fetchRemove(path)) |kv| self.gpa.free(kv.key);
            const copy = try self.gpa.dupe(u8, bytes);
            errdefer self.gpa.free(copy);
            if (self.files.getPtr(path)) |slot| {
                self.gpa.free(slot.*);
                slot.* = copy;
            } else {
                try self.files.put(self.gpa, try self.gpa.dupe(u8, path), copy);
            }
        }

        pub fn has(self: *Self, path: []const u8) bool {
            return self.files.contains(path) or self.placeholders.contains(path);
        }

        pub fn remove(self: *Self, path: []const u8) !void {
            if (!self.has(path)) return error.FileNotFound;
            try self.markDirty(path);
            if (self.files.fetchRemove(path)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            } else if (self.placeholders.fetchRemove(path)) |kv| self.gpa.free(kv.key);
        }

        fn markDirty(self: *Self, path: []const u8) !void {
            if (self.dirty.contains(path)) return;
            try self.dirty.put(self.gpa, try self.gpa.dupe(u8, path), {});
        }

        fn lessStr(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }

        // --------------------------------------------------------------- commit

        /// Upload new file contents, then ask the server to create a changeset.
        /// Only the paths the watcher saw change are sent.
        pub fn commit(self: *Self, message: []const u8) !Hash {
            if (self.conflicts.count() > 0) return error.UnresolvedConflicts;
            var paths: std.ArrayList([]const u8) = .empty;
            defer paths.deinit(self.gpa);
            var it = self.dirty.keyIterator();
            while (it.next()) |k| try paths.append(self.gpa, k.*);
            std.mem.sort([]const u8, paths.items, {}, lessStr);

            var changes: std.ArrayList(Change) = .empty;
            defer changes.deinit(self.gpa);
            for (paths.items) |p| {
                const before: ?Hash = if (self.base) |b| try self.server.fileBlob(b, p) else null;
                if (self.files.get(p)) |bytes| {
                    const h = try self.server.putBlob(bytes);
                    if (before) |old| {
                        if (hash.eql(old, h)) continue;
                    }
                    try changes.append(self.gpa, .{ .path = p, .op = if (before == null) .add else .modify, .blob = h });
                } else if (before != null) {
                    try changes.append(self.gpa, .{ .path = p, .op = .delete });
                }
            }

            const id = try self.server.createChangeset(.{
                .parent = self.base,
                .author = self.name,
                .message = message,
                .changes = changes.items,
            });
            self.clearDirty();
            self.base = id;
            return id;
        }

        /// Land the current base on `ref`; on success, move the working copy to
        /// what actually landed (which includes other people's changes if the
        /// server had to rebase).
        pub fn land(self: *Self, ref: []const u8) !server_mod.LandResult {
            if (self.conflicts.count() > 0) return error.UnresolvedConflicts;
            const result = try self.server.land(ref, self.base orelse return error.NothingToLand);
            switch (result) {
                .landed => |l| if (l.rebased) try self.moveTo(l.id, self.base) else {
                    self.base = l.id;
                },
                .conflict => {},
            }
            return result;
        }
    };
}

const testing = std.testing;
const Server = server_mod.Server;
const Tier = @import("cache.zig").Tier;
const Op = @import("changeset.zig").Op;

test "sparse and virtual checkouts fetch only what is used" {
    const gpa = testing.allocator;
    const s = try Server.create(gpa);
    defer s.destroy();
    const daemon = try Tier.create(gpa, "zap-daemon", s.source());
    defer daemon.destroy();

    var seed = Client.init(gpa, "seed", s, daemon.source());
    defer seed.deinit();
    try seed.write("svc/a.txt", "a\n");
    try seed.write("svc/b.txt", "b\n");
    try seed.write("research/big.bin", "big\n");
    try seed.write("README.md", "hi\n");
    _ = try seed.commit("seed");
    _ = try seed.land("main");

    var job = Client.init(gpa, "job", s, daemon.source());
    defer job.deinit();
    try job.checkout(s.resolve("main").?, &.{"svc"}, .sparse);
    try testing.expectEqual(@as(u64, 1), job.skipped_dirs);
    try testing.expect((try job.read("research/big.bin")) == null);
    try testing.expectEqualStrings("a\n", (try job.read("svc/a.txt")).?);
    try testing.expectError(error.OutsideSparseCheckout, job.write("README.md", "x"));

    try job.checkout(s.resolve("main").?, &.{}, .virtual);
    const before = job.object_requests;
    _ = try job.read("svc/b.txt");
    try testing.expectEqual(before + 1, job.object_requests);

    try job.write("svc/a.txt", "A\n");
    try job.remove("svc/b.txt");
    const id = try job.commit("edit");
    const cs = s.get(id).?;
    try testing.expectEqual(@as(usize, 2), cs.changes.len);
    try testing.expectEqual(Op.modify, cs.changes[0].op);
    try testing.expectEqual(Op.delete, cs.changes[1].op);
}

test "a failed remove doesn't delete the file on the next commit" {
    const gpa = testing.allocator;
    const s = try Server.create(gpa);
    defer s.destroy();
    var seed = Client.init(gpa, "seed", s, s.source());
    defer seed.deinit();
    try seed.write("svc/a.txt", "a\n");
    try seed.write("README.md", "hi\n");
    _ = try seed.commit("seed");
    _ = try seed.land("main");
    var job = Client.init(gpa, "job", s, s.source());
    defer job.deinit();
    try job.checkout(s.resolve("main").?, &.{"svc"}, .sparse);
    try testing.expectError(error.FileNotFound, job.remove("README.md"));
    try job.write("svc/a.txt", "b\n");
    const id = try job.commit("edit a");
    try testing.expectEqual(@as(usize, 1), s.get(id).?.changes.len);
}

test "sync keeps local work, and conflicts must be resolved before committing" {
    const gpa = testing.allocator;
    const s = try Server.create(gpa);
    defer s.destroy();
    var a = Client.init(gpa, "a", s, s.source());
    defer a.deinit();
    for ([_][]const u8{ "both.txt", "clean.txt", "gone.txt", "kept.txt", "other.txt" }) |p| try a.write(p, "1\n2\n3\n4\n5\n");
    _ = try a.commit("seed");
    _ = try a.land("main");

    var b = Client.init(gpa, "b", s, s.source());
    defer b.deinit();
    try b.checkout(s.resolve("main").?, &.{}, .virtual);
    // One commit that hasn't landed, plus uncommitted edits.
    try b.write("both.txt", "1\nB\n3\n4\n5\n");
    try b.write("clean.txt", "B\n2\n3\n4\n5\n");
    _ = try b.commit("b's work");
    try b.write("gone.txt", "1\n2\n3\n4\nB\n");
    try b.remove("kept.txt");
    try b.write("lib", "b's file\n");

    try a.write("both.txt", "1\nA\n3\n4\n5\n");
    try a.write("clean.txt", "1\n2\n3\n4\nA\n");
    try a.remove("gone.txt");
    try a.write("kept.txt", "A\n2\n3\n4\n5\n");
    try a.write("lib/x.txt", "a's directory\n");
    _ = try a.commit("a's work");
    _ = try a.land("main");

    try testing.expect(try b.land("main") == .conflict);
    try b.sync(s.resolve("main").?);
    try testing.expectEqualStrings("1\n<<<<<<< main\nA\n=======\nB\n>>>>>>> yours\n3\n4\n5\n", (try b.read("both.txt")).?);
    try testing.expectEqualStrings("B\n2\n3\n4\nA\n", (try b.read("clean.txt")).?);
    try testing.expectEqualStrings("1\n2\n3\n4\nB\n", (try b.read("gone.txt")).?);
    try testing.expectEqualStrings("A\n2\n3\n4\n5\n", (try b.read("kept.txt")).?);
    try testing.expectEqualStrings("b's file\n", (try b.read("lib.mine")).?);
    try testing.expect(!b.dirty.contains("other.txt"));

    try testing.expectEqual(@as(u32, 4), b.conflicts.count());
    try testing.expectError(error.UnresolvedConflicts, b.commit("too early"));
    try testing.expectError(error.UnresolvedConflicts, b.sync(s.resolve("main").?));
    try b.write("both.txt", "1\nAB\n3\n4\n5\n");
    for ([_][]const u8{ "both.txt", "gone.txt", "kept.txt", "lib.mine" }) |p| try b.resolve(p);
    try testing.expectError(error.NotInConflict, b.resolve("clean.txt"));
    _ = try b.commit("b's work, merged");
    try testing.expect(!(try b.land("main")).landed.rebased);
    try testing.expectEqualStrings("1\nAB\n3\n4\n5\n", (try s.readFile(s.resolve("main").?, "both.txt")).?);
}

test "landing with uncommitted edits keeps them" {
    const gpa = testing.allocator;
    const s = try Server.create(gpa);
    defer s.destroy();
    var a = Client.init(gpa, "a", s, s.source());
    defer a.deinit();
    try a.write("f.txt", "1\n2\n3\n");
    _ = try a.commit("seed");
    _ = try a.land("main");
    var b = Client.init(gpa, "b", s, s.source());
    defer b.deinit();
    try b.checkout(s.resolve("main").?, &.{}, .sparse);
    try b.write("f.txt", "1\n2\nB\n");
    _ = try b.commit("committed");
    try b.write("f.txt", "1\n2\nB, still editing\n");

    try a.write("f.txt", "A\n2\n3\n");
    _ = try a.commit("first");
    _ = try a.land("main");
    try testing.expect((try b.land("main")).landed.rebased);
    try testing.expectEqualStrings("A\n2\nB\n", (try s.readFile(s.resolve("main").?, "f.txt")).?);
    try testing.expectEqualStrings("A\n2\nB, still editing\n", (try b.read("f.txt")).?);
    try testing.expectEqual(@as(u32, 0), b.conflicts.count());
}
