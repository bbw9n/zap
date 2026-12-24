//! A checkout on disk. Holds no copy of the repository: `.zap/state` records
//! the server, the revision and the sparse directories, and everything else is
//! worked out by comparing the files with that revision's tree.
//!
//! A lazy checkout (see `mount.zig`) works the same way, except that a missing
//! file only means it hasn't been fetched. Deletions are recorded as empty
//! files under `.zap/deleted`, whose presence marks the checkout as lazy.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const wire = @import("wire.zig");
const changeset = @import("changeset.zig");
const Remote = @import("rpc.zig").Remote;
const Client = @import("client.zig").ClientOf(Remote);
const Ignore = @import("ignore.zig").Ignore;

pub const deleted_dir = ".zap/deleted";

/// What a file looked like when we last hashed it.
const Seen = struct {
    path: []const u8,
    size: u64,
    inode: u64,
    mtime: u64,
    ctime: u64,
    hash: Hash,

    fn init(path: []const u8, st: Io.File.Stat, h: Hash) Seen {
        return .{ .path = path, .size = st.size, .inode = @intCast(st.inode), .mtime = nanos(st.mtime), .ctime = nanos(st.ctime), .hash = h };
    }
    fn nanos(t: Io.Timestamp) u64 {
        return @bitCast(@as(i64, @truncate(t.nanoseconds)));
    }
};

pub const State = struct {
    socket: []const u8,
    base: ?Hash,
    include: []const []const u8,
    conflicts: []const []const u8,
};

pub const Status = struct { path: []const u8, kind: enum { added, modified, deleted }, conflict: bool };

