//! Line diffs (LCS based). Used by the server for diffs, blame and merges.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const EditKind = enum { equal, insert, delete };

/// A changed region: base lines [a_start, a_end) become new lines [b_start, b_end).
pub const Hunk = struct {
    a_start: usize,
    a_end: usize,
    b_start: usize,
    b_end: usize,
};

/// Split into lines without their '\n'. Slices point into `text`.
pub fn splitLines(gpa: Allocator, text: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    if (text.len == 0) return list.toOwnedSlice(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try list.append(gpa, line);
    if (text[text.len - 1] == '\n') _ = list.pop();
    return list.toOwnedSlice(gpa);
}

pub fn joinLines(gpa: Allocator, lines: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (lines) |l| total += l.len + 1;
    const out = try gpa.alloc(u8, total);
    var pos: usize = 0;
    for (lines) |l| {
        @memcpy(out[pos..][0..l.len], l);
        pos += l.len;
        out[pos] = '\n';
        pos += 1;
    }
    return out;
}

/// Edit script turning `a` into `b`.
pub fn diffLines(gpa: Allocator, a: []const []const u8, b: []const []const u8) ![]EditKind {
    const short = @min(a.len, b.len);
    var pre: usize = 0;
    while (pre < short and std.mem.eql(u8, a[pre], b[pre])) pre += 1;
    var post: usize = 0;
    while (post < short - pre and std.mem.eql(u8, a[a.len - 1 - post], b[b.len - 1 - post])) post += 1;

    var edits: std.ArrayList(EditKind) = .empty;
    errdefer edits.deinit(gpa);
    try edits.appendNTimes(gpa, .equal, pre);
    try lcs(gpa, &edits, a[pre .. a.len - post], b[pre .. b.len - post]);
    try edits.appendNTimes(gpa, .equal, post);
    return edits.toOwnedSlice(gpa);
}

/// 256 MiB of table at 4 bytes per cell.
const max_cells = 64 << 20;

fn lcs(gpa: Allocator, edits: *std.ArrayList(EditKind), a: []const []const u8, b: []const []const u8) !void {
    // ponytail: past this size the changed region is one big replacement (more
    // conflicts, never a wrong merge); use Myers' diff if that comes up.
    if ((a.len + 1) *| (b.len + 1) > max_cells) {
        try edits.appendNTimes(gpa, .delete, a.len);
        try edits.appendNTimes(gpa, .insert, b.len);
        return;
    }
    const n = a.len;
    const m = b.len;
    const w = m + 1;
    // dp[i*w + j] = length of the LCS of a[i..] and b[j..]
    const dp = try gpa.alloc(u32, (n + 1) * w);
    defer gpa.free(dp);
    @memset(dp, 0);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        var j: usize = m;
        while (j > 0) {
            j -= 1;
            dp[i * w + j] = if (std.mem.eql(u8, a[i], b[j]))
                dp[(i + 1) * w + j + 1] + 1
            else
                @max(dp[(i + 1) * w + j], dp[i * w + j + 1]);
        }
    }

    i = 0;
    var j: usize = 0;
    while (i < n or j < m) {
        if (i < n and j < m and std.mem.eql(u8, a[i], b[j])) {
            try edits.append(gpa, .equal);
            i += 1;
            j += 1;
        } else if (i < n and (j == m or dp[(i + 1) * w + j] >= dp[i * w + j + 1])) {
            try edits.append(gpa, .delete);
            i += 1;
        } else {
            try edits.append(gpa, .insert);
            j += 1;
        }
    }
}

pub fn hunks(gpa: Allocator, a: []const []const u8, b: []const []const u8) ![]Hunk {
    const edits = try diffLines(gpa, a, b);
    defer gpa.free(edits);
    var out: std.ArrayList(Hunk) = .empty;
    errdefer out.deinit(gpa);
    var ai: usize = 0;
    var bi: usize = 0;
    var k: usize = 0;
    while (k < edits.len) {
        if (edits[k] == .equal) {
            ai += 1;
            bi += 1;
            k += 1;
            continue;
        }
        var h: Hunk = .{ .a_start = ai, .a_end = ai, .b_start = bi, .b_end = bi };
        while (k < edits.len and edits[k] != .equal) : (k += 1) {
            switch (edits[k]) {
                .delete => ai += 1,
                .insert => bi += 1,
                .equal => unreachable,
            }
        }
        h.a_end = ai;
        h.b_end = bi;
        try out.append(gpa, h);
    }
    return out.toOwnedSlice(gpa);
}

/// Append a unified diff of one file to `out`.
pub fn unified(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    path: []const u8,
    existed: bool,
    exists: bool,
    a_text: []const u8,
    b_text: []const u8,
) !void {
    const a = try splitLines(gpa, a_text);
    defer gpa.free(a);
    const b = try splitLines(gpa, b_text);
    defer gpa.free(b);
    const hs = try hunks(gpa, a, b);
    defer gpa.free(hs);

    try out.print(gpa, "--- {s}{s}\n+++ {s}{s}\n", .{
        if (existed) "a/" else "", if (existed) path else "/dev/null",
        if (exists) "b/" else "",  if (exists) path else "/dev/null",
    });
    const ctx = 2;
    var g: usize = 0;
    while (g < hs.len) {
        // Hunks whose context would overlap are printed together.
        var last = g;
        while (last + 1 < hs.len and hs[last + 1].a_start - hs[last].a_end <= 2 * ctx) last += 1;
        const first = hs[g];
        const end = hs[last];
        const a_lo = first.a_start -| ctx;
        const a_hi = @min(a.len, end.a_end + ctx);
        const b_lo = first.b_start - (first.a_start - a_lo);
        const b_hi = end.b_end + (a_hi - end.a_end);
        // Like git, an empty range is written as starting at the line before it.
        const a_len = a_hi - a_lo;
        const b_len = b_hi - b_lo;
        try out.print(gpa, "@@ -{d},{d} +{d},{d} @@\n", .{
            if (a_len == 0) a_lo else a_lo + 1, a_len,
            if (b_len == 0) b_lo else b_lo + 1, b_len,
        });
        var pos = a_lo;
        for (hs[g .. last + 1]) |h| {
            for (a[pos..h.a_start]) |l| try out.print(gpa, " {s}\n", .{l});
            for (a[h.a_start..h.a_end]) |l| try out.print(gpa, "-{s}\n", .{l});
            for (b[h.b_start..h.b_end]) |l| try out.print(gpa, "+{s}\n", .{l});
            pos = h.a_end;
        }
        for (a[pos..a_hi]) |l| try out.print(gpa, " {s}\n", .{l});
        g = last + 1;
    }
}

test "hunks find changed regions" {
    const gpa = std.testing.allocator;
    const a = try splitLines(gpa, "a\nb\nc\nd\n");
    defer gpa.free(a);
    const b = try splitLines(gpa, "a\nB\nc\nd\ne\n");
    defer gpa.free(b);
    const hs = try hunks(gpa, a, b);
    defer gpa.free(hs);
    try std.testing.expectEqual(@as(usize, 2), hs.len);
    try std.testing.expectEqual(Hunk{ .a_start = 1, .a_end = 2, .b_start = 1, .b_end = 2 }, hs[0]);
    try std.testing.expectEqual(Hunk{ .a_start = 4, .a_end = 4, .b_start = 4, .b_end = 5 }, hs[1]);
}
