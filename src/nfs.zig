//! A `View` over NFS version 3 (RFC 1813), because macOS and Linux can both
//! mount that without extra software. It only serves this machine.
//!
//! Any local user can connect to a TCP port, so access is by secret: the path
//! to mount contains a random token that works once, and every file handle
//! contains another one. Requests must also come from our own user or root.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Mutex = @import("sync.zig").Mutex;
const mount = @import("mount.zig");
const View = mount.View;
const Attr = mount.Attr;

const max_io = 1 << 20;
const handle_len = 24;

const Proc = enum(u32) {
    null = 0,
    getattr = 1,
    setattr = 2,
    lookup = 3,
    access = 4,
    readlink = 5,
    read = 6,
    write = 7,
    create = 8,
    mkdir = 9,
    symlink = 10,
    mknod = 11,
    remove = 12,
    rmdir = 13,
    rename = 14,
    link = 15,
    readdir = 16,
    readdirplus = 17,
    fsstat = 18,
    fsinfo = 19,
    pathconf = 20,
    commit = 21,

    /// Every failure reply still carries its optional attributes, all absent here.
    fn failureWords(p: Proc) usize {
        return switch (p) {
            .null, .getattr => 0,
            .setattr, .write, .create, .mkdir, .symlink, .mknod, .remove, .rmdir, .commit => 2,
            .rename => 4,
            .link => 3,
            else => 1,
        };
    }
};

fn statusOf(err: anyerror) u32 {
    return switch (err) {
        error.PermissionDenied => 1,
        error.FileNotFound => 2,
        error.AccessDenied, error.SymLinkLoop => 13,
        error.PathAlreadyExists => 17,
        error.CrossDevice => 18,
        error.NotDir => 20,
        error.IsDir => 21,
        error.InvalidPath, error.BadPathName => 22,
        error.FileTooBig => 27,
        error.NoSpaceLeft => 28,
        error.ReadOnlyFileSystem => 30,
        error.NameTooLong => 63,
        error.DirNotEmpty => 66,
        error.DiskQuota => 69,
        error.StaleHandle => 70,
        error.BadHandle => 10001,
        error.NotSupported => 10004,
        else => blk: {
            std.log.warn("mount: {s}", .{@errorName(err)});
            break :blk 5;
        },
    };
}

