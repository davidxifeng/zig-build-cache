//! Automatic GC runs synchronously after successful builds. The root lock
//! serializes decisions across projects, including updates to both clocks.
const std = @import("std");
const c = @import("common.zig");

const sweep_stamp = ".last-gc";
const probe_stamp = ".last-budget-check";
const interval = 5 * 60;

// The stamp's mtime alone controls the schedule. Its contents are a bounded
// audit trail for people inspecting the store, never evidence for deletion.
const history_limit = 16;
const max_log_bytes = 32 * 1024;
pub const Metrics = struct {
    elapsed_ms: u64 = 0,
    generation_bytes: u64 = 0,
    scratch_bytes: u64 = 0,
    test_bytes: u64 = 0,
    strip_bytes: u64 = 0,
    dylib_bytes: u64 = 0,
    stale_bytes: u64 = 0,
    adopted_bytes: u64 = 0,
    orphan_bytes: u64 = 0,
    project_bytes: u64 = 0,
    pruned_manifests: usize = 0,
    pending_orphans: usize = 0,
    pending_bytes: u64 = 0,
    locked_outputs: usize = 0,
    locked_manifests: usize = 0,
    invalid_metadata: usize = 0,
    unsupported_projects: usize = 0,
    changed_projects: usize = 0,
    repaired_tasks: usize = 0,
    synced_tasks: usize = 0,
    expired_temp_projects: usize = 0,
    missing_manifests: usize = 0,
    history_out_of_date: usize = 0,
    no_objects: usize = 0,
    no_manifests: usize = 0,
    incomplete_manifests: usize = 0,
    invalid_history: usize = 0,
    invalid_usage: usize = 0,
    invalid_reclaim_index: usize = 0,

    pub fn report(self: Metrics, app: c.App) !void {
        try app.print("  Sweep took {d} ms. Removed (MiB): generations {d:.1}, scratch {d:.1}, tests {d:.1}, strip {d:.1}, dylibs {d:.1}, stale {d:.1}, adopted {d:.1}, orphans {d:.1}, whole projects {d:.1}.\n", .{
            self.elapsed_ms,              c.sizeMiB(self.generation_bytes), c.sizeMiB(self.scratch_bytes), c.sizeMiB(self.test_bytes),
            c.sizeMiB(self.strip_bytes),  c.sizeMiB(self.dylib_bytes),      c.sizeMiB(self.stale_bytes),   c.sizeMiB(self.adopted_bytes),
            c.sizeMiB(self.orphan_bytes), c.sizeMiB(self.project_bytes),
        });
        try app.print("  Pruned {d} GC-created manifests. Awaiting confirmation: {d} orphans ({d:.1} MiB). Skipped: {d} locked outputs, {d} manifest conflicts, {d} invalid metadata, {d} unsupported, {d} changed projects.\n", .{
            self.pruned_manifests, self.pending_orphans,  c.sizeMiB(self.pending_bytes), self.locked_outputs,
            self.locked_manifests, self.invalid_metadata, self.unsupported_projects,     self.changed_projects,
        });
        if (self.repaired_tasks > 0 or self.synced_tasks > 0 or self.expired_temp_projects > 0 or self.no_objects > 0 or self.no_manifests > 0 or self.incomplete_manifests > 0)
            try app.print("  Repaired {d} vanished tasks. Synced {d} settled tasks. Expired {d} temporary projects. No object directory: {d}. No manifests: {d}. Incomplete manifests: {d}.\n", .{ self.repaired_tasks, self.synced_tasks, self.expired_temp_projects, self.no_objects, self.no_manifests, self.incomplete_manifests });
        if (self.invalid_metadata > 0)
            try app.print("  Metadata errors: missing manifests {d}, history out of date {d}, invalid history {d}, invalid usage {d}, invalid reclaim index {d}.\n", .{ self.missing_manifests, self.history_out_of_date, self.invalid_history, self.invalid_usage, self.invalid_reclaim_index });
    }
};

pub const Result = struct {
    unix_seconds: i64,
    before_bytes: u64,
    removed_bytes: u64,
    after_bytes: u64,
    budget_bytes: u64,
    busy_projects: usize,
    metrics: ?Metrics = null,
};

fn history(app: c.App, root: c.Dir) ![]const Result {
    const st = try root.statFile(app.io, sweep_stamp, .{ .follow_symlinks = false });
    if (st.kind != .file or st.nlink != 1 or st.size == 0 or st.size > max_log_bytes) return &.{};
    const file = try root.openFile(app.io, sweep_stamp, .{ .follow_symlinks = false });
    defer file.close(app.io);
    var buf: [max_log_bytes]u8 = undefined;
    const bytes = buf[0..@intCast(st.size)];
    if (try file.readPositionalAll(app.io, bytes, 0) != bytes.len) return &.{};
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const results = try app.alloc.alloc(Result, history_limit);
    var count: usize = 0;
    while (lines.next()) |line| {
        if (count == results.len) return &.{};
        results[count] = try std.json.parseFromSliceLeaky(Result, app.alloc, line, .{});
        count += 1;
    }
    return results[0..count];
}

pub const Policy = enum {
    auto,
    always,
    off,

    pub fn read(app: c.App) !Policy {
        const name = app.env.get("ZCACHE_AUTO_GC") orelse "auto";
        return std.meta.stringToEnum(Policy, name) orelse error.InvalidAutoGc;
    }

    pub fn description(self: Policy) c.Str {
        return switch (self) {
            .auto => "auto (hourly sweep, pressure checks every 5 min)",
            .always => "always (after each successful managed build)",
            .off => "off (manual gc only)",
        };
    }
};

