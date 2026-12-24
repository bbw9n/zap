//! End-to-end walkthrough of the toy Zap: seeding a repo, committing,
//! asking history questions, concurrent landings, server-side rebase and
//! merge, conflicts, bisect and revert, and tiered checkouts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const hash = @import("hash.zig");
const Hash = hash.Hash;
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const LandResult = server_mod.LandResult;
const Client = @import("client.zig").Client;
const Tier = @import("cache.zig").Tier;

const handler_go =
    \\package router
    \\
    \\import "net/http"
    \\
    \\// Handler forwards requests to the backend.
    \\type Handler struct {
    \\    client *Client
    \\    cfg    *Config
    \\}
    \\
    \\func (h *Handler) Do(req *http.Request) error {
    \\    return h.client.Call(req)
    \\}
    \\
    \\func (h *Handler) Health() string {
    \\    return "ok"
    \\}
    \\
    \\func (h *Handler) Name() string {
    \\    return "router"
    \\}
    \\
;

const config_go =
    \\package router
    \\
    \\type Config struct {
    \\    Backend string
    \\}
    \\
    \\// Timeout is the request timeout in seconds.
    \\func (c *Config) Timeout() int {
    \\    return 30
    \\}
    \\
;

pub const Env = struct {
    gpa: Allocator,
    server: *Server,
    us_west: *Tier,
    m1: *Tier,
    m2: *Tier,
};

pub fn main() !void {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    const server = try Server.create(gpa);
    defer server.destroy();
    // Content lane topology: machine daemons -> regional cache -> server.
    const us_west = try Tier.create(gpa, "zap-cache us-west", server.source());
    defer us_west.destroy();
    const m1 = try Tier.create(gpa, "zap-daemon m1", us_west.source());
    defer m1.destroy();
    const m2 = try Tier.create(gpa, "zap-daemon m2", us_west.source());
    defer m2.destroy();

    const env: Env = .{ .gpa = gpa, .server = server, .us_west = us_west, .m1 = m1, .m2 = m2 };
    try runScenarios(env);

    const st = server.stats();
    heading("Totals");
    say("  {d} changesets, {d} stored objects", .{ st.changesets, st.objects });
    say("  ref swaps: {d} succeeded, {d} found the ref had moved", .{ st.cas_ok, st.cas_failed });
    say("  server-side rebases: {d}, clean file merges: {d}, conflicts: {d}", .{ st.rebases, st.clean_merges, st.conflicts });
    say("  derived data: {d} root trees, {d} graph nodes, {d} blame entries", .{ st.roots_derived, st.graph_nodes_derived, st.blame_derived });
}

/// Every scenario, in order. The TUI runs these with `quiet` set to seed its history.
pub fn runScenarios(env: Env) !void {
    try seed(env);
    try writeAChange(env);
    try askQuestions(env);
    try concurrentEdits(env);
    try sameLines(env);
    try manyAgents(env);
    try semanticBreak(env);
    try checkouts(env);
}

// ------------------------------------------------------------------ helpers

/// Set by the TUI, which owns the terminal.
pub var quiet = false;

fn say(comptime fmt: []const u8, args: anytype) void {
    if (quiet) return;
    std.debug.print(fmt ++ "\n", args);
}

fn heading(title: []const u8) void {
    if (quiet) return;
    std.debug.print("\n=== {s} ===\n", .{title});
}

fn mainHead(env: Env) Hash {
    return env.server.resolve("main").?;
}

fn edit(gpa: Allocator, c: *Client, path: []const u8, needle: []const u8, replacement: []const u8) !void {
    const cur = (try c.read(path)) orelse return error.FileNotFound;
    const at = std.mem.indexOf(u8, cur, needle) orelse return error.TextNotFound;
    const next = try std.mem.concat(gpa, u8, &.{ cur[0..at], replacement, cur[at + needle.len ..] });
    defer gpa.free(next);
    try c.write(path, next);
}

