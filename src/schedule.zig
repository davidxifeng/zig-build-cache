//! Automatic GC runs synchronously after successful builds. The root lock
//! serializes decisions across projects, including updates to both clocks.
const std = @import("std");
const c = @import("common.zig");

const sweep_stamp = ".last-gc";
const probe_stamp = ".last-budget-check";
const interval = 5 * 60;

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
}

pub fn record(app: c.App, root: c.Dir, action: Action) !void {
    const name = switch (action) {
        .sweep => sweep_stamp,
        .probe => probe_stamp,
        .off, .wait => unreachable,
    };
    var file = try root.createFileAtomic(app.io, name, .{ .replace = true });
    defer file.deinit(app.io);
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
