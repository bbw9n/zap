//! A lazy checkout seen as an ordinary directory. `View` lays a revision over
//! a lazy checkout's own directory (the backing directory): names and sizes
//! come from the server, and a file's contents are fetched the first time it
//! is read, after which it is an ordinary file in the backing directory.
//! Writes, new files and build output only ever go there, so stopping the
//! mount loses nothing.
//!
//! A path resolves like this:
//!   1. the backing directory has it: that's the file
//!   2. `.zap/deleted/<path>` exists: it was deleted
//!   3. otherwise, whatever the base revision has
//!
//! `nfs.zig` puts this behind a protocol the operating system can mount.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const tree = @import("tree.zig");
const client = @import("client.zig");
const Object = @import("store.zig").Object;
const Mutex = @import("sync.zig").Mutex;
const Remote = @import("rpc.zig").Remote;
const workspace = @import("workspace.zig");

/// The one synthetic file: tells `zap` where the backing directory is.
pub const pointer_path = ".zap/mount";

pub const root_id = 1 << 40; // Unlikely to equal the inode of the directory we mount over.

pub const Attr = struct {
    id: u64,
    kind: enum { file, directory, symlink },
    mode: u32,
    size: u64,
    mtime: Io.Timestamp,
    ctime: Io.Timestamp,
};

pub const Named = struct { id: u64, name: []const u8 };

const Entry = struct { name: []const u8, kind: tree.EntryKind, hash: Hash, size: u64 };