fn printChangeset(s: *Server, id: Hash) void {
    const cs = s.get(id).?;
    const sid = hash.short(id);
    const dash: [8]u8 = @splat('-');
    const parent = if (cs.firstParent()) |p| hash.short(p) else dash;
    say("  changeset {s}  parent {s}  author {s}", .{ &sid, &parent, cs.author });
    say("    \"{s}\"", .{cs.message});
    for (cs.changes) |c| {
        const tag: u8 = switch (c.op) {
            .add => 'A',
            .modify => 'M',
            .delete => 'D',
        };
        if (c.blob) |b| {
            const bh = hash.short(b);
            say("    {c} {s:<36} blob {s}", .{ tag, c.path, &bh });
        } else {
            say("    {c} {s}", .{ tag, c.path });
        }
    }
}

fn report(r: LandResult) void {
    switch (r) {
        .landed => |l| {
            const sid = hash.short(l.id);
            say("  landed {s} on main after {d} attempt(s){s}", .{
                &sid, l.attempts, if (l.rebased) ", rebased by the server" else "",
            });
        },
        .conflict => |c| {
            if (c.base_end <= c.base_start + 1) {
                say("  conflict in {s} ({s}) at line {d}", .{ c.path, @tagName(c.kind), c.base_start + 1 });
            } else {
                say("  conflict in {s} ({s}) at lines {d}-{d}", .{ c.path, @tagName(c.kind), c.base_start + 1, c.base_end });
            }
        },
    }
}

fn tierLine(t: *Tier) void {
    say("    {s:<22} hits {d:>3}  misses {d:>3}", .{ t.name, t.hits.load(.monotonic), t.misses.load(.monotonic) });
}

fn landDoc(env: Env, n: usize) !void {
    const path = try std.fmt.allocPrint(env.gpa, "docs/changelog/entry-{d:0>2}.md", .{n});
    defer env.gpa.free(path);
    const id = try env.server.createChangeset(.{
        .parent = mainHead(env),
        .author = "docs-bot",
        .message = path,
        .changes = &.{.{ .path = path, .op = .add, .blob = try env.server.putBlob("Release notes.\n") }},
    });
    _ = try env.server.land("main", id);
}

// ---------------------------------------------------------------- scenarios

fn seed(env: Env) !void {
    heading("0. Seed the monorepo");
    var c = Client.init(env.gpa, "seed-bot", env.server, env.m1.source());
    defer c.deinit();
    try c.write("README.md", "# monorepo\n");
    try c.write("svc/router/handler.go", handler_go);
    try c.write("svc/router/config.go", config_go);
    try c.write("svc/auth/token.go", "package auth\n");
    try c.write("svc/billing/invoice.go", "package billing\n");
    try c.write("docs/old-routing.md", "Routing used to live here.\n");
    try c.write("infra/deploy.yaml", "replicas: 3\n");
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        const p = try std.fmt.allocPrint(env.gpa, "research/exp-{d:0>2}/notes.md", .{i});
        defer env.gpa.free(p);
        try c.write(p, "Experiment notes.\n");
    }
    _ = try c.commit("Initial import");
    report(try c.land("main"));
}

fn writeAChange(env: Env) !void {
    heading("1. Write a change");
    var a = Client.init(env.gpa, "agent-a", env.server, env.m1.source());
    defer a.deinit();
    try a.checkout(mainHead(env), &.{ "svc/router", "docs" }, .sparse);
    say("  sparse checkout of svc/router and docs: {d} object requests, {d} directories never requested", .{ a.object_requests, a.skipped_dirs });

    try edit(env.gpa, &a, "svc/router/handler.go", "    return h.client.Call(req)\n",
        \\    return retry.WithBackoff(func() error {
        \\        return h.client.Call(req)
        \\    })
        \\
    );
    try a.write("svc/router/handler_test.go", "package router\n\nfunc TestRetry(t *testing.T) {}\n");
    try a.remove("docs/old-routing.md");

    const objects_before = env.server.stats().objects;
    const id = try a.commit("Route retries through backoff");
    say("  the client sent 2 new blobs and one CreateChangeset; nothing was pushed", .{});
    printChangeset(env.server, id);
    say("  new objects on the server: {d} (the 2 blobs, plus new trees only along the changed paths)", .{env.server.stats().objects - objects_before});
    report(try a.land("main"));
}

