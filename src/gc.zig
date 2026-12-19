//! Managed GC treats a verified project's local/ as a single disposable unit.
//! There is no dependency on the compiler or its cache layout.
const std = @import("std");
const c = @import("common.zig");
const disk = @import("disk.zig");
const index = @import("index.zig");
const manifest = @import("manifest.zig");
const objects = @import("objects.zig");
const schedule = @import("schedule.zig");
const store = @import("store.zig");
const usage = @import("usage.zig");
const Str = c.Str;
const Dir = c.Dir;

pub const PostBuild = struct {
    pruned: objects.Prune = .{},
    trimmed: objects.Trim = .{},
    zir: objects.ZirTrim = .{},

    pub fn removedBytes(self: PostBuild) u64 {
        return self.pruned.bytes +| self.trimmed.bytes +| self.zir.bytes;
    }
};

pub const Mode = union(enum) {
    stats,
    preview,
    apply,
    automatic: struct {
        policy: schedule.Policy,
        started: std.Io.Timestamp,
        post: PostBuild = .{},
    },
};

const Inode = std.Io.File.INode;
const reset = ".last-reset";
const trim_stamp = ".last-trim";
const trash = ".removing";
const recent = 6 * c.hour;
const reset_cooldown = 1 * c.hour;
const emergency_cooldown = 15 * 60;
const trim_cooldown = 60;

fn coldRecorded(app: c.App, dir: Dir, inode: Inode) bool {
    const data = (index.read(app, dir, store.cold_size) catch return false) orelse return false;
    const id, const size = std.mem.cutScalar(u8, data, ' ') orelse return false;
    if ((std.fmt.parseUnsigned(Inode, id, 10) catch return false) != inode) return false;
    _ = std.fmt.parseUnsigned(u64, size, 10) catch return false;
    return true;
}

// Record exactly one measurement per new cache, while still holding the
// build lease. The inode prevents an adoption from inheriting this estimate.
pub fn recordCold(app: c.App, dir: Dir) !void {
    const local = try dir.openDir(app.io, "local", c.open_options);
    defer local.close(app.io);
    const inode = (try local.stat(app.io)).inode;
    if (coldRecorded(app, dir, inode)) return;
    const bytes = try app.size(local);
    try index.write(app, dir, store.cold_size, try std.fmt.allocPrint(app.alloc, "{d} {d}", .{ inode, bytes }));
}

fn coldBytes(app: c.App, dir: Dir, inode: Inode) !u64 {
    const data = try index.read(app, dir, store.cold_size) orelse return 0;
    const id, const size = std.mem.cutScalar(u8, data, ' ') orelse return 0;
    if (try std.fmt.parseUnsigned(Inode, id, 10) != inode) return 0;
    return std.fmt.parseUnsigned(u64, size, 10);
}

const Decision = enum {
    expired,
    low_space,
    budget,
    oversized,
    within_budget,
    recent_use,
    cooldown,
    cold_build,

    fn message(self: Decision) Str {
        return switch (self) {
            .expired => "idle for 7 days",
            .low_space => "low disk space, least recently used",
            .budget => "over budget, least recently used",
            .oversized => "project exceeds budget",
            .within_budget => "within budget",
            .recent_use => "used within 6h",
            .cooldown => "reset recently",
            .cold_build => "cold build already reaches budget",
        };
    }
};

fn trimCooldownActive(app: c.App, dir: Dir, now: i64) bool {
    const st = dir.statFile(app.io, trim_stamp, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file or st.nlink != 1) return false;
    const stamp = st.mtime.toSeconds();
    return stamp <= now and now - stamp < trim_cooldown;
}

