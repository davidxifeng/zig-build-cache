//! A preview and an actual sweep use the same plan. Logical sizes exclude
//! busy entries and metadata. Size pressure can retire old generations and
//! vanished temporary workspaces. Expiry and a disk reserve are separate.
const std = @import("std");
const c = @import("common.zig");
const disk = @import("disk.zig");
const temporary = @import("temporary.zig");
const reclaim = @import("reclaim.zig");
const schedule = @import("schedule.zig");
const store = @import("store.zig");
const manifest = @import("manifest.zig");
const usage = @import("usage.zig");
const temp = @import("scratch.zig");
const objects = @import("objects.zig");
const Str = c.Str;
const Dir = c.Dir;

pub const Mode = union(enum) {
    stats,
    preview,
    apply,
    automatic: struct { policy: schedule.Policy, started: std.Io.Timestamp },
};
const Entry = struct {
    key: store.Key,
    info: store.Info,
    bytes: u64,
    trace: ?usage.Summary = null,
    fn largest(_: void, a: Entry, b: Entry) bool {
        if (a.bytes == b.bytes) return older({}, a, b);
        return a.bytes > b.bytes;
    }

    fn older(_: void, a: Entry, b: Entry) bool {
        if (a.info.used.nanoseconds == b.info.used.nanoseconds) return std.mem.lessThan(u8, &a.key, &b.key);
        return a.info.used.nanoseconds < b.info.used.nanoseconds;
    }
};