fn askQuestions(env: Env) !void {
    heading("2. Ask questions without a checkout");
    const head = mainHead(env);
    const parent = env.server.get(head).?.firstParent().?;
    const text = try env.server.diff(env.gpa, parent, head);
    defer env.gpa.free(text);
    say("  Diff(parent, main):", .{});
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |line| say("    {s}", .{line});

    say("  Blame(main, svc/router/handler.go):", .{});
    const lines = try env.server.blame(head, "svc/router/handler.go");
    for (lines[10..15]) |l| {
        const o = hash.short(l.origin);
        say("    {s} {s:<9} | {s}", .{ &o, env.server.get(l.origin).?.author, l.text });
    }
}

fn concurrentEdits(env: Env) !void {
    heading("3. Two agents edit the same file at once");
    const start = mainHead(env);
    var b = Client.init(env.gpa, "agent-b", env.server, env.m2.source());
    defer b.deinit();
    var c = Client.init(env.gpa, "agent-c", env.server, env.m1.source());
    defer c.deinit();
    try b.checkout(start, &.{"svc/router"}, .sparse);
    try c.checkout(start, &.{"svc/router"}, .sparse);

    try edit(env.gpa, &b, "svc/router/handler.go", "the backend.", "the backend, with retries.");
    try edit(env.gpa, &c, "svc/router/handler.go", "return \"ok\"", "return \"ok: \" + h.cfg.Region");
    try edit(env.gpa, &c, "svc/router/config.go", "    Backend string\n", "    Backend string\n    Region  string\n");

    _ = try b.commit("Document retry behavior");
    _ = try c.commit("Report region in health checks");
    say("  both changesets were created from the same parent, with no lock", .{});

    say("  agent-b lands first:", .{});
    report(try b.land("main"));
    say("  agent-c's compare-and-swap fails because main moved, so the server rebases it:", .{});
    say("    handler.go was touched by both sides -> three-way merge (different hunks: clean)", .{});
    say("    config.go was touched only by agent-c  -> carried over as is", .{});
    const r = try c.land("main");
    report(r);
    printChangeset(env.server, r.landed.id);
}

fn sameLines(env: Env) !void {
    heading("4. Two agents edit the same lines");
    // agent-d started before agent-b's comment edit landed.
    const stale = env.server.get(env.server.get(mainHead(env)).?.firstParent().?).?.firstParent().?;
    var d = Client.init(env.gpa, "agent-d", env.server, env.m2.source());
    defer d.deinit();
    try d.checkout(stale, &.{"svc/router"}, .sparse);
    try edit(env.gpa, &d, "svc/router/handler.go", "the backend.", "the backend, with tracing.");
    _ = try d.commit("Document tracing");
    const r = try d.land("main");
    report(r);
    say("  the server can't pick between the two edits, so it returns the conflict to agent-d", .{});

    say("  agent-d syncs to main, which marks both versions in the file:", .{});
    try d.sync(mainHead(env));
    const path = "svc/router/handler.go";
    const text = (try d.read(path)).?;
    const from = std.mem.indexOf(u8, text, "<<<<<<<").?;
    const to = std.mem.indexOfScalarPos(u8, text, std.mem.indexOf(u8, text, ">>>>>>>").?, '\n').? + 1;
    const marked = try env.gpa.dupe(u8, text[from..to]);
    defer env.gpa.free(marked);
    var it = std.mem.splitScalar(u8, marked[0 .. marked.len - 1], '\n');
    while (it.next()) |line| say("    {s}", .{line});
    say("  it writes the combined line, marks the file resolved, and lands again:", .{});
    try edit(env.gpa, &d, path, marked, "// Handler forwards requests to the backend, with retries and tracing.\n");
    try d.resolve(path);
    _ = try d.commit("Document tracing");
    report(try d.land("main"));
}

