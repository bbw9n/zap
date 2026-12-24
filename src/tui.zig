//! Terminal UI over a live zap server: browse main's history, read a
//! changeset's diff or blame through the server API, and watch agents land
//! concurrently while the cache-tier and ref-swap counters move.
//!
//! The history comes from the demo scenarios in main.zig, run quietly.

const std = @import("std");
const vaxis = @import("vaxis");
const hash = @import("hash.zig");
const Hash = hash.Hash;
const Server = @import("server.zig").Server;
const Tier = @import("cache.zig").Tier;
const Client = @import("client.zig").Client;
const demo = @import("main.zig");

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    /// Posted by agent threads after they land.
    refresh,
};

const Loop = vaxis.Loop(Event);

// stderr is the screen we draw on; vaxis's debug logs would scribble over it.
pub const std_options: std.Options = .{ .log_level = .warn };

const live_path = "svc/router/live.txt";
const agents_per_run = 8;

const App = struct {
    gpa: std.mem.Allocator,
    env: demo.Env,
    loop: *Loop,

    sel: usize = 0,
    log_top: usize = 0,
    detail_top: usize = 0,
    blame: bool = false,
    path_idx: usize = 0,

    runs: usize = 0,
    agents: std.ArrayList(*Agent) = .empty,
    running: std.atomic.Value(u32) = .init(0),
    failed: std.atomic.Value(u32) = .init(0),

    fn joinAll(self: *App) void {
        for (self.agents.items) |a| {
            a.thread.join();
            self.gpa.destroy(a);
        }
        self.agents.deinit(self.gpa);
    }

    /// First-parent history of main, newest first.
    fn history(self: *App, arena: std.mem.Allocator) ![]Hash {
        var out: std.ArrayList(Hash) = .empty;
        var cur = self.env.server.resolve("main");
        while (cur) |id| {
            try out.append(arena, id);
            cur = self.env.server.get(id).?.firstParent();
        }
        return out.items;
    }

    /// Start a round of agents, each bumping its own slot in one shared file.
    fn runAgents(self: *App) !void {
        const s = self.env.server;
        if ((try s.readFile(s.resolve("main").?, live_path)) == null) {
            var c = Client.init(self.gpa, "seed-bot", s, self.env.m1.source());
            defer c.deinit();
            try c.checkout(s.resolve("main").?, &.{"svc/router"}, .sparse);
            var table: std.ArrayList(u8) = .empty;
            defer table.deinit(self.gpa);
            for (0..agents_per_run) |i| try table.print(self.gpa, "slot-{d:0>2}: 0\n--\n", .{i});
            try c.write(live_path, table.items);
            _ = try c.commit("Add live agent slots");
            _ = try c.land("main");
        }
        self.runs += 1;
        for (0..agents_per_run) |i| {
            const a = try self.gpa.create(Agent);
            errdefer self.gpa.destroy(a);
            a.* = .{ .app = self, .slot = i, .thread = undefined };
            _ = try std.fmt.bufPrint(&a.name, "live-{d:0>2}", .{i});
            _ = self.running.fetchAdd(1, .monotonic);
            a.thread = std.Thread.spawn(.{}, Agent.run, .{a}) catch |err| {
                _ = self.running.fetchSub(1, .monotonic);
                return err;
            };
            try self.agents.append(self.gpa, a);
        }
    }
};

const Agent = struct {
    app: *App,
    slot: usize,
    name: [7]u8 = undefined,
    thread: std.Thread,

    fn run(self: *Agent) void {
        self.work() catch {
            _ = self.app.failed.fetchAdd(1, .monotonic);
        };
        _ = self.app.running.fetchSub(1, .monotonic);
        self.app.loop.postEvent(.refresh) catch {};
    }

    fn work(self: *Agent) !void {
        const env = self.app.env;
        const gpa = self.app.gpa;
        const daemon = if (self.slot % 2 == 0) env.m1 else env.m2;
        var c = Client.init(gpa, &self.name, env.server, daemon.source());
        defer c.deinit();
        try c.checkout(env.server.resolve("main").?, &.{"svc/router"}, .sparse);

        const cur = (try c.read(live_path)) orelse return error.FileNotFound;
        var key_buf: [16]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "slot-{d:0>2}: ", .{self.slot});
        const start = (std.mem.indexOf(u8, cur, key) orelse return error.TextNotFound) + key.len;
        const end = std.mem.indexOfScalarPos(u8, cur, start, '\n') orelse return error.TextNotFound;
        const n = try std.fmt.parseInt(u32, cur[start..end], 10);
        const next = try std.fmt.allocPrint(gpa, "{s}{d}{s}", .{ cur[0..start], n + 1, cur[end..] });
        defer gpa.free(next);
        try c.write(live_path, next);

        var msg_buf: [32]u8 = undefined;
        _ = try c.commit(try std.fmt.bufPrint(&msg_buf, "Bump slot {d} to {d}", .{ self.slot, n + 1 }));
        _ = try c.land("main");
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    const server = try Server.create(gpa);
    defer server.destroy();
    const us_west = try Tier.create(gpa, "zap-cache us-west", server.source());
    defer us_west.destroy();
    const m1 = try Tier.create(gpa, "zap-daemon m1", us_west.source());
    defer m1.destroy();
    const m2 = try Tier.create(gpa, "zap-daemon m2", us_west.source());
    defer m2.destroy();
    const env: demo.Env = .{ .gpa = gpa, .server = server, .us_west = us_west, .m1 = m1, .m2 = m2 };
    demo.quiet = true;
    try demo.runScenarios(env);

    var buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(init.io, &buffer);
    defer tty.deinit();
    var vx = try vaxis.init(init.io, gpa, init.environ_map, .{});
    defer vx.deinit(gpa, tty.writer());
    var loop: Loop = .init(init.io, &tty, &vx);
    // Not done by start(); without it, terminals that don't report resizes in-band never resize.
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    var app: App = .{ .gpa = gpa, .env = env, .loop = &loop };
    // Agents must finish before the loop and server they use go away.
    defer app.joinAll();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));

    var frame: std.heap.ArenaAllocator = .init(gpa);
    defer frame.deinit();

    while (true) {
        switch (try loop.nextEvent()) {
            .key_press => |key| if (try handleKey(&app, key)) break,
            .winsize => |ws| try vx.resize(gpa, tty.writer(), ws),
            .refresh => {},
        }
        // Cells point at frame memory, so it is reset only after the last render.
        _ = frame.reset(.retain_capacity);
        try draw(&app, frame.allocator(), vx.window());
        try vx.render(tty.writer());
    }
}

