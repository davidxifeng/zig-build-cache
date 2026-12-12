//! Join global manifests to o/<digest>. An input key, an output digest
//! and a reference from a different build step have distinct meanings.
const std = @import("std");
const c = @import("common.zig");
const global = @import("global.zig");
const manifest = @import("manifest.zig");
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
    shared: bool = false,
};

const Graph = struct {
    owners: std.AutoHashMapUnmanaged(Key, Owner) = .empty,
    deps: manifest.Snapshot = .{},
    binary: usize = 0,
    text: usize = 0,
    empty: usize = 0,

    fn read(self: *Graph, app: c.App, h: Dir) !void {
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
            const file = try h.openFile(app.io, entry.name, .{
                .follow_symlinks = false,
                .lock = .shared,
                .lock_nonblocking = true,
            });
            defer file.close(app.io);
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
            } else slot.value_ptr.* = .{ .name = try app.alloc.dupe(u8, entry.name), .stat = st };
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
    graph.read(app, h) catch |err| switch (err) {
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
