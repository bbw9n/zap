//! What the server keeps on disk: only what can't be recomputed.
//!
//!   objects/<hash>   one file per file version, write-once
//!   log              changesets and ref moves, append-only
//!
//! With a `Bucket` attached, the bucket is the authority and this directory is
//! a local copy: blobs and log entries go there first, and entries other
//! servers wrote are copied down. The log's order comes from conditional
//! writes: entry N is the object `log/N`, and only one server can create it.
//!
//! Trees, the commit graph, path history and blame are all derived from these.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const wire = @import("wire.zig");
const Mutex = @import("sync.zig").Mutex;
const Changeset = @import("changeset.zig").Changeset;
const Object = @import("store.zig").Object;

pub const Record = union(enum) {
    changeset: Changeset,
    ref: struct { name: []const u8, id: Hash },
};

/// Shared storage that several servers can use at once.
pub const Bucket = struct {
    ptr: *anyopaque,
    getFn: *const fn (*anyopaque, gpa: Allocator, key: []const u8) anyerror!?[]const u8,
    sizeFn: *const fn (*anyopaque, key: []const u8) anyerror!?u64,
    /// With `if_absent`, returns false and changes nothing when the key exists.
    putFn: *const fn (*anyopaque, key: []const u8, bytes: []const u8, if_absent: bool) anyerror!bool,

    fn get(b: Bucket, gpa: Allocator, key: []const u8) !?[]const u8 {
        return b.getFn(b.ptr, gpa, key);
    }
    fn put(b: Bucket, key: []const u8, bytes: []const u8, if_absent: bool) !bool {
        return b.putFn(b.ptr, key, bytes, if_absent);
    }
};

fn blobKey(h: Hash) [72]u8 {
    return "objects/".* ++ hash.hex(h);
}

fn logKey(n: u64) [24]u8 {
    var buf: [24]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "log/{d:0>20}", .{n}) catch unreachable;
    return buf;
}

