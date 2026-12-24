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
const Server = server_mod.Server;

pub const Mode = enum {
    /// Fetch every file under the included directories up front.
    sparse,
    /// Lay out names only; fetch a file's contents the first time it is read.
    virtual,
};

pub const Client = struct {
    gpa: Allocator,
    name: []const u8,
    server: *Server,
    objects: ObjectSource,

    base: ?Hash = null,
    mode: Mode = .sparse,
    include: std.ArrayList([]u8) = .empty,
    files: std.StringHashMapUnmanaged([]u8) = .empty,
    placeholders: std.StringHashMapUnmanaged(Hash) = .empty,
    dirty: std.StringHashMapUnmanaged(void) = .empty,

    object_requests: u64 = 0,
    skipped_dirs: u64 = 0,

    pub fn init(gpa: Allocator, name: []const u8, server: *Server, objects: ObjectSource) Client {
        return .{ .gpa = gpa, .name = name, .server = server, .objects = objects };
    }

    pub fn deinit(self: *Client) void {
        self.clear();
        self.files.deinit(self.gpa);
        self.placeholders.deinit(self.gpa);
        self.dirty.deinit(self.gpa);
        self.include.deinit(self.gpa);
    }

    fn clear(self: *Client) void {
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
        for (self.include.items) |p| self.gpa.free(p);
        self.include.clearRetainingCapacity();
        self.object_requests = 0;
        self.skipped_dirs = 0;
    }

    fn clearDirty(self: *Client) void {
        var dit = self.dirty.keyIterator();
        while (dit.next()) |k| self.gpa.free(k.*);
        self.dirty.clearRetainingCapacity();
    }

    // -------------------------------------------------------------- checkout

    /// Check out `rev`, limited to the `include` directories (empty = everything).
    pub fn checkout(self: *Client, rev: Hash, include: []const []const u8, mode: Mode) !void {
        self.clear();
        for (include) |p| try self.include.append(self.gpa, try self.gpa.dupe(u8, p));
        self.mode = mode;
        self.base = rev;
        // Metadata lane: which root tree does this revision have?
        const root = try self.server.rootTree(rev);
        // Content lane: walk from the root, asking only for what we want.
        if (root) |r| try self.walk(r, "");
    }

    /// Check out a newer revision with the same sparse settings.
    pub fn sync(self: *Client, rev: Hash) !void {
        if (self.dirty.count() > 0) return error.UncommittedChanges;
        var inc: std.ArrayList([]const u8) = .empty;
        defer inc.deinit(self.gpa);
        defer for (inc.items) |p| self.gpa.free(p);
        for (self.include.items) |p| try inc.append(self.gpa, try self.gpa.dupe(u8, p));
        try self.checkout(rev, inc.items, self.mode);
    }

    fn fetch(self: *Client, h: Hash) !Object {
        self.object_requests += 1;
        return (try self.objects.get(h)) orelse error.MissingObject;
    }

    fn walk(self: *Client, tree_hash: Hash, prefix: []const u8) anyerror!void {
        const obj = try self.fetch(tree_hash);
        const entries = try tree.decode(self.gpa, obj.bytes);
        defer self.gpa.free(entries);
        for (entries) |e| {
            const path = try std.fmt.allocPrint(self.gpa, "{s}{s}", .{ prefix, e.name });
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

    fn inside(path: []const u8, dir: []const u8) bool {
        return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
    }

    fn wantsDir(self: *Client, dir: []const u8) bool {
        if (self.include.items.len == 0) return true;
        for (self.include.items) |p| {
            if (inside(p, dir) or inside(dir, p)) return true;
        }
        return false;
    }

    fn wantsFile(self: *Client, path: []const u8) bool {
        if (self.include.items.len == 0) return true;
        for (self.include.items) |p| {
            if (inside(path, p)) return true;
        }
        return false;
    }

    // -------------------------------------------------------- working copy

    pub fn read(self: *Client, path: []const u8) !?[]const u8 {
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

    pub fn write(self: *Client, path: []const u8, bytes: []const u8) !void {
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

    pub fn remove(self: *Client, path: []const u8) !void {
        try self.markDirty(path);
        if (self.files.fetchRemove(path)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value);
        } else if (self.placeholders.fetchRemove(path)) |kv| {
            self.gpa.free(kv.key);
        } else return error.FileNotFound;
    }

    fn markDirty(self: *Client, path: []const u8) !void {
        if (self.dirty.contains(path)) return;
        try self.dirty.put(self.gpa, try self.gpa.dupe(u8, path), {});
    }

    fn lessStr(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    // --------------------------------------------------------------- commit

    /// Upload new file contents, then ask the server to create a changeset.
    /// Only the paths the watcher saw change are sent.
    pub fn commit(self: *Client, message: []const u8) !Hash {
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
    pub fn land(self: *Client, ref: []const u8) !server_mod.LandResult {
        const result = try self.server.land(ref, self.base orelse return error.NothingToLand);
        switch (result) {
            .landed => |l| if (l.rebased) try self.sync(l.id) else {
                self.base = l.id;
            },
            .conflict => {},
        }
        return result;
    }
};

const testing = std.testing;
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
