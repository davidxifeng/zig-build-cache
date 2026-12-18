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

// Retained through the caller's operation, including the last deletion.
pub const Locks = struct {
    files: std.ArrayList(std.Io.File) = .empty,
    budget: c.DescriptorBudget = .{},
    additional: usize = 0,

    pub fn prepare(self: *Locks) void {
        self.budget.prepare(self.additional + self.files.items.len);
    }

    pub fn release(self: *Locks, app: c.App) void {
        for (self.files.items) |file| file.close(app.io);
        self.files.deinit(app.alloc);
    }
};

pub const Record = struct {
    key: Hash,
    output: Hash,
    mtime: i128,
    size: u64,
    deps: []const Hash,
};

pub const Snapshot = struct {
    empty: usize = 0,
    complete: usize = 0,
    live: std.AutoHashMapUnmanaged(Hash, void) = .empty,
    empty_keys: std.AutoHashMapUnmanaged(Hash, void) = .empty,
    records: std.ArrayList(Record) = .empty,

    pub fn isLive(self: *const Snapshot, key: Hash) bool {
        return self.live.contains(key) or self.empty_keys.contains(key);
    }

    // Files in the manifest have their own content digests. These are NOT
    // output keys. Only record references in paths with an o/<hash> segment.
    pub fn dependencies(self: *Snapshot, a: std.mem.Allocator, path: c.Str) !void {
        try self.collectDependencies(a, path, null);
    }

    fn collectDependencies(self: *Snapshot, a: std.mem.Allocator, path: c.Str, out: ?*std.ArrayList(Hash)) !void {
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var under_o = false;
        while (parts.next()) |part| {
            if (under_o and c.isHash(part)) {
                const dep = part[0..32].*;
                try self.live.put(a, dep, {});
                if (out) |list| try list.append(a, dep);
            }
            under_o = c.eq(part, "o");
        }
    }

    // Populate only path dependencies so callers can distinguish direct
    // ownership from a reference by another task.
    pub fn decode(self: *Snapshot, a: std.mem.Allocator, key: Hash, bytes: c.Str) !Hash {
        return self.decodeDeps(a, key, bytes, null);
    }

    fn decodeDeps(self: *Snapshot, a: std.mem.Allocator, key: Hash, bytes: c.Str, out: ?*std.ArrayList(Hash)) !Hash {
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
            try self.collectDependencies(a, path, out);
        }
        var result: Cache.BinDigest = undefined;
        hash.final(&result);
        return Cache.binToHex(result);
    }

    fn parse(self: *Snapshot, a: std.mem.Allocator, key: Hash, bytes: c.Str) !void {
        _ = try self.parseRecord(a, key, bytes, null);
    }

    fn parseRecord(self: *Snapshot, a: std.mem.Allocator, key: Hash, bytes: c.Str, out: ?*std.ArrayList(Hash)) !Hash {
        const output = try self.decodeDeps(a, key, bytes, out);
        self.complete += 1;
        try self.live.put(a, output, {});
        // Some steps use the input key directly.
        try self.live.put(a, key, {});
        return output;
    }

    pub fn inspect(app: c.App, cache: c.Dir, locks: ?*Locks) !Snapshot {
        return inspectMode(app, cache, locks, false);
    }

    pub fn inspectRecords(app: c.App, cache: c.Dir, locks: *Locks) !Snapshot {
        return inspectMode(app, cache, locks, true);
    }

    fn inspectMode(app: c.App, cache: c.Dir, locks: ?*Locks, track_records: bool) !Snapshot {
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
            if (locks) |held| held.prepare();
            const file = try h.openFile(app.io, entry.name, .{
                .follow_symlinks = false,
                .lock = if (locks == null) .shared else .exclusive,
                .lock_nonblocking = true,
            });
            var retained = false;
            defer if (!retained) file.close(app.io);
            const st = try file.stat(app.io);
            if (st.kind != .file or st.nlink != 1 or st.size > 32 * c.mib) return error.InvalidManifest;
            if (locks) |held| {
                try held.files.append(app.alloc, file);
                retained = true;
            }
            // Zig Manifest.checkLocked treats zero bytes as an unfinished
            // miss. A single NUL is a valid, finalized no-input manifest.
            if (st.size == 0) {
                snapshot.empty += 1;
                try snapshot.empty_keys.put(app.alloc, entry.name[0..32].*, {});
                continue;
            }
            try buffer.resize(app.alloc, @intCast(st.size));
            if (try file.readPositionalAll(app.io, buffer.items, 0) != st.size) return error.IncompleteManifest;
            const key = entry.name[0..32].*;
            if (track_records) {
                var deps: std.ArrayList(Hash) = .empty;
                const output = try snapshot.parseRecord(app.alloc, key, buffer.items, &deps);
                try snapshot.records.append(app.alloc, .{
                    .key = key,
                    .output = output,
                    .mtime = st.mtime.nanoseconds,
                    .size = st.size,
                    .deps = deps.items,
                });
            } else {
                try snapshot.parse(app.alloc, key, buffer.items);
            }
        }
        if (snapshot.complete == 0) {
            if (snapshot.empty != 0) return error.IncompleteManifest;
            return error.NoManifests;
        }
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

test "only recognized object paths qualify as dependencies" {
    var snapshot: Snapshot = .{};
    const a = std.testing.allocator;
    defer snapshot.live.deinit(a);
    try snapshot.dependencies(a, "/cache/tmp/0123456789abcdef/root_zcu.o");
    try snapshot.dependencies(a, "other/5555555555555555");
    try snapshot.dependencies(a, "/cache/o/0123456789abcdef0123456789abcdef/dep.zig");
    try snapshot.dependencies(a, "other/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/main.zig");
    try std.testing.expectEqual(1, snapshot.live.count());
    try std.testing.expect(snapshot.live.contains("0123456789abcdef0123456789abcdef".*));
}

test "a finalized no-input manifest is distinct from a zero-byte file" {
    const a = std.testing.allocator;
    var snapshot: Snapshot = .{};
    defer snapshot.live.deinit(a);
    const key: Hash = @splat('a');
    try snapshot.parse(a, key, "\x00");
    try std.testing.expectEqual(1, snapshot.complete);
    try std.testing.expect(snapshot.live.contains(key));
    try std.testing.expectEqual(2, snapshot.live.count());
    try std.testing.expectEqual(0, snapshot.empty);
}