/// A directory of objects named by their hash. Safe to share between processes.
pub const Blobs = struct {
    io: Io,
    // ponytail: one flat directory; shard by hash prefix if listing it gets slow.
    dir: Io.Dir,
    /// False for a cache, whose contents can be fetched again.
    durable: bool,

    // ponytail: one fsync per file version; sync in bulk before the changeset if big commits drag.
    pub fn put(self: Blobs, h: Hash, bytes: []const u8) !void {
        const name = hash.hex(h);
        if (self.dir.access(self.io, &name, .{})) return else |_| {}
        var file = try self.dir.createFileAtomic(self.io, &name, .{ .replace = true });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, bytes);
        if (self.durable) try file.file.sync(self.io);
        try file.replace(self.io);
        if (self.durable) try syncDir(self.io, self.dir);
    }

    /// The name covers the kind too, so checking it also tells which kind this is.
    pub fn get(self: Blobs, gpa: Allocator, h: Hash) !?Object {
        const name = hash.hex(h);
        const bytes = self.dir.readFileAlloc(self.io, &name, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer gpa.free(bytes);
        for ([_]hash.Kind{ .blob, .tree }) |kind| {
            if (hash.eql(hash.of(kind, bytes), h)) return .{ .kind = kind, .bytes = bytes };
        }
        if (self.durable) return error.CorruptObject;
        self.dir.deleteFile(self.io, &name) catch {};
        gpa.free(bytes);
        return null;
    }

    pub fn size(self: Blobs, h: Hash) !?u64 {
        const name = hash.hex(h);
        const st = self.dir.statFile(self.io, &name, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return st.size;
    }
};

/// Record header: payload length, then the payload's CRC-32.
const header_len = 8;

pub const Disk = struct {
    io: Io,
    dir: Io.Dir,
    objects: Blobs,
    log: Io.File,
    bucket: ?Bucket = null,
    /// How many records the log holds.
    count: u64 = 0,
    /// Where the next record goes. Only moves once a record is safely on disk.
    end: u64 = 0,
    mutex: Mutex = .{},

    /// Open or create a data directory and return its log's records.
    /// Fails with `error.WouldBlock` if another server has it open.
    pub fn open(io: Io, dir: Io.Dir, arena: Allocator) !struct { Disk, []Record } {
        const log = try dir.createFile(io, "log", .{ .read = true, .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
        errdefer log.close(io);
        const objects = try dir.createDirPathOpen(io, "objects", .{});
        errdefer objects.close(io);
        try syncDir(io, dir);
        var self: Disk = .{ .io = io, .dir = dir, .objects = .{ .io = io, .dir = objects, .durable = true }, .log = log };
        const bytes = try dir.readFileAlloc(io, "log", arena, .unlimited);
        const records = try self.recover(bytes, arena); // Sets `end`, so it comes before the copy.
        return .{ self, records };
    }

    pub fn close(self: *Disk) void {
        self.objects.dir.close(self.io);
        self.log.close(self.io);
    }

    fn recover(self: *Disk, bytes: []const u8, arena: Allocator) ![]Record {
        var records: std.ArrayList(Record) = .empty;
        var pos: usize = 0;
        while (pos < bytes.len) {
            const rest = bytes[pos..];
            const len: usize = if (rest.len < header_len) rest.len else std.mem.readInt(u32, rest[0..4], .little);
            const whole = rest.len >= header_len and len <= rest.len - header_len;
            if (whole and len > 0) {
                var payload = rest[header_len..][0..len];
                if (std.hash.Crc32.hash(payload) == std.mem.readInt(u32, rest[4..8], .little)) {
                    try records.append(arena, try wire.decode(Record, &payload, arena));
                    pos += header_len + len;
                    continue;
                }
                // A bad record with more after it is damage, not a crash mid-write.
                if (header_len + len < rest.len) return error.CorruptLog;
            }
            if (len == 0 and !std.mem.allEqual(u8, rest, 0)) return error.CorruptLog;
            // The last append never finished, so nobody was told it succeeded.
            // Keep the bytes anyway: a damaged length looks the same from here.
            const name = try std.fmt.allocPrint(arena, "log.torn-{d}", .{pos});
            try self.dir.writeFile(self.io, .{ .sub_path = name, .data = rest });
            std.log.warn("dropped an unfinished {d}-byte log entry, saved as {s}", .{ rest.len, name });
            try self.log.setLength(self.io, pos);
            break;
        }
        self.end = pos;
        self.count = records.items.len;
        return records.items;
    }

    /// Make `bucket` the authority. `records` is what `open` returned. If the
    /// bucket doesn't have them yet they are uploaded, so an existing data
    /// directory can move to a bucket; stopping halfway and retrying is fine.
    pub fn attach(self: *Disk, bucket: Bucket, records: []const Record) !void {
        // Without conditional writes two servers would overwrite each other's log.
        _ = try bucket.put("probe", "", true);
        if (try bucket.put("probe", "", true)) return error.NoConditionalWrites;
        self.bucket = bucket;
        if (records.len == 0) return;
        if (try self.sameInBucket(1, records[0]) and try self.sameInBucket(records.len, records[records.len - 1])) return;
        for (records, 1..) |r, n| {
            if (try self.sameInBucket(n, r)) continue;
            if (r == .changeset) for (r.changeset.changes) |c| if (c.blob) |h| {
                const obj = (try self.objects.get(std.heap.smp_allocator, h)) orelse return error.MissingBlob;
                defer std.heap.smp_allocator.free(obj.bytes);
                _ = try bucket.put(&blobKey(h), obj.bytes, false);
            };
            var out: Io.Writer.Allocating = .init(std.heap.smp_allocator);
            defer out.deinit();
            try wire.encode(&out.writer, r);
            if (!try bucket.put(&logKey(n), out.written(), true)) return error.DifferentHistory;
        }
    }

    /// False if the bucket has no record `n`; an error if it has another one.
    fn sameInBucket(self: *Disk, n: u64, record: Record) !bool {
        const theirs = (try self.bucket.?.get(std.heap.smp_allocator, &logKey(n))) orelse return false;
        defer std.heap.smp_allocator.free(theirs);
        var out: Io.Writer.Allocating = .init(std.heap.smp_allocator);
        defer out.deinit();
        try wire.encode(&out.writer, record);
        return if (std.mem.eql(u8, theirs, out.written())) true else error.DifferentHistory;
    }

    /// Copy down the next record another server wrote, if there is one.
    // ponytail: one request per record, so a new server reads the log slowly; add snapshots when that hurts.
    pub fn next(self: *Disk, arena: Allocator) !?Record {
        const bucket = self.bucket orelse return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        const payload = (try bucket.get(arena, &logKey(self.count + 1))) orelse return null;
        var in = payload;
        const record = wire.decode(Record, &in, arena) catch return error.CorruptLog;
        try self.write(payload);
        return record;
    }

    // ponytail: one fsync per record; batch concurrent appends if commits queue up here.
    /// Fails with `error.Behind` if another server wrote this entry first.
    pub fn append(self: *Disk, record: Record) !void {
        var out: Io.Writer.Allocating = .init(std.heap.smp_allocator);
        defer out.deinit();
        try wire.encode(&out.writer, record);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.bucket) |b| if (!try b.put(&logKey(self.count + 1), out.written(), true)) return error.Behind;
        try self.write(out.written());
    }

    fn write(self: *Disk, payload: []const u8) !void {
        var header: [header_len]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], std.math.cast(u32, payload.len) orelse return error.MessageTooLarge, .little);
        std.mem.writeInt(u32, header[4..8], std.hash.Crc32.hash(payload), .little);
        errdefer self.log.setLength(self.io, self.end) catch {};
        try self.log.writePositionalAll(self.io, &header, self.end);
        try self.log.writePositionalAll(self.io, payload, self.end + header_len);
        try self.log.sync(self.io);
        self.end += header_len + payload.len;
        self.count += 1;
    }

    pub fn putBlob(self: *Disk, h: Hash, bytes: []const u8) !void {
        if (self.bucket) |b| {
            // A local copy is probably in the bucket, unless it predates the bucket.
            const there = try self.objects.size(h) != null and try b.sizeFn(b.ptr, &blobKey(h)) != null;
            if (!there) _ = try b.put(&blobKey(h), bytes, false);
        }
        try self.objects.put(h, bytes);
    }

    pub fn getBlob(self: *Disk, gpa: Allocator, h: Hash) !?[]const u8 {
        if (try self.objects.get(gpa, h)) |obj| return if (obj.kind == .blob) obj.bytes else error.CorruptObject;
        const b = self.bucket orelse return null;
        const bytes = (try b.get(gpa, &blobKey(h))) orelse return null;
        errdefer gpa.free(bytes);
        if (!hash.eql(hash.of(.blob, bytes), h)) return error.CorruptObject;
        try self.objects.put(h, bytes);
        return bytes;
    }

    pub fn blobSize(self: *Disk, h: Hash) !?u64 {
        if (try self.objects.size(h)) |n| return n;
        const b = self.bucket orelse return null;
        return b.sizeFn(b.ptr, &blobKey(h));
    }
};

