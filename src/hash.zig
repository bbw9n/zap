//! Content addressing. Every object is named by the hash of its kind and bytes,
//! so an object can never change once stored and any tier can cache it freely.

const std = @import("std");

pub const Hash = [32]u8;

pub const Kind = enum { blob, tree, changeset };

pub fn of(kind: Kind, bytes: []const u8) Hash {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(@tagName(kind));
    h.update(&[_]u8{0});
    h.update(bytes);
    return h.finalResult();
}

pub fn eql(a: Hash, b: Hash) bool {
    return std.mem.eql(u8, &a, &b);
}

pub fn optEql(a: ?Hash, b: ?Hash) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return eql(a.?, b.?);
}

pub fn hex(h: Hash) [64]u8 {
    return std.fmt.bytesToHex(h, .lower);
}

/// First 4 bytes as hex, for display.
pub fn short(h: Hash) [8]u8 {
    return std.fmt.bytesToHex(h[0..4].*, .lower);
}

pub fn parseHex(s: []const u8) !Hash {
    if (s.len != 64) return error.InvalidHash;
    var out: Hash = undefined;
    _ = try std.fmt.hexToBytes(&out, s);
    return out;
}

test "same bytes, same name; different kind, different name" {
    const a = of(.blob, "hello\n");
    try std.testing.expect(eql(a, of(.blob, "hello\n")));
    try std.testing.expect(!eql(a, of(.tree, "hello\n")));
    try std.testing.expect(eql(a, try parseHex(&hex(a))));
}
