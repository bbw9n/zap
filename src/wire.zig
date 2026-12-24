//! Binary encoding shared by the RPC protocol, the server's log and the
//! checkout state file. The layout follows from the Zig type: integers are
//! little-endian, slices are length-prefixed, optionals and unions carry a tag
//! byte. File contents pass through as raw bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Largest message, and so the largest file.
pub const max_frame = 64 << 20;

pub fn encode(w: *Writer, v: anytype) Writer.Error!void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.writeByte(@intFromBool(v)),
        .int => try w.writeInt(u64, v, .little),
        .@"enum" => try w.writeByte(@backingInt(v)),
        .optional => if (v) |x| {
            try w.writeByte(1);
            try encode(w, x);
        } else try w.writeByte(0),
        .array => |info| {
            comptime std.debug.assert(info.child == u8);
            try w.writeAll(&v);
        },
        .pointer => |info| {
            comptime std.debug.assert(info.size == .slice);
            try w.writeInt(u64, v.len, .little);
            if (info.child == u8) return w.writeAll(v);
            for (v) |x| try encode(w, x);
        },
        .@"struct" => |info| inline for (info.field_names) |name| try encode(w, @field(v, name)),
        .@"union" => switch (v) {
            inline else => |x, tag| {
                try w.writeByte(@backingInt(tag));
                try encode(w, x);
            },
        },
        else => @compileError("no wire encoding for " ++ @typeName(T)),
    }
}

pub const DecodeError = error{ Malformed, OutOfMemory };

/// Read a `T` from the front of `buf`. Byte slices in the result point into
/// the buffer. Input is untrusted: every length is checked against what is left.
pub fn decode(comptime T: type, buf: *[]const u8, arena: Allocator) DecodeError!T {
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return (try takeByte(buf)) != 0,
        .int => return std.math.cast(T, try takeInt(buf)) orelse error.Malformed,
        .@"enum" => return std.enums.fromInt(T, try takeByte(buf)) orelse error.Malformed,
        .optional => |info| return if (try takeByte(buf) == 0) null else try decode(info.child, buf, arena),
        .array => |info| return (try take(buf, info.len))[0..info.len].*,
        .pointer => |info| {
            const n = try takeInt(buf);
            if (n > buf.len) return error.Malformed; // Every element is at least one byte.
            if (info.child == u8) return take(buf, @intCast(n));
            var out: std.ArrayList(info.child) = .empty;
            for (0..@intCast(n)) |_| try out.append(arena, try decode(info.child, buf, arena));
            return out.items;
        },
        .@"struct" => |info| {
            var out: T = undefined;
            inline for (info.field_names, info.field_types) |name, F| @field(out, name) = try decode(F, buf, arena);
            return out;
        },
        .@"union" => |info| switch (try decode(info.tag_type.?, buf, arena)) {
            inline else => |tag| return @unionInit(T, @tagName(tag), try decode(@FieldType(T, @tagName(tag)), buf, arena)),
        },
        else => @compileError("no wire encoding for " ++ @typeName(T)),
    }
}

fn take(buf: *[]const u8, n: usize) error{Malformed}![]const u8 {
    if (n > buf.len) return error.Malformed;
    defer buf.* = buf.*[n..];
    return buf.*[0..n];
}

fn takeByte(buf: *[]const u8) error{Malformed}!u8 {
    return (try take(buf, 1))[0];
}

fn takeInt(buf: *[]const u8) error{Malformed}!u64 {
    return std.mem.readInt(u64, (try take(buf, 8))[0..8], .little);
}

pub fn writeFrame(w: *Writer, payload: []const u8) !void {
    if (payload.len > max_frame) return error.MessageTooLarge;
    try w.writeInt(u32, @intCast(payload.len), .little);
    try w.writeAll(payload);
    try w.flush();
}

pub fn readFrame(r: *Reader, arena: Allocator) ![]const u8 {
    const len = std.mem.readInt(u32, try r.takeArray(4), .little);
    if (len > max_frame) return error.MessageTooLarge;
    const buf = try arena.alloc(u8, len);
    try r.readSliceAll(buf);
    return buf;
}

test "values survive a round trip and truncated input is an error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const T = struct {
        n: u32,
        h: ?[4]u8,
        names: []const []const u8,
        u: union(enum) { none, text: []const u8 },
    };
    const v: T = .{ .n = 7, .h = "abcd".*, .names = &.{ "x", "" }, .u = .{ .text = "\x00\xff\n" } };
    var out: Writer.Allocating = .init(arena);
    try encode(&out.writer, v);
    var buf: []const u8 = out.written();
    try std.testing.expectEqualDeep(v, try decode(T, &buf, arena));
    try std.testing.expectEqual(@as(usize, 0), buf.len);
    for (0..out.written().len) |n| {
        buf = out.written()[0..n];
        try std.testing.expectError(error.Malformed, decode(T, &buf, arena));
    }
}
