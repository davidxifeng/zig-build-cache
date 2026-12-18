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

pub const Trim = struct {
    manifests: usize = 0,
    outputs: usize = 0,
    bytes: u64 = 0,
};

const Orphan = struct {
    bytes: u64,
    inode: std.Io.File.INode,
};

const InspectResult = union(enum) {
    absent,
    unsafe,
    ok: Orphan,
};

fn inspectOrphan(app: c.App, objects: c.Dir, key: Hash) !InspectResult {
    const dir = objects.openDir(app.io, &key, c.open_options) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        error.NotDir => return .unsafe,
        else => return err,
    };
    defer dir.close(app.io);
    if (!try store.lockFile(dir).tryLock(app.io, .exclusive)) return .unsafe;
    const inode = (try dir.stat(app.io)).inode;
    var bytes: u64 = 0;
    var walker = try dir.walkSelectively(app.alloc);
    defer walker.deinit();
    while (try walker.next(app.io)) |entry| {
        if (entry.kind == .directory) {
            try walker.enter(app.io, entry);
            continue;
        }
        if (entry.kind != .file) return .unsafe;
        const st = try entry.dir.statFile(app.io, entry.basename, .{ .follow_symlinks = false });
        if (st.kind != .file or st.nlink != 1) return .unsafe;
        bytes += st.size;
    }
    return .{ .ok = .{ .bytes = bytes, .inode = inode } };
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
        const inspected = inspectOrphan(scoped, o, key) catch .unsafe;
        const info = switch (inspected) {
            .ok => |v| v,
            .absent => continue,
            .unsafe => {
                if (explain) try app.print("  Keep o/{s}  busy or unsafe output\n", .{&key});
                continue;
            },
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

const Node = struct {
    key: Hash,
    output: Hash,
    mtime: i128,
    size: u64,
    deps: []const Hash,
    refs: []const Hash,
    retired: bool = false,

    fn older(_: void, a: Node, b: Node) bool {
        if (a.mtime == b.mtime) return std.mem.lessThan(u8, &a.key, &b.key);
        return a.mtime < b.mtime;
    }
};

fn addCount(a: std.mem.Allocator, map: *std.AutoHashMapUnmanaged(Hash, usize), key: Hash) !void {
    const hit = try map.getOrPut(a, key);
    if (!hit.found_existing) hit.value_ptr.* = 0;
    hit.value_ptr.* += 1;
}

fn decCount(map: *std.AutoHashMapUnmanaged(Hash, usize), key: Hash) void {
    if (map.getPtr(key)) |ptr| {
        if (ptr.* > 0) ptr.* -= 1;
    }
}

// Retire the oldest leaf manifests in h/ and their newly-unreferenced o/<hash>
// directories until at least `need` bytes are reclaimed. Shared dependencies
// and manifests within 60 seconds of the newest manifest stay intact.
pub fn trimManifests(app: c.App, local: c.Dir, need: u64, apply: bool) !Trim {
    if (need == 0) return .{};
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var scoped = app;
    scoped.alloc = arena.allocator();
    const a = scoped.alloc;
    var locks: manifest.Locks = .{};
    defer locks.release(scoped);
    const snapshot = manifest.Snapshot.inspectRecords(scoped, local, &locks) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return .{},
    };
    if (snapshot.records.items.len < 2) return .{};
    const h = local.openDir(scoped.io, "h", c.open_options) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{},
        else => return err,
    };
    defer h.close(scoped.io);
    const o = local.openDir(scoped.io, "o", c.open_options) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{},
        else => return err,
    };
    defer o.close(scoped.io);

    var dep_count: std.AutoHashMapUnmanaged(Hash, usize) = .empty;
    var ref_count: std.AutoHashMapUnmanaged(Hash, usize) = .empty;
    var empty_iter = snapshot.empty_keys.keyIterator();
    while (empty_iter.next()) |key| {
        try addCount(a, &dep_count, key.*);
        try addCount(a, &ref_count, key.*);
    }

    var nodes = try a.alloc(Node, snapshot.records.items.len);
    var newest: i128 = std.math.minInt(i128);
    for (snapshot.records.items, 0..) |rec, i| {
        newest = @max(newest, rec.mtime);
        var dep_set: std.AutoHashMapUnmanaged(Hash, void) = .empty;
        var ref_set: std.AutoHashMapUnmanaged(Hash, void) = .empty;
        var deps: std.ArrayList(Hash) = .empty;
        var refs: std.ArrayList(Hash) = .empty;
        for ([_]Hash{ rec.output, rec.key }) |k| {
            if (!(try ref_set.getOrPut(a, k)).found_existing) try refs.append(a, k);
        }
        for (rec.deps) |dep| {
            if (!(try ref_set.getOrPut(a, dep)).found_existing) try refs.append(a, dep);
            if (!c.eq(&dep, &rec.output) and !c.eq(&dep, &rec.key)) {
                if (!(try dep_set.getOrPut(a, dep)).found_existing) try deps.append(a, dep);
            }
        }
        for (deps.items) |dep| try addCount(a, &dep_count, dep);
        for (refs.items) |ref| try addCount(a, &ref_count, ref);
        nodes[i] = .{
            .key = rec.key,
            .output = rec.output,
            .mtime = rec.mtime,
            .size = rec.size,
            .deps = deps.items,
            .refs = refs.items,
        };
    }
    std.mem.sort(Node, nodes, {}, Node.older);
    const cutoff = newest - 60 * std.time.ns_per_s;

    const Victim = struct { key: Hash, info: Orphan };
    var victims: std.ArrayList(Victim) = .empty;
    var result: Trim = .{};
    for (0..8) |_| {
        var progress = false;
        for (nodes) |*node| {
            if (result.bytes >= need) break;
            if (node.retired or node.mtime > cutoff) continue;
            if ((dep_count.get(node.output) orelse 0) != 0 or (dep_count.get(node.key) orelse 0) != 0) continue;
            victims.clearRetainingCapacity();
            var safe = true;
            var obj_bytes: u64 = 0;
            for (node.refs) |ref| {
                if ((ref_count.get(ref) orelse 0) != 1) continue;
                const inspected = inspectOrphan(scoped, o, ref) catch .unsafe;
                switch (inspected) {
                    .absent => {},
                    .unsafe => {
                        safe = false;
                        break;
                    },
                    .ok => |info| {
                        try victims.append(a, .{ .key = ref, .info = info });
                        obj_bytes += info.bytes;
                    },
                }
            }
            if (!safe) continue;
            if (apply) {
                // Remove the manifest before its outputs so an interruption
                // can never leave a manifest pointing at deleted files.
                h.deleteFile(scoped.io, &node.key) catch continue;
                for (victims.items) |v| {
                    const st = o.statFile(scoped.io, &v.key, .{ .follow_symlinks = false }) catch continue;
                    if (st.kind != .directory or st.inode != v.info.inode) continue;
                    o.deleteTree(scoped.io, &v.key) catch continue;
                }
            }
            node.retired = true;
            progress = true;
            for (node.deps) |dep| decCount(&dep_count, dep);
            for (node.refs) |ref| decCount(&ref_count, ref);
            result.manifests += 1;
            result.outputs += victims.items.len;
            result.bytes += node.size + obj_bytes;
        }
        if (!progress or result.bytes >= need) break;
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
