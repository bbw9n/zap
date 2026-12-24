//! zap-server: the authoritative side. It creates changesets, moves refs,
//! rebases and merges, and answers history questions (diff, merge base,
//! blame, bisect) through plain API calls, so most jobs never need a checkout.

const std = @import("std");
const Mutex = @import("sync.zig").Mutex;
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const store_mod = @import("store.zig");
const ObjectStore = store_mod.ObjectStore;
const Object = store_mod.Object;
const tree = @import("tree.zig");
const changeset = @import("changeset.zig");
const Changeset = changeset.Changeset;
const Change = changeset.Change;
const MetaStore = @import("meta.zig").MetaStore;
const Table = @import("derived.zig").Table;
const textdiff = @import("textdiff.zig");
const merge = @import("merge.zig");
const persist = @import("persist.zig");
const Disk = persist.Disk;
const ObjectSource = @import("cache.zig").ObjectSource;

pub const max_skip = 32;

/// Commit-graph node with skip pointers: skip[k] is the ancestor 2^k steps
/// back along first parents. Gives O(log n) ancestry and merge-base queries
/// without reading history one changeset at a time.
pub const GraphNode = struct {
    generation: u32,
    skip: [max_skip]?Hash,
};

pub const CommitRequest = struct {
    parent: ?Hash,
    author: []const u8,
    message: []const u8,
    changes: []const Change,
};

pub const ConflictKind = enum {
    content,
    /// The change edits a file that is gone from the ref.
    modify_delete,
    /// The change deletes a file that was edited on the ref.
    delete_modify,
    /// A file on one side is a directory on the other.
    file_directory,
};

pub const ConflictInfo = struct {
    path: []const u8,
    kind: ConflictKind,
    /// Conflicting region in the merge-base version of the file (0-based lines).
    base_start: usize = 0,
    base_end: usize = 0,
    /// What is on the ref now.
    landed: Hash,
    /// The change that could not be merged.
    attempted: Hash,
};

pub const Landed = struct {
    id: Hash,
    attempts: u32,
    rebased: bool,
};

pub const LandResult = union(enum) {
    landed: Landed,
    conflict: ConflictInfo,
};

const RebaseResult = union(enum) {
    ok: Hash,
    conflict: ConflictInfo,
};

pub const BlameLine = struct {
    origin: Hash,
    text: []const u8,
};

pub const BisectResult = struct {
    culprit: Hash,
    probes: u32,
    distance: u32,
};

pub const Stats = struct {
    changesets: usize,
    objects: usize,
    rebases: u64,
    clean_merges: u64,
    conflicts: u64,
    cas_ok: u64,
    cas_failed: u64,
    storage_reads: u64,
    roots_derived: u64,
    graph_nodes_derived: u64,
    blame_derived: u64,
};

pub const Stored = struct { hash: Hash, object: Object };