/// Returns true to quit.
fn handleKey(app: *App, key: vaxis.Key) !bool {
    const K = vaxis.Key;
    if (key.matches('q', .{}) or key.matches('c', .{ .ctrl = true })) return true;
    if (key.matchesAny(&.{ 'j', K.down }, .{})) {
        app.sel += 1; // clamped in draw
        resetDetail(app);
    } else if (key.matchesAny(&.{ 'k', K.up }, .{})) {
        app.sel -|= 1;
        resetDetail(app);
    } else if (key.matchesAny(&.{ 'g', K.home }, .{})) {
        app.sel = 0;
        resetDetail(app);
    } else if (key.matchesAny(&.{ 'd', K.page_down }, .{})) {
        app.detail_top += 10;
    } else if (key.matchesAny(&.{ 'u', K.page_up }, .{})) {
        app.detail_top -|= 10;
    } else if (key.matches('b', .{})) {
        app.blame = !app.blame;
        app.detail_top = 0;
    } else if (key.matches(K.tab, .{})) {
        app.path_idx += 1;
        app.detail_top = 0;
    } else if (key.matches('r', .{})) {
        try app.runAgents();
    }
    return false;
}

fn resetDetail(app: *App) void {
    app.detail_top = 0;
    app.path_idx = 0;
}

// --------------------------------------------------------------------- draw

const dim: vaxis.Style = .{ .dim = true };
const bold: vaxis.Style = .{ .bold = true };
const green: vaxis.Style = .{ .fg = .{ .index = 2 } };
const red: vaxis.Style = .{ .fg = .{ .index = 1 } };
const cyan: vaxis.Style = .{ .fg = .{ .index = 6 } };
const yellow: vaxis.Style = .{ .fg = .{ .index = 3 } };

fn put(win: vaxis.Window, row: usize, segs: []const vaxis.Segment) void {
    if (row >= win.height) return;
    _ = win.print(segs, .{ .row_offset = @intCast(row), .wrap = .none });
}

