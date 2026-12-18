//! Classify local object directories without following links.
const std = @import("std");
const c = @import("common.zig");
const manifest = @import("manifest.zig");
const store = @import("store.zig");
const Str = c.Str;
const Hash = manifest.Hash;
const discovery = @import("discovery.zig");

pub const Prune = struct {
    count: usize = 0,
    bytes: u64 = 0,
};

const Orphan = struct {
    bytes: u64,
    inode: std.Io.File.INode,
};

fn inspectOrphan(app: c.App, objects: c.Dir, key: Hash) !?Orphan {
    const dir = objects.openDir(app.io, &key, c.open_options) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer dir.close(app.io);
    if (!try store.lockFile(dir).tryLock(app.io, .exclusive)) return null;
    const inode = (try dir.stat(app.io)).inode;
    var bytes: u64 = 0;
    var walker = try dir.walkSelectively(app.alloc);
    defer walker.deinit();
    while (try walker.next(app.io)) |entry| {
        if (entry.kind == .directory) {
            try walker.enter(app.io, entry);
            continue;
        }
        if (entry.kind != .file) return null;
        const st = try entry.dir.statFile(app.io, entry.basename, .{ .follow_symlinks = false });
        if (st.kind != .file or st.nlink != 1) return null;
        bytes += st.size;
    }
    return .{ .bytes = bytes, .inode = inode };
}

fn lessHash(_: void, a: Hash, b: Hash) bool {
    return std.mem.lessThan(u8, &a, &b);
}

// Prune local o/<hash> directories that are no longer referenced by any
// manifest in h/. Caller must hold an exclusive lock on the project entry.
pub fn pruneOrphans(app: c.App, local: c.Dir, apply: bool, explain: bool) !Prune {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var scoped = app;
    scoped.alloc = arena.allocator();
    var locks: manifest.Locks = .{};
    defer locks.release(scoped);
    const snapshot = manifest.Snapshot.inspect(scoped, local, &locks) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return .{},
    };
    const o = local.openDir(scoped.io, "o", c.open_options) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{},
        else => return err,
    };
    defer o.close(scoped.io);
    var keys: std.ArrayList(Hash) = .empty;
    var iter = o.iterate();
    while (try iter.next(scoped.io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) continue;
        const key = entry.name[0..32].*;
        if (snapshot.isLive(key)) continue;
        try keys.append(scoped.alloc, key);
    }
    std.mem.sort(Hash, keys.items, {}, lessHash);
    var result: Prune = .{};
    for (keys.items) |key| {
        const info = (inspectOrphan(scoped, o, key) catch null) orelse {
            if (explain) try app.print("  Keep o/{s}  busy or unsafe output\n", .{&key});
            continue;
        };
        if (apply) {
            const st = o.statFile(scoped.io, &key, .{ .follow_symlinks = false }) catch continue;
            if (st.kind != .directory or st.inode != info.inode) continue;
            o.deleteTree(scoped.io, &key) catch continue;
        }
        result.count += 1;
        result.bytes += info.bytes;
        if (explain) try app.print("  {s} o/{s}  {d:.1} MiB unreferenced\n", .{
            if (apply) "Prune" else "Would prune", &key, c.sizeMiB(info.bytes),
        });
    }
    return result;
}

fn flatSize(app: c.App, objects: c.Dir, key: Hash) !?u64 {
    const dir = try objects.openDir(app.io, &key, c.open_options);
    defer dir.close(app.io);
    var iter = dir.iterate();
    var bytes: u64 = 0;
    while (try iter.next(app.io)) |child| {
        if (child.kind != .file) return null;
        const st = try dir.statFile(app.io, child.name, .{ .follow_symlinks = false });
        if (st.kind != .file) return null;
        bytes += st.size;
    }
    return if (bytes == 0) null else bytes;
}

const Estimate = struct {
    empty: usize = 0,
    referenced: u64 = 0,
    count: usize = 0,
    bytes: u64 = 0,
};