/// Make a rename or create in `dir` survive power loss.
fn syncDir(io: Io, dir: Io.Dir) !void {
    const f = try dir.openFile(io, ".", .{});
    defer f.close(io);
    try f.sync(io);
}

test "an unfinished entry is dropped, a damaged one is an error" {
    const io = std.testing.io;
    std.testing.log_level = .err; // The warning is expected.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const a = hash.of(.changeset, "a");
    const b = hash.of(.changeset, "b");
    {
        var disk, const records = try Disk.open(io, tmp.dir, arena);
        defer disk.close();
        try std.testing.expectEqual(@as(usize, 0), records.len);
        try disk.append(.{ .ref = .{ .name = "main", .id = a } });
        try disk.append(.{ .ref = .{ .name = "main", .id = b } });
        try std.testing.expectError(error.WouldBlock, Disk.open(io, tmp.dir, arena));
    }
    const full = try tmp.dir.readFileAlloc(io, "log", arena, .unlimited);
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = full[0 .. full.len - 3] });
    {
        var disk, const records = try Disk.open(io, tmp.dir, arena);
        defer disk.close();
        try std.testing.expectEqual(@as(usize, 1), records.len);
        try disk.append(.{ .ref = .{ .name = "main", .id = b } });
    }
    try std.testing.expectEqualSlices(u8, full, try tmp.dir.readFileAlloc(io, "log", arena, .unlimited));

    const bad = try arena.dupe(u8, full);
    bad[header_len + 3] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = bad });
    try std.testing.expectError(error.CorruptLog, Disk.open(io, tmp.dir, arena));
}
