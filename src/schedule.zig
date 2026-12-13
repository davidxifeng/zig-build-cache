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
pub const Result = struct {
    unix_seconds: i64,
    before_bytes: u64,
    removed_bytes: u64,
    after_bytes: u64,
    budget_bytes: u64,
    busy_projects: usize,
};

fn history(app: c.App, root: c.Dir) ![]const Result {
    const st = try root.statFile(app.io, sweep_stamp, .{ .follow_symlinks = false });
    if (st.kind != .file or st.nlink != 1 or st.size == 0 or st.size > 4096) return &.{};
    const file = try root.openFile(app.io, sweep_stamp, .{ .follow_symlinks = false });
    defer file.close(app.io);
    var buf: [4096]u8 = undefined;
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

fn age(app: c.App, root: c.Dir, name: c.Str, now: i64) !?i64 {
    const st = root.statFile(app.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (st.kind != .file or st.nlink != 1) return error.InvalidTimestampFile;
    const elapsed = now - st.mtime.toSeconds();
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

pub fn decide(app: c.App, root: c.Dir, policy: Policy, now: i64) !Action {
    if (policy == .off) return .off;
    const elapsed = try age(app, root, sweep_stamp, now);
    const probe_age = if (policy == .auto and (elapsed orelse c.hour) < c.hour)
        try age(app, root, probe_stamp, now)
    else
        null;
    return plan(policy, elapsed, probe_age);
}

pub fn report(app: c.App, root: c.Dir, now: i64) !void {
    const policy = Policy.read(app) catch return app.print("Automatic GC: invalid ZCACHE_AUTO_GC.\n", .{});
    const action = decide(app, root, policy, now) catch |err|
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
    if (age(app, root, sweep_stamp, now) catch null) |seconds| {
        try app.print("Last automatic sweep: {d}h {d}m {d}s ago.\n", .{
            @divTrunc(seconds, c.hour), @mod(@divTrunc(seconds, 60), 60), @mod(seconds, 60),
        });
        const results = history(app, root) catch return;
        if (results.len == 0) return;
        const last = results[results.len - 1];
        try app.print("  Removed {d:.1} MiB ({d:.1} -> {d:.1} MiB). Busy projects skipped: {d}.\n", .{
            c.sizeMiB(last.removed_bytes), c.sizeMiB(last.before_bytes), c.sizeMiB(last.after_bytes), last.busy_projects,
        });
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
