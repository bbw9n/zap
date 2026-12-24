//! The `zap` command: a server, a cache, a mount, and a client that works on files.
//!
//! Results go to stdout and everything else to stderr. Exit status: 0 for
//! success, 1 for failure or a conflict, 2 for a command line we can't use.

const std = @import("std");
const Io = std.Io;
const hash = @import("hash.zig");
const Server = @import("server.zig").Server;
const persist = @import("persist.zig");
const S3 = @import("s3.zig").S3;
const rpc = @import("rpc.zig");
const mount = @import("mount.zig");
const nfs = @import("nfs.zig");
const workspace = @import("workspace.zig");
const Workspace = workspace.Workspace;

const Command = enum { serve, daemon, checkout, mount, status, commit, land, sync, resolve, log, completion };

const Info = struct {
    args: []const u8,
    summary: []const u8,
    min: usize = 0,
    max: usize = 0,
    json: bool = false,
    detail: []const u8 = "",
};

fn info(c: Command) Info {
    return switch (c) {
        .serve => .{ .args = "<data-dir> [s3://bucket/prefix]", .min = 1, .max = 2, .summary = "run a server", .detail =
        \\Files and history live in <data-dir>. With a bucket, they live there and
        \\<data-dir> is a local copy; any number of servers can use the same bucket.
        \\An existing <data-dir> is uploaded the first time.
        \\
        \\The bucket must support conditional writes (If-None-Match). It is reached with
        \\AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, and optionally AWS_SESSION_TOKEN,
        \\AWS_REGION and AWS_ENDPOINT_URL.
        \\
        },
        .daemon => .{ .args = "<server> <cache-dir>", .min = 2, .max = 2, .summary = "run a local cache in front of a server", .detail =
        \\Use <cache-dir> wherever a command asks for a <server>, including another
        \\daemon. It's safe to delete anything in <cache-dir>/objects at any time.
        \\
        },
        .checkout => .{ .args = "<server> [dir..]", .min = 1, .max = 1000, .summary = "check out main into the current directory", .detail =
        \\Only the given directories of the repository, if there are any.
        \\
        \\<server> is the data directory of `zap serve`, the cache directory of
        \\`zap daemon`, or a socket, such as one that ssh forwards:
        \\  ssh -N -L /tmp/zap.sock:/srv/zap-data/sock host
        \\
        },
        .mount => .{ .args = "<server> <dir> [dir..]", .min = 2, .max = 1000, .summary = "show main in <dir>, fetching files as they are read", .detail =
        \\Runs until you press Ctrl-C or unmount <dir>. What you change is kept in
        \\<dir>.zap, and mounting again continues from there. The other commands work
        \\inside <dir> as in any checkout. On Linux this needs root and nfs-common.
        \\
        },
        .status => .{ .args = "", .json = true, .summary = "list uncommitted changes", .detail =
        \\A added, M modified, D deleted, C in conflict. Untracked files that match
        \\.zapignore (or .gitignore, if there is no .zapignore) aren't listed.
        \\
        },
        .commit => .{ .args = "<message>", .min = 1, .max = 1, .json = true, .summary = "commit every change listed by status" },
        .land => .{ .args = "", .json = true, .summary = "land your commits on main" },
        .sync => .{ .args = "", .json = true, .summary = "move to the latest main, keeping your work" },
        .resolve => .{ .args = "<path>..", .min = 1, .max = 1000, .summary = "mark conflicts from sync as fixed" },
        .log => .{ .args = "", .json = true, .summary = "show the last 20 changesets" },
        .completion => .{ .args = "bash|zsh|fish", .min = 1, .max = 1, .summary = "print a shell completion script", .detail =
        \\bash: eval "$(zap completion bash)"
        \\zsh:  source <(zap completion zsh)      (after compinit)
        \\fish: zap completion fish | source
        \\
        },
    };
}

const commands = std.enums.values(Command);

fn printUsage(w: *Io.Writer) !void {
    try w.writeAll("usage: zap <command>\n\n");
    for (commands) |c| try w.print("  {t: <11} {s}\n", .{ c, info(c).summary });
    try w.writeAll(
        \\
        \\Run `zap <command> --help` for more. Commands that report something also take
        \\--json. Commits are signed with $ZAP_AUTHOR, or $USER if that isn't set.
        \\
    );
}