const Sweep = struct {
    app: c.App,
    mode: Mode,
    explain: bool,
    root: Dir,
    now: i64,
    limit: u64,
    generations: usize,
    shortfall: u64,
    total: u64 = 0,
    removed: u64 = 0,
    busy: usize = 0,
    busy_measured: usize = 0,
    busy_bytes: u64 = 0,
    metrics: schedule.Metrics = .{},

    // Both targets are satisfied by the same removals. Do not add the
    // shortfall to the amount already required by the size budget.
    fn needsSpace(self: *const Sweep) bool {
        return self.total > self.limit or self.removed < self.shortfall;
    }

    fn pressureReason(self: *const Sweep) Str {
        return if (self.total > self.limit) "over budget" else "low disk space";
    }

    // A building project can change during the walk. Never use its
    // approximate size as evidence for deleting another project's outputs.
    fn estimateBusy(self: *Sweep, dir: Dir, key: store.Key, name: Str) !void {
        const app = self.app;
        if (!try store.lockFile(dir).tryLock(app.io, .shared)) return error.WouldBlock;
        const info = try store.verify(app, dir, key);
        if (!c.eq(info.name, name)) return error.UnownedCache;
        const local = try dir.openDir(app.io, "local", c.open_options);
        defer local.close(app.io);
        const bytes = try app.size(local);
        self.busy_measured += 1;
        self.busy_bytes += bytes;
        try app.print("Busy (estimate): {d:.1} MiB  {s}\n", .{ c.sizeMiB(bytes), info.label });
    }

    fn inventory(self: *Sweep) ![]Entry {
        const app = self.app;
        var result: std.ArrayList(Entry) = .empty;
        var iter = self.root.iterate();
        while (try iter.next(app.io)) |entry| {
            if (entry.kind != .directory) continue;
            const key = store.directoryKey(entry.name) orelse continue;
            const dir = try self.root.openDir(app.io, entry.name, c.open_options);
            defer dir.close(app.io);
            if (!try store.lockFile(dir).tryLock(app.io, .exclusive)) {
                self.busy += 1;
                if (self.mode == .stats) self.estimateBusy(dir, key, entry.name) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled, error.WriteFailed => return err,
                    else => try app.print("Busy (size unavailable): {s}\n", .{entry.name}),
                };
                if (self.explain) try app.print("Skip {s}  project locked by a build\n", .{entry.name});
                continue;
            }
            const info = store.verify(app, dir, key) catch {
                self.metrics.invalid_metadata += 1;
                if (self.explain) try app.print("Skip {s}  unverified owner\n", .{entry.name});
                continue;
            };
            if (!c.eq(entry.name, info.name)) {
                self.metrics.invalid_metadata += 1;
                if (self.explain) try app.print("Skip {s}  directory name does not match owner\n", .{entry.name});
                continue;
            }
            const local = dir.openDir(app.io, "local", c.open_options) catch continue;
            defer local.close(app.io);
            const bytes = try app.size(local);
            const trace = if (self.mode == .stats) usage.summarize(app, local, self.now) catch null else null;
            try result.append(app.alloc, .{ .key = key, .info = info, .bytes = bytes, .trace = trace });
            self.total += bytes;
        }
        if (self.mode == .stats) {
            std.mem.sort(Entry, result.items, {}, Entry.largest);
        } else std.mem.sort(Entry, result.items, {}, Entry.older);
        return result.items;
    }

    // Entries may have been rebuilt after inventory. Recheck under lock and
    // never let a stale plan act on a new generation.
    fn reacquire(self: *Sweep, entry: Entry) !?Dir {
        const io = self.app.io;
        const dir = try self.root.openDir(io, entry.info.name, c.open_options);
        errdefer dir.close(io);
        if (try store.lockFile(dir).tryLock(io, .exclusive)) {
            const info = try store.verify(self.app, dir, entry.key);
            if (info.used.nanoseconds == entry.info.used.nanoseconds) return dir;
        }
        dir.close(io);
        self.metrics.changed_projects += 1;
        if (self.explain) try self.app.print("Skip {s}  active or rebuilt during scan\n", .{entry.info.label});
        return null;
    }

    fn remove(self: *Sweep, dir: Dir, name: Str, bytes: u64, label: Str) !void {
        const dry = self.mode == .preview;
        if (!dry) try dir.deleteTree(self.app.io, name);
        try self.account(name, bytes, label);
    }

    fn account(self: *Sweep, name: Str, bytes: u64, label: Str) !void {
        const dry = self.mode == .preview;
        self.total -|= bytes;
        self.removed += bytes;
        if (self.mode != .automatic) try self.app.print("{s} {d:.1} MiB  {s}  {s}\n", .{
            if (dry) "Would remove" else "Removed", c.sizeMiB(bytes), label, name,
        });
    }

    fn trimScratch(self: *Sweep, app: c.App, local: Dir, entry: *Entry, live_tmp: *const std.AutoHashMapUnmanaged(temp.Key, void)) !void {
        const tmp = try temp.openTmp(app, local) orelse return;
        defer tmp.close(app.io);
        // Enumerate before unlinking. Deleting while iterating can skip entries.
        var keys: std.ArrayList(temp.Key) = .empty;
        var iter = tmp.iterate();
        while (try iter.next(app.io)) |child| {
            if (child.kind != .directory or !temp.isKey(child.name)) continue;
            try keys.append(app.alloc, child.name[0..16].*);
        }
        for (keys.items) |key| {
            if (live_tmp.contains(key)) {
                if (self.explain) try app.print("  Keep tmp/{s}  referenced by a manifest\n", .{&key});
                continue;
            }
            const item = temp.Item.open(app, tmp, key) catch |err| {
                if (self.explain) try app.print("  Keep tmp/{s}  unchecked ({s})\n", .{ &key, @errorName(err) });
                continue;
            };
            defer item.close(app);
            if (item.age(self.now) < c.grace) {
                if (self.explain) try app.print("  Keep tmp/{s}  modified within 2h\n", .{&key});
                continue;
            }
            const name = try app.join(&.{ "tmp", &key, item.name });
            if (self.explain) try app.print("  Temporary Zig object unchanged for 2h\n", .{});
            if (self.mode != .preview) try item.remove(app, tmp) else try item.check(app, tmp);
            try self.account(name, item.stat.size, entry.info.label);
            self.metrics.scratch_bytes += item.stat.size;
            entry.bytes -|= item.stat.size;
        }
    }

    fn trim(self: *Sweep, entry: *Entry) !void {
        const app = self.app;
        const dir = try self.reacquire(entry.*) orelse return;
        defer dir.close(app.io);
        const local = try dir.openDir(app.io, "local", c.open_options);
        defer local.close(app.io);
        const o = local.openDir(app.io, "o", c.open_options) catch |err| {
            if (err == error.FileNotFound) self.metrics.no_objects += 1 else self.metrics.invalid_metadata += 1;
            if (self.explain) try app.print("  Skip object analysis: no usable object directory ({s})\n", .{@errorName(err)});
            return;
        };
        defer o.close(app.io);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var scratch = app;
        scratch.alloc = arena.allocator();
        const traces = usage.load(scratch, local, self.now) catch {
            self.metrics.invalid_usage += 1;
            self.metrics.invalid_metadata += 1;
            if (self.mode != .automatic) try app.print("Skipped object analysis for {s} (InvalidUsage)\n", .{entry.info.label});
            return;
        };
        if (self.explain) try traces.summary().report(app);
        var state = reclaim.State.load(scratch, local, self.now) catch {
            self.metrics.invalid_reclaim_index += 1;
            self.metrics.invalid_metadata += 1;
            if (self.mode != .automatic) try app.print("Skipped object analysis for {s} (InvalidReclaimIndex)\n", .{entry.info.label});
            return;
        };
        var locks: manifest.Locks = .{ .pressure = self.needsSpace(), .apply = self.mode != .preview, .retiring = state.due() };
        defer locks.release(scratch);
        const snapshot = manifest.Snapshot.read(scratch, local, &locks) catch |err| {
            switch (err) {
                error.WouldBlock => self.metrics.locked_manifests += 1,
                error.SourceChanged => self.metrics.changed_projects += 1,
                error.NoManifests => self.metrics.no_manifests += 1,
                error.IncompleteManifest => self.metrics.incomplete_manifests += 1,
                else => self.metrics.invalid_metadata += 1,
            }
            if (self.mode != .automatic) try app.print("Skipped object analysis for {s} ({s})\n", .{ entry.info.label, @errorName(err) });
            return;
        };
        self.trimScratch(scratch, local, entry, &snapshot.live_tmp) catch |err| {
            if (err == error.OutOfMemory or err == error.WriteFailed or err == error.Canceled) return err;
            if (self.explain) try app.print("  Skipped scratch cleanup ({s})\n", .{@errorName(err)});
        };
        var plan = objects.candidates(scratch, local, o, &snapshot, &traces, &locks, self.explain, .{
            .dir = dir,
            .key = entry.key,
            .label = entry.info.label,
            .keep = self.generations,
            .state = &state,
            .metrics = &self.metrics,
            .explain = self.explain,
        }) catch |err| {
            switch (err) {
                error.WouldBlock => self.metrics.locked_manifests += 1,
                error.SourceChanged => self.metrics.changed_projects += 1,
                else => {
                    self.metrics.invalid_metadata += 1;
                    switch (err) {
                        error.MissingManifest => self.metrics.missing_manifests += 1,
                        error.HistoryOutOfDate => self.metrics.history_out_of_date += 1,
                        error.InvalidHistory => self.metrics.invalid_history += 1,
                        else => {},
                    }
                },
            }
            if (self.mode != .automatic) try app.print("Skipped object analysis for {s} ({s})\n", .{ entry.info.label, @errorName(err) });
            return;
        };
        if (self.explain and traces.peak > 0) try app.print("  Tracked on disk: {d:.2} MiB\n", .{c.sizeMiB(plan.tracked)});
        for (plan.items) |obj| {
            const expired = self.now - obj.since() >= c.grace;
            const pressure = obj.last_seen != null and plan.tracked > traces.budget();
            if (!expired and !pressure and !self.needsSpace()) {
                if (self.explain) try app.print("  Keep {s}  replaced less than 2h ago, within budget\n", .{&obj.key});
                continue;
            }
            if (self.explain) try app.print("  Generation {d} of {s}  {s}\n", .{
                obj.proof.generation, &obj.proof.input, if (expired) "superseded for 2h" else if (pressure) "over trace budget" else self.pressureReason(),
            });
            try self.remove(o, &obj.key, obj.bytes, entry.info.label);
            self.metrics.generation_bytes += obj.bytes;
            entry.bytes -|= obj.bytes;
            if (obj.last_seen != null) plan.tracked -|= obj.bytes;
        }
        for (plan.pressure.items, 0..) |item, i| {
            if (!self.needsSpace()) {
                if (self.explain) try app.print("  Keep {s}  pressure relieved\n", .{&item.key});
                continue;
            }
            const bytes = plan.pressure.process(scratch, local, o, &locks, &state, i) catch |err| switch (err) {
                error.WouldBlock => {
                    self.metrics.locked_outputs += 1;
                    continue;
                },
                else => return err,
            };
            if (self.explain) {
                const reason: Str = switch (item.reason) {
                    .changed_source => "changed Zig source",
                    .changed_history => "older generation of changed Zig source",
                    .superseded_test => "superseded test executable",
                    .superseded_strip => "superseded strip chain",
                    .changed_strip => "strip chain with changed Zig source",
                    .changed_dylib => "dynamic library with changed Zig source",
                    .orphan => if (item.run != null) "confirmed test with only a leaf run" else "confirmed unreferenced pair",
                    .adopted_output => "pre-adoption compiler output",
                };
                try app.print("  Pressure: {s}  {s}\n", .{ reason, item.name });
                if (item.child) |child| try app.print("    Includes stripped output o/{s}\n", .{&child.key});
                for ([_]?store.Key{ item.run, item.owner }) |maybe| {
                    if (maybe) |input| try app.print("    {s} h/{s}\n", .{ if (locks.apply) "Invalidated" else "Would invalidate", &input });
                }
            }
            switch (item.reason) {
                .superseded_test => self.metrics.test_bytes += bytes,
                .superseded_strip, .changed_strip => self.metrics.strip_bytes += bytes,
                .changed_dylib => self.metrics.dylib_bytes += bytes,
                .orphan => self.metrics.orphan_bytes += bytes,
                .changed_source, .changed_history => self.metrics.stale_bytes += bytes,
                .adopted_output => self.metrics.adopted_bytes += bytes,
            }
            try self.account(&item.key, bytes, entry.info.label);
            entry.bytes -|= bytes;
        }
        const pruned = try state.prune(scratch, local, o, &locks);
        self.metrics.pruned_manifests += pruned;
        if (pruned > 0 and self.mode != .automatic)
            try app.print("  {s} {d} GC-created empty manifests\n", .{ if (locks.apply) "Pruned" else "Would prune", pruned });
        if (locks.apply) try state.save(scratch, local);
    }

    fn evict(self: *Sweep, entry: Entry, vanished: bool) !void {
        const dir = try self.reacquire(entry) orelse return;
        defer dir.close(self.app.io);
        const local = try dir.openDir(self.app.io, "local", c.open_options);
        defer local.close(self.app.io);
        if (self.now - entry.info.used.toSeconds() < 7 * c.day) {
            const summary = usage.summarize(self.app, local, self.now) catch {
                if (self.explain) try self.app.print("Keep project {s}  unreadable trace data\n", .{entry.info.label});
                return;
            };
            if (summary.peak > 0) {
                if (self.explain) try self.app.print("Keep project {s}  traced within 24h\n", .{entry.info.label});
                return;
            }
        }
        if (vanished and !temporary.vanished(self.app, entry.info.label)) return;
        if (self.explain) {
            if (vanished) {
                try self.app.print("  Whole cache: vanished temporary project, idle for at least 1h\n", .{});
            } else if (self.now - entry.info.used.toSeconds() >= 7 * c.day) {
                try self.app.print("  Whole cache: idle for 7 days\n", .{});
            } else try self.app.print("  Whole cache: low disk space, least recently used\n", .{});
        }
        try self.remove(dir, "local", entry.bytes, entry.info.label);
        self.metrics.project_bytes += entry.bytes;
        if (vanished) self.metrics.expired_temp_projects += 1;
        if (self.mode != .preview) {
            dir.deleteFile(self.app.io, store.origin) catch |err| if (err != error.FileNotFound) return err;
        }
    }

    fn reportObjects(self: *Sweep, entry: Entry) !void {
        const dir = try self.reacquire(entry) orelse return;
        defer dir.close(self.app.io);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var app = self.app;
        app.alloc = arena.allocator();
        try objects.report(app, dir, self.now, self.generations);
    }

    fn sweep(self: *Sweep, compiler: Str, entries: []Entry) !void {
        if (self.mode == .stats) {
            var recent: u64 = 0;
            var versions: std.StringHashMapUnmanaged(void) = .empty;
            for (entries) |entry| {
                try versions.put(self.app.alloc, entry.info.version, {});
                if (self.now - entry.info.used.toSeconds() < c.day) recent += entry.bytes;
                const share = c.percent(entry.bytes, self.total);
                const idle = @divTrunc(@max(0, self.now - entry.info.used.toSeconds()), c.hour);
                try self.app.print("{d:>9.1} MiB  {d:>5.1}%  {d}h idle  Zig {s}  {s}\n", .{
                    c.sizeMiB(entry.bytes), share, idle, entry.info.version, entry.info.label,
                });
                if (entry.trace) |t| try t.report(self.app) else try self.app.print("  Invalid trace data\n", .{});
                if (self.needsSpace() and manifest.supported(entry.info.version)) {
                    self.reportObjects(entry) catch |err| if (err != error.FileNotFound) {
                        try self.app.print("  Object breakdown unavailable ({s})\n", .{@errorName(err)});
                    };
                }
            }
            try self.app.print("Managed caches: {d}. Zig versions: {d}. Used within 24h: {d:.1} MiB. Idle 24h or more: {d:.1} MiB.\n", .{
                entries.len, versions.count(), c.sizeMiB(recent), c.sizeMiB(self.total - recent),
            });
        } else {
            for (entries) |*entry| {
                if (self.explain) try self.app.print("Project {s}  Zig {s}\n", .{ entry.info.label, entry.info.version });
                if (self.now - entry.info.used.toSeconds() >= 7 * c.day) {
                    try self.evict(entry.*, false);
                    entry.bytes = 0;
                } else if (self.needsSpace() and self.now - entry.info.used.toSeconds() >= c.hour and
                    temporary.vanished(self.app, entry.info.label))
                {
                    try self.evict(entry.*, true);
                    entry.bytes = 0;
                } else if (manifest.supported(compiler) and c.eq(entry.info.version, compiler)) {
                    try self.trim(entry);
                } else {
                    self.metrics.unsupported_projects += 1;
                    if (self.explain) try self.app.print("  Skip object analysis: compiler mismatch\n", .{});
                }
            }
            // The opt-in disk reserve alone can justify early whole-project
            // eviction. Stop once it is met, even if the store is over budget.
            for (entries) |entry| {
                if (self.removed >= self.shortfall) break;
                if (entry.bytes == 0) continue;
                if (self.now - entry.info.used.toSeconds() >= c.hour) {
                    try self.evict(entry, false);
                } else if (self.explain) try self.app.print("Keep project {s}  used within the last hour\n", .{entry.info.label});
            }
        }
        if (self.mode == .automatic) return;
        if (self.explain and self.metrics.pending_orphans > 0) {
            try self.app.print("Awaiting confirmation: {d} pairs ({d:.1} MiB).{s}\n", .{
                self.metrics.pending_orphans,
                c.sizeMiB(self.metrics.pending_bytes),
                if (self.mode == .preview) " Preview does not start the 2h observation period." else "",
            });
        }
        if (self.mode != .stats) try self.app.print("{s}: {d:.1} MiB. ", .{
            if (self.mode == .preview) "Preview" else "Removed", c.sizeMiB(self.removed),
        });
        try self.app.print("{s}{s}: {d:.1} MiB / {d} MiB. Busy projects skipped: {d}.\n", .{
            if (self.mode == .preview) "After GC" else "Managed",
            if (self.busy > 0) " (excluding busy projects)" else "",
            c.sizeMiB(self.total),
            self.limit / c.mib,
            self.busy,
        });
        if (self.mode == .stats and self.busy_measured > 0) {
            try self.app.print("Estimated total including {d} busy project{s}: {d:.1} MiB. Unmeasured: {d}.\n", .{
                self.busy_measured,
                if (self.busy_measured == 1) "" else "s",
                c.sizeMiB(self.total + self.busy_bytes),
                self.busy - self.busy_measured,
            });
        }
        if (self.total > self.limit) {
            try self.app.print("Over budget by {d:.1} MiB.\n", .{c.sizeMiB(self.total - self.limit)});
            if (self.mode != .stats) try self.app.print("The size budget alone never removes an existing project cache.\n", .{});
        }
    }
};