pub const Action = union(enum) { off, wait: i64, probe, sweep };

fn modified(app: c.App, root: c.Dir, name: c.Str) !?std.Io.Timestamp {
    const st = root.statFile(app.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (st.kind != .file or st.nlink != 1) return error.InvalidTimestampFile;
    return st.mtime;
}

fn age(now: i64, stamp: ?std.Io.Timestamp) ?i64 {
    const elapsed = now - (stamp orelse return null).toSeconds();
    return if (elapsed < 0) null else elapsed;
}

fn plan(policy: Policy, sweep_age: ?i64, probe_age: ?i64) Action {
    if (policy == .off) return .off;
    if (policy == .always) return .sweep;
    const elapsed = sweep_age orelse return .sweep;
    if (elapsed >= c.hour) return .sweep;
    // A size check must never postpone the hourly sweep.
    const since_check = @min(elapsed, probe_age orelse elapsed);
    if (since_check >= interval) return .probe;
    return .{ .wait = @min(interval - since_check, c.hour - elapsed) };
}

pub fn decide(app: c.App, root: c.Dir, policy: Policy, now: i64, started: ?std.Io.Timestamp) !Action {
    if (policy == .off) return .off;
    const sweep = try modified(app, root, sweep_stamp);
    const elapsed = age(now, sweep);
    const probe = if (policy == .auto and (elapsed orelse c.hour) < c.hour)
        try modified(app, root, probe_stamp)
    else
        null;
    const action = plan(policy, elapsed, age(now, probe));
    // A check completed during this build could not count its locked
    // project. Recheck the budget after releasing the lease, even when
    // another project's successful build just reset the shared clock.
    if (action == .wait and started != null) {
        for ([_]?std.Io.Timestamp{ sweep, probe }) |stamp| {
            const time = stamp orelse continue;
            if (time.nanoseconds >= started.?.nanoseconds and time.toSeconds() <= now) return .probe;
        }
    }
    return action;
}

pub fn report(app: c.App, root: c.Dir, now: i64) !void {
    const policy = Policy.read(app) catch return app.print("Automatic GC: invalid ZCACHE_AUTO_GC.\n", .{});
    const action = decide(app, root, policy, now, null) catch |err|
        return app.print("Automatic GC: schedule unavailable ({s}).\n", .{@errorName(err)});
    try app.print("Automatic GC: {s}. ", .{@tagName(policy)});
    switch (action) {
        .off => try app.print("Manual gc only.\n", .{}),
        .wait => |seconds| try app.print("Next check on a successful build in {d}s or later.\n", .{seconds}),
        .probe => try app.print("Budget check due on next successful build.\n", .{}),
        .sweep => try app.print("Sweep due on next successful build.\n", .{}),
    }
    // The shared sweep stamp records a completed pass, even if no objects
    // were eligible. Manual GC and budget-only probes leave it untouched.
    if (age(now, modified(app, root, sweep_stamp) catch null)) |seconds| {
        try app.print("Last automatic sweep: {d}h {d}m {d}s ago.\n", .{
            @divTrunc(seconds, c.hour), @mod(@divTrunc(seconds, 60), 60), @mod(seconds, 60),
        });
        const results = history(app, root) catch return;
        if (results.len == 0) return;
        const last = results[results.len - 1];
        try app.print("  Removed {d:.1} MiB ({d:.1} -> {d:.1} MiB). Busy projects skipped: {d}.\n", .{
            c.sizeMiB(last.removed_bytes), c.sizeMiB(last.before_bytes), c.sizeMiB(last.after_bytes), last.busy_projects,
        });
        if (last.metrics) |metrics| try metrics.report(app);
    }
}

pub fn record(app: c.App, root: c.Dir, result: ?Result) !void {
    const name = if (result != null) sweep_stamp else probe_stamp;
    var file = try root.createFileAtomic(app.io, name, .{ .replace = true });
    defer file.deinit(app.io);
    if (result) |latest| {
        const previous = history(app, root) catch &.{};
        var rows: std.Io.Writer.Allocating = .init(app.alloc);
        defer rows.deinit();
        for (previous[previous.len -| (history_limit - 1)..]) |item| {
            try std.json.Stringify.value(item, .{}, &rows.writer);
            try rows.writer.writeByte('\n');
        }
        try std.json.Stringify.value(latest, .{}, &rows.writer);
        try rows.writer.writeByte('\n');
        try file.file.writeStreamingAll(app.io, rows.written());
    }
    try file.replace(app.io);
}

test "automatic schedule respects both deadlines" {
    try std.testing.expect(plan(.auto, null, 0) == .sweep);
    try std.testing.expectEqual(300, plan(.auto, 0, null).wait);
    try std.testing.expectEqual(1, plan(.auto, 299, null).wait);
    try std.testing.expect(plan(.auto, 300, null) == .probe);
    try std.testing.expectEqual(299, plan(.auto, 600, 1).wait);
    try std.testing.expect(plan(.auto, 600, 300) == .probe);
    try std.testing.expectEqual(1, plan(.auto, 3599, 1).wait);
    try std.testing.expect(plan(.auto, 3600, 2) == .sweep);
}

test "manual and per-build policies override both clocks" {
    try std.testing.expect(plan(.off, null, null) == .off);
    try std.testing.expect(plan(.off, c.day, 0) == .off);
    try std.testing.expect(plan(.always, 0, 0) == .sweep);
}