pub const Server = struct {
    /// For temporaries. Must be thread-safe.
    backing: Allocator,
    arena_state: std.heap.ArenaAllocator,

    store: ObjectStore,
    meta: MetaStore,

    // Derived data. Root trees and graph nodes are built eagerly when a
    // changeset is created; blame is built only when someone asks.
    roots: Table(?Hash) = .{},
    graph: Table(GraphNode) = .{},
    blame_memo: Table([]const BlameLine) = .{},

    /// Path history index: path -> changesets that touched it, in creation order.
    index_mutex: Mutex = .{},
    path_index: std.StringHashMapUnmanaged(std.ArrayList(Hash)) = .empty,

    disk: ?*Disk = null,
    /// Held across each log write and each catch-up when the log is shared,
    /// so a ref is never compared against a state that is missing entries.
    shared_mutex: Mutex = .{},

    rebases: std.atomic.Value(u64) = .init(0),
    clean_merges: std.atomic.Value(u64) = .init(0),
    conflicts: std.atomic.Value(u64) = .init(0),

    pub fn create(backing: Allocator) !*Server {
        const self = try backing.create(Server);
        self.* = .{
            .backing = backing,
            .arena_state = std.heap.ArenaAllocator.init(backing),
            .store = undefined,
            .meta = undefined,
        };
        self.store = .{ .arena = self.arena_state.allocator() };
        self.meta = .{ .arena = self.arena_state.allocator() };
        return self;
    }

    /// A server backed by a data directory. Loads the log, then writes every
    /// new file version, changeset and ref move through to disk. `disk` is
    /// filled in here and must outlive the server; the caller closes it.
    /// With a bucket, any number of servers can work on the same repository.
    pub fn open(backing: Allocator, io: std.Io, dir: std.Io.Dir, disk: *Disk, bucket: ?persist.Bucket) !*Server {
        var scratch = std.heap.ArenaAllocator.init(backing);
        defer scratch.deinit();
        disk.*, const records = try Disk.open(io, dir, scratch.allocator());
        errdefer disk.close();
        if (bucket) |b| try disk.attach(b, records);
        const self = try create(backing);
        errdefer self.destroy();
        for (records) |r| try self.replayRecord(r);
        self.store.disk = disk;
        self.disk = disk;
        try self.refresh();
        self.meta.cas_ok.store(0, .monotonic);
        return self;
    }

    fn replayRecord(self: *Server, record: persist.Record) !void {
        switch (record) {
            .changeset => |cs| {
                const appended = try self.meta.append(cs, null);
                if (appended.new) try self.indexPaths(appended.cs);
            },
            .ref => |ref| if (!try self.meta.casRef(ref.name, self.meta.readRef(ref.name), ref.id, null)) unreachable,
        }
    }

    /// Catch up with what other servers wrote to a shared log.
    // ponytail: a bucket request per call, one at a time; let waiting callers share one if reads queue up.
    pub fn refresh(self: *Server) !void {
        if (!self.isShared()) return;
        self.shared_mutex.lock();
        defer self.shared_mutex.unlock();
        try self.catchUp();
    }

    fn isShared(self: *Server) bool {
        return if (self.disk) |d| d.bucket != null else false;
    }

    fn catchUp(self: *Server) !void {
        var scratch = std.heap.ArenaAllocator.init(self.backing);
        defer scratch.deinit();
        while (try self.disk.?.next(scratch.allocator())) |record| {
            try self.replayRecord(record);
            _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
        }
    }

    fn appendLog(self: *Server, cs: Changeset) !MetaStore.Appended {
        const shared = self.isShared();
        if (shared) self.shared_mutex.lock();
        defer if (shared) self.shared_mutex.unlock();
        while (true) return self.meta.append(cs, self.disk) catch |err| {
            if (err != error.Behind) return err;
            try self.catchUp();
            continue;
        };
    }

    fn casRef(self: *Server, ref: []const u8, expected: ?Hash, new: Hash) !bool {
        const shared = self.isShared();
        if (shared) self.shared_mutex.lock();
        defer if (shared) self.shared_mutex.unlock();
        while (true) return self.meta.casRef(ref, expected, new, self.disk) catch |err| {
            if (err != error.Behind) return err;
            try self.catchUp();
            continue;
        };
    }

    pub fn destroy(self: *Server) void {
        const backing = self.backing;
        self.arena_state.deinit();
        backing.destroy(self);
    }

    fn perm(self: *Server) Allocator {
        return self.arena_state.allocator();
    }

    // ---------------------------------------------------------------- content

    /// Upload one file version. Returns its content hash.
    pub fn putBlob(self: *Server, bytes: []const u8) !Hash {
        return self.store.put(.blob, bytes);
    }

    /// The server as the top tier of the content lane.
    pub fn source(self: *Server) ObjectSource {
        return .{ .ptr = self, .getFn = getImpl };
    }

    fn getImpl(ptr: *anyopaque, h: Hash) anyerror!?Object {
        const self: *Server = @ptrCast(@alignCast(ptr));
        return self.store.get(h);
    }

    // --------------------------------------------------------------- commits

    /// Create a changeset on the server. There is no local commit and no
    /// push: the client sends the changed paths with content hashes, and the
    /// server appends one entry to the log. No ref moves here.
    pub fn createChangeset(self: *Server, req: CommitRequest) !Hash {
        try changeset.validate(req.changes);
        if (req.parent) |p| {
            if (self.meta.get(p) == null) return error.UnknownParent;
        }
        for (req.changes) |c| {
            if (c.blob) |b| {
                const obj = (try self.store.get(b)) orelse return error.MissingBlob;
                if (obj.kind != .blob) return error.MissingBlob;
            }
            const present = if (req.parent) |p| (try self.fileBlob(p, c.path)) != null else false;
            switch (c.op) {
                .add => if (present) return error.PathExists,
                .modify, .delete => if (!present) return error.PathMissing,
            }
        }

        var parent_buf: [1]Hash = undefined;
        const parents: []const Hash = if (req.parent) |p| blk: {
            parent_buf[0] = p;
            break :blk parent_buf[0..1];
        } else &.{};
        const id = try changeset.computeId(self.backing, parents, req.author, req.message, req.changes);
        const cs: Changeset = .{
            .id = id,
            .parents = parents,
            .author = req.author,
            .message = req.message,
            .changes = req.changes,
        };
        // Build the tree first: a change that has no valid tree must not reach the log.
        if (req.parent) |p| _ = try self.rootTree(p);
        const root = try self.computeRoot(&cs);
        const appended = try self.appendLog(cs);
        if (!appended.new) return id;

        try self.roots.put(self.perm(), id, root);
        _ = try self.graphNode(id);
        try self.indexPaths(appended.cs);
        return id;
    }

    fn indexPaths(self: *Server, cs: *const Changeset) !void {
        self.index_mutex.lock();
        defer self.index_mutex.unlock();
        for (cs.changes) |c| {
            const gop = try self.path_index.getOrPut(self.perm(), c.path);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.perm(), cs.id);
        }
    }

    pub fn resolve(self: *Server, ref: []const u8) ?Hash {
        return self.meta.readRef(ref);
    }

    pub fn get(self: *Server, id: Hash) ?*const Changeset {
        return self.meta.get(id);
    }

    // ---------------------------------------------------------- derived data

    /// Compute derived data for `id`, first filling in any ancestors that are
    /// missing it, because each value is defined from the parents' values.
    /// Iterative, so long chains of lazily derived data don't overflow the stack.
    fn ensure(
        self: *Server,
        comptime V: type,
        table: *Table(V),
        comptime compute: fn (*Server, *const Changeset) anyerror!V,
        id: Hash,
    ) !V {
        if (table.get(id)) |v| return v;
        var stack: std.ArrayList(Hash) = .empty;
        defer stack.deinit(self.backing);
        try stack.append(self.backing, id);
        while (stack.items.len > 0) {
            const top = stack.items[stack.items.len - 1];
            if (table.get(top) != null) {
                _ = stack.pop();
                continue;
            }
            const cs = self.meta.get(top) orelse return error.UnknownChangeset;
            var ready = true;
            for (cs.parents) |p| {
                if (table.get(p) == null) {
                    ready = false;
                    try stack.append(self.backing, p);
                }
            }
            if (!ready) continue;
            try table.put(self.perm(), top, try compute(self, cs));
            _ = stack.pop();
        }
        return table.get(id).?;
    }

    /// Root tree of a changeset: parent's root with this changeset's edits applied.
    pub fn rootTree(self: *Server, id: Hash) !?Hash {
        return self.ensure(?Hash, &self.roots, computeRoot, id);
    }

    fn computeRoot(self: *Server, cs: *const Changeset) anyerror!?Hash {
        const base: ?Hash = if (cs.firstParent()) |p| self.roots.get(p).? else null;
        const edits = try self.backing.alloc(tree.Leaf, cs.changes.len);
        defer self.backing.free(edits);
        for (cs.changes, edits) |c, *e| e.* = .{ .path = c.path, .blob = c.blob };
        return tree.apply(self.backing, &self.store, base, edits);
    }

    pub fn graphNode(self: *Server, id: Hash) !GraphNode {
        return self.ensure(GraphNode, &self.graph, computeGraph, id);
    }

    fn computeGraph(self: *Server, cs: *const Changeset) anyerror!GraphNode {
        var node: GraphNode = .{ .generation = 0, .skip = @splat(null) };
        const p = cs.firstParent() orelse return node;
        node.generation = self.graph.get(p).?.generation + 1;
        node.skip[0] = p;
        var k: usize = 1;
        while (k < max_skip) : (k += 1) {
            const prev = node.skip[k - 1] orelse break;
            node.skip[k] = self.graph.get(prev).?.skip[k - 1];
        }
        return node;
    }

    // -------------------------------------------------------- history queries

    pub fn nthAncestor(self: *Server, id: Hash, n: u32) !?Hash {
        var cur = id;
        var rem = n;
        var k: usize = 0;
        while (rem > 0) : ({
            rem >>= 1;
            k += 1;
        }) {
            if ((rem & 1) == 1) {
                cur = (try self.graphNode(cur)).skip[k] orelse return null;
            }
        }
        return cur;
    }

    /// True when `a` is `b` or an ancestor of `b` along first parents.
    pub fn isAncestor(self: *Server, a: Hash, b: Hash) !bool {
        const ga = (try self.graphNode(a)).generation;
        const gb = (try self.graphNode(b)).generation;
        if (ga > gb) return false;
        const anc = (try self.nthAncestor(b, gb - ga)) orelse return false;
        return hash.eql(anc, a);
    }

    pub fn mergeBase(self: *Server, a: Hash, b: Hash) !?Hash {
        var x = a;
        var y = b;
        const gx = (try self.graphNode(x)).generation;
        const gy = (try self.graphNode(y)).generation;
        if (gx > gy) x = (try self.nthAncestor(x, gx - gy)).? else y = (try self.nthAncestor(y, gy - gx)).?;
        if (hash.eql(x, y)) return x;
        var k: usize = max_skip;
        while (k > 0) {
            k -= 1;
            const nx = (try self.graphNode(x)).skip[k];
            const ny = (try self.graphNode(y)).skip[k];
            if (nx != null and ny != null and !hash.eql(nx.?, ny.?)) {
                x = nx.?;
                y = ny.?;
            }
        }
        return (try self.graphNode(x)).skip[0];
    }

    pub fn fileBlob(self: *Server, at: Hash, path: []const u8) !?Hash {
        const root = try self.rootTree(at);
        const e = (try tree.lookup(self.backing, &self.store, root, path)) orelse return null;
        return if (e.kind == .blob) e.hash else null;
    }

    /// Read a file at a revision, server side. No checkout involved.
    pub fn readFile(self: *Server, at: Hash, path: []const u8) !?[]const u8 {
        const b = (try self.fileBlob(at, path)) orelse return null;
        return try self.blobBytes(b);
    }

    fn blobBytes(self: *Server, h: Hash) ![]const u8 {
        return ((try self.store.get(h)) orelse return error.MissingObject).bytes;
    }

    /// Up to `limit` changesets from `at` back along first parents, newest first.
    pub fn log(self: *Server, gpa: Allocator, at: Hash, limit: u32) ![]Changeset {
        var out: std.ArrayList(Changeset) = .empty;
        errdefer out.deinit(gpa);
        var cur: ?Hash = at;
        while (cur) |id| : (cur = out.items[out.items.len - 1].firstParent()) {
            if (out.items.len >= limit) break;
            try out.append(gpa, (self.meta.get(id) orelse return error.UnknownChangeset).*);
        }
        return out.toOwnedSlice(gpa);
    }

    /// Unified diff of every file that differs between two revisions.
    pub fn diff(self: *Server, gpa: Allocator, from: ?Hash, to: Hash) ![]u8 {
        const a_root: ?Hash = if (from) |f| try self.rootTree(f) else null;
        const b_root = try self.rootTree(to);
        var deltas: std.ArrayList(tree.FileDelta) = .empty;
        defer {
            for (deltas.items) |d| self.backing.free(d.path);
            deltas.deinit(self.backing);
        }
        try tree.diffTrees(self.backing, &self.store, a_root, b_root, "", &deltas);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (deltas.items) |d| {
            const before: []const u8 = if (d.before) |h| try self.blobBytes(h) else "";
            const after: []const u8 = if (d.after) |h| try self.blobBytes(h) else "";
            try textdiff.unified(gpa, &out, d.path, d.before != null, d.after != null, before, after);
        }
        return out.toOwnedSlice(gpa);
    }

    /// Changesets that touched `path` and are ancestors of `at`, newest first.
    pub fn history(self: *Server, at: Hash, path: []const u8) ![]Hash {
        const touched = blk: {
            self.index_mutex.lock();
            defer self.index_mutex.unlock();
            const list = self.path_index.get(path) orelse break :blk try self.backing.alloc(Hash, 0);
            break :blk try self.backing.dupe(Hash, list.items);
        };
        defer self.backing.free(touched);
        var out: std.ArrayList(Hash) = .empty;
        errdefer out.deinit(self.backing);
        var i = touched.len;
        while (i > 0) {
            i -= 1;
            if (try self.isAncestor(touched[i], at)) try out.append(self.backing, touched[i]);
        }
        return out.toOwnedSlice(self.backing);
    }

    fn blameKey(id: Hash, path: []const u8) Hash {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(&id);
        h.update(path);
        return h.finalResult();
    }

    /// Which changeset last touched each line. Derived lazily and memoized:
    /// blame after a change is blame before it, plus that change's diff.
    /// The result is owned by the server.
    pub fn blame(self: *Server, at: Hash, path: []const u8) ![]const BlameLine {
        if ((try self.fileBlob(at, path)) == null) return error.FileNotFound;
        const hist = try self.history(at, path);
        defer self.backing.free(hist);

        // Start from the newest point whose blame is already known.
        var start = hist.len;
        var cur: []const BlameLine = &.{};
        for (hist, 0..) |h, i| {
            if (self.blame_memo.get(blameKey(h, path))) |known| {
                cur = known;
                start = i;
                break;
            }
        }

        var i = start;
        while (i > 0) {
            i -= 1;
            const h = hist[i];
            const change = self.meta.get(h).?.find(path).?;
            var next: std.ArrayList(BlameLine) = .empty;
            defer next.deinit(self.backing);
            if (change.blob) |b| {
                const new_lines = try textdiff.splitLines(self.backing, try self.blobBytes(b));
                defer self.backing.free(new_lines);
                const old_lines = try self.backing.alloc([]const u8, cur.len);
                defer self.backing.free(old_lines);
                for (cur, old_lines) |l, *o| o.* = l.text;
                const edits = try textdiff.diffLines(self.backing, old_lines, new_lines);
                defer self.backing.free(edits);
                var ai: usize = 0;
                var bi: usize = 0;
                for (edits) |e| {
                    switch (e) {
                        .equal => {
                            try next.append(self.backing, cur[ai]);
                            ai += 1;
                            bi += 1;
                        },
                        .insert => {
                            try next.append(self.backing, .{ .origin = h, .text = new_lines[bi] });
                            bi += 1;
                        },
                        .delete => ai += 1,
                    }
                }
            }
            const stored = try self.perm().dupe(BlameLine, next.items);
            try self.blame_memo.put(self.perm(), blameKey(h, path), stored);
            cur = stored;
        }
        return cur;
    }

    /// Find the first bad changeset between a known-good and a known-bad one,
    /// probing O(log n) revisions through the API. `isBad` reads whatever it
    /// needs from the server; nothing is checked out.
    pub fn bisect(
        self: *Server,
        good: Hash,
        bad: Hash,
        ctx: anytype,
        comptime isBad: fn (@TypeOf(ctx), *Server, Hash) anyerror!bool,
    ) !BisectResult {
        if (!try self.isAncestor(good, bad)) return error.NotAncestor;
        const gg = (try self.graphNode(good)).generation;
        const gb = (try self.graphNode(bad)).generation;
        const d = gb - gg;
        var lo: u32 = 0; // offset from `good` known to be good
        var hi: u32 = d; // offset known to be bad
        var probes: u32 = 0;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            const id = (try self.nthAncestor(bad, d - mid)).?;
            probes += 1;
            if (try isBad(ctx, self, id)) hi = mid else lo = mid;
        }
        return .{ .culprit = (try self.nthAncestor(bad, d - hi)).?, .probes = probes, .distance = d };
    }

    // ----------------------------------------------------------------- landing

    /// Land a changeset on `ref`, together with any parents that haven't landed.
    ///
    /// The only contended step is a compare-and-swap on the ref row. If the
    /// ref moved since the changes were written, the server rebases them
    /// onto the new head (merging file contents only where both sides touched
    /// the same path) and tries the swap again. There is no merge-queue lock.
    /// The ref moves once, so either the whole stack lands or none of it does.
    pub fn land(self: *Server, ref: []const u8, cs_id: Hash) !LandResult {
        var candidate = cs_id;
        // Where the ref has to be for a plain fast-forward.
        var base: ?Hash = (self.meta.get(cs_id) orelse return error.UnknownChangeset).firstParent();
        if (self.meta.readRef(ref)) |h| {
            base = try self.mergeBase(candidate, h);
        } else if (base != null and self.meta.hasRefs()) {
            return error.RefMissing; // More likely a typo than a new branch.
        } else base = null;

        var attempts: u32 = 0;
        while (attempts < 1000) {
            attempts += 1;
            const rebased = !hash.eql(candidate, cs_id);
            if (hash.optEql(base, candidate)) {
                return .{ .landed = .{ .id = candidate, .attempts = attempts, .rebased = rebased } }; // Already there.
            }
            if (try self.casRef(ref, base, candidate)) {
                return .{ .landed = .{ .id = candidate, .attempts = attempts, .rebased = rebased } };
            }
            // The ref moved since the changes were written: rebase and retry.
            const h = self.meta.readRef(ref) orelse return error.RefMissing;
            base = try self.mergeBase(candidate, h);
            if (hash.optEql(base, candidate)) continue;
            switch (try self.rebaseOnto(candidate, base, h)) {
                .ok => |id| {
                    candidate = id;
                    base = h;
                },
                .conflict => |c| {
                    _ = self.conflicts.fetchAdd(1, .monotonic);
                    return .{ .conflict = c };
                },
            }
        }
        return error.TooMuchContention;
    }

    /// Paths changed by changesets after `base`, up to and including `head`.
    /// Computed from changeset metadata only; no file contents are read.
    /// A path appears once per changeset that touched it.
    pub fn changedSince(self: *Server, gpa: Allocator, base: ?Hash, head: Hash) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        var cur = head;
        while (!hash.optEql(base, cur)) {
            const cs = self.meta.get(cur) orelse return error.UnknownChangeset;
            for (cs.changes) |c| try out.append(gpa, c.path);
            cur = cs.firstParent() orelse if (base == null) break else return error.NotAncestor;
        }
        return out.toOwnedSlice(gpa);
    }

    /// Replay every changeset after `base`, up to and including `tip`, on top of `onto`.
    fn rebaseOnto(self: *Server, tip: Hash, base: ?Hash, onto: Hash) !RebaseResult {
        var stack: std.ArrayList(*const Changeset) = .empty;
        defer stack.deinit(self.backing);
        var cur: ?Hash = tip;
        while (!hash.optEql(cur, base)) {
            const cs = self.meta.get(cur.?).?;
            try stack.append(self.backing, cs);
            cur = cs.firstParent();
        }
        var head = onto;
        while (stack.pop()) |cs| {
            switch (try self.replay(cs, head)) {
                .ok => |id| head = id,
                .conflict => |c| return .{ .conflict = c },
            }
        }
        _ = self.rebases.fetchAdd(1, .monotonic);
        return .{ .ok = head };
    }

    /// Write one changeset again as a child of `onto`.
    fn replay(self: *Server, cs: *const Changeset, onto: Hash) !RebaseResult {
        const parent = cs.firstParent();
        var out: std.ArrayList(Change) = .empty;
        defer out.deinit(self.backing);

        for (cs.changes) |c| {
            const base: ?Hash = if (parent) |p| try self.fileBlob(p, c.path) else null;
            const ours = try self.fileBlob(onto, c.path);
            // Nobody else changed this path: carry the change over untouched.
            if (hash.optEql(base, ours)) {
                try out.append(self.backing, c);
                continue;
            }
            if (hash.optEql(ours, c.blob)) continue; // Same change already landed.

            // Both sides changed it: merge contents.
            var conflict: ConflictInfo = .{ .path = c.path, .kind = .content, .landed = onto, .attempted = cs.id };
            const theirs = c.blob orelse {
                conflict.kind = .delete_modify;
                return .{ .conflict = conflict };
            };
            const ours_blob = ours orelse {
                conflict.kind = .modify_delete;
                return .{ .conflict = conflict };
            };
            const base_text = if (base) |b| try self.blobBytes(b) else "";
            switch (try merge.merge3(self.backing, base_text, try self.blobBytes(ours_blob), try self.blobBytes(theirs))) {
                .conflict => |m| {
                    conflict.base_start = m.base_start;
                    conflict.base_end = m.base_end;
                    return .{ .conflict = conflict };
                },
                .clean => |bytes| {
                    defer self.backing.free(bytes);
                    _ = self.clean_merges.fetchAdd(1, .monotonic);
                    const merged = try self.putBlob(bytes);
                    if (hash.eql(merged, ours_blob)) continue; // Same edit already landed.
                    try out.append(self.backing, .{ .path = c.path, .op = .modify, .blob = merged });
                },
            }
        }
        // Everything in it has landed already, so there is nothing left to write.
        if (out.items.len == 0 and cs.changes.len > 0) return .{ .ok = onto };

        const id = self.createChangeset(.{
            .parent = onto,
            .author = cs.author,
            .message = cs.message,
            .changes = out.items,
        }) catch |err| switch (err) {
            error.PathConflict => return .{ .conflict = .{
                .path = try self.clashingPath(onto, out.items),
                .kind = .file_directory,
                .landed = onto,
                .attempted = cs.id,
            } },
            else => return err,
        };
        return .{ .ok = id };
    }

    /// The first added path that is a directory at `at`, or runs through a file there.
    fn clashingPath(self: *Server, at: Hash, changes: []const Change) ![]const u8 {
        const root = try self.rootTree(at);
        for (changes) |c| {
            if (c.op != .add) continue;
            if (try tree.lookup(self.backing, &self.store, root, c.path) != null) return c.path;
            var end: usize = 0;
            while (std.mem.indexOfScalarPos(u8, c.path, end, '/')) |s| : (end = s + 1) {
                if (try self.fileBlob(at, c.path[0..s]) != null) return c.path;
            }
        }
        return changes[0].path;
    }

    /// Undo a changeset by landing its inverse. The inverse is written on top
    /// of the target and goes through the normal rebase path, so later
    /// changes to the same files are preserved where they don't overlap.
    pub fn revert(self: *Server, ref: []const u8, target: Hash, author: []const u8) !LandResult {
        const cs = self.meta.get(target) orelse return error.UnknownChangeset;
        const parent = cs.firstParent();
        var changes: std.ArrayList(Change) = .empty;
        defer changes.deinit(self.backing);
        for (cs.changes) |c| {
            const before: ?Hash = if (parent) |p| try self.fileBlob(p, c.path) else null;
            if (before) |b| {
                try changes.append(self.backing, .{ .path = c.path, .op = if (c.op == .delete) .add else .modify, .blob = b });
            } else {
                try changes.append(self.backing, .{ .path = c.path, .op = .delete });
            }
        }
        const sid = hash.short(target);
        const msg = try std.fmt.allocPrint(self.backing, "Revert {s}: {s}", .{ &sid, cs.message });
        defer self.backing.free(msg);
        const id = try self.createChangeset(.{ .parent = target, .author = author, .message = msg, .changes = changes.items });
        return self.land(ref, id);
    }

    /// Every object reachable from a revision: what a periodically refreshed
    /// daemon snapshot contains.
    pub fn snapshot(self: *Server, gpa: Allocator, at: Hash) ![]Stored {
        var out: std.ArrayList(Stored) = .empty;
        errdefer out.deinit(gpa);
        if (try self.rootTree(at)) |root| try self.collect(gpa, root, &out);
        return out.toOwnedSlice(gpa);
    }

    fn collect(self: *Server, gpa: Allocator, h: Hash, out: *std.ArrayList(Stored)) anyerror!void {
        const obj = (try self.store.get(h)) orelse return error.MissingObject;
        try out.append(gpa, .{ .hash = h, .object = obj });
        if (obj.kind != .tree) return;
        const entries = try tree.decode(self.backing, obj.bytes);
        defer self.backing.free(entries);
        for (entries) |e| try self.collect(gpa, e.hash, out);
    }

    pub fn stats(self: *Server) Stats {
        return .{
            .changesets = self.meta.count(),
            .objects = self.store.count(),
            .rebases = self.rebases.load(.monotonic),
            .clean_merges = self.clean_merges.load(.monotonic),
            .conflicts = self.conflicts.load(.monotonic),
            .cas_ok = self.meta.cas_ok.load(.monotonic),
            .cas_failed = self.meta.cas_failed.load(.monotonic),
            .storage_reads = self.store.reads.load(.monotonic),
            .roots_derived = self.roots.computed.load(.monotonic),
            .graph_nodes_derived = self.graph.computed.load(.monotonic),
            .blame_derived = self.blame_memo.computed.load(.monotonic),
        };
    }
};

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn commitFile(s: *Server, parent: ?Hash, author: []const u8, path: []const u8, bytes: []const u8) !Hash {
    const op: changeset.Op = blk: {
        const p = parent orelse break :blk .add;
        break :blk if ((try s.fileBlob(p, path)) == null) .add else .modify;
    };
    return s.createChangeset(.{
        .parent = parent,
        .author = author,
        .message = path,
        .changes = &.{.{ .path = path, .op = op, .blob = try s.putBlob(bytes) }},
    });
}

