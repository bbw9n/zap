//! Line-based three-way merge, run on the server during rebases.

const std = @import("std");
const Allocator = std.mem.Allocator;
const textdiff = @import("textdiff.zig");
const Hunk = textdiff.Hunk;

pub const Conflict = struct {
    /// Overlapping region in the base file, as 0-based line indices [start, end).
    base_start: usize,
    base_end: usize,
};

pub const Result = union(enum) {
    /// Merged file contents, owned by the caller.
    clean: []u8,
    conflict: Conflict,
};

fn overlaps(o: Hunk, t: Hunk) bool {
    // Two insertions at the same point can't be ordered automatically.
    if (o.a_start == o.a_end and t.a_start == t.a_end) return o.a_start == t.a_start;
    return o.a_start < t.a_end and t.a_start < o.a_end;
}

fn sameLines(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |l, r| {
        if (!std.mem.eql(u8, l, r)) return false;
    }
    return true;
}

/// Merge `theirs` into `ours`, both edited from `base`. Edits to disjoint
/// regions combine. Edits to overlapping regions are a conflict unless both
/// sides made exactly the same edit.
pub fn merge3(gpa: Allocator, base_text: []const u8, ours_text: []const u8, theirs_text: []const u8) !Result {
    if (trivial(base_text, ours_text, theirs_text)) |text| return .{ .clean = try gpa.dupe(u8, text) };
    if (isBinary(base_text) or isBinary(ours_text) or isBinary(theirs_text))
        return .{ .conflict = .{ .base_start = 0, .base_end = 0 } };
    const base = try textdiff.splitLines(gpa, base_text);
    defer gpa.free(base);
    const ours = try textdiff.splitLines(gpa, ours_text);
    defer gpa.free(ours);
    const theirs = try textdiff.splitLines(gpa, theirs_text);
    defer gpa.free(theirs);
    const ho = try textdiff.hunks(gpa, base, ours);
    defer gpa.free(ho);
    const ht = try textdiff.hunks(gpa, base, theirs);
    defer gpa.free(ht);

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(gpa);
    var cursor: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < ho.len or j < ht.len) {
        const Pick = enum { ours, theirs, both };
        var pick: Pick = undefined;
        if (i >= ho.len) {
            pick = .theirs;
        } else if (j >= ht.len) {
            pick = .ours;
        } else {
            const o = ho[i];
            const t = ht[j];
            if (overlaps(o, t)) {
                const same = o.a_start == t.a_start and o.a_end == t.a_end and
                    sameLines(ours[o.b_start..o.b_end], theirs[t.b_start..t.b_end]);
                if (!same) return .{ .conflict = .{
                    .base_start = @min(o.a_start, t.a_start),
                    .base_end = @max(o.a_end, t.a_end),
                } };
                pick = .both;
            } else if (o.a_start < t.a_start or (o.a_start == t.a_start and o.a_end <= t.a_end)) {
                pick = .ours;
            } else {
                pick = .theirs;
            }
        }
        const h = if (pick == .theirs) ht[j] else ho[i];
        const lines = if (pick == .theirs) theirs else ours;
        try out.appendSlice(gpa, base[cursor..h.a_start]);
        try out.appendSlice(gpa, lines[h.b_start..h.b_end]);
        cursor = h.a_end;
        switch (pick) {
            .ours => i += 1,
            .theirs => j += 1,
            .both => {
                i += 1;
                j += 1;
            },
        }
    }
    try out.appendSlice(gpa, base[cursor..]);
    var bytes = try textdiff.joinLines(gpa, out.items);
    if (bytes.len > 0 and !finalNewline(base_text, ours_text, theirs_text)) {
        errdefer gpa.free(bytes);
        bytes = try gpa.realloc(bytes, bytes.len - 1);
    }
    return .{ .clean = bytes };
}

/// The answer when at most one side changed, or both made the same change.
fn trivial(base: []const u8, ours: []const u8, theirs: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, ours, theirs) or std.mem.eql(u8, base, theirs)) return ours;
    if (std.mem.eql(u8, base, ours)) return theirs;
    return null;
}

pub fn isBinary(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, 0) != null;
}

/// Lines don't carry their '\n', so whether the last one had it is merged separately.
fn finalNewline(base: []const u8, ours: []const u8, theirs: []const u8) bool {
    const o = std.mem.endsWith(u8, ours, "\n");
    return if (o != std.mem.endsWith(u8, base, "\n")) o else std.mem.endsWith(u8, theirs, "\n");
}