fn estimate(app: c.App, cache: c.Dir) !Estimate {
    const objects = try cache.openDir(app.io, "o", c.open_options);
    defer objects.close(app.io);
    const snapshot = try manifest.Snapshot.inspect(app, cache, null);
    var result: Estimate = .{ .empty = snapshot.empty };
    var iter = objects.iterate();
    while (try iter.next(app.io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) continue;
        const key = entry.name[0..32].*;
        if (snapshot.empty > 0) {
            if (snapshot.live.contains(key)) {
                const dir = try objects.openDir(app.io, &key, c.open_options);
                defer dir.close(app.io);
                result.referenced += try app.size(dir);
            }
            continue;
        }
        if (snapshot.live.contains(key)) continue;
        result.bytes += try flatSize(app, objects, key) orelse continue;
        result.count += 1;
    }
    return result;
}

const Row = struct {
    path: Str,
    bytes: u64,
    result: anyerror!Estimate,

    fn largest(_: void, a: Row, b: Row) bool {
        if (a.bytes == b.bytes) return std.mem.lessThan(u8, a.path, b.path);
        return a.bytes > b.bytes;
    }
};

const Scan = struct {
    rows: std.ArrayList(Row) = .empty,
    total: u64 = 0,

    fn add(self: *Scan, app: c.App, path: Str, cache: c.Dir, supported: bool) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var scratch = app;
        scratch.alloc = arena.allocator();
        const bytes = try scratch.size(cache);
        self.total += bytes;
        try self.rows.append(app.alloc, .{
            .path = path,
            .bytes = bytes,
            .result = if (bytes == 0) Estimate{} else if (supported) estimate(scratch, cache) else error.UnsupportedCompiler,
        });
    }

    fn report(self: *Scan, app: c.App) !void {
        std.mem.sort(Row, self.rows.items, {}, Row.largest);
        var stale: u64 = 0;
        var unknown: u64 = 0;
        var confirmed: u64 = 0;
        for (self.rows.items) |row| {
            try app.print("{d:>9.1} MiB  {d:>5.1}%  {s}", .{ c.sizeMiB(row.bytes), c.percent(row.bytes, self.total), row.path });
            if (row.bytes == 0) {
                try app.print("  (empty)\n", .{});
            } else if (row.result) |est| {
                if (est.empty > 0) {
                    const live = @min(row.bytes, est.referenced);
                    confirmed += live;
                    unknown += row.bytes - live;
                    try app.print("  (partial: {d} empty manifest{s}, {d:.1} MiB referenced, {d:.1} MiB unknown)\n", .{
                        est.empty, if (est.empty == 1) "" else "s", c.sizeMiB(live), c.sizeMiB(row.bytes - live),
                    });
                    continue;
                }
                stale += est.bytes;
                try app.print("  ({d:.1} MiB in {d} unreferenced directories)\n", .{ c.sizeMiB(est.bytes), est.count });
            } else |err| {
                unknown += row.bytes;
                try app.print("  (analysis skipped: {s})\n", .{@errorName(err)});
            }
        }
        try app.print("Read only. {d} cache{s}, {d:.1} MiB total. Unknown: {d:.1} MiB.\n", .{ self.rows.items.len, if (self.rows.items.len == 1) "" else "s", c.sizeMiB(self.total), c.sizeMiB(unknown) });
        if (confirmed > 0) try app.print("Partial scans confirmed {d:.1} MiB of referenced outputs.\n", .{c.sizeMiB(confirmed)});
        const complete = self.total - unknown - confirmed;
        if (complete > 0) try app.print("Of {d:.1} MiB with complete manifests, {d:.1} MiB without observed references.\n", .{ c.sizeMiB(complete), c.sizeMiB(stale) });
    }
};

pub fn inspect(app: c.App, roots: []const Str) !void {
    const supported = manifest.supported(try app.version());
    var scan: Scan = .{};
    for (try discovery.find(app, roots)) |found| {
        const cache = try c.Dir.cwd().openDir(app.io, found.display, c.open_options);
        defer cache.close(app.io);
        try scan.add(app, found.display, cache, supported);
    }
    try scan.report(app);
}