// Immediately prune unreferenced local o/<hash> directories for a single
// project after a successful build. When the project still exceeds its cap,
// also trim oldest leaf manifests (throttled to 60s unless > 1.5x cap) and
// overflow ZIR files so back-to-back builds never spike unboundedly.
pub fn pruneProject(app: c.App, desc: store.Description, limit: u64) !PostBuild {
    const dir = try store.openEntry(app, desc, false) orelse return .{};
    defer dir.close(app.io);
    if (!try store.lockFile(dir).tryLock(app.io, .exclusive)) return .{};
    const info = store.verify(app, dir, desc.key) catch return .{};
    if (!c.eq(info.name, desc.name) or !manifest.supported(info.version)) return .{};
    const local = dir.openDir(app.io, "local", c.open_options) catch return .{};
    defer local.close(app.io);
    var post: PostBuild = .{};
    post.pruned = try objects.pruneOrphans(app, local, true, false);
    const bytes = app.size(local) catch return post;
    const inode = (local.stat(app.io) catch return post).inode;
    const cold = coldBytes(app, dir, inode) catch 0;
    const project_cap = if (cold >= limit) cold +| limit else limit;
    if (bytes <= project_cap) return post;
    const now = app.now();
    if (trimCooldownActive(app, dir, now) and bytes <= project_cap +| (project_cap / 2)) return post;
    post.trimmed = try objects.trimManifests(app, local, bytes - project_cap, true);
    const remaining = bytes -| post.trimmed.bytes;
    if (remaining > project_cap) {
        post.zir = try objects.trimZir(app, local, now, objects.zirCap(limit), remaining - project_cap, true);
    }
    if (dir.createFileAtomic(app.io, trim_stamp, .{ .replace = true })) |created| {
        var f = created;
        defer f.deinit(app.io);
        f.replace(app.io) catch {};
    } else |_| {}
    store.lockFile(dir).setTimestamps(app.io, .{ .modify_timestamp = .{ .new = info.used } }) catch {};
    return post;
}