pub const View = struct {
    gpa: Allocator,
    io: Io,
    /// The backing directory, and its absolute path.
    dir: Io.Dir,
    path: []const u8,
    /// Held shared during each operation, so none runs in the middle of a `zap` command.
    lock: Io.File,
    remote: *Remote,
    // ponytail: one operation at a time, so a slow fetch holds up the others;
    // fetch outside the lock when that's noticeable.
    mutex: Mutex = .{},

    // ponytail: listings and names stay in memory until the mount ends.
    arena_state: std.heap.ArenaAllocator,
    listings: std.AutoHashMapUnmanaged(Hash, []const Entry) = .empty,
    paths: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    ids: std.StringHashMapUnmanaged(u64) = .empty,
    next_id: u64 = 16,

    /// Memory that lasts for one operation.
    scratch: std.heap.ArenaAllocator,

    /// The checkout's state file as last read.
    state_seen: ?struct { inode: Io.File.INode, mtime: i96 } = null,
    state_arena: std.heap.ArenaAllocator,
    base: ?Hash = null,
    root: ?Hash = null,
    include: []const []const u8 = &.{},

    /// Modification times of unfetched files: when the mount started, or when
    /// a later command changed what the path holds.
    started: Io.Timestamp,
    changed: std.StringHashMapUnmanaged(Io.Timestamp) = .empty,

    /// Recently used files, kept open: security software can make each open slow.
    open_files: [64]?OpenFile = @splat(null),
    clock: u64 = 0,

    /// The directory listing being read out, so that a page always continues the one before.
    page_arena: std.heap.ArenaAllocator,
    page_path: ?[]const u8 = null,
    page: []const Named = &.{},

    /// Known by inode, which can't be reused while the file is open, so
    /// renaming or replacing a path never leads to the wrong file.
    const OpenFile = struct { inode: Io.File.INode, file: Io.File, writable: bool, used: u64 };

    /// `dir` must be a lazy checkout, opened with `iterate`. Both must outlive the view.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) !*View {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        errdefer scratch.deinit();
        const state = try workspace.Workspace.readState(io, dir, scratch.allocator());
        const lock = try dir.createFile(io, ".zap/lock", .{ .truncate = false });
        errdefer lock.close(io);
        const remote = try Remote.connect(gpa, io, state.socket);
        errdefer remote.destroy();
        const self = try gpa.create(View);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .path = path,
            .lock = lock,
            .remote = remote,
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .scratch = scratch,
            .state_arena = std.heap.ArenaAllocator.init(gpa),
            .page_arena = std.heap.ArenaAllocator.init(gpa),
            .started = Io.Timestamp.now(io, .real),
        };
        errdefer self.close();
        try self.paths.put(self.perm(), root_id, "");
        try self.ids.put(self.perm(), "", root_id);
        try self.begin();
        self.end();
        return self;
    }

    pub fn close(self: *View) void {
        for (&self.open_files) |*slot| self.closeSlot(slot);
        self.remote.destroy();
        self.lock.close(self.io);
        self.page_arena.deinit();
        self.state_arena.deinit();
        self.scratch.deinit();
        self.arena_state.deinit();
        self.gpa.destroy(self);
    }

    fn perm(self: *View) Allocator {
        return self.arena_state.allocator();
    }

    /// Every operation below goes between `begin` and `end`. Results last until `end`.
    pub fn begin(self: *View) !void {
        self.mutex.lock();
        errdefer self.mutex.unlock();
        try self.lock.lock(self.io, .shared);
        errdefer self.lock.unlock(self.io);
        _ = self.scratch.reset(.{ .retain_with_limit = 1 << 20 });
        self.remote.reset();
        try self.reload();
    }

    pub fn end(self: *View) void {
        self.lock.unlock(self.io);
        self.mutex.unlock();
    }

    // ------------------------------------------------------------ the server

    fn Result(comptime name: []const u8) type {
        return @typeInfo(@typeInfo(@TypeOf(@field(Remote, name))).@"fn".return_type.?).error_union.payload;
    }

    /// Reads can be repeated, so a server that restarted is only a pause.
    fn call(self: *View, comptime name: []const u8, args: anytype) anyerror!Result(name) {
        return @call(.auto, @field(Remote, name), .{self.remote} ++ args) catch |err| {
            if (err == error.ServerError and !std.mem.eql(u8, self.remote.message, "UpstreamUnreachable")) return err;
            if (err != error.ServerError) try self.reconnect();
            return @call(.auto, @field(Remote, name), .{self.remote} ++ args);
        };
    }

    fn reconnect(self: *View) !void {
        const arena = self.scratch.allocator();
        const state = try workspace.Workspace.readState(self.io, self.dir, arena);
        const fresh = try Remote.connect(self.gpa, self.io, state.socket);
        self.remote.destroy();
        self.remote = fresh;
    }

    fn fetch(self: *View, h: Hash) !Object {
        if (try self.object(h)) |obj| return obj;
        // A server that restarted builds its trees again when asked for a root.
        if (self.base) |b| _ = try self.call("rootTree", .{b});
        return (try self.object(h)) orelse error.MissingObject;
    }

    fn object(self: *View, h: Hash) !?Object {
        return self.remote.source().get(h) catch |err| {
            if (err == error.CorruptObject) return err;
            if (err != error.ServerError) try self.reconnect();
            return self.remote.source().get(h);
        };
    }

    /// Pick up what a `zap` command did since the last operation.
    fn reload(self: *View) !void {
        const st = try self.dir.statFile(self.io, ".zap/state", .{});
        if (self.state_seen) |s| if (s.inode == st.inode and s.mtime == st.mtime.nanoseconds) return;
        var next = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next.deinit();
        const state = try workspace.Workspace.readState(self.io, self.dir, next.allocator());
        const root: ?Hash = if (state.base) |b| try self.call("rootTree", .{b}) else null;
        if (self.state_seen != null) try self.noteChanges(self.root, root, "");
        self.state_arena.deinit();
        self.state_arena = next;
        self.base = state.base;
        self.root = root;
        self.include = state.include;
        self.page_path = null;
        self.state_seen = .{ .inode = st.inode, .mtime = st.mtime.nanoseconds };
    }

    /// Give paths that differ between two trees a new modification time, or
    /// `make` and the kernel's cache would miss the change. Directories nobody
    /// has listed can't have been seen, so they aren't fetched for this.
    fn noteChanges(self: *View, old: ?Hash, new: ?Hash, dir: []const u8) anyerror!void {
        if (hash.optEql(old, new)) return;
        const now = Io.Timestamp.now(self.io, .real);
        const gop = try self.changed.getOrPut(self.perm(), dir);
        if (!gop.found_existing) gop.key_ptr.* = try self.perm().dupe(u8, dir);
        gop.value_ptr.* = now;
        const before = if (old) |h| self.listings.get(h) orelse return else &.{};
        const after = if (new) |h| try self.listing(h) else &.{};
        for (after) |e| {
            const was = findEntry(before, e.name);
            if (was) |w| if (w.kind == e.kind and hash.eql(w.hash, e.hash)) continue;
            const path = try self.join(dir, e.name);
            if (e.kind == .tree) {
                try self.noteChanges(if (was != null and was.?.kind == .tree) was.?.hash else null, e.hash, path);
            } else try self.changed.put(self.perm(), try self.perm().dupe(u8, path), now);
        }
    }

    // ----------------------------------------------------- the base revision

    fn listing(self: *View, h: Hash) ![]const Entry {
        if (self.listings.get(h)) |l| return l;
        const arena = self.scratch.allocator();
        const obj = try self.fetch(h);
        if (obj.kind != .tree) return error.NotATree;
        const decoded = try tree.decode(arena, try arena.dupe(u8, obj.bytes));
        var blobs: std.ArrayList(Hash) = .empty;
        for (decoded) |e| if (e.kind == .blob) try blobs.append(arena, e.hash);
        const sizes = if (blobs.items.len > 0) try self.call("sizes", .{@as([]const Hash, blobs.items)}) else &.{};
        if (sizes.len != blobs.items.len) return error.Malformed;
        const out = try self.perm().alloc(Entry, decoded.len);
        var n: usize = 0;
        for (decoded, out) |e, *o| {
            // The server checks names too, but these end up in paths on this machine.
            try @import("changeset.zig").validatePath(e.name);
            o.* = .{ .name = try self.perm().dupe(u8, e.name), .kind = e.kind, .hash = e.hash, .size = if (e.kind == .blob) sizes[n] else 0 };
            if (e.kind == .blob) n += 1;
        }
        try self.listings.put(self.perm(), h, out);
        return out;
    }

    fn findEntry(entries: []const Entry, name: []const u8) ?Entry {
        for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }

    fn included(self: *View, path: []const u8, kind: tree.EntryKind) bool {
        return if (kind == .tree) client.includesDir(self.include, path) else client.includesFile(self.include, path);
    }

    /// What the base revision has at `path`, deleted or not.
    fn baseEntry(self: *View, path: []const u8) !?Entry {
        var cur: Entry = .{ .name = "", .kind = .tree, .hash = self.root orelse return null, .size = 0 };
        if (path.len == 0) return cur;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |name| {
            if (cur.kind != .tree) return null;
            cur = findEntry(try self.listing(cur.hash), name) orelse return null;
        }
        return if (self.included(path, cur.kind)) cur else null;
    }

    /// Like `baseEntry`, minus what was deleted.
    fn liveEntry(self: *View, path: []const u8) !?Entry {
        const e = (try self.baseEntry(path)) orelse return null;
        if (path.len == 0) return e;
        return if (try self.isLive(path, e)) e else null;
    }

    /// A directory is gone once every file in it has been deleted.
    fn isLive(self: *View, path: []const u8, e: Entry) anyerror!bool {
        if (!self.included(path, e.kind)) return false;
        const marker = (try self.statBacking(try self.markerPath(path))) orelse return true;
        if (e.kind == .blob) return marker.kind != .file;
        if (marker.kind != .directory) return true;
        for (try self.listing(e.hash)) |c| if (try self.isLive(try self.join(path, c.name), c)) return true;
        return false;
    }

    fn markerPath(self: *View, path: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.scratch.allocator(), workspace.deleted_dir ++ "/{s}", .{path});
    }

    // ------------------------------------------------- the backing directory

    fn statBacking(self: *View, path: []const u8) !?Io.File.Stat {
        return self.dir.statFile(self.io, if (path.len == 0) "." else path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
    }

    fn ensureParent(self: *View, path: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try self.dir.createDirPath(self.io, d);
    }

    /// Bring a file into the backing directory, if it isn't there yet.
    fn materialize(self: *View, path: []const u8) !void {
        if (try self.statBacking(path) != null) return;
        const e = (try self.liveEntry(path)) orelse return error.FileNotFound;
        if (e.kind == .tree) return self.dir.createDirPath(self.io, path);
        const obj = try self.fetch(e.hash);
        try self.ensureParent(path);
        const partial = ".zap/fetching";
        const file = try self.dir.createFile(self.io, partial, .{ .read = true });
        errdefer file.close(self.io);
        try file.writeStreamingAll(self.io, obj.bytes);
        // Reading a file must not look like changing it.
        try file.setTimestamps(self.io, .{ .modify_timestamp = .{ .new = self.baseTime(path) } });
        try self.dir.rename(partial, self.dir, path, self.io);
        self.keepOpen((try file.stat(self.io)).inode, file, true);
    }

    fn closeSlot(self: *View, slot: *?OpenFile) void {
        if (slot.*) |f| f.file.close(self.io);
        slot.* = null;
    }

    /// Takes over `file`, closing the one that was used longest ago if there are too many.
    fn keepOpen(self: *View, inode: Io.File.INode, file: Io.File, writable: bool) void {
        var pick = &self.open_files[0];
        for (&self.open_files) |*slot| {
            const f = slot.* orelse {
                pick = slot;
                continue;
            };
            if (f.inode == inode) {
                pick = slot;
                break;
            }
            if (pick.*) |p| if (f.used < p.used) {
                pick = slot;
            };
        }
        self.closeSlot(pick);
        self.clock += 1;
        pick.* = .{ .inode = inode, .file = file, .writable = writable, .used = self.clock };
    }

    /// The backing file at `path`, open until the cache lets go of it. Don't close it.
    fn backingFile(self: *View, path: []const u8, writable: bool) !Io.File {
        const st = (try self.statBacking(path)) orelse return error.FileNotFound;
        if (st.kind != .file) return error.IsDir;
        for (&self.open_files) |*slot| if (slot.*) |*f| {
            if (f.inode != st.inode or (writable and !f.writable)) continue;
            self.clock += 1;
            f.used = self.clock;
            return f.file;
        };
        const file = try self.openAnyway(path, st, if (writable) .read_write else .read_only);
        // Between the check and the open it could only have been replaced from outside.
        self.keepOpen((try file.stat(self.io)).inode, file, writable);
        return file;
    }

    fn letGo(self: *View, inode: Io.File.INode) void {
        for (&self.open_files) |*slot| if (slot.*) |f| if (f.inode == inode) self.closeSlot(slot);
    }

    fn baseTime(self: *View, path: []const u8) Io.Timestamp {
        return self.changed.get(path) orelse self.started;
    }

    /// Record that the base revision's file at `path` is deleted.
    fn markDeleted(self: *View, path: []const u8) !void {
        const e = (try self.liveEntry(path)) orelse return;
        if (e.kind != .blob) return;
        const marker = try self.markerPath(path);
        try self.ensureParent(marker);
        try self.dir.writeFile(self.io, .{ .sub_path = marker, .data = "" });
    }

    // ----------------------------------------------------------------- names

    fn join(self: *View, dir: []const u8, name: []const u8) ![]const u8 {
        if (dir.len == 0) return self.scratch.allocator().dupe(u8, name);
        return std.fmt.allocPrint(self.scratch.allocator(), "{s}/{s}", .{ dir, name });
    }

    /// The path `name` in directory `dir`, for use by a client: never one of ours.
    pub fn child(self: *View, dir: []const u8, name: []const u8) ![]const u8 {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.AccessDenied;
        if (name.len > 255) return error.NameTooLong;
        if (std.mem.indexOfAny(u8, name, "/\x00") != null) return error.AccessDenied;
        if (std.ascii.eqlIgnoreCase(name, ".zap")) return error.AccessDenied;
        return self.join(dir, name);
    }

    /// Over NFS, macOS keeps a file's extended attributes in a "._" file next
    /// to it. They work, but aren't listed, so they don't look like content.
    fn isAttributes(name: []const u8) bool {
        return @import("builtin").os.tag == .macos and std.mem.startsWith(u8, name, "._");
    }

    pub fn pathOf(self: *View, id: u64) ![]const u8 {
        return self.scratch.allocator().dupe(u8, self.paths.get(id) orelse return error.StaleHandle);
    }

    fn idOf(self: *View, path: []const u8) !u64 {
        if (self.ids.get(path)) |id| return id;
        const p = try self.perm().dupe(u8, path);
        const id = self.next_id;
        try self.paths.put(self.perm(), id, p);
        try self.ids.put(self.perm(), p, id);
        self.next_id += 1;
        return id;
    }

    fn forget(self: *View, path: []const u8) void {
        if (self.ids.fetchRemove(path)) |kv| _ = self.paths.remove(kv.value);
    }

    /// An open file keeps its id when it, or a directory above it, is renamed.
    fn moveIds(self: *View, from: []const u8, to: []const u8) !void {
        const arena = self.scratch.allocator();
        self.forget(to);
        var moved: std.ArrayList([]const u8) = .empty;
        var it = self.ids.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, from) and (k.len == from.len or k.*[from.len] == '/')) try moved.append(arena, k.*);
        }
        for (moved.items) |old| {
            const id = self.ids.fetchRemove(old).?.value;
            const new = try std.mem.concat(self.perm(), u8, &.{ to, old[from.len..] });
            try self.ids.put(self.perm(), new, id);
            try self.paths.put(self.perm(), id, new);
        }
    }

    // ------------------------------------------------------------ operations

    pub fn attr(self: *View, path: []const u8) !Attr {
        return (try self.find(path)) orelse error.FileNotFound;
    }

    /// Look up `name` in `dir`, as a client would.
    pub fn lookup(self: *View, dir: []const u8, name: []const u8) !Attr {
        if (dir.len == 0 and std.mem.eql(u8, name, ".zap")) return self.attr(".zap");
        if (std.mem.eql(u8, dir, ".zap")) return if (std.mem.eql(u8, name, "mount")) self.attr(pointer_path) else error.FileNotFound;
        if (std.ascii.eqlIgnoreCase(name, ".zap")) return error.FileNotFound;
        return self.attr(try self.child(dir, name));
    }

    fn find(self: *View, path: []const u8) !?Attr {
        const pointer = std.mem.eql(u8, path, pointer_path);
        if (pointer or std.mem.eql(u8, path, ".zap")) return .{
            .id = try self.idOf(path),
            .kind = if (pointer) .file else .directory,
            .mode = if (pointer) 0o444 else 0o555,
            .size = if (pointer) self.path.len else 0,
            .mtime = self.started,
            .ctime = self.started,
        };
        if (try self.statBacking(path)) |st| {
            const mtime = if (st.kind == .directory) latest(st.mtime, self.baseTime(path)) else st.mtime;
            return .{
                .id = try self.idOf(path),
                .kind = switch (st.kind) {
                    .file => .file,
                    .directory => .directory,
                    .sym_link => .symlink,
                    else => return null,
                },
                .mode = @intCast(st.permissions.toMode() & 0o777),
                .size = st.size,
                .mtime = mtime,
                .ctime = latest(st.ctime, mtime),
            };
        }
        const e = (try self.liveEntry(path)) orelse return null;
        const time = self.baseTime(path);
        return .{
            .id = try self.idOf(path),
            .kind = if (e.kind == .tree) .directory else .file,
            .mode = if (e.kind == .tree) 0o755 else 0o644,
            .size = e.size,
            .mtime = time,
            .ctime = time,
        };
    }

    fn latest(a: Io.Timestamp, b: Io.Timestamp) Io.Timestamp {
        return if (a.nanoseconds > b.nanoseconds) a else b;
    }

    /// Everything in a directory, in a stable order. With `fresh` false this
    /// continues the listing from before, so deleting files along the way is fine.
    pub fn readDir(self: *View, path: []const u8, fresh: bool) ![]const Named {
        if (!fresh and self.page_path != null and std.mem.eql(u8, self.page_path.?, path)) return self.page;
        self.page_path = null;
        _ = self.page_arena.reset(.{ .retain_with_limit = 1 << 20 });
        const arena = self.page_arena.allocator();
        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        if (std.mem.eql(u8, path, ".zap")) {
            try names.put(arena, "mount", {});
        } else {
            if (try self.statBacking(path)) |st| {
                if (st.kind != .directory) return error.NotDir;
                const d = try self.dir.openDir(self.io, if (path.len == 0) "." else path, .{ .iterate = true, .follow_symlinks = false });
                defer d.close(self.io);
                var it = d.iterate();
                while (try it.next(self.io)) |e| {
                    if (std.ascii.eqlIgnoreCase(e.name, ".zap") or isAttributes(e.name)) continue;
                    try names.put(arena, try arena.dupe(u8, e.name), {});
                }
            }
            if (try self.baseEntry(path)) |b| if (b.kind == .tree) for (try self.listing(b.hash)) |e| {
                if (names.contains(e.name)) continue;
                if (try self.isLive(try self.join(path, e.name), e)) try names.put(arena, e.name, {});
            };
        }
        const out = try arena.alloc(Named, names.count());
        for (names.keys(), out) |name, *o| o.* = .{ .id = try self.idOf(try self.join(path, name)), .name = name };
        std.mem.sort(Named, out, {}, struct {
            fn less(_: void, a: Named, b: Named) bool {
                return a.id < b.id;
            }
        }.less);
        self.page = out;
        self.page_path = try arena.dupe(u8, path);
        return out;
    }

    /// Fill `buf` from `offset`; returns how much there was.
    pub fn read(self: *View, path: []const u8, offset: u64, buf: []u8) !usize {
        if (std.mem.eql(u8, path, pointer_path)) {
            const rest = self.path[@min(offset, self.path.len)..];
            const n = @min(rest.len, buf.len);
            @memcpy(buf[0..n], rest[0..n]);
            return n;
        }
        try self.materialize(path);
        const file = try self.backingFile(path, false);
        return file.readPositionalAll(self.io, buf, offset);
    }

    pub fn write(self: *View, path: []const u8, offset: u64, bytes: []const u8, sync: bool) !void {
        const file = try self.openForWriting(path);
        try file.writePositionalAll(self.io, bytes, offset);
        if (sync) try file.sync(self.io);
    }

    fn openForWriting(self: *View, path: []const u8) !Io.File {
        try self.guard(path);
        try self.materialize(path);
        return self.backingFile(path, true);
    }

    /// Permissions are checked when a program opens a file, which has already
    /// happened. It may go on writing to a file it created read-only.
    fn openAnyway(self: *View, path: []const u8, st: Io.File.Stat, mode: Io.Dir.OpenFileOptions.Mode) !Io.File {
        const options: Io.Dir.OpenFileOptions = .{ .mode = mode, .follow_symlinks = false };
        return self.dir.openFile(self.io, path, options) catch |err| {
            if (err != error.AccessDenied and err != error.PermissionDenied) return err;
            try self.dir.setFilePermissions(self.io, path, .fromMode(st.permissions.toMode() | 0o600), .{});
            defer self.dir.setFilePermissions(self.io, path, st.permissions, .{}) catch {};
            return self.dir.openFile(self.io, path, options);
        };
    }

    /// Make a file's contents survive power loss.
    pub fn commit(self: *View, path: []const u8) !void {
        const st = (try self.statBacking(path)) orelse return; // Never written to.
        if (st.kind == .file) try (try self.backingFile(path, false)).sync(self.io);
    }

    fn guard(_: *View, path: []const u8) !void {
        if (std.mem.eql(u8, path, ".zap") or std.mem.eql(u8, path, pointer_path)) return error.AccessDenied;
    }

    pub const Changes = struct {
        mode: ?u32 = null,
        size: ?u64 = null,
        atime: Io.File.SetTimestamp = .unchanged,
        mtime: Io.File.SetTimestamp = .unchanged,
    };

    pub fn setAttr(self: *View, path: []const u8, c: Changes) !void {
        try self.guard(path);
        const now = (try self.find(path)) orelse return error.FileNotFound;
        if (now.kind == .symlink) return;
        if (c.size) |size| {
            if (now.kind != .file) return error.IsDir;
            if (size == 0 and try self.statBacking(path) == null) {
                // About to be rewritten, so don't fetch the old contents.
                try self.ensureParent(path);
                const file = try self.dir.createFile(self.io, path, .{ .read = true });
                self.keepOpen((try file.stat(self.io)).inode, file, true);
            } else {
                const file = try self.openForWriting(path);
                try file.setLength(self.io, size);
            }
        }
        if (c.mode == null and c.atime == .unchanged and c.mtime == .unchanged) return;
        try self.materialize(path);
        const target = if (path.len == 0) "." else path;
        if (c.mode) |m| try self.dir.setFilePermissions(self.io, target, .fromMode(@intCast(m & 0o777)), .{});
        if (c.atime != .unchanged or c.mtime != .unchanged) {
            try self.dir.setTimestamps(self.io, target, .{ .access_timestamp = c.atime, .modify_timestamp = c.mtime });
        }
    }

    pub fn createFile(self: *View, path: []const u8, mode: u32) !void {
        if (try self.find(path) != null) return error.PathAlreadyExists;
        try self.ensureParent(path);
        const file = try self.dir.createFile(self.io, path, .{ .read = true, .exclusive = true, .permissions = .fromMode(@intCast(mode & 0o777)) });
        self.keepOpen((try file.stat(self.io)).inode, file, true);
    }

    pub fn makeDir(self: *View, path: []const u8, mode: u32) !void {
        if (try self.find(path) != null) return error.PathAlreadyExists;
        try self.ensureParent(path);
        try self.dir.createDir(self.io, path, .fromMode(@intCast(mode & 0o777)));
    }

    /// Kept in the backing directory only: zap doesn't track symlinks.
    pub fn makeSymlink(self: *View, path: []const u8, target: []const u8) !void {
        if (try self.find(path) != null) return error.PathAlreadyExists;
        try self.ensureParent(path);
        try self.dir.symLink(self.io, target, path, .{});
    }

    pub fn readLink(self: *View, path: []const u8) ![]const u8 {
        const buf = try self.scratch.allocator().alloc(u8, Io.Dir.max_path_bytes);
        return buf[0..try self.dir.readLink(self.io, path, buf)];
    }

    pub fn remove(self: *View, path: []const u8) !void {
        const a = try self.attr(path);
        if (a.kind == .directory) return error.IsDir;
        try self.dropFile(path);
        self.forget(path);
    }

    fn dropFile(self: *View, path: []const u8) !void {
        // The directory stays, even if this was the last file in it.
        try self.ensureParent(path);
        try self.markDeleted(path);
        if (try self.statBacking(path)) |st| self.letGo(st.inode);
        self.dir.deleteFile(self.io, path) catch |err| if (err != error.FileNotFound) return err;
    }

    pub fn removeDir(self: *View, path: []const u8) !void {
        if ((try self.attr(path)).kind != .directory) return error.NotDir;
        if (path.len == 0) return error.AccessDenied;
        if ((try self.readDir(path, true)).len > 0) return error.DirNotEmpty;
        try self.ensureParent(path);
        if (try self.statBacking(path) != null) {
            // Attributes can outlive their files, and nobody can see them to delete them.
            const d = try self.dir.openDir(self.io, path, .{ .iterate = true, .follow_symlinks = false });
            defer d.close(self.io);
            var it = d.iterate();
            while (try it.next(self.io)) |e| if (isAttributes(e.name)) try d.deleteFile(self.io, e.name);
            try self.dir.deleteDir(self.io, path);
        }
        self.forget(path);
    }

    pub fn rename(self: *View, from: []const u8, to: []const u8) !void {
        if (std.mem.eql(u8, from, to)) return;
        const a = try self.attr(from);
        const target = try self.find(to);
        if (a.kind == .directory) {
            if (std.mem.startsWith(u8, to, from) and to[from.len] == '/') return error.InvalidPath;
            // Moving fetched and unfetched files together would mean fetching
            // them all. Like other overlay filesystems, tell the caller to copy.
            if (try self.liveEntry(from) != null) return error.CrossDevice;
            if (target) |t| {
                if (t.kind != .directory) return error.NotDir;
                try self.removeDir(to);
            }
            try self.ensureParent(to);
        } else {
            if (target) |t| if (t.kind == .directory) return error.IsDir;
            try self.materialize(from);
            try self.ensureParent(to);
            try self.markDeleted(from);
        }
        try self.dir.rename(from, self.dir, to, self.io);
        try self.moveIds(from, to);
    }
};