fn printHelp(w: *Io.Writer, c: Command) !void {
    const i = info(c);
    try w.print("usage: zap {t}{s}{s}{s}\n\n{s}\n", .{ c, if (i.args.len > 0) " " else "", i.args, if (i.json) " [--json]" else "", i.summary });
    if (i.detail.len > 0) try w.print("\n{s}", .{i.detail});
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];

    if (args.len == 0) {
        var err_buf: [2048]u8 = undefined;
        var stderr = Io.File.stderr().writerStreaming(io, &err_buf);
        try printUsage(&stderr.interface);
        try stderr.interface.flush();
        return 2;
    }
    if (isOneOf(args[0], &.{ "--help", "-h", "help" })) {
        if (args.len > 1) if (std.meta.stringToEnum(Command, args[1])) |c| {
            try printHelp(out, c);
            try out.flush();
            return 0;
        };
        try printUsage(out);
        try out.flush();
        return 0;
    }
    const command = std.meta.stringToEnum(Command, args[0]) orelse {
        std.debug.print("zap: unknown command {s}", .{try printable(arena, args[0])});
        if (closest(args[0])) |c| std.debug.print(" (did you mean {t}?)", .{c});
        std.debug.print("\nRun `zap --help` for the list.\n", .{});
        return 2;
    };

    var json = false;
    var rest: std.ArrayList([:0]const u8) = .empty;
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, a, "--")) {
            try rest.appendSlice(arena, args[i + 1 ..]);
            break;
        }
        if (isOneOf(a, &.{ "--help", "-h" })) {
            try printHelp(out, command);
            try out.flush();
            return 0;
        }
        if (std.mem.eql(u8, a, "--json") and info(command).json) {
            json = true;
        } else if (a.len > 1 and a[0] == '-') {
            std.debug.print("zap {t}: unknown flag {s}; put `--` in front of an argument that starts with a dash\n", .{ command, try printable(arena, a) });
            return 2;
        } else try rest.append(arena, a);
    }
    if (rest.items.len < info(command).min or rest.items.len > info(command).max) {
        std.debug.print("usage: zap {t} {s}\n", .{ command, info(command).args });
        if (command == .commit and rest.items.len > 1) std.debug.print("Put quotes around the message.\n", .{});
        return 2;
    }
    const status = run(init, command, rest.items, json, out) catch |err| blk: {
        std.debug.print("zap: {s}\n", .{describe(err)});
        break :blk 1;
    };
    try out.flush();
    return status;
}

fn isOneOf(s: []const u8, all: []const []const u8) bool {
    for (all) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

/// The command a typo most likely stands for.
fn closest(word: []const u8) ?Command {
    var best: ?Command = null;
    var least: usize = 3; // More edits than this and it's a guess.
    for (commands) |c| {
        const d = distance(word, @tagName(c));
        if (d < least and d < @tagName(c).len / 2 + 1) {
            least = d;
            best = c;
        }
    }
    return best;
}

/// Single-character edits between two words, counting a swap of neighbours as one.
fn distance(a: []const u8, b: []const u8) usize {
    if (a.len > 15 or b.len > 15) return 99;
    var d: [16][16]usize = undefined;
    for (0..a.len + 1) |i| for (0..b.len + 1) |j| {
        if (i == 0 or j == 0) {
            d[i][j] = i + j;
            continue;
        }
        d[i][j] = @min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + @intFromBool(a[i - 1] != b[j - 1]));
        if (i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]) d[i][j] = @min(d[i][j], d[i - 2][j - 2] + 1);
    };
    return d[a.len][b.len];
}

/// Other people choose names and messages; don't let them control the terminal.
fn printable(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s, 0..) |c, i| {
        const c1 = c >= 0x80 and c < 0xa0 and i > 0 and s[i - 1] == 0xc2; // U+0080 to U+009F
        if (c < 0x20 or c == 0x7f or c1) try out.print(arena, "\\x{x:0>2}", .{c}) else try out.append(arena, c);
    }
    return out.items;
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.NotACheckout => "not in a checkout; run `zap checkout` first",
        error.AlreadyACheckout => "this directory is already a checkout; use `zap sync` to update it",
        error.DirectoryNotEmpty => "this directory has files in it; check out into an empty one",
        error.ConnectionRefused => "no server is running for this checkout; start it with `zap serve`",
        error.UnresolvedConflicts => "there are unresolved conflicts; fix the files, then run `zap resolve <path>`",
        error.NotInConflict => "that path isn't in conflict",
        error.NothingToCommit => "nothing to commit",
        error.NothingToLand => "nothing to land; commit something first",
        error.NothingLandedYet => "main is empty; nothing has landed yet",
        error.SocketPathTooLong => "the data directory's path is too long for a socket; use a shorter one",
        error.DataDirInUse => "that directory is already in use by another server or daemon",
        error.FileInTheWay => "an untracked file is in the way of one on main; nothing was changed",
        error.MountFailed => "mounting failed",
        error.BadBucketUrl => "write the bucket as s3://name or s3://name/prefix, with letters, digits and -._/ only",
        error.NoCredentials => "set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY",
        error.AccessDenied, error.PermissionDenied => "access denied",
        error.StorageError => "the bucket returned an error",
        error.NoConditionalWrites => "this storage ignores If-None-Match, so servers could overwrite each other; not starting",
        error.DifferentHistory => "the bucket holds a different repository than this data directory; use an empty directory or another prefix",
        error.CorruptLog => "the log is damaged; not starting, so that nothing is overwritten",
        error.NoAuthor => "set ZAP_AUTHOR to your name",
        error.StreamTooLong, error.MessageTooLarge => "a file is larger than the 64 MiB limit",
        else => @errorName(err),
    };
}