pub const Workspace = struct {
    arena_state: std.heap.ArenaAllocator,
    io: Io,
    dir: Io.Dir,
    lock: Io.File,
    socket: []const u8,
    remote: *Remote,
    client: Client,
    /// Files in the base revision, within the sparse directories.
    tracked: std.StringHashMapUnmanaged(void) = .empty,
    /// What was on disk when we looked.
    on_disk: std.StringHashMapUnmanaged(Hash) = .empty,
    lazy: bool = false,

    /// Turn `dir` into a checkout of main. `dir` needs the `iterate` option.
    pub fn create(gpa: Allocator, io: Io, dir: Io.Dir, author: []const u8, socket: []const u8, include: []const []const u8, lazy: bool) !*Workspace {
        for (include) |p| try changeset.validatePath(p);
        if (dir.access(io, ".zap/state", .{})) return error.AlreadyACheckout else |_| {}
        const remote = try Remote.connect(gpa, io, socket);
        errdefer remote.destroy();
        const head = try remote.resolve("main");
        // With nothing to check out, existing files can become the first commit.
        if (head != null) {
            var it = dir.iterate();
            while (try it.next(io)) |e| if (!changeset.isReserved(e.name)) return error.DirectoryNotEmpty;
        }
        if (lazy) try dir.createDirPath(io, deleted_dir);
        const self = try init(gpa, io, dir, author, remote, .{ .socket = socket, .base = head, .include = include, .conflicts = &.{} });
        errdefer self.deinitExceptRemote();
        try self.flush();
        return self;
    }

    /// Open the checkout in `dir` and find out what changed.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, author: []const u8) !*Workspace {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const socket = (try readState(io, dir, arena)).socket;
        const remote = try Remote.connect(gpa, io, socket);
        errdefer remote.destroy();
        const self = try init(gpa, io, dir, author, remote, null);
        errdefer self.deinitExceptRemote();
        try self.scan();
        return self;
    }

    fn init(gpa: Allocator, io: Io, dir: Io.Dir, author: []const u8, remote: *Remote, fresh: ?State) !*Workspace {
        try dir.createDirPath(io, ".zap");
        // One command at a time per checkout; the next one waits.
        const lock = try dir.createFile(io, ".zap/lock", .{ .lock = .exclusive });
        errdefer lock.close(io);
        const self = try gpa.create(Workspace);
        errdefer gpa.destroy(self);
        self.* = .{
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .dir = dir,
            .lock = lock,
            .socket = "",
            .remote = remote,
            .client = .init(gpa, author, remote, remote.source()),
            .lazy = if (dir.access(io, deleted_dir, .{})) true else |_| false,
        };
        errdefer self.arena_state.deinit();
        errdefer self.client.deinit();
        const arena = self.arena_state.allocator();
        const state = fresh orelse try readState(io, dir, arena);
        self.socket = try arena.dupe(u8, state.socket);
        if (state.base) |rev| {
            // ponytail: re-reads the base's trees on every command; cache them under .zap when that's slow.
            try self.client.checkout(rev, state.include, .virtual);
        } else for (state.include) |p| try self.client.include.append(gpa, try gpa.dupe(u8, p));
        for (state.conflicts) |p| try self.client.markConflict(p);
        var it = self.client.placeholders.keyIterator();
        while (it.next()) |k| try self.tracked.put(arena, try arena.dupe(u8, k.*), {});
        return self;
    }

    fn deinitExceptRemote(self: *Workspace) void {
        const gpa = self.arena_state.child_allocator;
        self.client.deinit();
        self.lock.close(self.io);
        self.arena_state.deinit();
        gpa.destroy(self);
    }

    pub fn close(self: *Workspace) void {
        const remote = self.remote;
        self.deinitExceptRemote();
        remote.destroy();
    }

    /// Tell the client about every file that differs from the base.
    fn scan(self: *Workspace) !void {
        const arena = self.arena_state.allocator();
        const ignore = try self.loadIgnore();
        // Directories to look through even if they are ignored.
        var tracked_dirs: std.StringHashMapUnmanaged(void) = .empty;
        if (ignore.rules.len > 0) {
            var tit = self.tracked.keyIterator();
            while (tit.next()) |k| {
                var p: []const u8 = k.*;
                while (std.fs.path.dirname(p)) |d| : (p = d) if ((try tracked_dirs.getOrPut(arena, d)).found_existing) break;
            }
        }
        var seen: std.StringHashMapUnmanaged(Seen) = .empty;
        const old_index = self.readIndex();
        for (old_index) |s| try seen.put(arena, s.path, s);
        var index: std.ArrayList(Seen) = .empty;
        var reread = false;
        // A file changed this recently could change again without its times showing it.
        const settled = Io.Timestamp.now(self.io, .real).subDuration(.fromSeconds(2)).nanoseconds;

        var walker = try self.dir.walkSelectively(self.client.gpa);
        defer walker.deinit();
        while (try walker.next(self.io)) |e| {
            if (changeset.isReserved(e.basename)) continue;
            switch (e.kind) {
                .directory => {
                    if (!tracked_dirs.contains(e.path) and ignore.matches(e.path, true)) continue;
                    try walker.enter(self.io, e);
                    continue;
                },
                .file => {},
                // Taking these for "not a file" would look like every file was deleted.
                .unknown => return error.UnsupportedFilesystem,
                else => continue,
            }
            if (!self.tracked.contains(e.path) and ignore.matches(e.path, false)) continue;
            changeset.validatePath(e.path) catch {
                std.log.warn("ignoring {s}: name not supported", .{e.path});
                continue;
            };
            if (!self.client.wantsFile(e.path)) {
                std.log.warn("ignoring {s}: outside the sparse checkout", .{e.path});
                continue;
            }
            const path = try arena.dupe(u8, e.path);
            const base = self.client.placeholders.get(path);
            const st = try e.dir.statFile(self.io, e.basename, .{ .follow_symlinks = false });
            if (seen.get(path)) |s| if (std.meta.eql(s, Seen.init(s.path, st, s.hash)) and hash.optEql(base, s.hash)) {
                try self.on_disk.put(arena, path, s.hash);
                try index.append(arena, s);
                continue;
            };
            const bytes = try e.dir.readFileAlloc(self.io, e.basename, self.client.gpa, .limited(wire.max_frame));
            defer self.client.gpa.free(bytes);
            const h = hash.of(.blob, bytes);
            try self.on_disk.put(arena, path, h);
            if (base != null and hash.eql(base.?, h)) {
                if (@max(st.mtime.nanoseconds, st.ctime.nanoseconds) < settled) {
                    try index.append(arena, .init(path, st, h));
                    reread = true;
                }
            } else try self.client.write(path, bytes);
        }
        var it = self.tracked.keyIterator();
        while (it.next()) |k| {
            if (self.on_disk.contains(k.*)) continue;
            if (!self.lazy or self.isDeleted(k.*)) try self.client.remove(k.*);
        }
        if (reread or index.items.len != old_index.len) {
            var out: Io.Writer.Allocating = .init(arena);
            try wire.encode(&out.writer, @as([]const Seen, index.items));
            self.writeFile(".zap/index", out.written()) catch {}; // Only makes the next scan slower.
        }
    }

    /// Unchanged files from the last scan. Anything wrong with it just means reading them again.
    fn readIndex(self: *Workspace) []const Seen {
        const arena = self.arena_state.allocator();
        var buf: []const u8 = self.dir.readFileAlloc(self.io, ".zap/index", arena, .unlimited) catch return &.{};
        return wire.decode([]const Seen, &buf, arena) catch &.{};
    }

    /// `.zapignore`, or `.gitignore` if there is none, from the top directory.
    fn loadIgnore(self: *Workspace) !Ignore {
        const arena = self.arena_state.allocator();
        for ([_][]const u8{ ".zapignore", ".gitignore" }) |name| {
            const text = self.dir.readFileAlloc(self.io, name, arena, .limited(1 << 20)) catch |err| switch (err) {
                error.FileNotFound => blk: {
                    if (!self.lazy or !self.tracked.contains(name) or self.isDeleted(name)) continue;
                    break :blk (try self.client.textAt(self.client.base, name)) orelse continue;
                },
                else => return err,
            };
            return .parse(arena, try std.mem.concat(arena, u8, &.{ if (self.lazy) nfs_leftovers else "", text }));
        }
        return .parse(arena, if (self.lazy) nfs_leftovers else "");
    }

    /// Files that macOS and the NFS client make for their own use.
    const nfs_leftovers = "._*\n.nfs*\n.DS_Store\n";

    fn isDeleted(self: *Workspace, path: []const u8) bool {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const marker = std.fmt.bufPrint(&buf, deleted_dir ++ "/{s}", .{path}) catch return false;
        const st = self.dir.statFile(self.io, marker, .{}) catch return false;
        return st.kind == .file;
    }

    /// Make the files match the client, then record the new state. State goes
    /// last: if this stops halfway, files that were already updated just look
    /// like local edits to the old revision.
    fn flush(self: *Workspace) !void {
        const arena = self.arena_state.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        var pit = self.client.placeholders.iterator();
        while (pit.next()) |e| {
            const have = self.on_disk.get(e.key_ptr.*);
            if (have) |h| if (hash.eql(h, e.value_ptr.*)) continue;
            if (!self.lazy) {
                if (have == null) try self.checkFree(e.key_ptr.*);
                try paths.append(arena, e.key_ptr.*);
            } else if (have != null) try paths.append(arena, e.key_ptr.*) else try self.checkFree(e.key_ptr.*);
        }
        var wit = self.client.files.keyIterator();
        while (wit.next()) |k| if (!self.on_disk.contains(k.*)) try self.checkFree(k.*);

        // Nothing has changed on disk up to here.
        var old = self.on_disk.keyIterator();
        while (old.next()) |k| if (!self.client.has(k.*)) try self.deleteFile(k.*);
        if (self.lazy) {
            // Out of date: drop the copy, and the next read fetches the new version.
            for (paths.items) |p| try self.deleteFile(p);
            paths.clearRetainingCapacity();
        }
        for (paths.items) |p| _ = try self.client.read(p); // Moves it into `files`.
        var fit = self.client.files.iterator();
        while (fit.next()) |e| {
            const h = hash.of(.blob, e.value_ptr.*);
            if (self.on_disk.get(e.key_ptr.*)) |was| if (hash.eql(was, h)) continue;
            try self.writeFile(e.key_ptr.*, e.value_ptr.*);
        }
        try self.save();
    }

    /// An ignored file that is in the way of a tracked one is the user's: don't overwrite it.
    fn checkFree(self: *Workspace, path: []const u8) !void {
        const st = self.dir.statFile(self.io, path, .{ .follow_symlinks = false }) catch return;
        if (st.kind == .directory) return;
        std.log.warn("{s} exists but isn't tracked; move it away first", .{path});
        return error.FileInTheWay;
    }

    fn writeFile(self: *Workspace, path: []const u8, bytes: []const u8) !void {
        // Zap doesn't track the executable bit, so at least don't clear it.
        const permissions = if (self.dir.statFile(self.io, path, .{})) |st| st.permissions else |_| Io.File.Permissions.default_file;
        var file = try self.dir.createFileAtomic(self.io, path, .{ .permissions = permissions, .make_path = true, .replace = true });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, bytes);
        try file.replace(self.io);
    }

    /// Also removes the directories this leaves empty.
    fn deleteFile(self: *Workspace, path: []const u8) !void {
        try self.dir.deleteFile(self.io, path);
        var p = path;
        while (std.fs.path.dirname(p)) |parent| : (p = parent) self.dir.deleteDir(self.io, parent) catch break;
    }

    fn save(self: *Workspace) !void {
        const arena = self.arena_state.allocator();
        const state: State = .{
            .socket = self.socket,
            .base = self.client.base,
            .include = self.client.include.items,
            .conflicts = try sortedKeys(arena, &self.client.conflicts),
        };
        if (self.lazy) {
            try self.dir.deleteTree(self.io, deleted_dir);
            try self.dir.createDirPath(self.io, deleted_dir);
            var it = self.client.dirty.keyIterator();
            while (it.next()) |k| if (!self.client.has(k.*)) try self.writeFile(try std.fmt.allocPrint(arena, deleted_dir ++ "/{s}", .{k.*}), "");
        }
        var out: Io.Writer.Allocating = .init(arena);
        try wire.encode(&out.writer, state);
        try self.writeFile(".zap/state", out.written());
    }

    pub fn readState(io: Io, dir: Io.Dir, arena: Allocator) !State {
        var buf: []const u8 = dir.readFileAlloc(io, ".zap/state", arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return error.NotACheckout,
            else => return err,
        };
        return wire.decode(State, &buf, arena);
    }

    // ------------------------------------------------------------ commands

    /// Uncommitted changes and unresolved paths, sorted. Valid until `close`.
    pub fn status(self: *Workspace) ![]Status {
        const arena = self.arena_state.allocator();
        var out: std.ArrayList(Status) = .empty;
        for (try sortedKeys(arena, &self.client.dirty)) |p| try out.append(arena, .{
            .path = p,
            .kind = if (!self.client.has(p)) .deleted else if (self.tracked.contains(p)) .modified else .added,
            .conflict = self.client.conflicts.contains(p),
        });
        // A conflicted path whose file matches main: someone edited what we deleted.
        for (try sortedKeys(arena, &self.client.conflicts)) |p| {
            if (!self.client.dirty.contains(p)) try out.append(arena, .{ .path = p, .kind = .deleted, .conflict = true });
        }
        return out.items;
    }

    pub fn commit(self: *Workspace, message: []const u8) !Hash {
        if (self.client.dirty.count() == 0 and self.client.conflicts.count() == 0) return error.NothingToCommit;
        const id = try self.client.commit(message);
        try self.save();
        return id;
    }

    pub fn land(self: *Workspace) !@import("server.zig").LandResult {
        const result = try self.client.land("main");
        if (result == .landed) try self.flush();
        return result;
    }

    pub fn sync(self: *Workspace) !Hash {
        const head = (try self.remote.resolve("main")) orelse return error.NothingLandedYet;
        try self.client.sync(head);
        try self.flush();
        return head;
    }

    pub fn resolve(self: *Workspace, path: []const u8) !void {
        try self.client.resolve(path);
        try self.save();
    }
};