const testing = std.testing;
const Server = @import("server.zig").Server;
const rpc = @import("rpc.zig");
const Workspace = workspace.Workspace;

test "a view fetches on demand, and commands see what was done through it" {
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

    const seed = try s.createChangeset(.{ .parent = null, .author = "a", .message = "seed", .changes = &.{
        .{ .path = "docs/a", .op = .add, .blob = try s.putBlob("docs\n") },
        .{ .path = "svc/deep/x", .op = .add, .blob = try s.putBlob("x\n") },
        .{ .path = "svc/f", .op = .add, .blob = try s.putBlob("1\n2\n3\n") },
        .{ .path = "svc/g", .op = .add, .blob = try s.putBlob("g\n") },
    } });
    _ = (try s.land("main", seed)).landed;

    const d = try tmp.dir.createDirPathOpen(io, "w", .{ .open_options = .{ .iterate = true } });
    defer d.close(io);
    (try Workspace.create(gpa, io, d, "a", sock, &.{"svc"}, true)).close();
    const v = try View.open(gpa, io, d, "/w");
    defer v.close();
    const Run = struct {
        fn status(g: Allocator, dir: Io.Dir, want: []const u8) !void {
            const w = try Workspace.open(g, testing.io, dir, "a");
            defer w.close();
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(g);
            for (try w.status()) |st| try out.print(g, "{c}{s} ", .{ @tagName(st.kind)[0], st.path });
            try testing.expectEqualStrings(want, out.items);
        }
        fn text(view: *View, path: []const u8, want: []const u8) !void {
            try view.begin();
            defer view.end();
            var buf: [256]u8 = undefined;
            try testing.expectEqualStrings(want, buf[0..try view.read(path, 0, &buf)]);
        }
    };

    // Listing fetches names and sizes only.
    {
        try v.begin();
        defer v.end();
        try testing.expectEqual(@as(usize, 1), (try v.readDir("", true)).len);
        try testing.expectEqual(@as(usize, 3), (try v.readDir("svc", true)).len);
        try testing.expectEqual(@as(u64, 6), (try v.attr("svc/f")).size);
        try testing.expectError(error.FileNotFound, v.attr("docs"));
        try testing.expectError(error.FileNotFound, d.access(io, "svc", .{}));
    }
    try Run.status(gpa, d, "");
    // Reading brings a file in without changing its times.
    const before = blk: {
        try v.begin();
        defer v.end();
        break :blk try v.attr("svc/g");
    };
    try Run.text(v, "svc/g", "g\n");
    {
        try v.begin();
        defer v.end();
        try testing.expectEqual(before.mtime, (try v.attr("svc/g")).mtime);
        try testing.expectEqual(before.id, (try v.attr("svc/g")).id);
        try d.access(io, "svc/g", .{});
    }
    try Run.status(gpa, d, "");

    // Write, create, delete a whole directory, rename over a file.
    {
        try v.begin();
        defer v.end();
        try v.write("svc/f", 0, "A", false);
        try v.createFile("svc/tmp", 0o644);
        try v.write("svc/tmp", 0, "new g\n", false);
        const id = (try v.attr("svc/tmp")).id;
        try v.rename("svc/tmp", "svc/g");
        try testing.expectEqualStrings("svc/g", try v.pathOf(id));
        try testing.expectError(error.CrossDevice, v.rename("svc/deep", "svc/moved"));
        try testing.expectError(error.DirNotEmpty, v.removeDir("svc/deep"));
        try v.remove("svc/deep/x");
        try testing.expectEqual(@as(usize, 0), (try v.readDir("svc/deep", true)).len);
        try v.removeDir("svc/deep");
        try testing.expectError(error.FileNotFound, v.attr("svc/deep"));
        try testing.expectError(error.AccessDenied, v.child("", ".zap"));
        try testing.expectError(error.AccessDenied, v.child("svc", ".."));
        try v.createFile("svc/._f", 0o644);
    }
    try Run.status(gpa, d, "dsvc/deep/x msvc/f msvc/g ");

    // Someone else changes the start of f's last line; both edits survive a landing.
    const other = try s.createChangeset(.{ .parent = seed, .author = "b", .message = "b", .changes = &.{
        .{ .path = "svc/f", .op = .modify, .blob = try s.putBlob("1\n2\n3\n4\n") },
        .{ .path = "svc/new", .op = .add, .blob = try s.putBlob("new\n") },
    } });
    _ = (try s.land("main", other)).landed;
    {
        const w = try Workspace.open(gpa, io, d, "a");
        defer w.close();
        _ = try w.commit("mine");
        _ = (try w.land()).landed;
    }
    try Run.status(gpa, d, "");
    try Run.text(v, "svc/f", "A\n2\n3\n4\n");
    try Run.text(v, "svc/new", "new\n");
    try Run.text(v, "svc/g", "new g\n");
    {
        try v.begin();
        defer v.end();
        try testing.expectError(error.FileNotFound, v.attr("svc/deep"));
        // What the landing changed has a new time; reading it didn't move it back.
        try testing.expect((try v.attr("svc/f")).mtime.nanoseconds > before.mtime.nanoseconds);
    }
    try testing.expect(try s.readFile(s.resolve("main").?, "svc/deep/x") == null);

    // A deleted path that comes back on main is visible again after a sync.
    const again = try s.createChangeset(.{ .parent = s.resolve("main").?, .author = "b", .message = "back", .changes = &.{
        .{ .path = "svc/deep/x", .op = .add, .blob = try s.putBlob("back\n") },
    } });
    _ = (try s.land("main", again)).landed;
    {
        const w = try Workspace.open(gpa, io, d, "a");
        defer w.close();
        _ = try w.sync();
    }
    try Run.text(v, "svc/deep/x", "back\n");
}
