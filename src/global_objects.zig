//! Join global manifests to o/<digest>. An input key, an output digest
//! and a reference from a different build step have distinct meanings.
const std = @import("std");
const c = @import("common.zig");
const global = @import("global.zig");
const manifest = @import("manifest.zig");
const store = @import("store.zig");
const Payload = @import("global_payload.zig").Payload;
const Cache = std.Build.Cache;
const Key = manifest.Hash;
const Dir = c.Dir;
const File = std.Io.File;

// Header 0 text manifests use the pre-binary SipHash128(1,3) seed.
// Preserve the digest order in the record, including discovered inputs.
fn textOutput(deps: *manifest.Snapshot, a: std.mem.Allocator, input: Key, bytes: c.Str) !Key {
    if (!std.mem.startsWith(u8, bytes, "0\n") or bytes[bytes.len - 1] != '\n' or
        std.mem.findScalar(u8, bytes, 0) != null) return error.InvalidGlobalManifest;
    var hash = Cache.Hasher.init(&.{
        0x33, 0x52, 0xa2, 0x84, 0xcf, 0x17, 0x56, 0x57,
        0x01, 0xbb, 0xcd, 0xe4, 0x77, 0xd6, 0xf0, 0x60,
    });
    var digest: Cache.BinDigest = undefined;
    _ = try std.fmt.hexToBytes(&digest, &input);
    hash.update(&digest);
    var lines = std.mem.splitScalar(u8, bytes[2..], '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidGlobalManifest, 10);
        _ = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidGlobalManifest, 10);
        _ = try std.fmt.parseInt(i64, fields.next() orelse return error.InvalidGlobalManifest, 10);
        const hex = fields.next() orelse return error.InvalidGlobalManifest;
        if (!c.isHash(hex)) return error.InvalidGlobalManifest;
        _ = try std.fmt.parseInt(u8, fields.next() orelse return error.InvalidGlobalManifest, 10);
        const path = fields.rest();
        if (path.len == 0) return error.InvalidGlobalManifest;
        try deps.dependencies(a, path);
        _ = try std.fmt.hexToBytes(&digest, hex);
        hash.update(&digest);
    }
    hash.final(&digest);
    return Cache.binToHex(digest);
}

const Owner = struct {
    name: c.Str,
    stat: File.Stat,
    locked: ?File,
    shared: bool = false,
};

const Graph = struct {
    owners: std.AutoHashMapUnmanaged(Key, Owner) = .empty,
    deps: manifest.Snapshot = .{},
    binary: usize = 0,
    text: usize = 0,
    empty: usize = 0,

    fn read(self: *Graph, app: c.App, h: Dir, locks: ?*manifest.Locks, apply: bool) !void {
        var iter = h.iterate();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(app.alloc);
        while (try iter.next(app.io)) |entry| {
            if (entry.kind != .file) return error.InvalidGlobalLayout;
            if (c.eq(entry.name, "timestamp")) continue;
            const hex = std.mem.cutSuffix(u8, entry.name, ".txt") orelse entry.name;
            if (!c.isHash(hex)) return error.InvalidGlobalLayout;
            const input = hex[0..32].*;
            try self.deps.live.put(app.alloc, input, {});
            if (locks) |held| held.prepare();
            const file = try h.openFile(app.io, entry.name, .{
                .follow_symlinks = false,
                .mode = if (apply) .read_write else .read_only,
                .lock = if (locks != null) .exclusive else .shared,
                .lock_nonblocking = true,
            });
            var retained = false;
            defer if (!retained) file.close(app.io);
            if (locks) |held| {
                try held.files.append(app.alloc, file);
                retained = true;
            }
            const st = try file.stat(app.io);
            if (st.kind != .file or st.nlink != 1 or st.size > 32 * c.mib) return error.InvalidGlobalLayout;
            if (st.size == 0) {
                self.empty += 1;
                continue;
            }
            try buf.resize(app.alloc, @intCast(st.size));
            if (try file.readPositionalAll(app.io, buf.items, 0) != st.size) return error.GlobalCacheChanged;
            const legacy = hex.len != entry.name.len;
            const output = (if (legacy) textOutput(&self.deps, app.alloc, input, buf.items) else self.deps.decode(app.alloc, input, buf.items)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.InvalidGlobalManifest,
            };
            if (legacy) self.text += 1 else self.binary += 1;
            const slot = try self.owners.getOrPut(app.alloc, output);
            if (slot.found_existing) {
                slot.value_ptr.shared = true;
            } else slot.value_ptr.* = .{ .name = try app.alloc.dupe(u8, entry.name), .stat = st, .locked = if (retained) file else null };
        }
    }
};

const Group = enum { paired, referenced, shared, unmatched };
const Row = struct {
    key: Key,
    bytes: u64,
    group: Group,
    owner: ?Owner,

    fn larger(_: void, a: Row, b: Row) bool {
        if (a.bytes == b.bytes) return std.mem.lessThan(u8, &a.key, &b.key);
        return a.bytes > b.bytes;
    }
};