fn landOk(s: *Server, id: Hash) !Hash {
    return switch (try s.land("main", id)) {
        .landed => |l| l.id,
        .conflict => error.UnexpectedConflict,
    };
}

test "stale changes rebase on the server and merge cleanly" {
    const s = try Server.create(testing.allocator);
    defer s.destroy();
    const base = try landOk(s, try commitFile(s, null, "seed", "f.txt", "1\n2\n3\n4\n5\n"));

    const a = try commitFile(s, base, "a", "f.txt", "ONE\n2\n3\n4\n5\n");
    const b = try commitFile(s, base, "b", "f.txt", "1\n2\n3\n4\nFIVE\n");
    _ = try landOk(s, a);
    const r = (try s.land("main", b)).landed;
    try testing.expect(r.rebased);
    try testing.expectEqual(@as(u32, 2), r.attempts);
    try testing.expectEqualStrings("ONE\n2\n3\n4\nFIVE\n", (try s.readFile(s.resolve("main").?, "f.txt")).?);

    // Blame attributes each line to the change that wrote it.
    const lines = try s.blame(s.resolve("main").?, "f.txt");
    try testing.expect(hash.eql(lines[0].origin, a));
    try testing.expect(hash.eql(lines[1].origin, base));
    try testing.expect(hash.eql(lines[4].origin, r.id));
}

