//! Test entry point: pulls in every module's tests.

pub const hash = @import("hash.zig");
pub const store = @import("store.zig");
pub const tree = @import("tree.zig");
pub const changeset = @import("changeset.zig");
pub const meta = @import("meta.zig");
pub const derived = @import("derived.zig");
pub const textdiff = @import("textdiff.zig");
pub const merge = @import("merge.zig");
pub const cache = @import("cache.zig");
pub const server = @import("server.zig");
pub const client = @import("client.zig");
pub const sync = @import("sync.zig");
pub const wire = @import("wire.zig");
pub const s3 = @import("s3.zig");
pub const ignore = @import("ignore.zig");
pub const persist = @import("persist.zig");
pub const rpc = @import("rpc.zig");
pub const cli = @import("cli.zig");
pub const workspace = @import("workspace.zig");
pub const mount = @import("mount.zig");
pub const nfs = @import("nfs.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