pub fn run(app: c.App, args: []const c.Str) !void {
    const explain = args.len == 1 and c.eq(args[0], "--explain");
    if (args.len > 0 and !explain) return error.InvalidGlobalObjects;
    const cache = try global.open(app) orelse return;
    const io = app.io;
    defer cache.root.close(io);
    try app.print("Global objects (read only): {s}\n", .{cache.path});
    const o = cache.root.openDir(io, "o", c.open_options) catch |err| switch (err) {
        error.FileNotFound => return app.print("No global objects.\n", .{}),
        else => return err,
    };
    defer o.close(io);
    const h = try cache.root.openDir(io, "h", c.open_options);
    defer h.close(io);
    var graph: Graph = .{};
    graph.read(app, h, null, false) catch |err| switch (err) {
        error.WouldBlock => return error.GlobalCacheBusy,
        else => return err,
    };
    try app.print("Manifests: {d} binary, {d} text, {d} unfinished.\n", .{ graph.binary, graph.text, graph.empty });
    var rows: std.ArrayList(Row) = .empty;
    var iter = o.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) continue;
        const key = entry.name[0..32].*;
        const dir = try o.openDir(io, &key, c.open_options);
        defer dir.close(io);
        const owner = graph.owners.get(key);
        const group: Group = if (graph.deps.live.contains(key)) .referenced else if (owner) |m|
            (if (m.shared) .shared else .paired)
        else
            .unmatched;
        try rows.append(app.alloc, .{ .key = key, .bytes = try app.size(dir), .group = group, .owner = owner });
    }
    std.mem.sort(Row, rows.items, {}, Row.larger);
    var counts = std.EnumArray(Group, usize).initFill(0);
    var sizes = std.EnumArray(Group, u64).initFill(0);
    for (rows.items) |row| {
        counts.getPtr(row.group).* += 1;
        sizes.getPtr(row.group).* += row.bytes;
        if (explain) try app.print("{s} o/{s}  {d} bytes  {s}\n", .{
            @tagName(row.group), &row.key, row.bytes, if (row.owner) |m| m.name else "-",
        });
    }
    inline for (std.meta.tags(Group)) |group| {
        try app.print("{s}: {d} directories, {d:.2} MiB.\n", .{ @tagName(group), counts.get(group), c.sizeMiB(sizes.get(group)) });
    }
    try app.print("Ownership alone does not establish reclaimable space. Unmatched directories are protected.\n", .{});
}

test "text manifest parsing validates records and keeps dependencies with spaces" {
    const a = std.testing.allocator;
    var deps: manifest.Snapshot = .{};
    defer deps.live.deinit(a);
    const input: Key = @splat('0');
    const line = "0\n1 2 3 0123456789abcdef0123456789abcdef 0 dir with spaces/o/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/file\n";
    _ = try textOutput(&deps, a, input, line);
    try std.testing.expect(deps.live.contains(@splat('a')));
    try std.testing.expectError(error.InvalidGlobalManifest, textOutput(&deps, a, input, "1\n"));
    try std.testing.expectError(error.InvalidGlobalManifest, textOutput(&deps, a, input, line[0 .. line.len - 1]));
}

test "legacy digest agrees with a Zig-generated output key" {
    var deps: manifest.Snapshot = .{};
    const out = try textOutput(&deps, std.testing.allocator, "56e09161519f86fc6d73c61ef29ce54d".*, "0\n0 1 2 82547a8dd7f3efb3f077622e34876868 1 input.c\n");
    try std.testing.expectEqualStrings("5537e3d6c8be8b8c70e584ae1144eed3", &out);
}

const Outcome = enum { recent, referenced, unmatched, shared, busy, unknown, eligible };

