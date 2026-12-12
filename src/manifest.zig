//! Decode with the same std.Build.Cache types and digest construction used by
//! this compiler's Maker.cacheCatOne. The binary format is version-specific.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("common.zig");
const Cache = std.Build.Cache;
const File = Cache.Manifest.File;
pub const Hash = Cache.HexDigest;

pub fn supported(version: c.Str) bool {
    return c.eq(version, builtin.zig_version_string);
}

pub const Snapshot = struct {
    outputs: std.AutoHashMapUnmanaged(Hash, Hash) = .empty,
    live: std.AutoHashMapUnmanaged(Hash, void) = .empty,

    // Files in the manifest have their own content digests. These are NOT
    // output keys. Only record references in paths with an o/<hash> segment.
    fn dependencies(self: *Snapshot, a: std.mem.Allocator, path: c.Str) !void {
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var under_o = false;
        while (parts.next()) |part| {
            if (under_o and c.isHash(part)) try self.live.put(a, part[0..32].*, {});
            under_o = c.eq(part, "o");
        }
    }

    fn parse(self: *Snapshot, a: std.mem.Allocator, key: Hash, bytes: c.Str) !void {
        if (bytes.len == 0 or bytes[bytes.len - 1] != 0) return error.IncompleteManifest;
        var input: Cache.BinDigest = undefined;
        _ = try std.fmt.hexToBytes(&input, &key);
        var hash = Cache.hasher_init;
        hash.update(&input);
        var pos: usize = 0;
        while (pos < bytes.len - 1) {
            const offset: File.Offset = @fromBackingInt(@intCast(pos));
            const file = try offset.getFallibleConst(bytes);
            const path = try offset.pathFallible(bytes);
            if (path.len == 0) return error.InvalidFormat;
            pos += File.sizeOf(path.len);
            if (pos >= bytes.len) return error.IncompleteManifest;
            hash.update(&file.digest);
            try self.dependencies(a, path);
        }
        var result: Cache.BinDigest = undefined;
        hash.final(&result);
        const output = Cache.binToHex(result);
        try self.outputs.put(a, key, output);
        try self.live.put(a, output, {});
        // Some steps use the input key directly.
        try self.live.put(a, key, {});
    }

    pub fn read(app: c.App, cache: c.Dir) !Snapshot {
        return scan(app, cache, null, null);
    }

    // Inspection and moves can use positive references only. Do not expose
    // the input/output map as a snapshot suitable for history or GC.
    pub const Inspection = struct {
        live: std.AutoHashMapUnmanaged(Hash, void),
        empty: usize,
    };

    pub fn inspect(app: c.App, cache: c.Dir) !Inspection {
        var empty: usize = 0;
        const snapshot = try scan(app, cache, &empty, null);
        return .{ .live = snapshot.live, .empty = empty };
    }

    // Keep every manifest exclusively locked until the caller has finished
    // moving the directory. A shared lock can indicate an active cache hit.
    pub fn forMove(app: c.App, cache: c.Dir, locks: *std.ArrayList(std.Io.File)) !Inspection {
        var empty: usize = 0;
        const snapshot = try scan(app, cache, &empty, locks);
        return .{ .live = snapshot.live, .empty = empty };
    }

    fn scan(app: c.App, cache: c.Dir, empty: ?*usize, locks: ?*std.ArrayList(std.Io.File)) !Snapshot {
        const h = try cache.openDir(app.io, "h", c.open_options);
        defer h.close(app.io);
        var snapshot: Snapshot = .{};
        var iter = h.iterate();
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(app.alloc);
        while (try iter.next(app.io)) |entry| {
            if (entry.kind != .file) return error.InvalidManifest;
            if (c.eq(entry.name, "timestamp")) continue;
            if (!c.isHash(entry.name)) return error.InvalidManifest;
            if (locks) |held| try held.ensureUnusedCapacity(app.alloc, 1);
            const file = try h.openFile(app.io, entry.name, .{
                .follow_symlinks = false,
                .lock = if (locks != null) .exclusive else .shared,
                .lock_nonblocking = true,
            });
            if (locks) |held| held.appendAssumeCapacity(file);
            defer if (locks == null) file.close(app.io);
            const st = try file.stat(app.io);
            if (st.kind != .file or st.size > 32 * c.mib) return error.InvalidManifest;
            if (st.size == 0) {
                const skipped = empty orelse return error.IncompleteManifest;
                skipped.* += 1;
                continue;
            }
            try buffer.resize(app.alloc, @intCast(st.size));
            if (try file.readPositionalAll(app.io, buffer.items, 0) != st.size) return error.IncompleteManifest;
            try snapshot.parse(app.alloc, entry.name[0..32].*, buffer.items);
        }
        if (snapshot.outputs.count() == 0) return error.NoManifests;
        return snapshot;
    }
};

test "empty, truncated and unterminated manifests are not a snapshot" {
    var snapshot: Snapshot = .{};
    const key: Hash = @splat('a');
    const a = std.testing.allocator;
    try std.testing.expectError(error.IncompleteManifest, snapshot.parse(a, key, ""));
    try std.testing.expectError(error.InvalidFormat, snapshot.parse(a, key, "short\x00"));
    try std.testing.expectError(error.IncompleteManifest, snapshot.parse(a, key, "x"));
}

test "only object paths qualify as dependencies" {
    var snapshot: Snapshot = .{};
    const a = std.testing.allocator;
    defer snapshot.live.deinit(a);
    try snapshot.dependencies(a, "/cache/o/0123456789abcdef0123456789abcdef/dep.zig");
    try snapshot.dependencies(a, "other/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/main.zig");
    try std.testing.expectEqual(1, snapshot.live.count());
    try std.testing.expect(snapshot.live.contains("0123456789abcdef0123456789abcdef".*));
}