/// XDR: big-endian words, with variable data padded to four bytes.
const In = struct {
    buf: []const u8,

    fn take(in: *In, n: usize) ![]const u8 {
        if (n > in.buf.len) return error.Garbage;
        defer in.buf = in.buf[n..];
        return in.buf[0..n];
    }
    fn int(in: *In, comptime T: type) !T {
        return std.mem.readInt(T, (try in.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
    fn boolean(in: *In) !bool {
        return try in.int(u32) != 0;
    }
    fn bytes(in: *In) ![]const u8 {
        const n = try in.int(u32);
        const out = try in.take(n);
        _ = try in.take((4 - n % 4) % 4);
        return out;
    }
    fn time(in: *In) !Io.Timestamp {
        const s: i96 = try in.int(u32);
        return .{ .nanoseconds = s * std.time.ns_per_s + try in.int(u32) };
    }
    fn changes(in: *In, self: *Server) !View.Changes {
        var c: View.Changes = .{};
        if (try in.boolean()) c.mode = try in.int(u32);
        // Everything belongs to whoever runs the mount.
        const foreign_user = try in.boolean() and try in.int(u32) != self.uid;
        if (try in.boolean()) _ = try in.int(u32);
        if (try in.boolean()) c.size = try in.int(u64);
        inline for (.{ "atime", "mtime" }) |name| @field(c, name) = switch (try in.int(u32)) {
            0 => .unchanged,
            1 => .now,
            2 => .{ .new = try in.time() },
            else => return error.Garbage,
        };
        return if (foreign_user) error.PermissionDenied else c;
    }
};

const Out = struct {
    w: *Io.Writer,

    fn int(out: Out, comptime T: type, v: T) !void {
        try out.w.writeInt(T, v, .big);
    }
    fn words(out: Out, vs: []const u32) !void {
        for (vs) |v| try out.int(u32, v);
    }
    fn bytes(out: Out, b: []const u8) !void {
        try out.int(u32, @intCast(b.len));
        try out.w.writeAll(b);
        try out.w.splatByteAll(0, (4 - b.len % 4) % 4);
    }
    fn time(out: Out, t: Io.Timestamp) !void {
        try out.int(u32, std.math.lossyCast(u32, @divFloor(t.nanoseconds, std.time.ns_per_s)));
        try out.int(u32, @intCast(@mod(t.nanoseconds, std.time.ns_per_s)));
    }
    fn attr(out: Out, self: *Server, a: Attr) !void {
        try out.words(&.{
            switch (a.kind) {
                .file => 1,
                .directory => 2,
                .symlink => 5,
            },
            a.mode,
            if (a.kind == .directory) 2 else 1,
            self.uid,
            self.gid,
        });
        try out.int(u64, a.size);
        try out.int(u64, std.mem.alignForward(u64, a.size, 4096));
        try out.words(&.{ 0, 0 });
        try out.int(u64, 0x7a6170);
        try out.int(u64, a.id);
        try out.time(a.mtime);
        try out.time(a.mtime);
        try out.time(a.ctime);
    }
    /// Attributes after the operation, if the path still exists.
    fn after(out: Out, self: *Server, path: []const u8) !void {
        const a = self.view.attr(path) catch return out.int(u32, 0);
        try out.int(u32, 1);
        try out.attr(self, a);
    }
    fn change(out: Out, self: *Server, path: []const u8) !void {
        try out.int(u32, 0);
        try out.after(self, path);
    }
    fn handle(out: Out, self: *Server, id: u64) !void {
        try out.int(u32, handle_len);
        try out.w.writeAll(&self.secret);
        try out.int(u64, id);
    }
};

pub const Server = struct {
    view: *View,
    uid: u32,
    gid: u32,
    secret: [16]u8,
    token: [32]u8,
    /// The token works for one mount, since others can read it from the mount command.
    token_used: std.atomic.Value(bool) = .init(false),
    connections: std.atomic.Value(u32) = .init(0),
    /// Exclusive creates by file id, so that a repeated request isn't an error.
    created: std.AutoHashMapUnmanaged(u64, [8]u8) = .empty,

    pub fn init(view: *View) !Server {
        var random: [32]u8 = undefined;
        try view.io.randomSecure(&random);
        return .{
            .view = view,
            .uid = std.posix.system.getuid(),
            .gid = std.posix.system.getgid(),
            .secret = random[0..16].*,
            .token = std.fmt.bytesToHex(random[16..32], .lower),
        };
    }

    pub fn deinit(self: *Server) void {
        self.created.deinit(self.view.gpa);
    }

    fn acceptLoop(self: *Server, listener: *Io.net.Server) void {
        const io = self.view.io;
        while (true) {
            const stream = listener.accept(io) catch {
                io.sleep(.fromMilliseconds(100), .awake) catch {};
                continue;
            };
            _ = self.connections.fetchAdd(1, .monotonic);
            const t = std.Thread.spawn(.{}, serveConnection, .{ self, stream }) catch {
                _ = self.connections.fetchSub(1, .monotonic);
                stream.close(io);
                continue;
            };
            t.detach();
        }
    }

    fn serveConnection(self: *Server, stream: Io.net.Stream) void {
        const io = self.view.io;
        defer _ = self.connections.fetchSub(1, .monotonic);
        defer stream.close(io);
        var rbuf: [64 << 10]u8 = undefined;
        var wbuf: [64 << 10]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        var request: Io.Writer.Allocating = .init(self.view.gpa);
        defer request.deinit();
        var reply: Io.Writer.Allocating = .init(self.view.gpa);
        defer reply.deinit();
        while (true) {
            // A message is one or more fragments, each with a length word whose top bit marks the last.
            request.clearRetainingCapacity();
            while (true) {
                const head = std.mem.readInt(u32, reader.interface.takeArray(4) catch return, .big);
                const len = head & 0x7fff_ffff;
                if (request.written().len + len > max_io + 4096) return;
                reader.interface.streamExact(&request.writer, len) catch return;
                if (head >> 31 == 1) break;
            }
            reply.clearRetainingCapacity();
            self.answer(request.written(), &reply) catch return; // Not something we can reply to.
            writer.interface.writeInt(u32, @as(u32, @intCast(reply.written().len)) | 1 << 31, .big) catch return;
            writer.interface.writeAll(reply.written()) catch return;
            writer.interface.flush() catch return;
        }
    }

    fn answer(self: *Server, request: []const u8, reply: *Io.Writer.Allocating) !void {
        var in: In = .{ .buf = request };
        const out: Out = .{ .w = &reply.writer };
        const xid = try in.int(u32);
        if (try in.int(u32) != 0 or try in.int(u32) != 2) return error.Garbage;
        const program = try in.int(u32);
        const version = try in.int(u32);
        const proc = try in.int(u32);
        const flavor = try in.int(u32);
        var cred: In = .{ .buf = try in.bytes() };
        _ = try in.int(u32);
        _ = try in.bytes();

        var trusted = false;
        if (flavor == 1) {
            _ = try cred.int(u32);
            _ = try cred.bytes();
            const uid = try cred.int(u32);
            trusted = uid == self.uid or uid == 0;
        }

        try out.words(&.{ xid, 1, 0, 0, 0 });
        if (program != 100003 and program != 100005) return out.int(u32, 1);
        if (version != 3) return out.words(&.{ 2, 3, 3 });
        const body = reply.written().len;
        try out.int(u32, 0);
        const result = if (program == 100005)
            self.mountProc(proc, &in, out, trusted)
        else if (std.enums.fromInt(Proc, proc)) |p|
            self.nfsProc(p, &in, reply, trusted)
        else
            error.NoSuchProc;
        result catch |err| {
            reply.shrinkRetainingCapacity(body);
            try out.int(u32, switch (err) {
                error.NoSuchProc => 3,
                error.Garbage => 4,
                else => return err,
            });
        };
    }

    fn mountProc(self: *Server, proc: u32, in: *In, out: Out, trusted: bool) !void {
        switch (proc) {
            0, 3, 4 => {}, // Null and unmount: the connection closing is what counts.
            1 => {
                const path = std.mem.trimStart(u8, try in.bytes(), "/");
                const right = path.len == self.token.len and std.crypto.timing_safe.eql([32]u8, path[0..32].*, self.token);
                if (!trusted or !right or self.token_used.swap(true, .acq_rel)) return out.int(u32, 13);
                try out.int(u32, 0);
                try out.handle(self, mount.root_id);
                try out.words(&.{ 1, 1 });
            },
            2, 5 => try out.int(u32, 0),
            else => return error.NoSuchProc,
        }
    }

    fn nfsProc(self: *Server, proc: Proc, in: *In, reply: *Io.Writer.Allocating, trusted: bool) !void {
        if (proc == .null) return;
        const start = reply.written().len;
        const out: Out = .{ .w = &reply.writer };
        const result = if (trusted or proc == .fsinfo or proc == .pathconf) self.run(proc, in, out) else error.AccessDenied;
        result catch |err| {
            if (err == error.Garbage or err == error.WriteFailed) return err;
            reply.shrinkRetainingCapacity(start);
            try out.int(u32, statusOf(err));
            for (0..proc.failureWords()) |_| try out.int(u32, 0);
        };
    }

    fn handle(self: *Server, in: *In) ![]const u8 {
        const h = try in.bytes();
        if (h.len != handle_len) return error.BadHandle;
        if (!std.crypto.timing_safe.eql([16]u8, h[0..16].*, self.secret)) return error.BadHandle;
        return self.view.pathOf(std.mem.readInt(u64, h[16..24], .big));
    }

    fn run(self: *Server, proc: Proc, in: *In, out: Out) anyerror!void {
        const v = self.view;
        try v.begin();
        defer v.end();
        const path = try self.handle(in);
        switch (proc) {
            .null => unreachable,
            .getattr => {
                const a = try v.attr(path);
                try out.int(u32, 0);
                try out.attr(self, a);
            },
            .setattr => {
                const c = try in.changes(self);
                if (try in.boolean()) {
                    // Only if nobody changed it in the meantime.
                    const seen = try in.time();
                    if ((try v.attr(path)).ctime.nanoseconds != seen.nanoseconds) {
                        try out.words(&.{ 10002, 0, 0 });
                        return;
                    }
                }
                try v.setAttr(path, c);
                try out.int(u32, 0);
                try out.change(self, path);
            },
            .lookup => {
                const name = try in.bytes();
                const a = if (std.mem.eql(u8, name, "."))
                    try v.attr(path)
                else if (std.mem.eql(u8, name, ".."))
                    try v.attr(std.fs.path.dirname(path) orelse "")
                else
                    try v.lookup(path, name);
                try out.int(u32, 0);
                try out.handle(self, a.id);
                try out.int(u32, 1);
                try out.attr(self, a);
                try out.after(self, path);
            },
            .access => {
                const wanted = try in.int(u32);
                const a = try v.attr(path);
                var allowed: u32 = 0;
                if (a.mode & 0o400 != 0) allowed |= 0x01;
                if (a.mode & 0o200 != 0) allowed |= 0x04 | 0x08 | 0x10;
                if (a.mode & 0o100 != 0) allowed |= if (a.kind == .directory) 0x02 else 0x20;
                try out.int(u32, 0);
                try out.after(self, path);
                try out.int(u32, wanted & allowed);
            },
            .readlink => {
                const target = try v.readLink(path);
                try out.int(u32, 0);
                try out.after(self, path);
                try out.bytes(target);
            },
            .read => {
                const offset = try in.int(u64);
                const buf = try v.scratch.allocator().alloc(u8, @min(try in.int(u32), max_io));
                const n = try v.read(path, offset, buf);
                const a = try v.attr(path);
                try out.words(&.{ 0, 1 });
                try out.attr(self, a);
                try out.words(&.{ @intCast(n), @intFromBool(offset + n >= a.size) });
                try out.bytes(buf[0..n]);
            },
            .write => {
                const offset = try in.int(u64);
                _ = try in.int(u32);
                const stable = try in.int(u32) != 0;
                const bytes = try in.bytes();
                try v.write(path, offset, bytes, stable);
                try out.int(u32, 0);
                try out.change(self, path);
                try out.words(&.{ @intCast(bytes.len), if (stable) 2 else 0 });
                try out.w.writeAll(self.verifier());
            },
            .create => {
                const target = try v.child(path, try in.bytes());
                switch (try in.int(u32)) {
                    0, 1 => |how| {
                        const c = try in.changes(self);
                        v.createFile(target, 0o600) catch |err| if (how == 1 or err != error.PathAlreadyExists) return err;
                        try v.setAttr(target, c);
                    },
                    2 => {
                        const verf = (try in.take(8))[0..8].*;
                        if (v.createFile(target, 0o600)) {
                            try self.created.put(v.gpa, (try v.attr(target)).id, verf);
                        } else |err| {
                            if (err != error.PathAlreadyExists) return err;
                            const before = self.created.get((try v.attr(target)).id) orelse return err;
                            if (!std.mem.eql(u8, &before, &verf)) return err;
                        }
                    },
                    else => return error.Garbage,
                }
                try self.made(out, path, target);
            },
            .mkdir => {
                const target = try v.child(path, try in.bytes());
                const c = try in.changes(self);
                try v.makeDir(target, 0o700);
                try v.setAttr(target, c);
                try self.made(out, path, target);
            },
            .symlink => {
                const target = try v.child(path, try in.bytes());
                _ = try in.changes(self);
                try v.makeSymlink(target, try in.bytes());
                try self.made(out, path, target);
            },
            .mknod, .link => return error.NotSupported,
            .remove, .rmdir => {
                const target = try v.child(path, try in.bytes());
                if (proc == .remove) {
                    if (v.attr(target)) |a| _ = self.created.remove(a.id) else |_| {}
                    try v.remove(target);
                } else try v.removeDir(target);
                try out.int(u32, 0);
                try out.change(self, path);
            },
            .rename => {
                const from = try v.child(path, try in.bytes());
                const to_dir = try self.handle(in);
                const to = try v.child(to_dir, try in.bytes());
                try v.rename(from, to);
                try out.int(u32, 0);
                try out.change(self, path);
                try out.change(self, to_dir);
            },
            .readdir, .readdirplus => try self.list(proc == .readdirplus, path, in, out),
            .fsstat => {
                try out.int(u32, 0);
                try out.after(self, path);
                // The backing directory's disk has the real limit; it answers writes with "no space".
                for (0..6) |_| try out.int(u64, 1 << 40);
                try out.int(u32, 0);
            },
            .fsinfo => {
                try out.int(u32, 0);
                try out.after(self, path);
                try out.words(&.{ max_io, max_io, 4096, max_io, max_io, 4096, 64 << 10 });
                try out.int(u64, std.math.maxInt(i64));
                try out.words(&.{ 0, 1, 0x1a }); // Nanosecond times; symlinks, uniform, times can be set.
            },
            .pathconf => {
                try out.int(u32, 0);
                try out.after(self, path);
                try out.words(&.{ 1, 255, 1, 1, 0, 1 });
            },
            .commit => {
                try v.commit(path);
                try out.int(u32, 0);
                try out.change(self, path);
                try out.w.writeAll(self.verifier());
            },
        }
    }

    /// Different after a restart, so clients send again what they hadn't committed.
    fn verifier(self: *Server) []const u8 {
        return self.token[0..8];
    }

    fn made(self: *Server, out: Out, dir: []const u8, path: []const u8) !void {
        const a = try self.view.attr(path);
        try out.words(&.{ 0, 1 });
        try out.handle(self, a.id);
        try out.int(u32, 1);
        try out.attr(self, a);
        try out.change(self, dir);
    }

    fn list(self: *Server, plus: bool, path: []const u8, in: *In, out: Out) !void {
        const v = self.view;
        const cookie = try in.int(u64);
        _ = try in.take(8);
        if (plus) _ = try in.int(u32);
        const limit = @min(try in.int(u32), max_io);
        const self_id = (try v.attr(path)).id;
        const parent_id = (try v.attr(std.fs.path.dirname(path) orelse "")).id;
        const names = try v.readDir(path, cookie == 0);

        try out.int(u32, 0);
        try out.after(self, path);
        try out.w.splatByteAll(0, 8);
        // A cookie is the id of the last entry sent, and ids only go up.
        const dots = [_]mount.Named{ .{ .id = self_id, .name = "." }, .{ .id = parent_id, .name = ".." } };
        var used: usize = 128; // What comes before and after the entries.
        for (0..dots.len + names.len) |i| {
            const e = if (i < dots.len) dots[i] else names[i - dots.len];
            const mark: u64 = if (i < dots.len) i + 1 else e.id;
            if (mark <= cookie) continue;
            used += 32 + e.name.len + @as(usize, if (plus) 8 + 84 + 8 + handle_len else 0);
            if (used > limit) return out.words(&.{ 0, 0 });
            try out.int(u32, 1);
            try out.int(u64, e.id);
            try out.bytes(e.name);
            try out.int(u64, mark);
            if (!plus) continue;
            const child = if (i < dots.len) null else try v.child(path, e.name);
            const a = if (child) |c| v.attr(c) catch null else null;
            if (a) |x| {
                try out.int(u32, 1);
                try out.attr(self, x);
                try out.int(u32, 1);
                try out.handle(self, x.id);
            } else try out.words(&.{ 0, 0 });
        }
        try out.words(&.{ 0, 1 });
    }
};

var stop_requested: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

/// Mount `view` on the directory `target` and serve it until it is unmounted
/// or the process is told to stop. `ready` is called once it is mounted.
pub fn mountAndServe(view: *View, target: []const u8, out: *Io.Writer) !void {
    const io = view.io;
    var server = try Server.init(view);
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{});
    const port = listener.socket.address.getPort();
    const covered = (try Io.Dir.cwd().statFile(io, target, .{})).inode;
    (try std.Thread.spawn(.{}, Server.acceptLoop, .{ &server, &listener })).detach();

    var options_buf: [512]u8 = undefined;
    var source_buf: [64]u8 = undefined;
    // `hard`: a slow answer must delay programs, not fail their writes.
    // `actimeo=0` makes the kernel ask before using cached attributes, so files
    // that a `zap` command replaced are noticed at once.
    const options = try std.fmt.bufPrint(&options_buf, "vers=3,port={d},mountport={d},hard,actimeo=0,nosuid,nodev,{s}", .{
        port, port,
        switch (builtin.os.tag) {
            .linux => "proto=tcp,mountproto=tcp,nolock,lookupcache=none",
            else => "tcp,deadtimeout=60,locallocks,nonegnamecache,nobrowse",
        },
    });
    const source = try std.fmt.bufPrint(&source_buf, "127.0.0.1:/{s}", .{&server.token});
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |sig| std.posix.sigaction(sig, &.{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    }, null);
    if (!try succeeds(io, &.{ "mount", "-t", "nfs", "-o", options, source, target })) return error.MountFailed;
    try out.print("mounted on {s}; press Ctrl-C or run `umount` to stop\n", .{target});
    try out.flush();

    while (true) {
        try io.sleep(.fromMilliseconds(200), .awake);
        if (stop_requested.swap(false, .acq_rel) and !try succeeds(io, &.{ "umount", target })) {
            std.log.warn("still in use, so still mounted; close what is using it and stop again", .{});
        }
        // Asking the mount for its own attributes would keep the connection open for no reason.
        if (server.connections.load(.monotonic) > 0) continue;
        const st = Io.Dir.cwd().statFile(io, target, .{}) catch continue;
        if (st.inode == covered) return;
    }
}

fn succeeds(io: Io, argv: []const []const u8) !bool {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore });
    return switch (try child.wait(io)) {
        .exited => |code| code == 0,
        else => false,
    };
}

