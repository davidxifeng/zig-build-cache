//! Treat cache-cat as a read-only interface. Never remove manifests, generated
//! inputs, or an object when any manifest cannot be accounted for.
const std = @import("std");
const c = @import("common.zig");
const Str = c.Str;
const Hash = [32]u8;
const Live = std.AutoHashMapUnmanaged(Hash, void);

pub const Object = struct {
    key: Hash,
    bytes: u64,
    modified: i64,

    fn older(_: void, a: Object, b: Object) bool {
        if (a.modified == b.modified) return std.mem.lessThan(u8, &a.key, &b.key);
        return a.modified < b.modified;
    }
};

fn parse(alloc: std.mem.Allocator, text: Str, names: []const Str, live: *Live) !void {
    var inputs: usize = 0;
    var outputs: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const input = "    .input_hash = \"";
        const output = "    .discovered_hash = \"";
        if (std.mem.startsWith(u8, line, input)) {
            if (inputs >= names.len or inputs != outputs or line.len != input.len + 34 or
                !std.mem.endsWith(u8, line, "\",") or
                !c.eq(line[input.len..][0..32], names[inputs])) return error.BadManifest;
            inputs += 1;
        } else if (std.mem.startsWith(u8, line, output)) {
            if (inputs != outputs + 1 or line.len != output.len + 34 or
                !std.mem.endsWith(u8, line, "\",") or
                !c.isHash(line[output.len..][0..32])) return error.BadManifest;
            outputs += 1;
        }
        // Also retain paths embedded in the list of discovered dependencies.
        var tokens = std.mem.tokenizeAny(u8, line, "\"/\\");
        while (tokens.next()) |token| {
            if (c.isHash(token)) try live.put(alloc, token[0..32].*, {});
        }
    }
    if (inputs != names.len or outputs != names.len) return error.BadManifest;
}

fn readBatch(app: c.App, h: c.Dir, names: []const Str, live: *Live) !void {
    var argv: [18]Str = undefined;
    argv[0] = app.zig;
    argv[1] = "cache-cat";
    @memcpy(argv[2..][0..names.len], names);
    // Release each batch before decoding the next one, even with an arena.
    var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer temp.deinit();
    const result = try std.process.run(temp.allocator(), app.io, .{
        .argv = argv[0 .. 2 + names.len],
        .cwd = .{ .dir = h },
        .stdout_limit = .limited(32 * c.mib),
        .stderr_limit = .limited(65536),
    });
    if (result.term != .exited or result.term.exited != 0) return error.BadManifest;
    try parse(app.alloc, result.stdout, names, live);
}

fn references(app: c.App, cache: c.Dir) !Live {
    const h = try cache.openDir(app.io, "h", c.open_options);
    defer h.close(app.io);
    var live: Live = .empty;
    var iter = h.iterate();
    var names: [16]Str = undefined;
    var count: usize = 0;
    while (try iter.next(app.io)) |entry| {
        if (entry.kind != .file) return error.BadManifest;
        if (c.eq(entry.name, "timestamp")) continue;
        if (!c.isHash(entry.name)) return error.BadManifest;
        names[count] = try app.alloc.dupe(u8, entry.name);
        count += 1;
        if (count == names.len) {
            try readBatch(app, h, &names, &live);
            count = 0;
        }
    }
    if (count > 0) try readBatch(app, h, names[0..count], &live);
    if (live.count() == 0) return error.NoManifests;
    return live;
}

fn object(app: c.App, objects: c.Dir, key: Hash) !?Object {
    const dir = try objects.openDir(app.io, &key, c.open_options);
    defer dir.close(app.io);
    var iter = dir.iterate();
    var result = Object{ .key = key, .bytes = 0, .modified = 0 };
    var compiler_object = false;
    while (try iter.next(app.io)) |child| {
        if (child.kind != .file) return null;
        const st = try dir.statFile(app.io, child.name, .{ .follow_symlinks = false });
        if (st.kind != .file) return null;
        if (std.mem.endsWith(u8, child.name, "_zcu.o")) compiler_object = true;
        result.bytes += st.size;
        result.modified = @max(result.modified, st.mtime.toSeconds());
    }
    return if (compiler_object) result else null;
}