const Entry = struct {
    key: store.Key,
    info: store.Info,
    bytes: u64,
    inode: Inode,
    cold: u64 = 0,
    last_reset: ?i64 = null,
    trace: ?usage.Summary = null,
    skipped: bool = false,

    fn cap(self: Entry, limit: u64) u64 {
        return if (self.cold >= limit) self.cold +| limit else limit;
    }

    fn decide(self: Entry, now: i64, limit: u64, total: u64, low: bool) Decision {
        const idle = now - self.info.used.toSeconds();
        if (idle >= 7 * c.day) return .expired;
        if (self.bytes == 0) return .within_budget;
        if (!low and total <= limit) return .within_budget;
        if (idle >= recent and (low or total > self.bytes)) return if (low) .low_space else .budget;
        if (self.bytes <= limit) return .recent_use;
        // A cold build can itself exceed the entire store budget. Allow one
        // budget's worth of growth before another reset would be useful.
        if (self.cold >= limit and self.bytes <= self.cold +| limit) return .cold_build;
        if (self.last_reset) |stamp| {
            if (stamp <= now) {
                const since = now - stamp;
                const hard = self.cap(limit) +| limit;
                const wait: i64 = if (low or self.bytes > hard) emergency_cooldown else reset_cooldown;
                if (since < wait) return .cooldown;
            }
        }
        return .oversized;
    }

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
    minimum: ?u64,
    shortfall: u64,
    total: u64 = 0,
    removed: u64 = 0,
    busy: usize = 0,
    busy_measured: usize = 0,
    busy_bytes: u64 = 0,
    metrics: schedule.Metrics = .{},

    // Only resume a deletion if the detached directory is the one recorded
    // before rename. An unrelated file or link at this name is never removed.
    fn finishRemoval(self: *Sweep, dir: Dir, info: store.Info) !void {
        const app = self.app;
        const st = dir.statFile(app.io, trash, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const saved = try index.read(app, dir, reset) orelse return error.UnownedCache;
        if (st.kind != .directory or st.inode != try std.fmt.parseUnsigned(Inode, saved, 10)) return error.UnownedCache;
        if (self.mode == .stats or self.mode == .preview) {
            try app.print("Pending removal: {s}/{s}\n", .{ info.name, trash });
            return;
        }
        try dir.deleteTree(app.io, trash);
        // Resuming an interrupted removal must not refresh a new local/
        // or cause our own last-use check to report a concurrent build.
        try store.lockFile(dir).setTimestamps(app.io, .{ .modify_timestamp = .{ .new = info.used } });
        // Logical bytes can differ greatly from reclaimed space (hard links,
        // sparse files and snapshots). Only the volume can confirm success.
        if (self.shortfall > 0) self.shortfall = disk.Space.measure(app, self.minimum).shortfall();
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
            self.finishRemoval(dir, info) catch |err| {
                self.metrics.invalid_metadata += 1;
                if (self.explain) try app.print("Skip {s}  pending removal ({s})\n", .{ info.name, @errorName(err) });
                continue;
            };
            const local = dir.openDir(app.io, "local", c.open_options) catch |err| {
                if (err != error.FileNotFound) {
                    self.metrics.invalid_metadata += 1;
                    if (self.explain) try app.print("Skip {s}  unsafe local directory\n", .{info.name});
                }
                continue;
            };
            defer local.close(app.io);
            const bytes = try app.size(local);
            const inode = (try local.stat(app.io)).inode;
            var item = Entry{ .key = key, .info = info, .bytes = bytes, .inode = inode };
            if (self.mode == .stats) {
                item.trace = usage.summarize(app, local, self.now) catch null;
            } else if (bytes > self.limit) {
                item.cold = coldBytes(app, dir, inode) catch 0;
                if (dir.statFile(app.io, reset, .{ .follow_symlinks = false })) |st| {
                    if (st.kind == .file and st.nlink == 1) item.last_reset = st.mtime.toSeconds();
                } else |_| {}
            }
            try result.append(app.alloc, item);
            self.total += bytes;
        }
        if (self.mode == .stats) {
            std.mem.sort(Entry, result.items, {}, Entry.largest);
        } else std.mem.sort(Entry, result.items, {}, Entry.older);
        return result.items;
    }

    // Entries may have been rebuilt after inventory. Recheck under lock and
    // never let a stale plan act on a replacement directory.
    fn reacquire(self: *Sweep, entry: Entry) !?Dir {
        const io = self.app.io;
        const dir = try self.root.openDir(io, entry.info.name, c.open_options);
        errdefer dir.close(io);
        if (try store.lockFile(dir).tryLock(io, .exclusive)) {
            const info = try store.verify(self.app, dir, entry.key);
            const st = dir.statFile(io, "local", .{ .follow_symlinks = false }) catch null;
            if (c.eq(info.name, entry.info.name) and info.used.nanoseconds == entry.info.used.nanoseconds and
                st != null and st.?.kind == .directory and st.?.inode == entry.inode) return dir;
        }
        dir.close(io);
        self.metrics.changed_projects += 1;
        if (self.explain) try self.app.print("Skip {s}  active or rebuilt during scan\n", .{entry.info.label});
        return null;
    }

    fn collect(self: *Sweep, entry: Entry) !void {
        const app = self.app;
        const decision = entry.decide(self.now, self.limit, self.total, self.shortfall > 0);
        const keep = switch (decision) {
            .expired, .low_space, .budget, .oversized => false,
            else => true,
        };
        if (self.explain) try app.print("{s} {s}  {s}\n", .{
            if (keep) "Keep" else "Whole cache", entry.info.label, decision.message(),
        });
        if (self.explain and decision == .cold_build)
            try app.print("  Cold build {d:.1} MiB. Reset above {d:.1} MiB.\n", .{ c.sizeMiB(entry.cold), c.sizeMiB(entry.cold +| self.limit) });
        if (keep) return;
        const dir = try self.reacquire(entry) orelse return;
        defer dir.close(app.io);
        if (self.mode == .preview) {
            self.shortfall -|= entry.bytes;
        } else {
            try index.write(app, dir, reset, try std.fmt.allocPrint(app.alloc, "{d}", .{entry.inode}));
            try dir.renamePreserve("local", dir, trash, app.io);
            dir.deleteFile(app.io, store.origin) catch |err| if (err != error.FileNotFound) return err;
            dir.deleteFile(app.io, store.cold_size) catch |err| if (err != error.FileNotFound) return err;
            dir.deleteFile(app.io, trim_stamp) catch |err| if (err != error.FileNotFound) return err;
            try self.finishRemoval(dir, entry.info);
        }
        switch (decision) {
            .expired => self.metrics.expired += 1,
            .low_space => self.metrics.low_space += 1,
            .budget => self.metrics.budget += 1,
            .oversized => self.metrics.oversized += 1,
            else => unreachable,
        }
        self.total -= entry.bytes;
        self.removed += entry.bytes;
        if (self.mode != .automatic) try app.print("{s} {d:.1} MiB  {s}  local\n", .{
            if (self.mode == .preview) "Would remove" else "Removed", c.sizeMiB(entry.bytes), entry.info.label,
        });
    }

    fn pruneEntry(self: *Sweep, entry: *Entry) !void {
        const app = self.app;
        if (self.now - entry.info.used.toSeconds() >= 7 * c.day) return;
        if (entry.bytes == 0 or !manifest.supported(entry.info.version)) return;
        const dir = try self.reacquire(entry.*) orelse {
            entry.skipped = true;
            return;
        };
        defer dir.close(app.io);
        const local = dir.openDir(app.io, "local", c.open_options) catch return;
        defer local.close(app.io);
        const pruned = try objects.pruneOrphans(app, local, self.mode != .preview, self.explain);
        if (pruned.count > 0) {
            const reclaimed = @min(entry.bytes, pruned.bytes);
            entry.bytes -= reclaimed;
            self.total -= reclaimed;
            self.removed += reclaimed;
            self.metrics.pruned_outputs += pruned.count;
            if (self.mode == .preview) {
                self.shortfall -|= reclaimed;
            } else if (self.shortfall > 0) {
                self.shortfall = disk.Space.measure(app, self.minimum).shortfall();
            }
            if (self.mode != .automatic) try app.print("{s} {d:.1} MiB  {s}  {d} unreferenced output{s}\n", .{
                if (self.mode == .preview) "Would prune" else "Pruned",
                c.sizeMiB(reclaimed),
                entry.info.label,
                pruned.count,
                if (pruned.count == 1) "" else "s",
            });
        }
        const project_cap = entry.cap(self.limit);
        if (entry.bytes > project_cap) {
            const trimmed = try objects.trimManifests(app, local, entry.bytes - project_cap, self.mode != .preview);
            if (trimmed.manifests > 0) {
                const reclaimed = @min(entry.bytes, trimmed.bytes);
                entry.bytes -= reclaimed;
                self.total -= reclaimed;
                self.removed += reclaimed;
                self.metrics.pruned_outputs += trimmed.outputs;
                self.metrics.trimmed_manifests += trimmed.manifests;
                if (self.mode == .preview) {
                    self.shortfall -|= reclaimed;
                } else if (self.shortfall > 0) {
                    self.shortfall = disk.Space.measure(app, self.minimum).shortfall();
                }
                if (self.mode != .automatic) try app.print("{s} {d:.1} MiB  {s}  {d} old manifest{s}, {d} output{s}\n", .{
                    if (self.mode == .preview) "Would trim" else "Trimmed",
                    c.sizeMiB(reclaimed),
                    entry.info.label,
                    trimmed.manifests,
                    if (trimmed.manifests == 1) "" else "s",
                    trimmed.outputs,
                    if (trimmed.outputs == 1) "" else "s",
                });
            }
        }
        const extra = if (entry.bytes > project_cap) entry.bytes - project_cap else 0;
        const zir = try objects.trimZir(app, local, self.now, objects.zirCap(self.limit), extra, self.mode != .preview);
        if (zir.count > 0) {
            const reclaimed = @min(entry.bytes, zir.bytes);
            entry.bytes -= reclaimed;
            self.total -= reclaimed;
            self.removed += reclaimed;
            self.metrics.trimmed_zir += zir.count;
            if (self.mode == .preview) {
                self.shortfall -|= reclaimed;
            } else if (self.shortfall > 0) {
                self.shortfall = disk.Space.measure(app, self.minimum).shortfall();
            }
            if (self.mode != .automatic) try app.print("{s} {d:.1} MiB  {s}  {d} old ZIR file{s}\n", .{
                if (self.mode == .preview) "Would trim" else "Trimmed",
                c.sizeMiB(reclaimed),
                entry.info.label,
                zir.count,
                if (zir.count == 1) "" else "s",
            });
        }
    }

    fn sweep(self: *Sweep, entries: []Entry) !void {
        if (self.mode == .stats) {
            var recent_bytes: u64 = 0;
            var versions: std.StringHashMapUnmanaged(void) = .empty;
            for (entries) |entry| {
                try versions.put(self.app.alloc, entry.info.version, {});
                if (self.now - entry.info.used.toSeconds() < c.day) recent_bytes += entry.bytes;
                const share = c.percent(entry.bytes, self.total);
                const idle = @divTrunc(@max(0, self.now - entry.info.used.toSeconds()), c.hour);
                try self.app.print("{d:>9.1} MiB  {d:>5.1}%  {d}h idle  Zig {s}  {s}\n", .{
                    c.sizeMiB(entry.bytes), share, idle, entry.info.version, entry.info.label,
                });
                if (entry.trace) |t| try t.report(self.app) else try self.app.print("  Invalid trace data\n", .{});
            }
            try self.app.print("Managed caches: {d}. Zig versions: {d}. Used within 24h: {d:.1} MiB. Idle 24h or more: {d:.1} MiB.\n", .{
                entries.len, versions.count(), c.sizeMiB(recent_bytes), c.sizeMiB(self.total - recent_bytes),
            });
        } else {
            for (entries) |*entry| try self.pruneEntry(entry);
            for (entries) |entry| {
                if (!entry.skipped) try self.collect(entry);
            }
        }
        if (self.mode == .automatic) return;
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
        }
    }
};