test "overlapping edits come back as a conflict" {
    const s = try Server.create(testing.allocator);
    defer s.destroy();
    const base = try landOk(s, try commitFile(s, null, "seed", "f.txt", "1\n2\n3\n"));
    _ = try landOk(s, try commitFile(s, base, "a", "f.txt", "1\nA\n3\n"));
    const r = try s.land("main", try commitFile(s, base, "b", "f.txt", "1\nB\n3\n"));
    try testing.expectEqualStrings("f.txt", r.conflict.path);
    try testing.expectEqual(@as(usize, 1), r.conflict.base_start);
}

test "merge base, bisect and revert work from metadata" {
    const s = try Server.create(testing.allocator);
    defer s.destroy();
    const good = try landOk(s, try commitFile(s, null, "seed", "ok.txt", "fine\n"));
    var head = good;
    var i: usize = 0;
    var culprit: Hash = undefined;
    while (i < 20) : (i += 1) {
        const name = try std.fmt.allocPrint(testing.allocator, "doc{d}.txt", .{i});
        defer testing.allocator.free(name);
        head = try landOk(s, try commitFile(s, head, "bot", name, "x\n"));
        if (i == 13) {
            head = try landOk(s, try commitFile(s, head, "bad", "ok.txt", "broken\n"));
            culprit = head;
        }
    }
    const Probe = struct {
        fn isBad(_: void, srv: *Server, id: Hash) anyerror!bool {
            return std.mem.eql(u8, (try srv.readFile(id, "ok.txt")).?, "broken\n");
        }
    };
    const found = try s.bisect(good, head, {}, Probe.isBad);
    try testing.expect(hash.eql(found.culprit, culprit));
    try testing.expect(found.probes <= 5);

    try testing.expect(hash.eql((try s.mergeBase(culprit, head)).?, culprit));
    const reverted = (try s.revert("main", culprit, "revert-bot")).landed;
    try testing.expectEqualStrings("fine\n", (try s.readFile(reverted.id, "ok.txt")).?);
}

