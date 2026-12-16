//! A second pass for busy, over-budget projects. It can invalidate a stale
//! compiler task or a verified leaf step, never a general dependency tree.
const std = @import("std");
const c = @import("common.zig");
const manifest = @import("manifest.zig");
const history = @import("history.zig");
const store = @import("store.zig");
const reclaim = @import("reclaim.zig");
const macho = @import("macho.zig");
const Metrics = @import("schedule.zig").Metrics;
const index = @import("index.zig");
const Usage = @import("usage.zig").Usage;
const Payload = @import("global_payload.zig").Payload;
const Cache = std.Build.Cache;
const Hash = manifest.Hash;
const Set = std.AutoHashMapUnmanaged(Hash, void);
const Map = std.AutoHashMapUnmanaged(Hash, Hash);

const SourceState = union(enum) { unknown, missing, digest: Cache.BinDigest };

// Only read bounded, ordinary project sources below this checkout. Every
// component is opened relative to the previous directory without following links.
fn sourceDigest(app: c.App, parent: c.Dir, path: c.Str) !SourceState {
    var dir = parent;
    defer if (dir.handle != parent.handle) dir.close(app.io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| : (depth += 1) {
        if (part.len == 0 or c.eq(part, "..") or c.eq(part, ".")) return .unknown;
        if (depth == 0 and (c.eq(part, ".zig-cache") or c.eq(part, "zig-out"))) return .unknown;
        if (parts.peek() != null) {
            const next = dir.openDir(app.io, part, c.open_options) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return .missing,
                error.Canceled => return err,
                else => return .unknown,
            };
            if (dir.handle != parent.handle) dir.close(app.io);
            dir = next;
            continue;
        }
        const st = dir.statFile(app.io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .missing,
            error.Canceled => return err,
            else => return .unknown,
        };
        if (st.kind != .file or st.size > 8 * c.mib) return .unknown;
        const file = dir.openFile(app.io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .missing,
            error.Canceled => return err,
            else => return .unknown,
        };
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
        return .{ .digest = digest };
    }
    return .unknown;
}

const Consumer = struct {
    input: Hash,
    name: c.Str,
    size: u64,
    mtime: i64,
    single: bool,

    fn matches(self: Consumer, payload: *const Payload) bool {
        for (payload.parts[0..payload.len]) |part| {
            if (part.kind == .executable and c.eq(self.name, part.name) and
                self.size == part.stat.size and (self.mtime == 0 or self.mtime == part.stat.mtime.nanoseconds)) return true;
        }
        return false;
    }
};

fn isTest(name: c.Str) bool {
    return c.eq(name, "test") or std.mem.startsWith(u8, name, "test-") or std.mem.endsWith(u8, name, "-test");
}

