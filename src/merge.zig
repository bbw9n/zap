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
    return .{ .clean = try textdiff.joinLines(gpa, out.items) };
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
