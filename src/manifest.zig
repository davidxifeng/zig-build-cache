//! Decode with the same std.Build.Cache types and digest construction used by
//! this compiler's Maker.cacheCatOne. The binary format is version-specific.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("common.zig");
const Cache = std.Build.Cache;
const scratch = @import("scratch.zig");
const File = Cache.Manifest.File;
pub const Hash = Cache.HexDigest;

pub fn supported(version: c.Str) bool {
    return c.eq(version, builtin.zig_version_string);
}

// Retained through the caller's operation, including the last deletion.
// Pressure sweeps and adoption keep all locks. Ordinary scans hold only
// unfinished files.
pub const Locks = struct {
    files: std.ArrayList(std.Io.File) = .empty,
    budget: c.DescriptorBudget = .{},
    additional: usize = 0,
    pressure: bool = false,
    retiring: bool = false,
    apply: bool = false,
    records: std.AutoHashMapUnmanaged(Hash, Record) = .empty,
    h_stat: ?std.Io.File.Stat = null,

    pub const Record = struct { file: std.Io.File, stat: std.Io.File.Stat };

    pub fn prepare(self: *Locks) void {
        self.budget.prepare(self.additional + self.files.items.len);
    }

    pub fn release(self: *Locks, app: c.App) void {
        for (self.files.items) |file| file.close(app.io);
        self.files.deinit(app.alloc);
        self.records.deinit(app.alloc);
    }
};

const Mode = union(enum) {
    inspect,
    managed: *Locks,
    move: *Locks,
};