fn sortedKeys(arena: Allocator, map: *std.StringHashMapUnmanaged(void)) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = map.keyIterator();
    while (it.next()) |k| try out.append(arena, k.*);
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return out.items;
}

const testing = std.testing;
const Server = @import("server.zig").Server;
const rpc = @import("rpc.zig");

test "two checkouts over a socket: commit, land, conflict, resolve" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var sock_buf: [64]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sock_buf, ".zig-cache/tmp/{s}/s", .{&tmp.sub_path});
    const s = try Server.create(gpa);
    defer s.destroy();
    var server: rpc.TestServer = undefined;
    try server.start(sock, rpc.ServerSession{ .server = s });
    defer server.stop();

    var a = try tmp.dir.createDirPathOpen(io, "a", .{ .open_options = .{ .iterate = true } });
    defer a.close(io);
    var b = try tmp.dir.createDirPathOpen(io, "b", .{ .open_options = .{ .iterate = true } });
    defer b.close(io);

    // Files that were there before the first checkout become the first commit.
    try a.createDirPath(io, "svc/deep");
    try a.writeFile(io, .{ .sub_path = "svc/f.txt", .data = "1\n2\n3\n" });
    try a.writeFile(io, .{ .sub_path = "svc/deep/old.txt", .data = "old\n" });
    try a.writeFile(io, .{ .sub_path = "bin", .data = "\x00\xff" });
    (try Workspace.create(gpa, io, a, "a", sock, &.{}, false)).close();
    {
        const w = try Workspace.open(gpa, io, a, "a");
        defer w.close();
        try testing.expectEqual(@as(usize, 3), (try w.status()).len);
        _ = try w.commit("seed");
        _ = (try w.land()).landed;
    }
    (try Workspace.create(gpa, io, b, "b", sock, &.{"svc"}, false)).close();
    try testing.expectError(error.FileNotFound, b.access(io, "bin", .{}));

    // a lands an edit and a delete; b has a conflicting commit and an uncommitted new file.
    try a.writeFile(io, .{ .sub_path = "svc/f.txt", .data = "1\nA\n3\n" });
    try a.deleteFile(io, "svc/deep/old.txt");
    {
        const w = try Workspace.open(gpa, io, a, "a");
        defer w.close();
        _ = try w.commit("a");
        _ = (try w.land()).landed;
    }
    try b.writeFile(io, .{ .sub_path = "svc/f.txt", .data = "1\nB\n3\n" });
    {
        const w = try Workspace.open(gpa, io, b, "b");
        defer w.close();
        _ = try w.commit("b");
        try testing.expectError(error.NothingToCommit, w.commit("again"));
        _ = (try w.land()).conflict;
    }
    try b.writeFile(io, .{ .sub_path = "svc/new.txt", .data = "new\n" });
    {
        const w = try Workspace.open(gpa, io, b, "b");
        defer w.close();
        _ = try w.sync();
    }
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("1\n<<<<<<< main\nA\n=======\nB\n>>>>>>> yours\n3\n", try b.readFile(io, "svc/f.txt", &buf));
    try testing.expectError(error.FileNotFound, b.access(io, "svc/deep", .{}));
    try testing.expectEqualStrings("new\n", try b.readFile(io, "svc/new.txt", &buf));

    try b.writeFile(io, .{ .sub_path = "svc/f.txt", .data = "1\nAB\n3\n" });
    {
        const w = try Workspace.open(gpa, io, b, "b");
        defer w.close();
        const st = try w.status();
        try testing.expectEqual(@as(usize, 2), st.len);
        try testing.expect(st[0].conflict and st[0].kind == .modified and st[1].kind == .added);
        try testing.expectError(error.UnresolvedConflicts, w.commit("too early"));
        try w.resolve("svc/f.txt");
        _ = try w.commit("merged");
        _ = (try w.land()).landed;
        try testing.expectEqual(@as(usize, 0), (try w.status()).len);
    }
    const head = s.resolve("main").?;
    try testing.expectEqualStrings("1\nAB\n3\n", (try s.readFile(head, "svc/f.txt")).?);
    try testing.expectEqualStrings("\x00\xff", (try s.readFile(head, "bin")).?);
}