const Worker = struct {
    env: Env,
    base: Hash,
    index: usize,
    landed: bool = false,
    attempts: u32 = 0,

    fn run(self: *Worker) void {
        self.work() catch |err| say("  worker {d} failed: {s}", .{ self.index, @errorName(err) });
    }

    fn work(self: *Worker) !void {
        const gpa = self.env.gpa;
        const daemon = if (self.index % 2 == 0) self.env.m1 else self.env.m2;
        var c = Client.init(gpa, "swarm", self.env.server, daemon.source());
        defer c.deinit();
        try c.checkout(self.base, &.{"svc/router"}, .sparse);

        const needle = try std.fmt.allocPrint(gpa, "agent-{d:0>2}: 100\n", .{self.index});
        defer gpa.free(needle);
        const repl = try std.fmt.allocPrint(gpa, "agent-{d:0>2}: {d}\n", .{ self.index, 100 + self.index });
        defer gpa.free(repl);
        try edit(gpa, &c, "svc/router/limits.txt", needle, repl);
        const own = try std.fmt.allocPrint(gpa, "svc/router/agents/agent-{d:0>2}.txt", .{self.index});
        defer gpa.free(own);
        const note = try std.fmt.allocPrint(gpa, "registered agent {d}\n", .{self.index});
        defer gpa.free(note);
        try c.write(own, note);
        _ = try c.commit("Tune my rate limit");
        switch (try c.land("main")) {
            .landed => |l| {
                self.landed = true;
                self.attempts = l.attempts;
            },
            .conflict => {},
        }
    }
};