/// Merge for a person or agent to finish: overlapping edits keep both sides
/// between conflict markers. Only call this after `merge3` reported a conflict.
/// Text only.
pub fn mergeMarked(gpa: Allocator, base_text: []const u8, ours_text: []const u8, theirs_text: []const u8) ![]u8 {
    const base = try textdiff.splitLines(gpa, base_text);
    defer gpa.free(base);
    const ours = try textdiff.splitLines(gpa, ours_text);
    defer gpa.free(ours);
    const theirs = try textdiff.splitLines(gpa, theirs_text);
    defer gpa.free(theirs);
    const ho = try textdiff.hunks(gpa, base, ours);
    defer gpa.free(ho);
    const ht = try textdiff.hunks(gpa, base, theirs);
    defer gpa.free(ht);

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(gpa);
    var cursor: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < ho.len or j < ht.len) {
        const from_ours = j >= ht.len or (i < ho.len and
            (ho[i].a_start < ht[j].a_start or (ho[i].a_start == ht[j].a_start and ho[i].a_end <= ht[j].a_end)));
        // Grow the region until no hunk on either side overlaps it.
        var region = if (from_ours) ho[i] else ht[j];
        const oi = i;
        const tj = j;
        while (true) {
            const h = if (i < ho.len and overlaps(region, ho[i])) blk: {
                i += 1;
                break :blk ho[i - 1];
            } else if (j < ht.len and overlaps(region, ht[j])) blk: {
                j += 1;
                break :blk ht[j - 1];
            } else break;
            region.a_start = @min(region.a_start, h.a_start);
            region.a_end = @max(region.a_end, h.a_end);
        }
        try out.appendSlice(gpa, base[cursor..region.a_start]);
        cursor = region.a_end;
        const o = side(ours, ho[oi..i], region);
        const t = side(theirs, ht[tj..j], region);
        if (tj == j or (oi != i and sameLines(o, t))) {
            try out.appendSlice(gpa, o);
        } else if (oi == i) {
            try out.appendSlice(gpa, t);
        } else {
            try out.append(gpa, "<<<<<<< main");
            try out.appendSlice(gpa, o);
            try out.append(gpa, "=======");
            try out.appendSlice(gpa, t);
            try out.append(gpa, ">>>>>>> yours");
        }
    }
    try out.appendSlice(gpa, base[cursor..]);
    return textdiff.joinLines(gpa, out.items);
}

/// One side's version of a base region that covers exactly `hs`.
fn side(lines: []const []const u8, hs: []const Hunk, region: Hunk) []const []const u8 {
    if (hs.len == 0) return &.{};
    const last = hs[hs.len - 1];
    return lines[hs[0].b_start - (hs[0].a_start - region.a_start) .. last.b_end + (region.a_end - last.a_end)];
}

test "disjoint edits merge cleanly" {
    const gpa = std.testing.allocator;
    const r = try merge3(gpa, "1\n2\n3\n4\n5\n", "ONE\n2\n3\n4\n5\n", "1\n2\n3\n4\nFIVE\n");
    try std.testing.expectEqualStrings("ONE\n2\n3\n4\nFIVE\n", r.clean);
    gpa.free(r.clean);
}

test "overlapping edits conflict, identical edits don't" {
    const gpa = std.testing.allocator;
    const r = try merge3(gpa, "1\n2\n3\n", "1\nX\n3\n", "1\nY\n3\n");
    try std.testing.expectEqual(Conflict{ .base_start = 1, .base_end = 2 }, r.conflict);

    const same = try merge3(gpa, "1\n2\n3\n", "1\nX\n3\n", "1\nX\n3\n");
    try std.testing.expectEqualStrings("1\nX\n3\n", same.clean);
    gpa.free(same.clean);

    const ins = try merge3(gpa, "1\n2\n", "1\n2\na\n", "1\n2\nb\n");
    try std.testing.expect(ins == .conflict);
}

test "marked merge keeps clean edits and both sides of a conflict" {
    const gpa = std.testing.allocator;
    // Their one edit of lines 2-4 spans two separate edits of ours; line 6 merges cleanly.
    const m = try mergeMarked(gpa, "1\n2\n3\n4\n5\n6\n", "1\nA\n3\nB\n5\n6\n", "1\nX\nY\nZ\n5\nsix\n");
    defer gpa.free(m);
    try std.testing.expectEqualStrings("1\n<<<<<<< main\nA\n3\nB\n=======\nX\nY\nZ\n>>>>>>> yours\n5\nsix\n", m);

    const ins = try mergeMarked(gpa, "1\n", "1\na\n", "1\nb\n");
    defer gpa.free(ins);
    try std.testing.expectEqualStrings("1\n<<<<<<< main\na\n=======\nb\n>>>>>>> yours\n", ins);
}

test "binary files conflict and a missing final newline survives" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try merge3(gpa, "a\x00\nb\n", "A\x00\nb\n", "a\x00\nB\n") == .conflict);
    const r = try merge3(gpa, "1\n2\n3", "ONE\n2\n3", "1\n2\nTHREE");
    defer gpa.free(r.clean);
    try std.testing.expectEqualStrings("ONE\n2\nTHREE", r.clean);
}