test "ignored files are left alone, and unchanged files aren't read again" {
    const io = testing.io;
    const gpa = testing.allocator;
    std.testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var sock_buf: [64]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sock_buf, ".zig-cache/tmp/{s}/s", .{&tmp.sub_path});
    const s = try Server.create(gpa);
    defer s.destroy();
    var server: rpc.TestServer = undefined;
    try server.start(sock, rpc.ServerSession{ .server = s });
    defer server.stop();
    var a = try tmp.dir.createDirPathOpen(io, "a", .{ .open_options = .{ .iterate = true } });
    defer a.close(io);

    try a.createDirPath(io, "out/deep");
    try a.writeFile(io, .{ .sub_path = "f", .data = "one\n" });
    try a.writeFile(io, .{ .sub_path = "out/deep/kept", .data = "k\n" });
    (try Workspace.create(gpa, io, a, "a", sock, &.{}, false)).close();
    {
        const w = try Workspace.open(gpa, io, a, "a");
        defer w.close();
        _ = try w.commit("seed");
        _ = (try w.land()).landed;
    }
    // "out" is ignored from now on, but the file in it is tracked already.
    try a.writeFile(io, .{ .sub_path = ".zapignore", .data = "out/\n.env\n" });
    try a.writeFile(io, .{ .sub_path = ".env", .data = "SECRET\n" });
    try a.writeFile(io, .{ .sub_path = "out/junk", .data = "junk\n" });
    try a.writeFile(io, .{ .sub_path = "out/deep/kept", .data = "k2\n" });
    const old: Io.Timestamp = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s };
    try a.setTimestamps(io, "f", .{ .modify_timestamp = .{ .new = old } });
    {
        const w = try Workspace.open(gpa, io, a, "a");
        defer w.close();
        const st = try w.status();
        try testing.expectEqual(@as(usize, 2), st.len);
        try testing.expectEqualStrings(".zapignore", st[0].path);
        try testing.expectEqualStrings("out/deep/kept", st[1].path);
        try testing.expectEqual(@as(usize, 0), w.readIndex().len); // Too fresh to trust.
    }
    // Same size and modification time, but the change is still noticed.
    try io.sleep(.fromMilliseconds(2100), .awake);
    (try Workspace.open(gpa, io, a, "a")).close();
    {
        const w = try Workspace.open(gpa, io, a, "a");
        defer w.close();
        try testing.expectEqual(@as(usize, 1), w.readIndex().len);
        try testing.expectEqual(@as(usize, 2), (try w.status()).len);
    }
    try a.writeFile(io, .{ .sub_path = "f", .data = "two\n" });
    try a.setTimestamps(io, "f", .{ .modify_timestamp = .{ .new = old } });
    {
        const w = try Workspace.open(gpa, io, a, "a");
        defer w.close();
        try testing.expectEqual(@as(usize, 3), (try w.status()).len);
        _ = try w.commit("more");
        _ = (try w.land()).landed;
    }
    // Someone lands a file where I have an ignored one: mine must survive.
    const head = s.resolve("main").?;
    const id = try s.createChangeset(.{ .parent = head, .author = "b", .message = "env", .changes = &.{
        .{ .path = ".env", .op = .add, .blob = try s.putBlob("theirs\n") },
    } });
    _ = (try s.land("main", id)).landed;
    {
        const w = try Workspace.open(gpa, io, a, "a");
        defer w.close();
        try testing.expectError(error.FileInTheWay, w.sync());
    }
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("SECRET\n", try a.readFile(io, ".env", &buf));
}