fn run(init: std.process.Init, command: Command, args: []const [:0]const u8, json: bool, out: *Io.Writer) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    switch (command) {
        .serve => return serve(init, args, out),
        .daemon => return daemon(init, args, out),
        .completion => return completion(args[0], out),
        else => {},
    }
    const author = init.environ_map.get("ZAP_AUTHOR") orelse init.environ_map.get("USER") orelse return error.NoAuthor;

    if (command == .checkout or command == .mount) {
        const socket = try socketOf(io, arena, args[0]);
        const paths = args[if (command == .mount) 2 else 1..];
        const include = try arena.alloc([]const u8, paths.len);
        for (paths, include) |a, *i| i.* = std.mem.trimEnd(u8, a, "/");
        if (command == .mount) return mountDir(init, socket, args[1], include, author, out);

        const cwd = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
        defer cwd.close(io);
        const w = Workspace.create(gpa, io, cwd, author, socket, include, false) catch |err| return noServer(err);
        defer w.close();
        if (w.client.base) |b| {
            try out.print("checked out {s}: {d} files\n", .{ &hash.short(b), w.client.files.count() });
        } else try out.print("main is empty; commit and land to start it\n", .{});
        return 0;
    }

    const top, const prefix = try findCheckout(io, arena);
    defer top.close(io);
    const w = Workspace.open(gpa, io, top, author) catch |err| return noServer(err);
    defer w.close();
    return client(w, arena, command, args, prefix, json, out) catch |err| {
        if (err != error.ServerError) return err;
        std.debug.print("zap: server: {s}\n", .{w.remote.message});
        return 1;
    };
}

fn noServer(err: anyerror) anyerror {
    return if (err == error.FileNotFound) error.ConnectionRefused else err;
}

/// The socket of the server or daemon that `arg` names.
fn socketOf(io: Io, arena: std.mem.Allocator, arg: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, arg, .{}) catch |err| return noServer(err);
    if (st.kind == .directory) return std.fs.path.join(arena, &.{ try cwd.realPathFileAlloc(io, arg, arena), "sock" });
    const dir = try cwd.realPathFileAlloc(io, std.fs.path.dirname(arg) orelse ".", arena);
    return std.fs.path.join(arena, &.{ dir, std.fs.path.basename(arg) });
}

/// The checkout we are in, and our path within it. In a mount, its backing directory.
fn findCheckout(io: Io, arena: std.mem.Allocator) !struct { Io.Dir, []const u8 } {
    const here = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    var top: []const u8 = here;
    while (true) {
        const prefix = std.mem.trimStart(u8, here[top.len..], "/");
        const dir = try Io.Dir.openDirAbsolute(io, top, .{ .iterate = true });
        if (dir.access(io, ".zap/state", .{})) return .{ dir, prefix } else |_| {}
        const pointer = dir.readFileAlloc(io, mount.pointer_path, arena, .limited(4096)) catch null;
        dir.close(io);
        if (pointer) |p| return .{ try Io.Dir.openDirAbsolute(io, p, .{ .iterate = true }), prefix };
        top = std.fs.path.dirname(top) orelse return error.NotACheckout;
    }
}

const Change = struct { path: []const u8, state: []const u8, conflict: bool };