const Agent = struct {
    server: *Server,
    base: Hash,
    index: usize,
    landed: bool = false,

    fn run(self: *Agent) void {
        self.work() catch return;
    }

    fn work(self: *Agent) !void {
        const gpa = testing.allocator;
        const shared = (try self.server.readFile(self.base, "table.txt")).?;
        const needle = try std.fmt.allocPrint(gpa, "row {d} = 0\n", .{self.index});
        defer gpa.free(needle);
        const replacement = try std.fmt.allocPrint(gpa, "row {d} = {d}\n", .{ self.index, self.index * 10 });
        defer gpa.free(replacement);
        const at = std.mem.indexOf(u8, shared, needle).?;
        const edited = try std.mem.concat(gpa, u8, &.{ shared[0..at], replacement, shared[at + needle.len ..] });
        defer gpa.free(edited);
        const own = try std.fmt.allocPrint(gpa, "agents/{d}.txt", .{self.index});
        defer gpa.free(own);

        var changes = [_]Change{
            .{ .path = own, .op = .add, .blob = try self.server.putBlob("hello\n") },
            .{ .path = "table.txt", .op = .modify, .blob = try self.server.putBlob(edited) },
        };
        changeset.sortChanges(&changes);
        const id = try self.server.createChangeset(.{ .parent = self.base, .author = own, .message = own, .changes = &changes });
        self.landed = (try self.server.land("main", id)) == .landed;
    }
};

