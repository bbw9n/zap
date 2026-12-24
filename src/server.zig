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

pub const ConflictKind = enum { content, modify_delete, delete_modify };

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
                if (!self.store.contains(b)) return error.MissingBlob;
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
        const appended = try self.meta.append(.{
            .id = id,
            .parents = parents,
            .author = req.author,
            .message = req.message,
            .changes = req.changes,
        });
        if (!appended.new) return id;

        _ = try self.rootTree(id);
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
        return self.store.get(b).?.bytes;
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
            const before: []const u8 = if (d.before) |h| self.store.get(h).?.bytes else "";
            const after: []const u8 = if (d.after) |h| self.store.get(h).?.bytes else "";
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
                const new_lines = try textdiff.splitLines(self.backing, self.store.get(b).?.bytes);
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

    /// Land a changeset on `ref`.
    ///
    /// The only contended step is a compare-and-swap on the ref row. If the
    /// ref moved since the change was written, the server rebases the change
    /// onto the new head (merging file contents only where both sides touched
    /// the same path) and tries the swap again. There is no merge-queue lock.
    pub fn land(self: *Server, ref: []const u8, cs_id: Hash) !LandResult {
        var candidate = cs_id;
        var attempts: u32 = 0;
        while (attempts < 1000) {
            attempts += 1;
            const cand = self.meta.get(candidate) orelse return error.UnknownChangeset;
            // Swap the ref only if it still points at the change's parent.
            if (try self.meta.casRef(ref, cand.firstParent(), candidate)) {
                return .{ .landed = .{ .id = candidate, .attempts = attempts, .rebased = !hash.eql(candidate, cs_id) } };
            }
            // The ref moved since this change was written: rebase and retry.
            const h = self.meta.readRef(ref) orelse return error.RefMissing;
            if (try self.isAncestor(candidate, h)) {
                return .{ .landed = .{ .id = candidate, .attempts = attempts, .rebased = false } };
            }
            switch (try self.rebaseOnto(candidate, h)) {
                .ok => |id| candidate = id,
                .conflict => |c| return .{ .conflict = c },
            }
        }
        return error.TooMuchContention;
    }

    /// Paths changed by changesets after `base`, up to and including `head`.
    /// Computed from changeset metadata only; no file contents are read.
    fn changedSince(self: *Server, base: Hash, head: Hash) !std.StringHashMapUnmanaged(void) {
        var set: std.StringHashMapUnmanaged(void) = .empty;
        errdefer set.deinit(self.backing);
        var cur = head;
        while (!hash.eql(cur, base)) {
            const cs = self.meta.get(cur).?;
            for (cs.changes) |c| try set.put(self.backing, c.path, {});
            cur = cs.firstParent() orelse return error.NotAncestor;
        }
        return set;
    }

    fn rebaseOnto(self: *Server, cand_id: Hash, onto: Hash) !RebaseResult {
        const cand = self.meta.get(cand_id).?;
        const base = cand.firstParent() orelse return error.CannotRebaseRoot;
        if (!try self.isAncestor(base, onto)) return error.BaseNotOnTarget;

        var touched = try self.changedSince(base, onto);
        defer touched.deinit(self.backing);

        var out: std.ArrayList(Change) = .empty;
        defer out.deinit(self.backing);
        var merged_blobs: std.ArrayList([]u8) = .empty;
        defer {
            for (merged_blobs.items) |b| self.backing.free(b);
            merged_blobs.deinit(self.backing);
        }

        for (cand.changes) |c| {
            // Nobody else touched this path: carry the change over untouched.
            if (!touched.contains(c.path)) {
                try out.append(self.backing, c);
                continue;
            }
            // Both sides touched it: merge contents.
            const base_c = try self.readFile(base, c.path);
            const ours = try self.readFile(onto, c.path);
            const theirs: ?[]const u8 = if (c.blob) |b| self.store.get(b).?.bytes else null;
            const conflict: ConflictInfo = .{ .path = c.path, .kind = .content, .landed = onto, .attempted = cand_id };

            if (theirs == null) {
                if (ours == null) continue; // Already deleted upstream.
                if (base_c != null and std.mem.eql(u8, ours.?, base_c.?)) {
                    try out.append(self.backing, .{ .path = c.path, .op = .delete });
                    continue;
                }
                _ = self.conflicts.fetchAdd(1, .monotonic);
                var cf = conflict;
                cf.kind = .delete_modify;
                return .{ .conflict = cf };
            }
            if (ours == null) {
                if (base_c == null) {
                    try out.append(self.backing, .{ .path = c.path, .op = .add, .blob = c.blob });
                    continue;
                }
                _ = self.conflicts.fetchAdd(1, .monotonic);
                var cf = conflict;
                cf.kind = .modify_delete;
                return .{ .conflict = cf };
            }

            switch (try merge.merge3(self.backing, base_c orelse "", ours.?, theirs.?)) {
                .conflict => |m| {
                    _ = self.conflicts.fetchAdd(1, .monotonic);
                    var cf = conflict;
                    cf.base_start = m.base_start;
                    cf.base_end = m.base_end;
                    return .{ .conflict = cf };
                },
                .clean => |bytes| {
                    try merged_blobs.append(self.backing, bytes);
                    _ = self.clean_merges.fetchAdd(1, .monotonic);
                    if (std.mem.eql(u8, bytes, ours.?)) continue; // Same edit already landed.
                    const bh = try self.putBlob(bytes);
                    try out.append(self.backing, .{ .path = c.path, .op = .modify, .blob = bh });
                },
            }
        }

        _ = self.rebases.fetchAdd(1, .monotonic);
        const id = try self.createChangeset(.{
            .parent = onto,
            .author = cand.author,
            .message = cand.message,
            .changes = out.items,
        });
        return .{ .ok = id };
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
        const obj = self.store.get(h) orelse return error.MissingObject;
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
