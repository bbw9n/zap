//! Which untracked files to leave alone: the rules in `.zapignore`, written
//! like a `.gitignore`. Tracked files are never ignored.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Ignore = struct {
    rules: []const Rule = &.{},

    const Rule = struct { pattern: []const u8, negated: bool, dir_only: bool, anchored: bool };

    /// Patterns point into `text`.
    pub fn parse(arena: Allocator, text: []const u8) !Ignore {
        var rules: std.ArrayList(Rule) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var p = std.mem.trimEnd(u8, line, " \t\r");
            if (p.len == 0 or p[0] == '#') continue;
            const negated = p[0] == '!';
            if (negated) p = p[1..];
            const dir_only = std.mem.endsWith(u8, p, "/");
            if (dir_only) p = p[0 .. p.len - 1];
            // A slash anywhere but the end ties the pattern to the top directory.
            const anchored = std.mem.indexOfScalar(u8, p, '/') != null;
            if (std.mem.startsWith(u8, p, "/")) p = p[1..];
            if (p.len > 0) try rules.append(arena, .{ .pattern = p, .negated = negated, .dir_only = dir_only, .anchored = anchored });
        }
        return .{ .rules = rules.items };
    }

    /// Is this path ignored, by itself or because a directory above it is?
    pub fn matches(self: Ignore, path: []const u8, is_dir: bool) bool {
        if (self.rules.len == 0) return false;
        var end: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, end, '/')) |s| : (end = s + 1) {
            if (self.matchesOne(path[0..s], true)) return true;
        }
        return self.matchesOne(path, is_dir);
    }

    /// The last rule that matches decides.
    fn matchesOne(self: Ignore, path: []const u8, is_dir: bool) bool {
        var i = self.rules.len;
        while (i > 0) {
            i -= 1;
            const r = self.rules[i];
            if (r.dir_only and !is_dir) continue;
            if (glob(r.pattern, if (r.anchored) path else std.fs.path.basename(path))) return !r.negated;
        }
        return false;
    }
};

fn glob(p: []const u8, s: []const u8) bool {
    if (p.len == 0) return s.len == 0;
    if (std.mem.eql(u8, p, "**")) return s.len > 0;
    if (std.mem.startsWith(u8, p, "**/")) {
        if (glob(p[3..], s)) return true;
        for (s, 0..) |c, i| if (c == '/' and glob(p[3..], s[i + 1 ..])) return true;
        return false;
    }
    switch (p[0]) {
        '*' => {
            const rest = std.mem.trimStart(u8, p, "*");
            for (0..s.len + 1) |i| {
                if (glob(rest, s[i..])) return true;
                if (i < s.len and s[i] == '/') return false;
            }
            return false;
        },
        '?' => return s.len > 0 and s[0] != '/' and glob(p[1..], s[1..]),
        '[' => {
            const negated = p.len > 1 and (p[1] == '!' or p[1] == '^');
            const first: usize = if (negated) 2 else 1;
            // A "]" right after the bracket is an ordinary character.
            const close = std.mem.indexOfScalarPos(u8, p, first + 1, ']') orelse return s.len > 0 and s[0] == '[' and glob(p[1..], s[1..]);
            if (s.len == 0 or s[0] == '/') return false;
            const set = p[first..close];
            var hit = false;
            var i: usize = 0;
            while (i < set.len) {
                if (i + 2 < set.len and set[i + 1] == '-') {
                    if (s[0] >= set[i] and s[0] <= set[i + 2]) hit = true;
                    i += 3;
                } else {
                    if (s[0] == set[i]) hit = true;
                    i += 1;
                }
            }
            return hit != negated and glob(p[close + 1 ..], s[1..]);
        },
        '\\' => if (p.len > 1) return s.len > 0 and s[0] == p[1] and glob(p[2..], s[1..]),
        else => {},
    }
    return s.len > 0 and s[0] == p[0] and glob(p[1..], s[1..]);
}

test "patterns work like .gitignore" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ig = try Ignore.parse(arena_state.allocator(),
        \\# comment
        \\*.py[cod]
        \\build/
        \\/top.txt
        \\docs/*.html
        \\a/**/z
        \\**/tmp?
        \\.env*
        \\!.env.example
        \\out/**
        \\
    );
    const Case = struct { []const u8, bool, bool };
    for ([_]Case{
        .{ "x.pyc", false, true },             .{ "deep/x.pyo", false, true },
        .{ "x.py", false, false },             .{ "build", true, true },
        .{ "build", false, false },            .{ "sub/build/x/y", false, true },
        .{ "top.txt", false, true },           .{ "sub/top.txt", false, false },
        .{ "docs/a.html", false, true },       .{ "docs/sub/a.html", false, false },
        .{ "a/z", false, true },               .{ "a/b/c/z", false, true },
        .{ "q/tmp1", false, true },            .{ "tmp", false, false },
        .{ ".env", false, true },              .{ "svc/.env.local", false, true },
        .{ "svc/.env.example", false, false }, .{ "out/x", false, true },
        .{ "# comment", false, false },        .{ "xdocs/a.html", false, false },
    }) |c| std.testing.expectEqual(c[2], ig.matches(c[0], c[1])) catch |err| {
        std.debug.print("path: {s}\n", .{c[0]});
        return err;
    };
}