fn client(w: *Workspace, arena: std.mem.Allocator, command: Command, args: []const [:0]const u8, prefix: []const u8, json: bool, out: *Io.Writer) !u8 {
    switch (command) {
        .serve, .daemon, .checkout, .mount, .completion => unreachable,
        .status => {
            const st = try changes(w, arena);
            if (json) try writeJson(out, st) else try printStatus(st, arena, out);
        },
        .commit => {
            const files = (try w.status()).len;
            const id = try w.commit(args[0]);
            if (json) try writeJson(out, .{ .id = &hash.hex(id), .files = files }) else try out.print("committed {s}: {d} files\n", .{ &hash.short(id), files });
        },
        .land => switch (try w.land()) {
            .landed => |l| if (json)
                try writeJson(out, .{ .landed = true, .id = &hash.hex(l.id), .rebased = l.rebased })
            else
                try out.print("landed {s}{s}\n", .{ &hash.short(l.id), if (l.rebased) ", rebased onto newer changes" else "" }),
            .conflict => |c| {
                if (json)
                    try writeJson(out, .{ .landed = false, .path = c.path, .reason = @tagName(c.kind) })
                else
                    try out.print("conflict in {s} ({t}); nothing landed. Run `zap sync` to merge main into your files.\n", .{ try printable(arena, c.path), c.kind });
                return 1;
            },
        },
        .sync => {
            const head = try w.sync();
            const st = try changes(w, arena);
            if (json) try writeJson(out, .{ .id = &hash.hex(head), .changes = st }) else {
                try out.print("now at {s}\n", .{&hash.short(head)});
                try printStatus(st, arena, out);
            }
            if (w.client.conflicts.count() > 0) {
                if (!json) try out.print("Fix the files marked C, then run `zap resolve <path>`.\n", .{});
                return 1;
            }
        },
        .resolve => for (args) |p| {
            // As typed from here, or as `zap status` prints it.
            const local = try std.fs.path.resolvePosix(arena, &.{ prefix, p });
            try w.resolve(if (w.client.conflicts.contains(local)) local else p);
        },
        .log => {
            const Row = struct { id: []const u8, author: []const u8, message: []const u8 };
            const head = (try w.remote.resolve("main")) orelse return error.NothingLandedYet;
            const list = try w.remote.log(head, 20);
            const rows = try arena.alloc(Row, list.len);
            for (list, rows) |cs, *r| r.* = .{ .id = try arena.dupe(u8, &hash.hex(cs.id)), .author = cs.author, .message = cs.message };
            if (json) try writeJson(out, rows) else for (rows) |r| {
                const end = std.mem.indexOfScalar(u8, r.message, '\n') orelse r.message.len;
                try out.print("{s} {s}: {s}\n", .{ r.id[0..8], try printable(arena, r.author), try printable(arena, r.message[0..end]) });
            }
        },
    }
    return 0;
}

fn writeJson(out: *Io.Writer, v: anytype) !void {
    try std.json.Stringify.value(v, .{}, out);
    try out.writeByte('\n');
}

fn changes(w: *Workspace, arena: std.mem.Allocator) ![]const Change {
    const st = try w.status();
    const rows = try arena.alloc(Change, st.len);
    for (st, rows) |s, *r| r.* = .{ .path = s.path, .state = @tagName(s.kind), .conflict = s.conflict };
    return rows;
}

fn printStatus(rows: []const Change, arena: std.mem.Allocator, out: *Io.Writer) !void {
    for (rows) |r| {
        try out.print("{c} {s}\n", .{ if (r.conflict) 'C' else std.ascii.toUpper(r.state[0]), try printable(arena, r.path) });
    }
}

fn mountDir(init: std.process.Init, socket: []const u8, target: []const u8, include: []const []const u8, author: []const u8, out: *Io.Writer) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, target);
    const real = try cwd.realPathFileAlloc(io, target, arena);
    {
        const dir = try cwd.openDir(io, real, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        if (try it.next(io) != null) return error.DirectoryNotEmpty;
    }
    const backing = try std.fmt.allocPrint(arena, "{s}.zap", .{real});
    const dir = try cwd.createDirPathOpen(io, backing, .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);
    if (dir.access(io, ".zap/state", .{})) {
        const state = try Workspace.readState(io, dir, arena);
        if (include.len > 0 or !std.mem.eql(u8, state.socket, socket)) {
            std.debug.print("zap: {s} already belongs to {s}; mount that without naming directories, or use another <dir>\n", .{ backing, state.socket });
            return 1;
        }
        dir.access(io, workspace.deleted_dir, .{}) catch return error.AlreadyACheckout;
    } else |_| (Workspace.create(init.gpa, io, dir, author, socket, include, true) catch |err| return noServer(err)).close();
    const view = mount.View.open(init.gpa, io, dir, backing) catch |err| return noServer(err);
    try nfs.mountAndServe(view, real, out);
    std.process.exit(0); // Connection threads may still be using the view.
}

