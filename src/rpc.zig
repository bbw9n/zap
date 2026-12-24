//! The server over a Unix socket, and `Daemon`, a cache that speaks the same
//! protocol and can stand in for the server. Each request is one frame holding a method
//! number and its arguments; each response is one frame holding a status byte
//! and either the result or an error name. See `wire.zig` for the encoding.
//!
//! There is no authentication here: whoever can open the socket can write to
//! the repository, so the data directory's permissions are the access control.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Hash = @import("hash.zig").Hash;
const wire = @import("wire.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const CommitRequest = server_mod.CommitRequest;
const LandResult = server_mod.LandResult;
const Changeset = @import("changeset.zig").Changeset;
const Object = @import("store.zig").Object;
const Blobs = @import("persist.zig").Blobs;
const ObjectSource = @import("cache.zig").ObjectSource;

/// Everything a remote client can ask for. The wire format is derived from
/// these signatures, so changing one changes the protocol.
const Handlers = struct {
    pub fn resolve(s: *Server, _: Allocator, ref: []const u8) anyerror!?Hash {
        try s.refresh();
        return s.resolve(ref);
    }
    pub fn rootTree(s: *Server, _: Allocator, rev: Hash) anyerror!?Hash {
        return s.rootTree(rev);
    }
    pub fn fileBlob(s: *Server, _: Allocator, rev: Hash, path: []const u8) anyerror!?Hash {
        return s.fileBlob(rev, path);
    }
    pub fn getObject(s: *Server, _: Allocator, h: Hash) anyerror!?Object {
        return s.store.get(h);
    }
    /// File lengths, so a directory can be listed without fetching its files.
    pub fn sizes(s: *Server, arena: Allocator, hashes: []const Hash) anyerror![]const u64 {
        const out = try arena.alloc(u64, hashes.len);
        if (s.disk == null or s.disk.?.bucket == null) {
            for (hashes, out) |h, *n| n.* = (try s.store.size(h)) orelse return error.MissingBlob;
            return out;
        }
        // Each one may be a request to the bucket.
        const Job = struct {
            fn run(srv: *Server, h: Hash, n: *u64, failed: *std.atomic.Value(bool)) Io.Cancelable!void {
                n.* = (srv.store.size(h) catch null) orelse return failed.store(true, .monotonic);
            }
        };
        const io = s.disk.?.io;
        var failed: std.atomic.Value(bool) = .init(false);
        var at: usize = 0;
        while (at < hashes.len) {
            const end = @min(at + 32, hashes.len);
            var group: Io.Group = .init;
            for (hashes[at..end], out[at..end]) |h, *n| group.async(io, Job.run, .{ s, h, n, &failed });
            try group.await(io);
            at = end;
        }
        return if (failed.load(.monotonic)) error.MissingBlob else out;
    }
    pub fn putBlob(s: *Server, _: Allocator, bytes: []const u8) anyerror!Hash {
        return s.putBlob(bytes);
    }
    pub fn createChangeset(s: *Server, _: Allocator, req: CommitRequest) anyerror!Hash {
        return s.createChangeset(req);
    }
    pub fn land(s: *Server, _: Allocator, ref: []const u8, id: Hash) anyerror!LandResult {
        return s.land(ref, id);
    }
    pub fn mergeBase(s: *Server, _: Allocator, a: Hash, b: Hash) anyerror!?Hash {
        return s.mergeBase(a, b);
    }
    pub fn changedSince(s: *Server, arena: Allocator, base: ?Hash, head: Hash) anyerror![][]const u8 {
        return s.changedSince(arena, base, head);
    }
    pub fn log(s: *Server, arena: Allocator, at: Hash, limit: u32) anyerror![]Changeset {
        return s.log(arena, at, limit);
    }
};

const Method = std.meta.DeclEnum(Handlers);

fn Result(comptime m: Method) type {
    const F = @TypeOf(@field(Handlers, @tagName(m)));
    return @typeInfo(@typeInfo(F).@"fn".return_type.?).error_union.payload;
}

/// Accept connections until accepting fails for good, each on its own thread.
/// `session` starts as a copy of `template`; it needs `respond` and `deinit`.
// ponytail: a thread per connection, unbounded; fine while clients are local.
pub fn serve(io: Io, gpa: Allocator, listener: *Io.net.Server, template: anytype) noreturn {
    while (true) {
        const stream = listener.accept(io) catch |err| {
            std.log.err("accept: {s}", .{@errorName(err)});
            io.sleep(.fromMilliseconds(100), .awake) catch {};
            continue;
        };
        const thread = std.Thread.spawn(.{}, serveConnection, .{ io, gpa, template, stream }) catch |err| {
            std.log.err("connection dropped: {s}", .{@errorName(err)});
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

/// Answer requests on one connection until the other side closes it.
pub fn serveConnection(io: Io, gpa: Allocator, template: anytype, stream: Io.net.Stream) void {
    defer stream.close(io);
    var session = template;
    defer session.deinit();
    var rbuf: [16 << 10]u8 = undefined;
    var wbuf: [16 << 10]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    while (true) {
        _ = arena_state.reset(.{ .retain_with_limit = 1 << 20 });
        const arena = arena_state.allocator();
        const request = wire.readFrame(&reader.interface, arena) catch return;
        const response = session.respond(arena, request) catch |err|
            failure(arena, err) catch return;
        wire.writeFrame(&writer.interface, response) catch return;
    }
}

pub const ServerSession = struct {
    server: *Server,

    pub fn deinit(_: *ServerSession) void {}

    pub fn respond(self: *ServerSession, arena: Allocator, request: []const u8) ![]const u8 {
        return answer(self.server, arena, request) catch |err| switch (err) {
            // Another server may have written it; catch up and look again.
            error.UnknownChangeset, error.UnknownParent => {
                try self.server.refresh();
                return answer(self.server, arena, request);
            },
            else => err,
        };
    }
};

fn answer(server: *Server, arena: Allocator, request: []const u8) ![]const u8 {
    var in = request;
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte(1);
    switch (try wire.decode(Method, &in, arena)) {
        inline else => |m| {
            const f = @field(Handlers, @tagName(m));
            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
            args[0] = server;
            args[1] = arena;
            inline for (2..args.len) |i| args[i] = try wire.decode(@TypeOf(args[i]), &in, arena);
            try wire.encode(&out.writer, try @call(.auto, f, args));
        },
    }
    if (out.written().len > wire.max_frame) return error.MessageTooLarge;
    return out.written();
}

fn failure(arena: Allocator, err: anyerror) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte(0);
    try wire.encode(&out.writer, @as([]const u8, @errorName(err)));
    return out.written();
}

/// A cache on this machine. Objects are answered from its directory once it has
/// them; every other request goes to the one upstream it was built with, which
/// may be another daemon. Clients can't tell it from the server.
pub const Daemon = struct {
    io: Io,
    gpa: Allocator,
    /// The upstream's socket.
    upstream: []const u8,
    // ponytail: grows forever; it's safe to delete files from the directory at any time.
    blobs: Blobs,
    link: ?*Remote = null,

    pub fn deinit(self: *Daemon) void {
        if (self.link) |r| r.destroy();
    }

    pub fn respond(self: *Daemon, arena: Allocator, request: []const u8) ![]const u8 {
        var in = request;
        const method = try wire.decode(Method, &in, arena);
        if (method == .getObject) {
            const h = try wire.decode(Hash, &in, arena);
            if (try self.blobs.get(arena, h)) |obj| return success(arena, @as(?Object, obj));
            const response = try self.forward(arena, request);
            var body = response;
            if (try wire.decode(bool, &body, arena)) if (try wire.decode(?Object, &body, arena)) |obj| {
                const hash = @import("hash.zig");
                if (!hash.eql(hash.of(obj.kind, obj.bytes), h)) return error.CorruptObject;
                self.keep(h, obj.bytes);
            };
            return response;
        }
        const response = try self.forward(arena, request);
        if (method == .putBlob and response.len == 33 and response[0] == 1) {
            const bytes = try wire.decode([]const u8, &in, arena);
            const h = @import("hash.zig").of(.blob, bytes);
            if (std.mem.eql(u8, &h, response[1..])) self.keep(h, bytes);
        }
        return response;
    }

    /// A cache that can't be written to is slow, not broken.
    fn keep(self: *Daemon, h: Hash, bytes: []const u8) void {
        self.blobs.put(h, bytes) catch |err| std.log.warn("cache: {s}", .{@errorName(err)});
    }

    /// Never sent twice: the first copy may have been carried out.
    fn forward(self: *Daemon, arena: Allocator, request: []const u8) ![]const u8 {
        const link = self.link orelse blk: {
            self.link = Remote.connect(self.gpa, self.io, self.upstream) catch return error.UpstreamUnreachable;
            break :blk self.link.?;
        };
        return link.exchange(arena, request) catch {
            link.destroy();
            self.link = null;
            return error.UpstreamUnreachable;
        };
    }
};

fn success(arena: Allocator, v: anytype) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte(1);
    try wire.encode(&out.writer, v);
    return out.written();
}

/// A connection to a server in another process. Has the same methods as
/// `Server`, so `ClientOf(Remote)` works like the in-process client.
/// Not thread-safe. Results live until `destroy`.
pub const Remote = struct {
    io: Io,
    arena_state: std.heap.ArenaAllocator,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    rbuf: [16 << 10]u8 = undefined,
    wbuf: [16 << 10]u8 = undefined,
    /// The server's error name, set when a call returns `error.ServerError`.
    message: []const u8 = "",

    pub fn connect(gpa: Allocator, io: Io, path: []const u8) !*Remote {
        const address = try socketAddress(path);
        const self = try gpa.create(Remote);
        errdefer gpa.destroy(self);
        const stream = try address.connect(io);
        self.* = .{
            .io = io,
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .stream = stream,
            .reader = undefined,
            .writer = undefined,
        };
        self.reader = stream.reader(io, &self.rbuf);
        self.writer = stream.writer(io, &self.wbuf);
        return self;
    }

    pub fn destroy(self: *Remote) void {
        const gpa = self.arena_state.child_allocator;
        self.stream.close(self.io);
        self.arena_state.deinit();
        gpa.destroy(self);
    }

    /// Free the results so far.
    pub fn reset(self: *Remote) void {
        _ = self.arena_state.reset(.{ .retain_with_limit = 1 << 20 });
        self.message = "";
    }

    fn exchange(self: *Remote, arena: Allocator, request: []const u8) ![]const u8 {
        try wire.writeFrame(&self.writer.interface, request);
        return wire.readFrame(&self.reader.interface, arena);
    }

    fn call(self: *Remote, comptime m: Method, args: anytype) !Result(m) {
        const arena = self.arena_state.allocator();
        const Args = std.meta.ArgsTuple(@TypeOf(@field(Handlers, @tagName(m))));
        var out: Io.Writer.Allocating = .init(arena);
        defer out.deinit();
        try wire.encode(&out.writer, m);
        inline for (args, 2..) |arg, i| try wire.encode(&out.writer, @as(@FieldType(Args, std.fmt.comptimePrint("{d}", .{i})), arg));
        var in = try self.exchange(arena, out.written());
        if (!try wire.decode(bool, &in, arena)) {
            self.message = try wire.decode([]const u8, &in, arena);
            return error.ServerError;
        }
        return wire.decode(Result(m), &in, arena);
    }

    pub fn resolve(self: *Remote, ref: []const u8) !?Hash {
        return self.call(.resolve, .{ref});
    }
    pub fn rootTree(self: *Remote, rev: Hash) !?Hash {
        return self.call(.rootTree, .{rev});
    }
    pub fn fileBlob(self: *Remote, rev: Hash, path: []const u8) !?Hash {
        return self.call(.fileBlob, .{ rev, path });
    }
    pub fn sizes(self: *Remote, hashes: []const Hash) ![]const u64 {
        return self.call(.sizes, .{hashes});
    }
    pub fn putBlob(self: *Remote, bytes: []const u8) !Hash {
        return self.call(.putBlob, .{bytes});
    }
    pub fn createChangeset(self: *Remote, req: CommitRequest) !Hash {
        return self.call(.createChangeset, .{req});
    }
    pub fn land(self: *Remote, ref: []const u8, id: Hash) !LandResult {
        return self.call(.land, .{ ref, id });
    }
    pub fn mergeBase(self: *Remote, a: Hash, b: Hash) !?Hash {
        return self.call(.mergeBase, .{ a, b });
    }
    pub fn changedSince(self: *Remote, _: Allocator, base: ?Hash, head: Hash) ![][]const u8 {
        return self.call(.changedSince, .{ base, head });
    }
    pub fn log(self: *Remote, at: Hash, limit: u32) ![]Changeset {
        return self.call(.log, .{ at, limit });
    }

    /// The content lane, over the same connection.
    pub fn source(self: *Remote) ObjectSource {
        return .{ .ptr = self, .getFn = getImpl };
    }

    fn getImpl(ptr: *anyopaque, h: Hash) anyerror!?Object {
        const self: *Remote = @ptrCast(@alignCast(ptr));
        const obj = (try self.call(.getObject, .{h})) orelse return null;
        const hash = @import("hash.zig");
        if (!hash.eql(hash.of(obj.kind, obj.bytes), h)) return error.CorruptObject;
        return obj;
    }
};

/// Unix socket paths are short by definition: 104 bytes on macOS, 108 on Linux, with the terminator.
pub fn socketAddress(path: []const u8) !Io.net.UnixAddress {
    if (path.len >= 104) return error.SocketPathTooLong;
    return .init(path);
}

test "garbage requests get an error, not a crash" {
    const s = try Server.create(std.testing.allocator);
    defer s.destroy();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.Malformed, answer(s, arena, ""));
    try std.testing.expectError(error.Malformed, answer(s, arena, "\xff"));
    const unknown: [32]u8 = @splat(7);
    inline for (comptime std.enums.values(Method)) |m| {
        // An unknown hash for every argument, then the same cut short.
        const req = [_]u8{@backingInt(m)} ++ unknown ++ unknown ++ unknown;
        if (answer(s, arena, &req)) |_| {} else |_| {}
        try std.testing.expectError(error.Malformed, answer(s, arena, req[0..1]));
    }
}

/// A server on a socket for tests in other files. Connections must be closed before `stop`.
pub const TestServer = struct {
    listener: Io.net.Server,
    address: Io.net.UnixAddress,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    pub fn start(self: *TestServer, path: []const u8, session: anytype) !void {
        const address = try socketAddress(path);
        self.* = .{ .listener = try address.listen(std.testing.io, .{}), .address = address };
        self.thread = try std.Thread.spawn(.{}, run(@TypeOf(session)), .{ self, session });
    }

    pub fn stop(self: *TestServer) void {
        self.stopping.store(true, .release);
        if (self.address.connect(std.testing.io)) |c| c.close(std.testing.io) else |_| {}
        self.thread.join();
        self.listener.deinit(std.testing.io);
    }

    fn run(comptime Session: type) fn (*TestServer, Session) void {
        return struct {
            fn f(self: *TestServer, session: Session) void {
                var threads: std.ArrayList(std.Thread) = .empty;
                defer threads.deinit(std.testing.allocator);
                while (self.listener.accept(std.testing.io)) |stream| {
                    if (self.stopping.load(.acquire)) {
                        stream.close(std.testing.io);
                        break;
                    }
                    const t = std.Thread.spawn(.{}, serveConnection, .{ std.testing.io, std.testing.allocator, session, stream }) catch unreachable;
                    threads.append(std.testing.allocator, t) catch unreachable;
                } else |_| {}
                for (threads.items) |t| t.join();
            }
        }.f;
    }
};

test "a daemon answers from its cache and passes everything else on" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.createDirPathOpen(io, "objects", .{});
    defer dir.close(io);
    var up_buf: [64]u8 = undefined;
    var down_buf: [64]u8 = undefined;
    const up = try std.fmt.bufPrint(&up_buf, ".zig-cache/tmp/{s}/u", .{&tmp.sub_path});
    const down = try std.fmt.bufPrint(&down_buf, ".zig-cache/tmp/{s}/d", .{&tmp.sub_path});

    const s = try Server.create(gpa);
    defer s.destroy();
    var server: TestServer = undefined;
    try server.start(up, ServerSession{ .server = s });
    var daemon: TestServer = undefined;
    try daemon.start(down, Daemon{ .io = io, .gpa = gpa, .upstream = up, .blobs = .{ .io = io, .dir = dir, .durable = false } });

    const r = try Remote.connect(gpa, io, down);
    const b = try s.putBlob("text\n");
    const id = try r.createChangeset(.{ .parent = null, .author = "a", .message = "m", .changes = &.{.{ .path = "f", .op = .add, .blob = b }} });
    _ = (try r.land("main", id)).landed;
    const root = (try r.rootTree(id)).?;
    const before = s.stats().storage_reads;
    for (0..3) |_| {
        try std.testing.expectEqualStrings("text\n", (try r.source().get(b)).?.bytes);
        try std.testing.expectEqual(.tree, (try r.source().get(root)).?.kind);
    }
    try std.testing.expectEqual(before + 2, s.stats().storage_reads);
    try std.testing.expectEqualSlices(u64, &.{5}, try r.sizes(&.{b}));

    // A damaged copy is thrown away and fetched again.
    const name = @import("hash.zig").hex(b);
    try dir.writeFile(io, .{ .sub_path = &name, .data = "tex" });
    try std.testing.expectEqualStrings("text\n", (try r.source().get(b)).?.bytes);
    try std.testing.expectError(error.ServerError, r.rootTree(@splat(7)));
    try std.testing.expectEqualStrings("UnknownChangeset", r.message);
    r.destroy();
    daemon.stop();
    server.stop();
}
