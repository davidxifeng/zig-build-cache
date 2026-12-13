//! A second pass for busy, over-budget projects. It can invalidate a stale
//! compiler task or a leaf test-run record, never a general dependency tree.
const std = @import("std");
const c = @import("common.zig");
const manifest = @import("manifest.zig");
const history = @import("history.zig");
const store = @import("store.zig");
const index = @import("index.zig");
const Usage = @import("usage.zig").Usage;
const Payload = @import("global_payload.zig").Payload;
const Cache = std.Build.Cache;
const Hash = manifest.Hash;
const Set = std.AutoHashMapUnmanaged(Hash, void);
const Map = std.AutoHashMapUnmanaged(Hash, Hash);

// Only read bounded, ordinary Zig sources below this checkout. Every component
// is opened relative to the previous directory without following links.
fn sourceDigest(app: c.App, parent: c.Dir, path: c.Str) !Cache.BinDigest {
    var dir = parent;
    defer if (dir.handle != parent.handle) dir.close(app.io);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or c.eq(part, "..") or c.eq(part, ".")) return error.InvalidPath;
        if (parts.peek() != null) {
            const next = try dir.openDir(app.io, part, c.open_options);
            if (dir.handle != parent.handle) dir.close(app.io);
            dir = next;
            continue;
        }
        const st = try dir.statFile(app.io, part, .{ .follow_symlinks = false });
        if (st.kind != .file or st.size > 8 * c.mib) return error.UnknownSource;
        const file = try dir.openFile(app.io, part, .{ .follow_symlinks = false });
        defer file.close(app.io);
        var hasher = Cache.hasher_init;
        var buf: [16384]u8 = undefined;
        var pos: u64 = 0;
        while (pos < st.size) {
            const n = try file.readPositionalAll(app.io, &buf, pos);
            if (n == 0) return error.SourceChanged;
            hasher.update(buf[0..n]);
            pos += n;
        }
        if (pos != st.size or !c.sameStat(st, try file.stat(app.io))) return error.SourceChanged;
        var digest: Cache.BinDigest = undefined;
        hasher.final(&digest);
        return digest;
    }
    return error.InvalidPath;
}

const Graph = struct {
    owners: Map = .empty,
    stale: Set = .empty,
    veto: Set = .empty,
    runs: Map = .empty,
    sources: std.StringHashMapUnmanaged(?Cache.BinDigest) = .empty,

    fn changed(self: *Graph, app: c.App, project: c.Dir, path: c.Str, file: *const Cache.Manifest.File) !bool {
        if (file.flags.prefix != 4 or file.flags.is_directory or file.flags.metadata_only or
            !std.mem.startsWith(u8, path, "src/") or !std.mem.endsWith(u8, path, ".zig")) return false;
        const slot = try self.sources.getOrPut(app.alloc, path);
        if (!slot.found_existing) {
            slot.key_ptr.* = try app.alloc.dupe(u8, path);
            slot.value_ptr.* = sourceDigest(app, project, path) catch null;
        }
        const digest = slot.value_ptr.* orelse return false;
        return !c.eq(&digest, &file.digest);
    }

    // A run can declare other file inputs after its test executable. Accept
    // absolute files and generated files, never another test or a directory.
    // These paths still veto eviction of any objects they reference.
    fn extraInput(flags: Cache.Manifest.File.Flags, path: c.Str) bool {
        if (flags.is_directory or flags.metadata_only) return false;
        const name = std.fs.path.basename(path);
        if (name.len == 0 or c.eq(name, "test") or c.eq(name, ".") or c.eq(name, "..")) return false;
        if (flags.prefix == 0) return std.fs.path.isAbsolute(path);
        if (flags.prefix != 2 or path.len <= 35 or !c.eq(path[0..2], "o/") or
            !c.isHash(path[2..34]) or path[34] != '/') return false;
        return c.eq(name, path[35..]);
    }

    fn read(self: *Graph, app: c.App, project: ?c.Dir, snap: *const manifest.Snapshot, locks: *const manifest.Locks) !void {
        const a = app.alloc;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        var it = locks.records.iterator();
        while (it.next()) |entry| {
            const input = entry.key_ptr.*;
            const rec = entry.value_ptr.*;
            const output = snap.outputs.get(input) orelse return error.InvalidManifest;
            if ((try self.owners.fetchPut(a, output, input)) != null) try self.veto.put(a, output, {});
            try buf.resize(a, @intCast(rec.stat.size));
            if (try rec.file.readPositionalAll(app.io, buf.items, 0) != rec.stat.size or
                !c.sameStat(rec.stat, try rec.file.stat(app.io))) return error.SourceChanged;
            var pos: usize = 0;
            var test_key: ?Hash = null;
            const File = Cache.Manifest.File;
            while (pos < buf.items.len - 1) {
                const off: File.Offset = @fromBackingInt(@intCast(pos));
                const file = try off.getFallibleConst(buf.items);
                const path = try off.pathFallible(buf.items);
                pos += File.sizeOf(path.len);
                if (project) |dir| {
                    if (!self.stale.contains(input) and try self.changed(app, dir, path, file))
                        try self.stale.put(a, input, {});
                }
                if (file.flags.prefix == 2 and !file.flags.is_directory and !file.flags.metadata_only and
                    path.len == 39 and pos == File.sizeOf(path.len) and
                    c.eq(path[0..2], "o/") and c.isHash(path[2..34]) and c.eq(path[34..], "/test"))
                {
                    test_key = path[2..34].*;
                    continue;
                }
                if (test_key) |key| {
                    if (!extraInput(file.flags, path)) try self.veto.put(a, key, {});
                }
                var parts = std.mem.tokenizeScalar(u8, path, '/');
                var under_o = false;
                while (parts.next()) |part| {
                    if (under_o and c.isHash(part)) try self.veto.put(a, part[0..32].*, {});
                    under_o = c.eq(part, "o");
                }
            }
            if (test_key) |key| {
                if ((try self.runs.fetchPut(a, key, input)) != null) try self.veto.put(a, key, {});
            }
        }
    }
};