pub fn run(app: c.App, mode: Mode, explain: bool) !void {
    if (mode != .stats) try @import("cache_paths.zig").check(app, null, &.{});
    const limit = try app.limit();
    const minimum = try disk.reserve(app);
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
    }
    const space = if (minimum == 0 and mode == .automatic)
        disk.Space{ .minimum = 0, .free = null }
    else
        disk.Space.measure(app, minimum);
    if (mode != .automatic) try space.report(app);
    var collector = Sweep{ .app = app, .mode = mode, .explain = explain, .root = root, .now = now, .limit = limit, .minimum = minimum, .shortfall = space.shortfall() };
    const start = std.Io.Timestamp.now(app.io, .awake);
    const entries = try collector.inventory();
    // Reuse the locked inventory when a pressure check needs a full sweep.
    if (action == .probe and collector.total <= limit and collector.shortfall == 0) return schedule.record(app, root, null);
    const post: PostBuild = if (mode == .automatic) mode.automatic.post else .{};
    const post_bytes = post.removedBytes();
    const before = collector.total + post_bytes;
    collector.removed += post_bytes;
    collector.metrics.pruned_outputs += post.pruned.count + post.trimmed.outputs;
    collector.metrics.trimmed_manifests += post.trimmed.manifests;
    collector.metrics.trimmed_zir += post.zir.count;
    try collector.sweep(entries);
    if (mode == .stats) try schedule.report(app, root, now);
    if (mode == .preview and collector.shortfall > 0)
        try app.print("Estimated remaining shortfall: {d:.1} MiB. Based on logical sizes.\n", .{c.sizeMiB(collector.shortfall)});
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
    const entry: Entry = .{ .key = @splat('a'), .bytes = 1, .inode = 1, .info = .{ .name = "a", .version = "0.17.1", .used = .fromNanoseconds(10), .label = "a" } };
    var other = entry;
    other.key = @splat('b');
    try std.testing.expect(Entry.older({}, entry, other));
    other.info.used = .fromNanoseconds(1);
    try std.testing.expect(Entry.older({}, other, entry));
}