test "many agents landing at once all get in" {
    const s = try Server.create(testing.allocator);
    defer s.destroy();
    const n = 8;
    var table: std.ArrayList(u8) = .empty;
    defer table.deinit(testing.allocator);
    for (0..n) |i| try table.print(testing.allocator, "row {d} = 0\n--\n", .{i});
    const base = try landOk(s, try commitFile(s, null, "seed", "table.txt", table.items));

    var agents: [n]Agent = undefined;
    var threads: [n]std.Thread = undefined;
    for (&agents, &threads, 0..) |*a, *t, i| {
        a.* = .{ .server = s, .base = base, .index = i };
        t.* = try std.Thread.spawn(.{}, Agent.run, .{a});
    }
    for (threads) |t| t.join();
    for (agents) |a| try testing.expect(a.landed);

    const head = s.resolve("main").?;
    const final = (try s.readFile(head, "table.txt")).?;
    for (0..n) |i| {
        const line = try std.fmt.allocPrint(testing.allocator, "row {d} = {d}\n", .{ i, i * 10 });
        defer testing.allocator.free(line);
        try testing.expect(std.mem.indexOf(u8, final, line) != null);
    }
    try testing.expectEqual(@as(u32, n), (try s.graphNode(head)).generation);
}

test "a stack of changesets lands together, rebased if main moved" {
    const s = try Server.create(testing.allocator);
    defer s.destroy();
    // Two commits before the first landing.
    const root = try commitFile(s, null, "seed", "f.txt", "1\n2\n3\n4\n5\n");
    const base = try landOk(s, try commitFile(s, root, "seed", "g.txt", "g\n"));

    const one = try commitFile(s, base, "a", "f.txt", "ONE\n2\n3\n4\n5\n");
    const two = try commitFile(s, one, "a", "f.txt", "ONE\nTWO\n3\n4\n5\n");
    _ = try landOk(s, try commitFile(s, base, "b", "f.txt", "1\n2\n3\n4\nFIVE\n"));
    const head = try landOk(s, two);
    try testing.expectEqualStrings("ONE\nTWO\n3\n4\nFIVE\n", (try s.readFile(head, "f.txt")).?);
    try testing.expectEqual(@as(u32, 4), (try s.graphNode(head)).generation); // Both kept their own changeset.

    // Landing it again changes nothing.
    try testing.expect(hash.eql(head, try landOk(s, head)));
    try testing.expectError(error.RefMissing, s.land("mian", two));

    // If one changeset conflicts, main doesn't move.
    const ok = try commitFile(s, base, "c", "new.txt", "new\n");
    const clash = try commitFile(s, ok, "c", "f.txt", "uno\n2\n3\n4\n5\n");
    try testing.expect(hash.eql(clash, (try s.land("main", clash)).conflict.attempted));
    try testing.expect(hash.eql(head, s.resolve("main").?));
}