test "leaf test runs accept regular file inputs and reject ambiguous dependencies" {
    const expect = std.testing.expect;
    const object = "o/0123456789abcdef0123456789abcdef/";
    var flags: Cache.Manifest.File.Flags = .{ .prefix = 2, .is_directory = false, .metadata_only = false };
    try expect(Graph.extraInput(flags, object ++ "fixture.bin"));
    try expect(!Graph.extraInput(flags, object ++ "test"));
    try expect(!Graph.extraInput(flags, object ++ "../other"));
    try expect(!Graph.extraInput(flags, "o/bad/fixture.bin"));
    flags.prefix = 0;
    try expect(Graph.extraInput(flags, "/project/fixture.json"));
    try expect(!Graph.extraInput(flags, "fixture.json"));
    flags.is_directory = true;
    try expect(!Graph.extraInput(flags, "/project/fixture.json"));
    flags.is_directory = false;
    flags.metadata_only = true;
    try expect(!Graph.extraInput(flags, "/project/fixture.json"));
}

fn adoptionTime(app: c.App, dir: c.Dir, local: c.Dir, key: Hash, label: c.Str) !?i128 {
    const origin = try index.read(app, dir, store.origin) orelse return null;
    const expected = try std.fmt.allocPrint(app.alloc, "{s}\n{s}\n{d}", .{ &key, &store.keyFor(label), (try local.stat(app.io)).inode });
    if (!c.eq(origin, expected)) return null;
    return (try dir.statFile(app.io, store.origin, .{ .follow_symlinks = false })).mtime.nanoseconds;
}

fn emptyLeaf(app: c.App, o: c.Dir, output: Hash) bool {
    const dir = o.openDir(app.io, &output, c.open_options) catch |err| return err == error.FileNotFound;
    defer dir.close(app.io);
    var it = dir.iterate();
    return (it.next(app.io) catch return false) == null;
}

const Reason = enum { superseded_test, changed_history, changed_source, adopted_output };
pub const Candidate = struct {
    key: Hash,
    owner: ?Hash,
    run: ?Hash,
    time: i128,
    name: c.Str,
    reason: Reason,
    bytes: u64,
    inode: std.Io.File.INode,

    fn older(_: void, a: Candidate, b: Candidate) bool {
        if (a.reason != b.reason) return @backingInt(a.reason) < @backingInt(b.reason);
        if (a.time == b.time) return std.mem.lessThan(u8, &a.key, &b.key);
        return a.time < b.time;
    }
};

const Product = struct {
    name: c.Str,
    time: i128,

    fn identify(payload: *const Payload) ?Product {
        var name: ?c.Str = null;
        var latest: i128 = 0;
        for (payload.parts[0..payload.len]) |part| {
            latest = @max(latest, part.stat.mtime.nanoseconds);
            if (part.kind == .executable) name = part.name;
            if (payload.len == 1 and part.kind == .object)
                name = std.mem.cutSuffix(u8, part.name, "_zcu.o");
        }
        return .{ .name = name orelse return null, .time = latest };
    }
};

pub const Context = struct {
    dir: c.Dir,
    key: Hash,
    label: c.Str,
    keep: usize,
};