const Sweep = struct {
    app: c.App,
    cache: global.Cache,
    o: Dir,
    h: Dir,
    h_stat: File.Stat,
    graph: Graph,
    legacy: bool,
    cutoff: i64,
    opts: global.Options,
    bytes: u64 = 0,

    fn verify(self: *const Sweep, owner: Owner) !void {
        const io = self.app.io;
        const opt = Dir.StatFileOptions{ .follow_symlinks = false };
        const root = try Dir.cwd().statFile(io, self.cache.path, opt);
        const o = try self.cache.root.statFile(io, "o", opt);
        if (root.kind != .directory or root.inode != (try self.cache.root.stat(io)).inode or
            o.kind != .directory or o.inode != (try self.o.stat(io)).inode or
            !c.sameStat(self.h_stat, try self.cache.root.statFile(io, "h", opt)) or
            !c.sameStat(owner.stat, try self.h.statFile(io, owner.name, opt))) return error.GlobalCacheChanged;
    }

    fn process(self: *Sweep, key: Key) !Outcome {
        if (self.graph.deps.live.contains(key)) return .referenced;
        const owner = self.graph.owners.get(key) orelse return .unmatched;
        if (owner.shared) return .shared;
        if (owner.stat.mtime.toSeconds() > self.cutoff) return .recent;
        if (owner.name.len > 32 and !self.legacy) return .unknown;
        const io = self.app.io;
        const payload = Payload.open(self.app, self.o, key, self.cutoff) catch |err| switch (err) {
            error.WouldBlock => return .busy,
            error.RecentObject => return .recent,
            error.UnknownOutput => return .unknown,
            else => return err,
        };
        defer payload.close(io);
        try self.verify(owner);
        try payload.check(io, self.o);
        if (self.opts.apply) {
            // A zero-byte record is a miss in both formats. Preserve the
            // lock inode and persist this miss before unlinking any output.
            const file = owner.locked.?;
            try file.setLength(io, 0);
            try file.sync(io);
            try payload.remove(io, self.o);
        }
        self.bytes += payload.bytes;
        if (self.opts.explain) try self.app.print("{s} o/{s}  {d} bytes  {s} h/{s}\n", .{
            if (self.opts.apply) "Removed" else "Would remove",         &key,       payload.bytes,
            if (self.opts.apply) "invalidated" else "would invalidate", owner.name,
        });
        return .eligible;
    }
};

// If the hard limit leaves no room for the largest payload, fail before
// touching even a one-file output. The collector runs single-threaded.
fn checkHeadroom(io: std.Io, o: Dir) !void {
    var handles: [4]Dir = undefined;
    var opened: usize = 0;
    defer for (handles[0..opened]) |dir| dir.close(io);
    for (&handles) |*handle| {
        handle.* = o.openDir(io, ".", c.open_options) catch |err| switch (err) {
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => return error.GlobalLockLimit,
            else => return err,
        };
        opened += 1;
    }
}

pub fn collect(app: c.App, opts: global.Options) !void {
    try @import("cache_paths.zig").check(app, null, &.{});
    const cache = try global.open(app) orelse return;
    const io = app.io;
    defer cache.root.close(io);
    try app.print("Global objects: {s}\nMinimum age: {d} days. Eligible output directories and their manifest contents only.\n", .{ cache.path, opts.days });
    const o = cache.root.openDir(io, "o", c.open_options) catch |err| switch (err) {
        error.FileNotFound => return app.print("No global objects.\n", .{}),
        else => return err,
    };
    defer o.close(io);
    if (!try store.lockFile(o).tryLock(io, .exclusive)) return error.CollectorBusy;
    const legacy = try global.detectLegacy(app, cache.root);
    const h = try cache.root.openDir(io, "h", c.open_options);
    defer h.close(io);
    const h_stat = try h.stat(io);
    var locks: manifest.Locks = .{};
    defer locks.release(app);
    var graph: Graph = .{};
    graph.read(app, h, &locks, opts.apply) catch |err| switch (err) {
        error.WouldBlock => return error.GlobalCacheBusy,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => return error.GlobalLockLimit,
        else => return err,
    };
    try checkHeadroom(io, o);
    var sweep = Sweep{
        .app = app,
        .cache = cache,
        .o = o,
        .h = h,
        .h_stat = h_stat,
        .graph = graph,
        .legacy = legacy,
        .cutoff = app.now() - @as(i64, opts.days) * c.day,
        .opts = opts,
    };
    var queue = global.Queue{ .target = opts.target };
    var counts = std.EnumArray(Outcome, usize).initFill(0);
    var iter = o.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) {
            counts.getPtr(.unknown).* += 1;
            continue;
        }
        const key = entry.name[0..32].*;
        const owner = graph.owners.get(key);
        try queue.add(app, o, key, if (owner) |m| m.stat.mtime else null);
    }
    while (queue.next(sweep.bytes)) |key| {
        const decision = try sweep.process(key);
        counts.getPtr(decision).* += 1;
        if (decision != .eligible and opts.explain)
            try app.print("Keep o/{s}  {s}\n", .{ &key, @tagName(decision) });
    }
    try app.print("Kept: {d} recent, {d} referenced, {d} unmatched, {d} shared, {d} busy, {d} unknown.\n", .{
        counts.get(.recent), counts.get(.referenced), counts.get(.unmatched), counts.get(.shared), counts.get(.busy), counts.get(.unknown),
    });
    try app.print("{s}: {d} paired directories, {d:.2} MiB ({d} bytes).\n", .{
        if (opts.apply) "Removed" else "Preview", counts.get(.eligible), c.sizeMiB(sweep.bytes), sweep.bytes,
    });
    try queue.report(app, sweep.bytes);
    if (!opts.apply) try app.print("Stop all Zig processes before global gc --objects --apply. Zig may rebuild these outputs.\n", .{});
}