fn draw(app: *App, arena: std.mem.Allocator, win: vaxis.Window) !void {
    win.clear();
    win.hideCursor();
    if (win.width < 60 or win.height < 10) {
        put(win, 0, &.{.{ .text = "terminal too small for zap-tui (need 60x10)" }});
        return;
    }
    const s = app.env.server;
    const hist = try app.history(arena);
    app.sel = @min(app.sel, hist.len - 1);
    const sel = hist[app.sel];

    // Header.
    const head = hash.short(hist[0]);
    put(win, 0, &.{
        .{ .text = " zap ", .style = .{ .reverse = true, .bold = true } },
        .{ .text = try std.fmt.allocPrint(arena, "  main @ {s}  ·  {d} changesets on main  ·  {d} in log", .{ &head, hist.len, s.stats().changesets }) },
    });

    // Panes.
    const body_h = win.height - 3;
    const left_w: u16 = @min(56, win.width * 2 / 5);
    const left = win.child(.{ .y_off = 1, .width = left_w, .height = body_h, .border = .{ .where = .all, .style = dim } });
    const right = win.child(.{ .x_off = left_w, .y_off = 1, .width = win.width - left_w, .height = body_h, .border = .{ .where = .all, .style = dim } });
    try drawLog(app, arena, left, hist);
    try drawDetail(app, arena, right, sel);

    // Footer: the counters the demo prints at the end, live.
    const st = s.stats();
    const e = app.env;
    put(win, win.height - 2, &.{
        .{ .text = try std.fmt.allocPrint(arena, " CAS ok {d} / moved {d}   rebases {d}   clean merges {d}   conflicts {d}   ", .{ st.cas_ok, st.cas_failed, st.rebases, st.clean_merges, st.conflicts }) },
        .{ .text = try std.fmt.allocPrint(arena, "m1 {d}/{d}  m2 {d}/{d}  us-west {d}/{d} (hit/miss)", .{
            e.m1.hits.load(.monotonic),      e.m1.misses.load(.monotonic),
            e.m2.hits.load(.monotonic),      e.m2.misses.load(.monotonic),
            e.us_west.hits.load(.monotonic), e.us_west.misses.load(.monotonic),
        }), .style = dim },
    });
    const running = app.running.load(.monotonic);
    const failed = app.failed.load(.monotonic);
    put(win, win.height - 1, &.{
        .{ .text = " j/k move  d/u scroll  b diff/blame  tab next file  r run agents  q quit", .style = dim },
        .{ .text = if (running > 0) try std.fmt.allocPrint(arena, "   ● {d} agents landing", .{running}) else "", .style = yellow },
        .{ .text = if (failed > 0) try std.fmt.allocPrint(arena, "   {d} agents failed", .{failed}) else "", .style = red },
    });
}

fn drawLog(app: *App, arena: std.mem.Allocator, win: vaxis.Window, hist: []const Hash) !void {
    if (app.sel < app.log_top) app.log_top = app.sel;
    if (app.sel >= app.log_top + win.height) app.log_top = app.sel + 1 - win.height;
    for (hist[app.log_top..], 0..) |id, row| {
        if (row >= win.height) break;
        const cs = app.env.server.get(id).?;
        const sid = hash.short(id);
        const on = app.log_top + row == app.sel;
        const base: vaxis.Style = .{ .reverse = on };
        put(win, row, &.{
            .{ .text = try arena.dupe(u8, &sid), .style = .{ .reverse = on, .fg = .{ .index = 3 } } },
            .{ .text = try std.fmt.allocPrint(arena, " {s:<10} ", .{cs.author[0..@min(10, cs.author.len)]}), .style = .{ .reverse = on, .dim = !on } },
            .{ .text = try std.fmt.allocPrint(arena, "{s:<80}", .{cs.message}), .style = base },
        });
    }
}

fn drawDetail(app: *App, arena: std.mem.Allocator, win: vaxis.Window, id: Hash) !void {
    const s = app.env.server;
    const cs = s.get(id).?;
    var lines: std.ArrayList([]const vaxis.Segment) = .empty;

    if (!app.blame) {
        const text = try s.diff(arena, cs.firstParent(), id);
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
        while (it.next()) |l| {
            const style: vaxis.Style = if (std.mem.startsWith(u8, l, "+++") or std.mem.startsWith(u8, l, "---"))
                bold
            else if (std.mem.startsWith(u8, l, "@@"))
                cyan
            else if (std.mem.startsWith(u8, l, "+"))
                green
            else if (std.mem.startsWith(u8, l, "-"))
                red
            else
                .{};
            try lines.append(arena, try arena.dupe(vaxis.Segment, &.{.{ .text = l, .style = style }}));
        }
    } else {
        // Blame one of the files this changeset left in place; tab cycles them.
        var paths: std.ArrayList([]const u8) = .empty;
        for (cs.changes) |c| if (c.blob != null) try paths.append(arena, c.path);
        if (paths.items.len == 0) {
            try lines.append(arena, &.{.{ .text = "this changeset only deletes files; nothing to blame", .style = dim }});
        } else {
            const path = paths.items[app.path_idx % paths.items.len];
            try lines.append(arena, try arena.dupe(vaxis.Segment, &.{
                .{ .text = "blame ", .style = dim },
                .{ .text = path, .style = bold },
                .{ .text = try std.fmt.allocPrint(arena, "  ({d}/{d}, tab for next)", .{ app.path_idx % paths.items.len + 1, paths.items.len }), .style = dim },
            }));
            for (try s.blame(id, path)) |bl| {
                const o = hash.short(bl.origin);
                const author = s.get(bl.origin).?.author;
                try lines.append(arena, try arena.dupe(vaxis.Segment, &.{
                    .{ .text = try arena.dupe(u8, &o), .style = .{ .fg = .{ .index = 3 }, .bold = hash.eql(bl.origin, id) } },
                    .{ .text = try std.fmt.allocPrint(arena, " {s:<10} │ ", .{author[0..@min(10, author.len)]}), .style = dim },
                    .{ .text = bl.text },
                }));
            }
        }
    }

    const max_top = lines.items.len -| win.height;
    app.detail_top = @min(app.detail_top, max_top);
    for (lines.items[app.detail_top..], 0..) |segs, row| {
        if (row >= win.height) break;
        put(win, row, segs);
    }
}