pub const Plan = struct {
    items: []const Candidate = &.{},

    pub fn collect(app: c.App, ctx: Context, local: c.Dir, o: c.Dir, snap: *const manifest.Snapshot, locks: *const manifest.Locks, proofs: *const history.Proofs, traces: *const Usage) !Plan {
        const a = app.alloc;
        const plain = std.fs.path.isAbsolute(ctx.label);
        const project: ?c.Dir = if (plain) c.Dir.cwd().openDir(app.io, ctx.label, c.open_options) catch null else null;
        defer if (project) |p| p.close(app.io);
        const adopted = if (project != null) adoptionTime(app, ctx.dir, local, ctx.key, ctx.label) catch null else null;
        var graph: Graph = .{};
        try graph.read(app, project, snap, locks);
        var times: std.StringHashMapUnmanaged(std.ArrayList(i128)) = .empty;
        var list: std.ArrayList(Candidate) = .empty;
        var iter = o.iterate();
        candidate: while (try iter.next(app.io)) |entry| {
            if (entry.kind != .directory or !c.isHash(entry.name)) continue;
            const hash = entry.name[0..32].*;
            if (snap.outputs.contains(hash) or graph.veto.contains(hash) or proofs.protected.contains(hash)) continue;
            const owner = graph.owners.get(hash);
            const run = graph.runs.get(hash);
            const proof = proofs.replaced.get(hash);
            if (owner == null and run == null and proof == null and adopted == null) continue;
            const payload = Payload.openManaged(app, o, hash) catch |err| switch (err) {
                error.WouldBlock, error.UnknownOutput, error.FileNotFound => continue,
                else => return err,
            };
            defer payload.close(app.io);
            const product = Product.identify(&payload) orelse continue;
            if (owner) |input| {
                if (!proofs.current.contains(input)) continue;
                const slot = try times.getOrPut(a, product.name);
                if (!slot.found_existing) slot.value_ptr.* = .empty;
                try slot.value_ptr.append(a, product.time);
            }
            if (traces.seen.contains(hash)) continue;
            if (run) |consumer| {
                const out = snap.outputs.get(consumer).?;
                if (!c.eq(product.name, "test") or snap.outputs.contains(out) or graph.owners.contains(consumer)) continue;
                // Zig can use either the input or the discovered key as an
                // output. Both must be leaves before invalidating this run.
                for ([_]Hash{ consumer, out }) |key| {
                    if (graph.veto.contains(key) or graph.runs.contains(key) or proofs.protected.contains(key) or
                        traces.seen.contains(key) or !emptyLeaf(app, o, key)) continue :candidate;
                }
            }
            const reason: Reason = if (proof) |replacement| blk: {
                if (owner != null or replacement.shared) continue;
                if (replacement.generation > ctx.keep) {
                    if (run == null) continue; // handled by the ordinary pass
                    break :blk .superseded_test;
                }
                if (!graph.stale.contains(replacement.input)) continue;
                break :blk .changed_history;
            } else if (owner) |input| blk: {
                // Retire older versions first. A zeroed owner is treated as
                // unfinished next time and would pin any remaining versions.
                if (!graph.stale.contains(input) or proofs.has_previous.contains(input)) continue;
                break :blk .changed_source;
            } else blk: {
                if (payload.len != 2 or product.time >= (adopted orelse continue)) continue;
                break :blk .adopted_output;
            };
            try list.append(a, .{ .key = hash, .owner = owner, .run = run, .time = product.time, .name = product.name, .reason = reason, .bytes = payload.bytes, .inode = payload.stat.inode });
        }
        // Even after a source edit keep the newest builds of each product.
        var groups = times.valueIterator();
        while (groups.next()) |group| std.mem.sort(i128, group.items, {}, std.sort.desc(i128));
        var n: usize = 0;
        for (list.items) |item| {
            if (item.reason != .superseded_test) {
                const recent = times.get(item.name) orelse continue;
                const required = if (item.reason == .adopted_output) 1 else ctx.keep;
                if (recent.items.len < required or recent.items[required - 1] <= item.time) continue;
            }
            list.items[n] = item;
            n += 1;
        }
        std.mem.sort(Candidate, list.items[0..n], {}, Candidate.older);
        return .{ .items = list.items[0..n] };
    }

    pub fn process(self: Plan, app: c.App, local: c.Dir, o: c.Dir, locks: *const manifest.Locks, i: usize) !u64 {
        const item = self.items[i];
        const io = app.io;
        const payload = try Payload.openManaged(app, o, item.key);
        defer payload.close(io);
        const product = Product.identify(&payload) orelse return error.SourceChanged;
        if (payload.bytes != item.bytes or payload.stat.inode != item.inode or
            product.time != item.time or !c.eq(product.name, item.name)) return error.SourceChanged;
        const opt = c.Dir.StatFileOptions{ .follow_symlinks = false };
        const h = try local.openDir(io, "h", c.open_options);
        defer h.close(io);
        if (!c.sameStat(locks.h_stat.?, try h.stat(io)) or
            (try local.statFile(io, "o", opt)).inode != (try o.stat(io)).inode) return error.SourceChanged;
        try payload.check(io, o);
        var bytes = item.bytes;
        for ([_]?Hash{ item.run, item.owner }) |maybe| {
            const input = maybe orelse continue;
            const rec = locks.records.get(input) orelse return error.InvalidManifest;
            if (!c.sameStat(rec.stat, try h.statFile(io, &input, opt))) return error.SourceChanged;
            bytes += rec.stat.size;
        }
        if (locks.apply) {
            // Preserve lock inodes. A crash can leave a miss, never a valid
            // manifest pointing at an output that we already removed.
            for ([_]?Hash{ item.run, item.owner }) |maybe| {
                const input = maybe orelse continue;
                const file = locks.records.get(input).?.file;
                try file.setLength(io, 0);
                try file.sync(io);
            }
            try payload.remove(io, o);
        }
        return bytes;
    }
};
