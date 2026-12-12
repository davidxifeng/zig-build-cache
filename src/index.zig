//! Bounded, checksummed metadata stored under the managed local directory.
const std = @import("std");
const c = @import("common.zig");
pub const max_bytes = 16 * c.mib;

fn checksum(bytes: c.Str) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn read(app: c.App, local: c.Dir, filename: c.Str) !?c.Str {
    const st = local.statFile(app.io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (st.kind != .file or st.nlink != 1 or st.size > max_bytes) return error.InvalidIndex;
    const file = try local.openFile(app.io, filename, .{ .follow_symlinks = false });
    defer file.close(app.io);
    const bytes = try app.alloc.alloc(u8, @intCast(st.size));
    if (try file.readPositionalAll(app.io, bytes, 0) != bytes.len) return error.InvalidIndex;
    if (bytes.len < 65 or bytes[64] != '\n' or !c.eq(&checksum(bytes[65..]), bytes[0..64]))
        return error.InvalidIndex;
    return bytes[65..];
}

pub fn write(app: c.App, local: c.Dir, filename: c.Str, body: c.Str) !void {
    if (body.len + 65 > max_bytes) return error.IndexTooLarge;
    var file = try local.createFileAtomic(app.io, filename, .{ .replace = true });
    defer file.deinit(app.io);
    try file.file.writeStreamingAll(app.io, &checksum(body));
    try file.file.writeStreamingAll(app.io, "\n");
    try file.file.writeStreamingAll(app.io, body);
    try file.replace(app.io);
}
