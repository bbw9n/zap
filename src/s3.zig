//! A `Bucket` on S3 or anything that speaks its protocol. Three requests are
//! enough: GET, HEAD, and PUT with an optional `If-None-Match: *`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const persist = @import("persist.zig");

pub const S3 = struct {
    http: std.http.Client,
    /// Scheme, host and maybe a port, with no slash at the end.
    endpoint: []const u8,
    bucket: []const u8,
    /// Goes in front of every key. Empty, or ends with a slash.
    prefix: []const u8,
    region: []const u8,
    key_id: []const u8,
    secret: []const u8,
    token: ?[]const u8,

    /// `url` is s3://bucket or s3://bucket/some/prefix. The rest comes from the
    /// usual AWS environment variables.
    pub fn init(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, url: []const u8) !S3 {
        const rest = std.mem.cutPrefix(u8, url, "s3://") orelse return error.BadBucketUrl;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const bucket = rest[0..slash];
        const prefix = std.mem.trim(u8, rest[slash..], "/");
        if (bucket.len == 0) return error.BadBucketUrl;
        // Nothing here needs URL encoding, so the signature can use keys as they are.
        for (rest) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._/", c) == null) return error.BadBucketUrl;
        const region = env.get("AWS_REGION") orelse env.get("AWS_DEFAULT_REGION") orelse "us-east-1";
        const endpoint = env.get("AWS_ENDPOINT_URL") orelse try std.fmt.allocPrint(arena, "https://s3.{s}.amazonaws.com", .{region});
        return .{
            .http = .{ .allocator = gpa, .io = io },
            .endpoint = std.mem.trimEnd(u8, endpoint, "/"),
            .bucket = bucket,
            .prefix = if (prefix.len == 0) "" else try std.fmt.allocPrint(arena, "{s}/", .{prefix}),
            .region = region,
            .key_id = env.get("AWS_ACCESS_KEY_ID") orelse return error.NoCredentials,
            .secret = env.get("AWS_SECRET_ACCESS_KEY") orelse return error.NoCredentials,
            .token = env.get("AWS_SESSION_TOKEN"),
        };
    }

    pub fn deinit(self: *S3) void {
        self.http.deinit();
    }

    pub fn bucketApi(self: *S3) persist.Bucket {
        return .{ .ptr = self, .getFn = get, .sizeFn = size, .putFn = put };
    }

    fn get(ptr: *anyopaque, gpa: Allocator, key: []const u8) anyerror!?[]const u8 {
        const self: *S3 = @ptrCast(@alignCast(ptr));
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const r = try self.request(.GET, key, "", false, &out);
        return switch (r.status) {
            .ok => try out.toOwnedSlice(),
            .not_found => null,
            else => failed(r.status, key),
        };
    }

    fn size(ptr: *anyopaque, key: []const u8) anyerror!?u64 {
        const self: *S3 = @ptrCast(@alignCast(ptr));
        const r = try self.request(.HEAD, key, "", false, null);
        return switch (r.status) {
            .ok => r.length orelse error.StorageError,
            .not_found => null,
            else => failed(r.status, key),
        };
    }

    fn put(ptr: *anyopaque, key: []const u8, bytes: []const u8, if_absent: bool) anyerror!bool {
        const self: *S3 = @ptrCast(@alignCast(ptr));
        const r = try self.request(.PUT, key, bytes, if_absent, null);
        return switch (r.status) {
            .ok, .created, .no_content => true,
            // 409: another conditional write to the key is in progress.
            .precondition_failed, .conflict => if (if_absent) false else failed(r.status, key),
            else => failed(r.status, key),
        };
    }

    fn failed(status: std.http.Status, key: []const u8) error{ AccessDenied, StorageError } {
        std.log.err("storage answered {d} for {s}", .{ @backingInt(status), key });
        return if (status == .forbidden or status == .unauthorized) error.AccessDenied else error.StorageError;
    }

    const Reply = struct { status: std.http.Status, length: ?u64 };

    /// Every request can be repeated safely: blobs are the same bytes each time,
    /// and a log entry that was written after all is found by the next catch-up.
    // ponytail: no timeout, so a hung connection blocks its caller; add one when std.http has them.
    fn request(self: *S3, method: std.http.Method, key: []const u8, body: []const u8, if_absent: bool, out: ?*Io.Writer.Allocating) !Reply {
        var attempt: u6 = 0;
        while (true) : (attempt += 1) {
            if (attempt > 0) try self.http.io.sleep(.fromMilliseconds(@as(i64, 100) << attempt), .awake);
            if (out) |o| o.clearRetainingCapacity();
            const r = self.once(method, key, body, if_absent, out) catch |err| {
                if (attempt < 4 and err != error.OutOfMemory) continue;
                return err;
            };
            if (attempt < 4 and (@backingInt(r.status) >= 500 or r.status == .too_many_requests)) continue;
            return r;
        }
    }

    fn once(self: *S3, method: std.http.Method, key: []const u8, body: []const u8, if_absent: bool, out: ?*Io.Writer.Allocating) !Reply {
        var arena_state = std.heap.ArenaAllocator.init(self.http.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const path = try std.fmt.allocPrint(arena, "/{s}/{s}{s}", .{ self.bucket, self.prefix, key });
        const uri = try std.Uri.parse(try std.fmt.allocPrint(arena, "{s}{s}", .{ self.endpoint, path }));
        const host = self.endpoint[(std.mem.indexOf(u8, self.endpoint, "://") orelse return error.BadEndpoint) + 3 ..];

        const date = amzDate(@intCast(Io.Timestamp.now(self.http.io, .real).toSeconds()));
        const body_hash = sha(body);
        var headers: std.ArrayList(std.http.Header) = .empty; // Sorted by name, as the signature needs.
        if (if_absent) try headers.append(arena, .{ .name = "if-none-match", .value = "*" });
        try headers.append(arena, .{ .name = "x-amz-content-sha256", .value = &body_hash });
        try headers.append(arena, .{ .name = "x-amz-date", .value = &date });
        if (self.token) |t| try headers.append(arena, .{ .name = "x-amz-security-token", .value = t });
        const auth = try self.authorization(arena, @tagName(method), path, host, headers.items, &body_hash, &date);

        var req = try self.http.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = headers.items,
            .headers = .{
                .host = .{ .override = host },
                .authorization = .{ .override = auth },
                .user_agent = .{ .override = "zap" },
                .accept_encoding = .omit,
            },
        });
        defer req.deinit();
        if (method == .PUT) {
            req.transfer_encoding = .{ .content_length = body.len };
            var w = try req.sendBodyUnflushed(&.{});
            try w.writer.writeAll(body);
            try w.end();
            try req.connection.?.flush();
        } else try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        const reply: Reply = .{ .status = response.head.status, .length = response.head.content_length };
        if (method != .HEAD) {
            const reader = response.reader(&.{});
            const n = if (out != null and reply.status == .ok) try reader.streamRemaining(&out.?.writer) else try reader.discardRemaining();
            // A connection that closes early must not pass for a short object.
            if (reply.length) |want| if (n != want) return error.EndOfStream;
        }
        return reply;
    }

    /// AWS Signature Version 4.
    fn authorization(self: *const S3, arena: Allocator, method: []const u8, path: []const u8, host: []const u8, headers: []const std.http.Header, body_hash: []const u8, date: *const [16]u8) ![]const u8 {
        var names: std.ArrayList(u8) = .empty;
        var lines: std.ArrayList(u8) = .empty;
        try names.appendSlice(arena, "host");
        try lines.print(arena, "host:{s}\n", .{host});
        for (headers) |h| {
            std.debug.assert(std.mem.lessThan(u8, "host", h.name));
            try names.print(arena, ";{s}", .{h.name});
            try lines.print(arena, "{s}:{s}\n", .{ h.name, h.value });
        }
        const canonical = try std.fmt.allocPrint(arena, "{s}\n{s}\n\n{s}\n{s}\n{s}", .{ method, path, lines.items, names.items, body_hash });
        const scope = try std.fmt.allocPrint(arena, "{s}/{s}/s3/aws4_request", .{ date[0..8], self.region });
        const to_sign = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ date, scope, &sha(canonical) });

        var k: [32]u8 = undefined;
        Hmac.create(&k, date[0..8], try std.fmt.allocPrint(arena, "AWS4{s}", .{self.secret}));
        for ([_][]const u8{ self.region, "s3", "aws4_request", to_sign }) |part| {
            const prev = k;
            Hmac.create(&k, part, &prev);
        }
        return std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256 Credential={s}/{s},SignedHeaders={s},Signature={s}", .{
            self.key_id, scope, names.items, &std.fmt.bytesToHex(k, .lower),
        });
    }
};

fn sha(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// 20130524T000000Z
fn amzDate(seconds: u64) [16]u8 {
    const t: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year = t.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = t.getDaySeconds();
    var buf: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year.year,             month.month.numeric(),    month.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
    }) catch unreachable;
    return buf;
}

test "signature matches the example in the AWS documentation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const s: S3 = .{
        .http = undefined,
        .endpoint = "",
        .bucket = "",
        .prefix = "",
        .region = "us-east-1",
        .key_id = "AKIAIOSFODNN7EXAMPLE", // The documentation's own example key.
        .secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        .token = null,
    };
    const date = amzDate(1369353600);
    try std.testing.expectEqualStrings("20130524T000000Z", &date);
    const empty = sha("");
    const auth = try s.authorization(arena_state.allocator(), "GET", "/test.txt", "examplebucket.s3.amazonaws.com", &.{
        .{ .name = "range", .value = "bytes=0-9" },
        .{ .name = "x-amz-content-sha256", .value = &empty },
        .{ .name = "x-amz-date", .value = &date },
    }, &empty, &date);
    try std.testing.expect(std.mem.endsWith(u8, auth, "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"));
}