test "a file and a directory of the same name conflict" {
    const s = try Server.create(testing.allocator);
    defer s.destroy();
    const base = try landOk(s, try commitFile(s, null, "seed", "f.txt", "x\n"));
    _ = try landOk(s, try commitFile(s, base, "a", "lib/a.txt", "a\n"));
    const before = s.stats().changesets;
    const r = try s.land("main", try commitFile(s, base, "b", "lib", "b\n"));
    try testing.expectEqual(ConflictKind.file_directory, r.conflict.kind);
    try testing.expectEqualStrings("lib", r.conflict.path);
    try testing.expectEqual(before + 1, s.stats().changesets); // The failed rebase left nothing behind.
}

test "a reopened server has the same history" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var base: Hash = undefined;
    var head: Hash = undefined;
    var root: ?Hash = undefined;
    {
        var disk: Disk = undefined;
        const s = try Server.open(testing.allocator, io, tmp.dir, &disk, null);
        defer disk.close();
        defer s.destroy();
        base = try landOk(s, try commitFile(s, null, "seed", "d/f.txt", "1\n2\n"));
        head = try landOk(s, try commitFile(s, base, "a", "d/f.txt", "1\nTWO\n"));
        root = try s.rootTree(head);
    }
    var disk: Disk = undefined;
    const s = try Server.open(testing.allocator, io, tmp.dir, &disk, null);
    defer disk.close();
    defer s.destroy();
    try testing.expect(hash.eql(head, s.resolve("main").?));
    try testing.expect(hash.optEql(root, try s.rootTree(head)));
    const lines = try s.blame(head, "d/f.txt");
    try testing.expect(hash.eql(lines[0].origin, base));
    try testing.expect(hash.eql(lines[1].origin, head));
    _ = try landOk(s, try commitFile(s, head, "a", "d/g.txt", "new\n"));
}