pub fn candidates(app: c.App, cache: c.Dir, objects: c.Dir) ![]Object {
    var live = try references(app, cache);
    defer live.deinit(app.alloc);
    var result: std.ArrayList(Object) = .empty;
    var iter = objects.iterate();
    while (try iter.next(app.io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) continue;
        const key = entry.name[0..32].*;
        if (live.contains(key)) continue;
        if (try object(app, objects, key)) |obj| try result.append(app.alloc, obj);
    }
    std.mem.sort(Object, result.items, {}, Object.older);
    return result.items;
}

const Scan = struct {
    count: usize = 0,
    total: u64 = 0,
    stale: u64 = 0,

    fn add(self: *Scan, app: c.App, path: Str, cache: c.Dir, supported: bool) !void {
        const bytes = try app.size(cache);
        self.count += 1;
        self.total += bytes;
        try app.print("{d:>9.1} MiB  {s}", .{ c.sizeMiB(bytes), path });
        if (bytes == 0) return app.print("  (empty)\n", .{});
        if (!supported) return app.print("  (analysis unsupported)\n", .{});
        const objects = cache.openDir(app.io, "o", c.open_options) catch return app.print("  (no object directory)\n", .{});
        defer objects.close(app.io);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var scratch = app;
        scratch.alloc = arena.allocator();
        const list = candidates(scratch, cache, objects) catch |err| return app.print("  (analysis skipped: {s})\n", .{@errorName(err)});
        var stale: u64 = 0;
        for (list) |obj| stale += obj.bytes;
        self.stale += stale;
        try app.print("  ({d:.1} MiB in {d} candidates)\n", .{ c.sizeMiB(stale), list.len });
    }
};

pub fn inspect(app: c.App, roots: []const Str) !void {
    const supported = std.mem.startsWith(u8, try app.version(), "0.17.");
    var scan: Scan = .{};
    for (roots) |path| {
        const dir = try c.Dir.cwd().openDir(app.io, path, c.open_options);
        defer dir.close(app.io);
        if (c.eq(std.fs.path.basename(path), ".zig-cache")) {
            try scan.add(app, path, dir, supported);
            continue;
        }
        var walker = try dir.walkSelectively(app.alloc);
        defer walker.deinit();
        while (try walker.next(app.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (c.eq(entry.basename, ".zig-cache")) {
                const cache = try entry.dir.openDir(app.io, entry.basename, c.open_options);
                defer cache.close(app.io);
                try scan.add(app, try app.join(&.{ path, entry.path }), cache, supported);
                continue;
            }
            if (entry.basename[0] == '.' or c.eq(entry.basename, "zig-out") or c.eq(entry.basename, "zig-pkg") or
                c.eq(entry.basename, "node_modules") or c.eq(entry.basename, "target")) continue;
            try walker.enter(app.io, entry);
        }
    }
    try app.print("Read only. {d} caches, {d:.1} MiB total, {d:.1} MiB in candidates.\n", .{ scan.count, c.sizeMiB(scan.total), c.sizeMiB(scan.stale) });
}

test "cache-cat protects generated inputs and outputs and rejects incomplete batches" {
    const a = std.testing.allocator;
    const key = "0123456789abcdef0123456789abcdef";
    const dep = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const out = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const text = "    .input_hash = \"" ++ key ++ "\",\n    .path = \"o/" ++ dep ++ "/a\",\n    .discovered_hash = \"" ++ out ++ "\",\n";
    var live: Live = .empty;
    defer live.deinit(a);
    try parse(a, text, &.{key}, &live);
    try std.testing.expect(live.contains(dep.*) and live.contains(out.*));
    try std.testing.expectError(error.BadManifest, parse(a, text, &.{ key, dep }, &live));
    try std.testing.expectError(error.BadManifest, parse(a, text, &.{dep}, &live));
}