test "handles can't be guessed and bad requests don't crash" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    const rpc = @import("rpc.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var sock_buf: [64]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sock_buf, ".zig-cache/tmp/{s}/s", .{&tmp.sub_path});
    const s = try @import("server.zig").Server.create(gpa);
    defer s.destroy();
    var up: rpc.TestServer = undefined;
    try up.start(sock, rpc.ServerSession{ .server = s });
    defer up.stop();
    const d = try tmp.dir.createDirPathOpen(io, "w", .{ .open_options = .{ .iterate = true } });
    defer d.close(io);
    (try @import("workspace.zig").Workspace.create(gpa, io, d, "a", sock, &.{}, true)).close();
    const v = try View.open(gpa, io, d, "/w");
    defer v.close();
    var server = try Server.init(v);
    defer server.deinit();

    const Call = struct {
        server: *Server,
        reply: Io.Writer.Allocating,

        /// Returns the first word of the result; the rest is left in `reply`.
        fn send(c: *@This(), uid: u32, program: u32, proc: u32, args: []const u8) !u32 {
            var req: Io.Writer.Allocating = .init(testing.allocator);
            defer req.deinit();
            const o: Out = .{ .w = &req.writer };
            try o.words(&.{ 9, 0, 2, program, 3, proc, 1, 20, 0, 0, uid, 0, 0, 0, 0 });
            try o.w.writeAll(args);
            c.reply.clearRetainingCapacity();
            try c.server.answer(req.written(), &c.reply);
            const r = c.reply.written();
            try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, r[20..24], .big));
            return std.mem.readInt(u32, r[24..28], .big);
        }
    };
    var call: Call = .{ .server = &server, .reply = .init(gpa) };
    defer call.reply.deinit();
    const me = server.uid;

    var path: [36]u8 = undefined;
    std.mem.writeInt(u32, path[0..4], 32, .big);
    path[4..].* = @splat('0');
    try testing.expectEqual(@as(u32, 13), try call.send(me, 100005, 1, &path));
    path[4..].* = server.token;
    try testing.expectEqual(@as(u32, 13), try call.send(me + 1, 100005, 1, &path));
    try testing.expectEqual(@as(u32, 0), try call.send(me, 100005, 1, &path));
    var root: [28]u8 = call.reply.written()[28..56].*;
    try testing.expectEqual(@as(u32, 13), try call.send(me, 100005, 1, &path)); // Only once.

    try testing.expectEqual(@as(u32, 0), try call.send(me, 100003, 1, &root));
    try testing.expectEqual(@as(u32, 13), try call.send(me + 1, 100003, 1, &root));
    root[10] ^= 1;
    try testing.expectEqual(@as(u32, 10001), try call.send(me, 100003, 1, &root));
    root[10] ^= 1;

    // Every procedure, with its arguments cut short everywhere.
    var args: [160]u8 = @splat(0);
    args[0..28].* = root;
    for (0..24) |proc| for (0..args.len / 4) |n| {
        var req: Io.Writer.Allocating = .init(gpa);
        defer req.deinit();
        const o: Out = .{ .w = &req.writer };
        try o.words(&.{ 9, 0, 2, 100003, 3, @intCast(proc), 1, 20, 0, 0, me, 0, 0, 0, 0 });
        try o.w.writeAll(args[0 .. n * 4]);
        call.reply.clearRetainingCapacity();
        try server.answer(req.written(), &call.reply);
    };
}