/// A bucket in memory, shared by the servers in a test.
const TestBucket = struct {
    arena: Allocator,
    mutex: Mutex = .{},
    keys: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Fail this many writes after storing them, as a lost response would.
    lose_replies: u32 = 0,

    fn bucket(self: *TestBucket) persist.Bucket {
        return .{ .ptr = self, .getFn = get, .sizeFn = size, .putFn = put };
    }
    fn get(ptr: *anyopaque, gpa: Allocator, key: []const u8) anyerror!?[]const u8 {
        const self: *TestBucket = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return try gpa.dupe(u8, self.keys.get(key) orelse return null);
    }
    fn size(ptr: *anyopaque, key: []const u8) anyerror!?u64 {
        const self: *TestBucket = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return (self.keys.get(key) orelse return null).len;
    }
    fn put(ptr: *anyopaque, key: []const u8, bytes: []const u8, if_absent: bool) anyerror!bool {
        const self: *TestBucket = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (if_absent and self.keys.contains(key)) return false;
        try self.keys.put(self.arena, try self.arena.dupe(u8, key), try self.arena.dupe(u8, bytes));
        if (self.lose_replies > 0 and std.mem.startsWith(u8, key, "log/")) {
            self.lose_replies -= 1;
            return error.ConnectionReset;
        }
        return true;
    }
};

test "servers sharing a bucket agree on one history" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var shared: TestBucket = .{ .arena = arena.allocator() };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirs: [3]std.Io.Dir = undefined;
    for (&dirs, [_][]const u8{ "a", "b", "c" }) |*d, name| d.* = try tmp.dir.createDirPathOpen(io, name, .{});
    defer for (dirs) |d| d.close(io);
    var disks: [3]Disk = undefined;

    // The first server starts on its own directory only, then moves to the bucket.
    const seed = blk: {
        const s = try Server.open(testing.allocator, io, dirs[0], &disks[0], null);
        defer s.destroy();
        defer disks[0].close();
        const id = try s.createChangeset(.{ .parent = null, .author = "a", .message = "seed", .changes = &.{
            .{ .path = "seed", .op = .add, .blob = try s.putBlob("seed\n") },
        } });
        break :blk (try s.land("main", id)).landed.id;
    };
    const a = try Server.open(testing.allocator, io, dirs[0], &disks[0], shared.bucket());
    defer a.destroy();
    defer disks[0].close();
    const b = try Server.open(testing.allocator, io, dirs[1], &disks[1], shared.bucket());
    defer b.destroy();
    defer disks[1].close();
    try testing.expect(hash.eql(seed, b.resolve("main").?));
    try testing.expectEqualStrings("seed\n", (try b.readFile(seed, "seed")).?);

    // Both land from several threads at once; nothing may be lost.
    const Lander = struct {
        fn run(s: *Server, base: Hash, n: usize, failed: *std.atomic.Value(u32)) void {
            go(s, base, n) catch |err| {
                std.debug.print("lander {d}: {s}\n", .{ n, @errorName(err) });
                _ = failed.fetchAdd(1, .monotonic);
            };
        }
        fn go(s: *Server, base: Hash, n: usize) !void {
            for (0..5) |i| {
                var buf: [32]u8 = undefined;
                const path = try std.fmt.bufPrint(&buf, "f{d}-{d}", .{ n, i });
                const id = try s.createChangeset(.{ .parent = base, .author = "t", .message = path, .changes = &.{
                    .{ .path = path, .op = .add, .blob = try s.putBlob(path) },
                } });
                _ = (try s.land("main", id)).landed;
            }
        }
    };
    var failed: std.atomic.Value(u32) = .init(0);
    var threads: [6]std.Thread = undefined;
    for (&threads, 0..) |*t, n| t.* = try std.Thread.spawn(.{}, Lander.run, .{ if (n % 2 == 0) a else b, seed, n, &failed });
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u32, 0), failed.load(.monotonic));

    // A write that got through although its reply was lost is found again, not repeated.
    const id = try a.createChangeset(.{ .parent = seed, .author = "a", .message = "late", .changes = &.{
        .{ .path = "late", .op = .add, .blob = try a.putBlob("late") },
    } });
    _ = try a.land("main", id);
    shared.lose_replies = 1;
    try testing.expectError(error.ConnectionReset, a.revert("main", a.resolve("main").?, "a"));
    const reverted = (try a.revert("main", a.resolve("main").?, "a")).landed.id;

    // A server with an empty directory rebuilds the same state.
    const c = try Server.open(testing.allocator, io, dirs[2], &disks[2], shared.bucket());
    defer c.destroy();
    defer disks[2].close();
    try b.refresh();
    for ([_]*Server{ a, b, c }) |s| {
        try testing.expect(hash.eql(reverted, s.resolve("main").?));
        try testing.expect(hash.optEql(try a.rootTree(reverted), try s.rootTree(reverted)));
        for (0..6) |n| for (0..5) |i| {
            var buf: [32]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "f{d}-{d}", .{ n, i });
            try testing.expectEqualStrings(path, (try s.readFile(reverted, path)).?);
        };
        try testing.expect(try s.readFile(reverted, "late") == null);
    }
    try testing.expectEqual(disks[0].count, disks[2].count);

    // A directory with another history must not be mixed in.
    var other = try tmp.dir.createDirPathOpen(io, "other", .{});
    defer other.close(io);
    var disk: Disk = undefined;
    {
        const s = try Server.open(testing.allocator, io, other, &disk, null);
        defer s.destroy();
        defer disk.close();
        _ = try s.createChangeset(.{ .parent = null, .author = "x", .message = "x", .changes = &.{} });
    }
    try testing.expectError(error.DifferentHistory, Server.open(testing.allocator, io, other, &disk, shared.bucket()));
}