/// Create `path` if needed, make sure nobody else is using it, and listen on
/// its socket. Only the owner can reach a directory we create.
fn openServiceDir(io: Io, arena: std.mem.Allocator, path: []const u8) !struct { Io.Dir, []const u8 } {
    _ = try Io.Dir.cwd().createDirPathStatus(io, path, .fromMode(0o700));
    const real = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);
    return .{ try Io.Dir.cwd().openDir(io, real, .{ .iterate = true }), try std.fs.path.join(arena, &.{ real, "sock" }) };
}

/// Call only with the directory's lock held: a socket still there belongs to a dead process.
fn listenIn(io: Io, dir: Io.Dir, socket: []const u8) !Io.net.Server {
    const address = try rpc.socketAddress(socket);
    dir.deleteFile(io, "sock") catch |err| if (err != error.FileNotFound) return err;
    return address.listen(io, .{});
}

fn serve(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var s3: S3 = undefined;
    if (args.len > 1) s3 = try S3.init(init.gpa, arena, io, init.environ_map, args[1]);
    errdefer if (args.len > 1) s3.deinit();
    const dir, const socket = try openServiceDir(io, arena, args[0]);
    _ = try rpc.socketAddress(socket);
    var disk: persist.Disk = undefined;
    const server = Server.open(init.gpa, io, dir, &disk, if (args.len > 1) s3.bucketApi() else null) catch |err| return switch (err) {
        error.WouldBlock => error.DataDirInUse,
        else => err,
    };
    var listener = try listenIn(io, dir, socket);
    try out.print("serving {s} ({d} changesets)\n", .{ std.fs.path.dirname(socket).?, server.meta.count() });
    try out.flush();
    rpc.serve(io, init.gpa, &listener, rpc.ServerSession{ .server = server });
}

fn daemon(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const upstream = try socketOf(io, arena, args[0]);
    const dir, const socket = try openServiceDir(io, arena, args[1]);
    if (std.mem.eql(u8, upstream, socket) or if (dir.access(io, "log", .{})) true else |_| false) return error.DataDirInUse;
    _ = dir.createFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| return switch (err) {
        error.WouldBlock => error.DataDirInUse,
        else => err,
    };
    const objects = try dir.createDirPathOpen(io, "objects", .{});
    var listener = try listenIn(io, dir, socket);
    try out.print("caching {s} in {s}\n", .{ upstream, std.fs.path.dirname(socket).? });
    try out.flush();
    rpc.serve(io, init.gpa, &listener, rpc.Daemon{
        .io = io,
        .gpa = init.gpa,
        .upstream = upstream,
        .blobs = .{ .io = io, .dir = objects, .durable = false },
    });
}

fn completion(shell: []const u8, out: *Io.Writer) !u8 {
    const kind = std.meta.stringToEnum(enum { bash, zsh, fish }, shell) orelse {
        std.debug.print("usage: zap completion {s}\n", .{info(.completion).args});
        return 2;
    };
    switch (kind) {
        .bash => {
            try out.writeAll("_zap() {\n  local cur=\"${COMP_WORDS[COMP_CWORD]}\"\n  if [ \"$COMP_CWORD\" = 1 ]; then\n    COMPREPLY=($(compgen -W \"");
            for (commands) |c| try out.print("{t} ", .{c});
            try out.writeAll("help\" -- \"$cur\"))\n  else\n    COMPREPLY=($(compgen -f -- \"$cur\"))\n  fi\n}\ncomplete -o filenames -F _zap zap\n");
        },
        .zsh => {
            try out.writeAll("_zap() {\n  if (( CURRENT > 2 )); then _files; return; fi\n  local -a names=(\n");
            for (commands) |c| try out.print("    '{t}:{s}'\n", .{ c, info(c).summary });
            try out.writeAll("  )\n  _describe command names\n}\ncompdef _zap zap\n");
        },
        .fish => for (commands) |c| try out.print("complete -c zap -n __fish_use_subcommand -f -a {t} -d '{s}'\n", .{ c, info(c).summary }),
    }
    return 0;
}

test "typos and control characters" {
    try std.testing.expectEqual(Command.status, closest("stauts").?);
    try std.testing.expectEqual(Command.checkout, closest("chekout").?);
    try std.testing.expectEqual(null, closest("push"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a\\x1b[2Jé", try printable(arena.allocator(), "a\x1b[2Jé"));
}
