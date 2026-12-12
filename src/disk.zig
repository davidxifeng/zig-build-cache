//! A reserve is opt-in. Missing or ambiguous filesystem data never creates
//! additional pressure. GC continues to enforce the configured size limit.
const std = @import("std");
const c = @import("common.zig");

pub fn reserve(app: c.App) !u64 {
    const text = app.env.get("ZCACHE_MIN_FREE_MIB") orelse return 0;
    if (text.len == 0) return error.InvalidReserve;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidReserve;
    const n = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidReserve;
    return std.math.mul(u64, n, c.mib) catch return error.InvalidReserve;
}

// POSIX -P fixes the layout and -k fixes the unit. Device and mount names
// can contain spaces. Accept only one complete numeric group before a %.
fn parse(text: c.Str) !u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    _ = lines.next() orelse return error.InvalidDiskReport;
    const row = lines.next() orelse return error.InvalidDiskReport;
    if (lines.next() != null) return error.InvalidDiskReport;
    var fields = std.mem.tokenizeAny(u8, row, " \t");
    _ = fields.next() orelse return error.InvalidDiskReport;
    var nums: [3]?u64 = @splat(null);
    var result: ?u64 = null;
    while (fields.next()) |field| {
        if (std.mem.endsWith(u8, field, "%") and nums[0] != null and nums[1] != null and nums[2] != null) {
            const total = nums[0].?;
            const used = nums[1].?;
            const available = nums[2].?;
            _ = std.fmt.parseUnsigned(u64, field[0 .. field.len - 1], 10) catch return error.InvalidDiskReport;
            if (result != null or total == 0 or used > total or available > total or fields.peek() == null)
                return error.InvalidDiskReport;
            result = try std.math.mul(u64, available, 1024);
        }
        nums = .{ nums[1], nums[2], std.fmt.parseUnsigned(u64, field, 10) catch null };
    }
    return result orelse error.InvalidDiskReport;
}

fn queryAvailable(app: c.App) !u64 {
    // doctor and stats also work before the first managed build.
    var path = app.root;
    while (true) {
        c.Dir.cwd().access(app.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                path = std.fs.path.dirname(path) orelse return err;
                continue;
            },
            else => return err,
        };
        break;
    }
    var env = try app.env.clone(app.alloc);
    try env.put("LC_ALL", "C");
    const result = try std.process.run(app.alloc, app.io, .{
        .argv = &.{ "/bin/df", "-Pk", path },
        .environ_map = &env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    if (result.term != .exited or result.term.exited != 0) return error.DiskQueryFailed;
    return parse(result.stdout);
}

pub const Space = struct {
    minimum: u64,
    free: ?u64,

    pub fn measure(app: c.App, minimum: u64) Space {
        return .{ .minimum = minimum, .free = queryAvailable(app) catch null };
    }

    pub fn shortfall(self: Space) u64 {
        return self.minimum -| (self.free orelse return 0);
    }

    pub fn report(self: Space, app: c.App) !void {
        try app.print("Managed volume: ", .{});
        if (self.free) |free| {
            try app.print("{d:.1} MiB available", .{c.sizeMiB(free)});
        } else try app.print("available space unknown, pressure disabled", .{});
        if (self.minimum == 0) return app.print(", reserve off\n", .{});
        try app.print(", reserve {d} MiB", .{self.minimum / c.mib});
        if (self.shortfall() > 0) try app.print(", shortfall {d:.1} MiB", .{c.sizeMiB(self.shortfall())});
        try app.print("\n", .{});
    }
};

test "parse macOS and Linux df with spaced paths and reject ambiguous data" {
    try std.testing.expectEqual(200 * 1024, try parse("header\n/dev/disk3s5 1000 700 200 78% /System/Volumes/Data\n"));
    try std.testing.expectEqual(0, try parse("header\nnetwork share 1000 1000 0 100% /tmp/with spaces"));
    try std.testing.expectError(error.InvalidDiskReport, parse("header\nfs 90 30 60 33% / 50 20 30 40% /"));
    try std.testing.expectError(error.InvalidDiskReport, parse("header\nfs 0 0 0 0% /"));
    try std.testing.expectError(error.InvalidDiskReport, parse("header\nfs 900 10 ? 33% /"));
}

test "unknown or sufficient free space cannot trigger pressure" {
    try std.testing.expectEqual(0, (Space{ .minimum = 100, .free = null }).shortfall());
    try std.testing.expectEqual(0, (Space{ .minimum = 100, .free = 101 }).shortfall());
    try std.testing.expectEqual(20, (Space{ .minimum = 100, .free = 80 }).shortfall());
}