fn manyAgents(env: Env) !void {
    heading("5. Sixteen agents land at once");
    const n = 16;
    {
        var c = Client.init(env.gpa, "seed-bot", env.server, env.m1.source());
        defer c.deinit();
        try c.checkout(mainHead(env), &.{"svc/router"}, .sparse);
        var table: std.ArrayList(u8) = .empty;
        defer table.deinit(env.gpa);
        for (0..n) |i| try table.print(env.gpa, "agent-{d:0>2}: 100\n#\n", .{i});
        try c.write("svc/router/limits.txt", table.items);
        _ = try c.commit("Add per-agent rate limits");
        _ = try c.land("main");
    }

    const before = env.server.stats();
    const base = mainHead(env);
    var workers: [n]Worker = undefined;
    var threads: [n]std.Thread = undefined;
    for (&workers, &threads, 0..) |*w, *t, i| {
        w.* = .{ .env = env, .base = base, .index = i };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |t| t.join();

    var landed: usize = 0;
    var max_attempts: u32 = 0;
    for (workers) |w| {
        if (w.landed) landed += 1;
        max_attempts = @max(max_attempts, w.attempts);
    }
    const after = env.server.stats();
    say("  {d}/{d} landed, all from the same stale base, on {d} threads", .{ landed, n, n });
    say("  compare-and-swaps that found main had moved: {d}", .{after.cas_failed - before.cas_failed});
    say("  server-side rebases: {d}, clean file merges: {d}", .{
        after.rebases - before.rebases, after.clean_merges - before.clean_merges,
    });
    say("  most attempts by one agent: {d}", .{max_attempts});

    const final = (try env.server.readFile(mainHead(env), "svc/router/limits.txt")).?;
    var ok: usize = 0;
    for (0..n) |i| {
        const line = try std.fmt.allocPrint(env.gpa, "agent-{d:0>2}: {d}\n", .{ i, 100 + i });
        defer env.gpa.free(line);
        if (std.mem.indexOf(u8, final, line) != null) ok += 1;
    }
    say("  limits.txt on main contains all {d} edits: {s}", .{ n, if (ok == n) "yes" else "NO" });
}

fn isBroken(_: void, s: *Server, id: Hash) anyerror!bool {
    const handler = (try s.readFile(id, "svc/router/handler.go")).?;
    const config = (try s.readFile(id, "svc/router/config.go")).?;
    return std.mem.indexOf(u8, handler, "h.cfg.Timeout()") != null and
        std.mem.indexOf(u8, config, "func (c *Config) Timeout()") == null;
}

fn semanticBreak(env: Env) !void {
    heading("6. A clean merge that still breaks main");
    const good = mainHead(env);
    for (0..5) |i| try landDoc(env, i);

    var e = Client.init(env.gpa, "agent-e", env.server, env.m1.source());
    defer e.deinit();
    try e.checkout(mainHead(env), &.{"svc/router"}, .sparse);
    try edit(env.gpa, &e, "svc/router/handler.go", "    return \"router\"\n", "    return fmt.Sprintf(\"router (%ds)\", h.cfg.Timeout())\n");
    _ = try e.commit("Show timeout in name");

    // agent-f works from an older revision and never sees agent-e's new call.
    var f = Client.init(env.gpa, "agent-f", env.server, env.m2.source());
    defer f.deinit();
    try f.checkout(good, &.{"svc/router"}, .sparse);
    try edit(env.gpa, &f, "svc/router/config.go", "Timeout is the request timeout in seconds.", "TimeoutMs is the request timeout in milliseconds.");
    try edit(env.gpa, &f, "svc/router/config.go", "Timeout() int {\n    return 30\n", "TimeoutMs() int {\n    return 30000\n");
    _ = try f.commit("Switch timeout to milliseconds");

    report(try e.land("main"));
    for (5..8) |i| try landDoc(env, i);
    report(try f.land("main"));
    for (8..11) |i| try landDoc(env, i);
    say("  both merged cleanly (different files), but main no longer builds", .{});

    const bad = mainHead(env);
    say("  post-merge test: good={s} bad={s}", .{
        if (try isBroken({}, env.server, good)) "fails" else "passes",
        if (try isBroken({}, env.server, bad)) "fails" else "passes",
    });
    const found = try env.server.bisect(good, bad, {}, isBroken);
    say("  bisect over {d} changesets took {d} probes, all via the API:", .{ found.distance, found.probes });
    printChangeset(env.server, found.culprit);
    say("  revert it:", .{});
    report(try env.server.revert("main", found.culprit, "revert-bot"));
    say("  post-merge test on main: {s}", .{if (try isBroken({}, env.server, mainHead(env))) "fails" else "passes"});
}

fn checkouts(env: Env) !void {
    heading("7. Checkouts: cold, warm, snapshot and virtual");
    const gpa = env.gpa;
    const us_east = try Tier.create(gpa, "zap-cache us-east", env.server.source());
    defer us_east.destroy();
    const m3 = try Tier.create(gpa, "zap-daemon m3", us_east.source());
    defer m3.destroy();
    const m4 = try Tier.create(gpa, "zap-daemon m4", us_east.source());
    defer m4.destroy();
    const head = mainHead(env);
    const include: []const []const u8 = &.{"svc/router"};

    {
        say("  cold: first job in a new region (m3)", .{});
        const reads = env.server.stats().storage_reads;
        var job = Client.init(gpa, "ci-job", env.server, m3.source());
        defer job.deinit();
        try job.checkout(head, include, .sparse);
        say("    {d} object requests, {d} directories skipped", .{ job.object_requests, job.skipped_dirs });
        tierLine(m3);
        tierLine(us_east);
        say("    reads that reached storage: {d}", .{env.server.stats().storage_reads - reads});
    }
    m3.resetStats();
    us_east.resetStats();
    {
        say("  warm: next job on the same machine (m3)", .{});
        var job = Client.init(gpa, "ci-job", env.server, m3.source());
        defer job.deinit();
        try job.checkout(head, include, .sparse);
        tierLine(m3);
        tierLine(us_east);
    }
    m3.resetStats();
    us_east.resetStats();
    {
        say("  regional: a different machine in the same region (m4)", .{});
        var job = Client.init(gpa, "ci-job", env.server, m4.source());
        defer job.deinit();
        try job.checkout(head, include, .sparse);
        tierLine(m4);
        tierLine(us_east);
    }
    {
        say("  snapshot: a new daemon (m5) booted from an older snapshot", .{});
        const m5 = try Tier.create(gpa, "zap-daemon m5", us_east.source());
        defer m5.destroy();
        const old = (try env.server.nthAncestor(head, 12)).?;
        const snap = try env.server.snapshot(gpa, old);
        defer gpa.free(snap);
        for (snap) |o| _ = try m5.insert(o.hash, o.object);
        us_east.resetStats();
        var job = Client.init(gpa, "ci-job", env.server, m5.source());
        defer job.deinit();
        try job.checkout(head, include, .sparse);
        say("    snapshot held {d} objects; only objects newer than it leave the machine", .{snap.len});
        tierLine(m5);
    }
    {
        say("  virtual: whole repo, materialize on read (m4)", .{});
        var job = Client.init(gpa, "agent-g", env.server, m4.source());
        defer job.deinit();
        try job.checkout(head, &.{}, .virtual);
        const trees_only = job.object_requests;
        _ = try job.read("svc/router/config.go");
        say("    layout took {d} tree requests; reading one file took {d} more", .{ trees_only, job.object_requests - trees_only });
    }
}
