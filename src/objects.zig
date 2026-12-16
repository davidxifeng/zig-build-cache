//! Classify local object directories without following links.
const std = @import("std");
const c = @import("common.zig");
const manifest = @import("manifest.zig");
const Str = c.Str;
const Hash = manifest.Hash;
const Usage = @import("usage.zig").Usage;
const discovery = @import("discovery.zig");
const history = @import("history.zig");
const pressure = @import("pressure.zig");

pub const Object = struct {
    key: Hash,
    bytes: u64,
    proof: history.Proof,
    last_seen: ?i64,

    pub fn since(self: Object) i64 {
        return @max(self.proof.replaced, self.last_seen orelse 0);
    }

    fn older(_: void, a: Object, b: Object) bool {
        if (a.since() != b.since()) return a.since() < b.since();
        // Several replacements can have the same second-resolution timestamp.
        if (a.proof.generation != b.proof.generation) return a.proof.generation > b.proof.generation;
        return std.mem.lessThan(u8, &a.key, &b.key);
    }
};

// Ordinary generation pruning and inspection accept flat directories.
// The pressure pass verifies individual compiler files separately.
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

pub const Plan = struct {
    pressure: pressure.Plan = .{},
    items: []Object,
    tracked: u64,
};

pub fn candidates(app: c.App, cache: c.Dir, objects: c.Dir, snapshot: *const manifest.Snapshot, usage: *const Usage, locks: *manifest.Locks, explain: bool, ctx: pressure.Context) !Plan {
    var tracked: u64 = 0;
    if (explain and snapshot.unfinished.count() > 0) {
        try app.print("  Manifests: {d} complete, {d} empty. Protecting unfinished tasks.\n", .{
            snapshot.outputs.count(), snapshot.unfinished.count(),
        });
    }
    const proofs = try history.proofs(app, ctx.dir, cache, objects, snapshot, usage, ctx.state.now, locks.apply);
    ctx.metrics.repaired_tasks += proofs.repaired;
    ctx.metrics.synced_tasks += proofs.synced;
    if (explain and proofs.repaired > 0) try app.print("  {s} history for {d} vanished task{s}\n", .{ if (locks.apply) "Repaired" else "Would repair", proofs.repaired, if (proofs.repaired == 1) "" else "s" });
    if (explain and proofs.synced > 0) try app.print("  {s} history for {d} settled task{s}\n", .{ if (locks.apply) "Synced" else "Would sync", proofs.synced, if (proofs.synced == 1) "" else "s" });
    try ctx.state.prepare(app, snapshot, usage);
    const extra: pressure.Plan = if (locks.pressure)
        try pressure.Plan.collect(app, ctx, cache, objects, snapshot, locks, &proofs, usage)
    else
        .{};
    var selected: std.AutoHashMapUnmanaged(Hash, void) = .empty;
    for (extra.items) |item| {
        try selected.put(app.alloc, item.key, {});
        if (item.child) |child| try selected.put(app.alloc, child.key, {});
    }
    var result: std.ArrayList(Object) = .empty;
    var iter = objects.iterate();
    while (try iter.next(app.io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) continue;
        const key = entry.name[0..32].*;
        const hit = usage.seen.get(key);
        if (hit) |use| {
            const dir = try objects.openDir(app.io, &key, c.open_options);
            defer dir.close(app.io);
            tracked += try app.size(dir);
            if (use.pinned) {
                if (explain) try app.print("  Keep {s}  latest trace for a checkout (last seen {d})\n", .{ &key, use.last });
                continue;
            }
        }
        if (selected.contains(key) or ctx.state.observed.contains(key)) continue;
        if (snapshot.live.contains(key)) {
            if (explain) try app.print("  Keep {s}  referenced by a manifest\n", .{&key});
            continue;
        }
        if (proofs.protected.get(key)) |input| {
            if (explain) try app.print("  Keep {s}  empty manifest for {s}\n", .{ &key, &input });
            continue;
        }
        const proof = proofs.replaced.get(key) orelse {
            if (explain) try app.print("  Keep {s}  no recorded replacement\n", .{&key});
            continue;
        };
        if (proof.generation <= ctx.keep) {
            if (explain) try app.print("  Keep {s}  generation {d} of {s} (keep {d})\n", .{ &key, proof.generation, &proof.input, ctx.keep });
            continue;
        }
        const bytes = try flatSize(app, objects, key) orelse {
            if (explain) try app.print("  Keep {s}  empty or non-regular output\n", .{&key});
            continue;
        };
        try result.append(app.alloc, .{
            .key = key,
            .bytes = bytes,
            .proof = proof,
            .last_seen = if (hit) |use| use.last else null,
        });
    }
    std.mem.sort(Object, result.items, {}, Object.older);
    return .{ .items = result.items, .tracked = tracked, .pressure = extra };
}

// Counts describe the references before a sweep. Use gc --explain to see
// which stale tasks pressure could invalidate.
pub fn report(app: c.App, entry_dir: c.Dir, now: i64, keep: usize) !void {
    const cache = try entry_dir.openDir(app.io, "local", c.open_options);
    defer cache.close(app.io);
    const o = try cache.openDir(app.io, "o", c.open_options);
    defer o.close(app.io);
    const snapshot = try manifest.Snapshot.forStats(app, cache);
    const traces = try @import("usage.zig").load(app, cache, now);
    const proofs = try history.proofs(app, entry_dir, cache, o, &snapshot, &traces, now, false);
    if (proofs.repaired > 0) try app.print("  History: {d} vanished task{s} can be repaired on the next sweep.\n", .{ proofs.repaired, if (proofs.repaired == 1) "" else "s" });
    if (proofs.synced > 0) try app.print("  History: {d} settled task{s} will sync on the next sweep.\n", .{ proofs.synced, if (proofs.synced == 1) "" else "s" });
    var referenced: u64 = 0;
    var unknown: u64 = 0;
    var retained: u64 = 0;
    var older: u64 = 0;
    var iter = o.iterate();
    while (try iter.next(app.io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) continue;
        const key = entry.name[0..32].*;
        const dir = try o.openDir(app.io, &key, c.open_options);
        defer dir.close(app.io);
        const size = try app.size(dir);
        const pinned = if (traces.seen.get(key)) |use| use.pinned else false;
        if (proofs.protected.contains(key) or pinned) {
            retained += size;
        } else if (snapshot.live.contains(key)) {
            referenced += size;
        } else if (proofs.replaced.get(key)) |proof| {
            if (proof.generation <= keep) retained += size else older += size;
        } else unknown += size;
    }
    try app.print("  Objects: {d:.1} MiB referenced, {d:.1} MiB protected, {d:.1} MiB older, {d:.1} MiB without history. See gc --explain.\n", .{
        c.sizeMiB(referenced), c.sizeMiB(retained), c.sizeMiB(older), c.sizeMiB(unknown),
    });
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
    const snapshot = try manifest.Snapshot.inspect(app, cache);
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