pub fn run(app: c.App, mode: Mode, compiler: Str, explain: bool) !void {
    if (mode != .stats) try @import("cache_paths.zig").check(app, null, &.{});
    const generations = try app.generations();
    const limit = try app.limit();
    const minimum = try disk.reserve(app);
    var space = disk.Space{ .minimum = minimum, .free = null };
    if (mode != .automatic and (mode == .stats or explain or minimum > 0)) {
        space = disk.Space.measure(app, minimum);
        try space.report(app);
    }
    const root = Dir.cwd().openDir(app.io, app.root, c.open_options) catch |err| switch (err) {
        error.FileNotFound => return app.print("No managed caches in {s}.\n", .{app.root}),
        else => return err,
    };
    defer root.close(app.io);
    if (!try store.lockFile(root).tryLock(app.io, .exclusive)) {
        if (mode != .automatic) return error.CollectorBusy;
        return;
    }
    const now = app.now();
    var action: schedule.Action = .sweep;
    if (mode == .automatic) {
        action = try schedule.decide(app, root, mode.automatic.policy, now, mode.automatic.started);
        if (action == .off or action == .wait) return;
        if (minimum > 0) space = disk.Space.measure(app, minimum);
    }
    var collector = Sweep{ .app = app, .mode = mode, .explain = explain, .root = root, .now = now, .limit = limit, .generations = generations, .shortfall = space.shortfall() };
    const start = std.Io.Timestamp.now(app.io, .awake);
    const entries = try collector.inventory();
    // Reuse the locked inventory when a pressure check needs a full sweep.
    if (action == .probe and !collector.needsSpace()) return schedule.record(app, root, null);
    const before = collector.total;
    try collector.sweep(compiler, entries);
    if (mode == .stats) try schedule.report(app, root, now);
    if (mode == .preview and space.shortfall() > collector.removed)
        try app.print("Estimated remaining shortfall: {d:.1} MiB. Protected caches retained.\n", .{c.sizeMiB(space.shortfall() - collector.removed)});
    if (mode == .apply and space.shortfall() > 0) {
        try app.print("After GC. ", .{});
        try disk.Space.measure(app, minimum).report(app);
    }
    const elapsed = std.Io.Timestamp.now(app.io, .awake).nanoseconds - start.nanoseconds;
    collector.metrics.elapsed_ms = @intCast(@divTrunc(@max(0, elapsed), std.time.ns_per_ms));
    if (mode == .automatic) try schedule.record(app, root, .{
        .unix_seconds = app.now(),
        .before_bytes = before,
        .removed_bytes = collector.removed,
        .after_bytes = collector.total,
        .budget_bytes = limit,
        .busy_projects = collector.busy,
        .metrics = collector.metrics,
    });
}

test "LRU sorts oldest projects first with a stable tie breaker" {
    const entry: Entry = .{ .key = @splat('a'), .bytes = 1, .info = .{ .name = "a", .version = "0.17.1", .used = .fromNanoseconds(10), .label = "a" } };
    var other = entry;
    other.key = @splat('b');
    try std.testing.expect(Entry.older({}, entry, other));
    other.info.used = .fromNanoseconds(1);
    try std.testing.expect(Entry.older({}, other, entry));
}