test "ordinary pressure respects 6h of use and 7d expiry is unconditional" {
    const item: Entry = .{ .key = @splat('a'), .inode = 1, .bytes = 9, .info = .{
        .name = "a",
        .version = "0.16.0",
        .used = .fromNanoseconds(0),
        .label = "a",
    } };
    try std.testing.expectEqual(Decision.recent_use, item.decide(recent - 1, 10, 11, false));
    try std.testing.expectEqual(Decision.budget, item.decide(recent, 10, 11, false));
    try std.testing.expectEqual(Decision.within_budget, item.decide(7 * c.day - 1, 10, 10, false));
    try std.testing.expectEqual(Decision.expired, item.decide(7 * c.day, 10, 9, false));
}

test "low disk space evicts idle caches while protecting recent use, cooldown and cold builds" {
    var item: Entry = .{ .key = @splat('a'), .inode = 1, .bytes = 9, .info = .{
        .name = "a",
        .version = "0.17.1",
        .used = .fromNanoseconds(0),
        .label = "a",
    } };
    try std.testing.expectEqual(Decision.recent_use, item.decide(recent - 1, 10, 9, true));
    try std.testing.expectEqual(Decision.low_space, item.decide(recent, 10, 9, true));
    item.bytes = 20;
    item.cold = 10;
    item.last_reset = 0;
    try std.testing.expectEqual(Decision.cold_build, item.decide(emergency_cooldown - 1, 10, 20, true));
    try std.testing.expectEqual(Decision.low_space, item.decide(recent, 10, 20, true));
    try std.testing.expectEqual(Decision.cold_build, item.decide(reset_cooldown - 1, 10, 20, false));
    try std.testing.expectEqual(Decision.cold_build, item.decide(recent, 10, 20, false));
    // Above cold + limit: 1h normal cooldown, 15m under low space or above hard ceiling.
    item.bytes = 21;
    try std.testing.expectEqual(Decision.cooldown, item.decide(emergency_cooldown - 1, 10, 21, true));
    try std.testing.expectEqual(Decision.oversized, item.decide(emergency_cooldown, 10, 21, true));
    try std.testing.expectEqual(Decision.cooldown, item.decide(reset_cooldown - 1, 10, 21, false));
    try std.testing.expectEqual(Decision.oversized, item.decide(reset_cooldown, 10, 21, false));
    // Hard ceiling (cap + limit = 30): breaches 1h cooldown after 15m even when disk is not low.
    item.bytes = 31;
    try std.testing.expectEqual(Decision.cooldown, item.decide(emergency_cooldown - 1, 10, 31, false));
    try std.testing.expectEqual(Decision.oversized, item.decide(emergency_cooldown, 10, 31, false));
}