pub const Snapshot = struct {
    live_tmp: std.AutoHashMapUnmanaged(scratch.Key, void) = .empty,
    unfinished: std.AutoHashMapUnmanaged(Hash, std.Io.File.Stat) = .empty,
    outputs: std.AutoHashMapUnmanaged(Hash, Hash) = .empty,
    live: std.AutoHashMapUnmanaged(Hash, void) = .empty,

    // Files in the manifest have their own content digests. These are NOT
    // output keys. Only record references in paths with an o/<hash> segment.
    pub fn dependencies(self: *Snapshot, a: std.mem.Allocator, path: c.Str) !void {
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var under_o = false;
        var under_tmp = false;
        while (parts.next()) |part| {
            if (under_o and c.isHash(part)) try self.live.put(a, part[0..32].*, {});
            if (under_tmp and scratch.isKey(part)) try self.live_tmp.put(a, part[0..16].*, {});
            under_o = c.eq(part, "o");
            under_tmp = c.eq(part, "tmp");
        }
    }

    // Populate only path dependencies so callers can distinguish direct
    // ownership from a reference by another task.
    pub fn decode(self: *Snapshot, a: std.mem.Allocator, key: Hash, bytes: c.Str) !Hash {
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
        return Cache.binToHex(result);
    }

    fn parse(self: *Snapshot, a: std.mem.Allocator, key: Hash, bytes: c.Str) !void {
        const output = try self.decode(a, key, bytes);
        try self.outputs.put(a, key, output);
        try self.live.put(a, output, {});
        // Some steps use the input key directly.
        try self.live.put(a, key, {});
    }

    pub fn read(app: c.App, cache: c.Dir, locks: *Locks) !Snapshot {
        return scan(app, cache, .{ .managed = locks });
    }

    // Unfinished keys are retention hints only. They cannot establish live
    // references for the read-only inspector or prove ownership for adoption.
    pub const Inspection = struct {
        live: std.AutoHashMapUnmanaged(Hash, void),
        empty: usize,
    };

    pub fn forStats(app: c.App, cache: c.Dir) !Snapshot {
        return scan(app, cache, .inspect);
    }

    pub fn inspect(app: c.App, cache: c.Dir) !Inspection {
        const snapshot = try scan(app, cache, .inspect);
        return .{ .live = snapshot.live, .empty = snapshot.unfinished.count() };
    }

    pub fn forMove(app: c.App, cache: c.Dir, locks: *Locks) !Inspection {
        const snapshot = try scan(app, cache, .{ .move = locks });
        return .{ .live = snapshot.live, .empty = snapshot.unfinished.count() };
    }

    fn scan(app: c.App, cache: c.Dir, mode: Mode) !Snapshot {
        const h = cache.openDir(app.io, "h", c.open_options) catch |err| {
            if (err == error.FileNotFound and mode == .managed) return error.NoManifests;
            return err;
        };
        defer h.close(app.io);
        const pressure = mode == .managed and mode.managed.pressure;
        const hold_all = pressure or (mode == .managed and mode.managed.retiring);
        if (hold_all) mode.managed.h_stat = try h.stat(app.io);
        var snapshot: Snapshot = .{};
        var iter = h.iterate();
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(app.alloc);
        while (try iter.next(app.io)) |entry| {
            if (entry.kind != .file) return error.InvalidManifest;
            if (c.eq(entry.name, "timestamp")) continue;
            if (!c.isHash(entry.name)) return error.InvalidManifest;
            if (mode == .move) mode.move.prepare();
            if (mode == .managed) mode.managed.prepare();
            const file = try h.openFile(app.io, entry.name, .{
                .follow_symlinks = false,
                .mode = if (pressure and mode.managed.apply) .read_write else .read_only,
                .lock = if (mode == .inspect) .shared else .exclusive,
                .lock_nonblocking = true,
            });
            var retained = false;
            defer if (!retained) file.close(app.io);
            const st = try file.stat(app.io);
            if (st.kind != .file or st.nlink != 1 or st.size > 32 * c.mib) return error.InvalidManifest;
            const hold: ?*Locks = switch (mode) {
                .inspect => null,
                .managed => |locks| if (hold_all or st.size == 0) locks else null,
                .move => |locks| locks,
            };
            if (hold) |locks| {
                try locks.files.append(app.alloc, file);
                retained = true;
            }
            // Zig Manifest.checkLocked treats zero bytes as an unfinished
            // miss. A single NUL is a valid, finalized no-input manifest.
            if (st.size == 0) {
                try snapshot.unfinished.put(app.alloc, entry.name[0..32].*, st);
                continue;
            }
            if (pressure) try mode.managed.records.put(app.alloc, entry.name[0..32].*, .{ .file = file, .stat = st });
            try buffer.resize(app.alloc, @intCast(st.size));
            if (try file.readPositionalAll(app.io, buffer.items, 0) != st.size) return error.IncompleteManifest;
            try snapshot.parse(app.alloc, entry.name[0..32].*, buffer.items);
        }
        if (hold_all and !c.sameStat(mode.managed.h_stat.?, try h.stat(app.io))) return error.SourceChanged;
        if (snapshot.outputs.count() == 0) {
            if (snapshot.unfinished.count() != 0) return error.IncompleteManifest;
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

test "only recognized object and scratch paths qualify as dependencies" {
    var snapshot: Snapshot = .{};
    const a = std.testing.allocator;
    defer snapshot.live.deinit(a);
    defer snapshot.live_tmp.deinit(a);
    try snapshot.dependencies(a, "/cache/tmp/0123456789abcdef/root_zcu.o");
    try snapshot.dependencies(a, "other/5555555555555555");
    try std.testing.expectEqual(1, snapshot.live_tmp.count());
    try std.testing.expect(snapshot.live_tmp.contains("0123456789abcdef".*));
    try snapshot.dependencies(a, "/cache/o/0123456789abcdef0123456789abcdef/dep.zig");
    try snapshot.dependencies(a, "other/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/main.zig");
    try std.testing.expectEqual(1, snapshot.live.count());
    try std.testing.expect(snapshot.live.contains("0123456789abcdef0123456789abcdef".*));
}

test "a finalized no-input manifest is distinct from a zero-byte file" {
    const a = std.testing.allocator;
    var snapshot: Snapshot = .{};
    defer snapshot.outputs.deinit(a);
    defer snapshot.live.deinit(a);
    const key: Hash = @splat('a');
    try snapshot.parse(a, key, "\x00");
    try std.testing.expect(snapshot.outputs.contains(key));
    try std.testing.expect(snapshot.live.contains(snapshot.outputs.get(key).?));
    try std.testing.expectEqual(0, snapshot.unfinished.count());
}