const Graph = struct {
    label: c.Str = "",
    owners: Map = .empty,
    stale: Set = .empty,
    veto: Set = .empty,
    runs: std.AutoHashMapUnmanaged(Hash, Consumer) = .empty,
    sources: std.StringHashMapUnmanaged(SourceState) = .empty,

    fn changed(self: *Graph, app: c.App, project: c.Dir, path: c.Str, file: *const Cache.Manifest.File) !bool {
        if (file.flags.is_directory or file.flags.metadata_only) return false;
        const rel: c.Str = if (file.flags.prefix == 4)
            path
        else if (file.flags.prefix == 0 and self.label.len > 1 and
            std.mem.startsWith(u8, path, self.label) and path.len > self.label.len and path[self.label.len] == '/')
            path[self.label.len + 1 ..]
        else
            return false;
        const slot = try self.sources.getOrPut(app.alloc, rel);
        if (!slot.found_existing) {
            slot.key_ptr.* = try app.alloc.dupe(u8, rel);
            slot.value_ptr.* = try sourceDigest(app, project, rel);
        }
        return switch (slot.value_ptr.*) {
            .unknown => false,
            .missing => true,
            .digest => |digest| !c.eq(&digest, &file.digest),
        };
    }

    // A run can declare other file inputs after its test executable. Accept
    // absolute files and generated files, never another test or a directory.
    // These paths still veto eviction of any objects they reference.
    fn extraInput(flags: Cache.Manifest.File.Flags, path: c.Str) bool {
        if (flags.is_directory or flags.metadata_only) return false;
        const name = std.fs.path.basename(path);
        if (name.len == 0 or isTest(name) or c.eq(name, ".") or c.eq(name, "..")) return false;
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
            var first: ?Hash = null;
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
                    path.len > 35 and pos == File.sizeOf(path.len) and
                    c.eq(path[0..2], "o/") and c.isHash(path[2..34]) and path[34] == '/' and
                    c.eq(std.fs.path.basename(path), path[35..]))
                {
                    const key = path[2..34].*;
                    first = key;
                    const consumer = Consumer{
                        .input = input,
                        .name = try a.dupe(u8, path[35..]),
                        .size = file.size,
                        .mtime = file.mtime,
                        .single = pos == buf.items.len - 1,
                    };
                    // The first reference is special only for a verified leaf.
                    // A second consumer always vetoes the exception.
                    if (try self.runs.fetchPut(a, key, consumer) != null) try self.veto.put(a, key, {});
                    continue;
                }
                if (first) |key| {
                    if (!isTest(self.runs.get(key).?.name) or !extraInput(file.flags, path)) try self.veto.put(a, key, {});
                }
                var parts = std.mem.tokenizeScalar(u8, path, '/');
                var under_o = false;
                while (parts.next()) |part| {
                    if (under_o and c.isHash(part)) try self.veto.put(a, part[0..32].*, {});
                    under_o = c.eq(part, "o");
                }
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
    try expect(!Graph.extraInput(flags, object ++ "test-pkg-core"));
    try expect(isTest("core-test"));
    try expect(!isTest("contest"));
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

const Adoption = union(enum) { none, invalid, at: i128 };

fn adoptionState(app: c.App, dir: c.Dir, local: c.Dir, key: Hash, label: c.Str) Adoption {
    const origin = (index.read(app, dir, store.origin) catch return .invalid) orelse return .none;
    const local_st = local.stat(app.io) catch return .invalid;
    const expected = std.fmt.allocPrint(app.alloc, "{s}\n{s}\n{d}", .{ &key, &store.keyFor(label), local_st.inode }) catch return .invalid;
    if (!c.eq(origin, expected)) return .invalid;
    const st = dir.statFile(app.io, store.origin, .{ .follow_symlinks = false }) catch return .invalid;
    return .{ .at = st.mtime.nanoseconds };
}

fn emptyLeaf(app: c.App, o: c.Dir, output: Hash) bool {
    const dir = o.openDir(app.io, &output, c.open_options) catch |err| return err == error.FileNotFound;
    defer dir.close(app.io);
    var it = dir.iterate();
    return (it.next(app.io) catch return false) == null;
}

const Reason = enum { superseded_test, superseded_strip, changed_strip, changed_dylib, orphan, changed_history, changed_source, adopted_output };
const Output = struct {
    key: Hash,
    id: Hash,

    fn from(payload: *const Payload) Output {
        return .{ .key = payload.key, .id = reclaim.fingerprint(payload) };
    }

    fn reopen(self: Output, app: c.App, o: c.Dir) !Payload {
        const payload = try Payload.openManaged(app, o, self.key);
        errdefer payload.close(app.io);
        if (!c.eq(&reclaim.fingerprint(&payload), &self.id)) return error.SourceChanged;
        try payload.check(app.io, o);
        return payload;
    }
};

const Pair = struct {
    output: Output,
    child: ?Output = null,
    time: i128,

    fn newer(_: void, a: Pair, b: Pair) bool {
        return a.time > b.time;
    }
};

pub const Candidate = struct {
    key: Hash,
    owner: ?Hash,
    run: ?Hash,
    time: i128,
    name: c.Str,
    reason: Reason,
    bytes: u64,
    id: Hash,
    child: ?Output = null,
    family: ?Hash = null,
    replacement: ?Output = null,
    replacement_child: ?Output = null,

    fn older(_: void, a: Candidate, b: Candidate) bool {
        if (a.reason != b.reason) return @backingInt(a.reason) < @backingInt(b.reason);
        if (a.time == b.time) return std.mem.lessThan(u8, &a.key, &b.key);
        return a.time < b.time;
    }
};

const Product = struct {
    name: c.Str,
    time: i128,
    library: bool = false,
    executable: bool = false,

    fn identify(payload: *const Payload) ?Product {
        var library = false;
        var executable = false;
        var name: ?c.Str = null;
        var latest: i128 = 0;
        for (payload.parts[0..payload.len]) |part| {
            latest = @max(latest, part.stat.mtime.nanoseconds);
            switch (part.kind) {
                .dylib => {
                    library = true;
                    name = part.name;
                },
                .executable => {
                    executable = true;
                    name = part.name;
                },
                .archive, .wasm => name = part.name,
                .object => if (payload.len == 1) {
                    name = std.mem.cutSuffix(u8, part.name, "_zcu.o") orelse part.name;
                },
            }
        }
        return .{ .name = name orelse return null, .time = latest, .library = library, .executable = executable };
    }
};

pub const Context = struct {
    dir: c.Dir,
    key: Hash,
    label: c.Str,
    keep: usize,
    state: *reclaim.State,
    metrics: *Metrics,
    explain: bool,
};

pub const Plan = struct {
    items: []const Candidate = &.{},

    pub fn collect(app: c.App, ctx: Context, local: c.Dir, o: c.Dir, snap: *const manifest.Snapshot, locks: *const manifest.Locks, proofs: *const history.Proofs, traces: *const Usage) !Plan {
        const a = app.alloc;
        const plain = std.fs.path.isAbsolute(ctx.label);
        const project: ?c.Dir = if (plain) c.Dir.cwd().openDir(app.io, ctx.label, c.open_options) catch null else null;
        defer if (project) |p| p.close(app.io);
        const adopted: Adoption = if (project != null) adoptionState(app, ctx.dir, local, ctx.key, ctx.label) else .none;
        var graph: Graph = .{ .label = if (plain) std.mem.trimEnd(u8, ctx.label, "/") else "" };
        try graph.read(app, project, snap, locks);
        var times: std.StringHashMapUnmanaged(std.ArrayList(i128)) = .empty;
        var pairs: std.StringHashMapUnmanaged(std.ArrayList(Pair)) = .empty;
        var families: std.AutoHashMapUnmanaged(Hash, std.ArrayList(Pair)) = .empty;
        var list: std.ArrayList(Candidate) = .empty;
        var iter = o.iterate();
        candidate: while (try iter.next(app.io)) |entry| {
            if (entry.kind != .directory or !c.isHash(entry.name)) continue;
            const hash = entry.name[0..32].*;
            if (snap.outputs.contains(hash) or graph.veto.contains(hash) or proofs.protected.contains(hash)) continue;
            const owner = graph.owners.get(hash);
            const consumer = graph.runs.get(hash);
            const run = if (consumer) |link| link.input else null;
            const proof = proofs.replaced.get(hash);
            if (owner == null and run == null and proof == null and project == null) continue;
            const payload = Payload.openManaged(app, o, hash) catch |err| switch (err) {
                error.WouldBlock => {
                    ctx.metrics.locked_outputs += 1;
                    continue;
                },
                error.UnknownOutput, error.FileNotFound => continue,
                else => return err,
            };
            defer payload.close(app.io);
            const product = Product.identify(&payload) orelse continue;
            var family: ?Hash = null;
            if (product.library) {
                const input = owner orelse continue;
                if (project == null or consumer != null or proof != null or !proofs.current.contains(input)) continue;
                family = try macho.dylib(app, &payload) orelse continue;
            } else if (owner) |input| {
                if (!proofs.current.contains(input)) continue;
                const slot = try times.getOrPut(a, product.name);
                if (!slot.found_existing) slot.value_ptr.* = .empty;
                try slot.value_ptr.append(a, product.time);
                if (payload.len == 2 and product.executable) {
                    const pair = try pairs.getOrPut(a, product.name);
                    if (!pair.found_existing) pair.value_ptr.* = .empty;
                    try pair.value_ptr.append(a, .{ .time = product.time, .output = .from(&payload) });
                }
            }
            if (traces.seen.contains(hash)) continue;
            var child: ?Output = null;
            var bytes = payload.bytes;
            if (consumer) |link| {
                const input = link.input;
                const out = snap.outputs.get(input).?;
                if (!link.matches(&payload) or snap.outputs.contains(out) or graph.owners.contains(input) or
                    proofs.has_previous.contains(input) or !emptyLeaf(app, o, input)) continue;
                for ([_]Hash{ input, out }) |key| {
                    if (graph.veto.contains(key) or graph.runs.contains(key) or proofs.protected.contains(key) or
                        proofs.replaced.contains(key) or traces.seen.contains(key)) continue :candidate;
                }
                if (isTest(link.name)) {
                    if (!emptyLeaf(app, o, out)) continue;
                } else {
                    if (!link.single or !proofs.current.contains(input) or !plain) continue;
                    if (proof) |replacement| {
                        if (replacement.shared or replacement.generation <= ctx.keep or owner != null) continue;
                    } else if (owner == null or project == null) continue;
                    const result = Payload.openManaged(app, o, out) catch |err| switch (err) {
                        error.WouldBlock => {
                            ctx.metrics.locked_outputs += 1;
                            continue;
                        },
                        error.UnknownOutput, error.FileNotFound => continue,
                        else => return err,
                    };
                    defer result.close(app.io);
                    family = try macho.stripped(app, &payload, &result) orelse continue;
                    child = .from(&result);
                    bytes += result.bytes;
                }
            }
            // Distinct input hashes can describe builds of the same product
            // when generated dependencies change. Keep a complete, verified
            // chain as a witness, never a bare matching basename.
            if (family) |id| {
                if (owner) |input| {
                    if (graph.veto.contains(input) or graph.runs.contains(input) or graph.owners.contains(input) or
                        traces.seen.contains(input) or proofs.protected.contains(input) or !emptyLeaf(app, o, input)) continue;
                    const group = try families.getOrPut(a, id);
                    if (!group.found_existing) group.value_ptr.* = .empty;
                    try group.value_ptr.append(a, .{ .output = .from(&payload), .time = product.time, .child = child });
                }
            }
            const reason: Reason = if (proof) |replacement| blk: {
                if (owner != null or replacement.shared) continue;
                if (replacement.generation > ctx.keep) {
                    if (run == null) continue; // handled by the ordinary pass
                    break :blk if (child != null) .superseded_strip else .superseded_test;
                }
                if (!graph.stale.contains(replacement.input)) continue;
                break :blk .changed_history;
            } else if (owner) |input| blk: {
                // Retire older versions first. A zeroed owner is treated as
                // unfinished next time and would pin any remaining versions.
                if (!graph.stale.contains(input) or proofs.has_previous.contains(input)) continue;
                if (child != null) break :blk .changed_strip;
                if (product.library) break :blk .changed_dylib;
                break :blk .changed_source;
            } else blk: {
                if (payload.len != 2 or !product.executable or project == null) continue;
                switch (adopted) {
                    .invalid => continue,
                    .at => |time| {
                        if (product.time >= time) continue;
                        break :blk .adopted_output;
                    },
                    .none => {},
                }
                // A failed or overlapping build can leave only the run
                // manifest. The leaf checks above rule out other consumers,
                // downstream dependencies and nonempty run outputs.
                if (consumer) |link| {
                    if (!isTest(link.name)) continue;
                } else if (snap.live.contains(hash)) continue;
                break :blk .orphan;
            };
            try list.append(a, .{
                .key = hash,
                .owner = owner,
                .run = run,
                .time = product.time,
                .name = product.name,
                .reason = reason,
                .bytes = bytes,
                .id = reclaim.fingerprint(&payload),
                .child = child,
                .family = family,
            });
        }
        // Even after a source edit keep the newest builds of each product.
        var groups = times.valueIterator();
        while (groups.next()) |group| std.mem.sort(i128, group.items, {}, std.sort.desc(i128));
        var compiled = pairs.valueIterator();
        while (compiled.next()) |group| std.mem.sort(Pair, group.items, {}, Pair.newer);
        var linked = families.valueIterator();
        while (linked.next()) |group| std.mem.sort(Pair, group.items, {}, Pair.newer);
        var n: usize = 0;
        for (list.items) |candidate| {
            var item = candidate;
            switch (item.reason) {
                .superseded_test => {},
                .changed_strip, .changed_dylib => {
                    const recent = families.get(item.family.?).?.items;
                    if (recent.len < ctx.keep or recent[ctx.keep - 1].time <= item.time) continue;
                    item.replacement = recent[0].output;
                    item.replacement_child = recent[0].child;
                },
                .superseded_strip => {
                    // Verify the actual replacement for this compiler task,
                    // even when several tasks emit a binary with the same name.
                    const input = proofs.replaced.get(item.key).?.input;
                    const current = snap.outputs.get(input).?;
                    const recent = pairs.get(item.name) orelse continue;
                    for (recent.items) |pair| {
                        if (c.eq(&current, &pair.output.key)) {
                            item.replacement = pair.output;
                            break;
                        }
                    } else continue;
                },
                .orphan => {
                    const recent = pairs.get(item.name) orelse continue;
                    if (recent.items.len < ctx.keep or recent.items[ctx.keep - 1].time <= item.time) continue;
                    item.replacement = recent.items[0].output;
                },
                else => {
                    const recent = times.get(item.name) orelse continue;
                    const required = if (item.reason == .adopted_output) 1 else ctx.keep;
                    if (recent.items.len < required or recent.items[required - 1] <= item.time) continue;
                },
            }
            if (item.reason == .orphan) {
                const identity = if (item.run) |input|
                    reclaim.testIdentity(item.id, input, snap.outputs.get(input).?, locks.records.get(input).?.stat)
                else
                    item.id;
                if (!try ctx.state.observe(app, item.key, identity)) {
                    ctx.metrics.pending_orphans += 1;
                    ctx.metrics.pending_bytes += item.bytes;
                    if (ctx.explain) try app.print("  Keep {s}  {s} {s}, needs confirmation after 2h ({d:.1} MiB)\n", .{
                        &item.key, if (item.run != null) "test with only a leaf run" else "unreferenced pair", item.name, c.sizeMiB(item.bytes),
                    });
                    continue;
                }
            }
            list.items[n] = item;
            n += 1;
        }
        std.mem.sort(Candidate, list.items[0..n], {}, Candidate.older);
        return .{ .items = list.items[0..n] };
    }

    pub fn process(self: Plan, app: c.App, local: c.Dir, o: c.Dir, locks: *const manifest.Locks, state: *reclaim.State, i: usize) !u64 {
        const item = self.items[i];
        const io = app.io;
        const target = Output{ .key = item.key, .id = item.id };
        const payload = try target.reopen(app, o);
        defer payload.close(io);
        const child = if (item.child) |link| try link.reopen(app, o) else null;
        defer if (child) |*result| result.close(io);
        // Hold the newer compiler output through the entire deletion.
        const replacement = if (item.replacement) |link| try link.reopen(app, o) else null;
        defer if (replacement) |*current| current.close(io);
        const replacement_child = if (item.replacement_child) |link| try link.reopen(app, o) else null;
        defer if (replacement_child) |*current| current.close(io);
        const opt = c.Dir.StatFileOptions{ .follow_symlinks = false };
        const h = try local.openDir(io, "h", c.open_options);
        defer h.close(io);
        if (!c.sameStat(locks.h_stat.?, try h.stat(io)) or
            (try local.statFile(io, "o", opt)).inode != (try o.stat(io)).inode) return error.SourceChanged;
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
                try state.invalidated(app, input, try file.stat(io));
            }
            if (child) |*result| try result.remove(io, o);
            try payload.remove(io, o);
            if (state.observed.remove(item.key)) state.dirty = true;
        }
        return bytes;
    }
};
