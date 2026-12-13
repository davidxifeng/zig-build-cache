const std = @import("std");
pub const Str = []const u8;
pub const Dir = std.Io.Dir;
pub const mib = 1024 * 1024;
pub const hour = 3600;
pub const day = 24 * hour;
pub const open_options: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

pub fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn isHash(name: Str) bool {
    if (name.len != 32) return false;
    for (name) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub fn sameStat(a: std.Io.File.Stat, b: std.Io.File.Stat) bool {
    return a.kind == b.kind and a.inode == b.inode and a.size == b.size and a.nlink == b.nlink and
        a.ctime.nanoseconds == b.ctime.nanoseconds and a.mtime.nanoseconds == b.mtime.nanoseconds;
}

pub fn sizeMiB(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / mib;
}

pub fn percent(bytes: u64, total: u64) f64 {
    if (total == 0) return 0;
    return 100 * @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(total));
}

pub const Generations = struct {
    normal: usize = 2,
    idle: usize = 1,

    pub fn keep(self: Generations, idle_seconds: i64, pressure: bool) usize {
        return if (pressure and idle_seconds >= hour) self.idle else self.normal;
    }
};

pub const App = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    zig: Str,
    root: Str,

    pub fn join(self: App, parts: []const Str) !Str {
        return std.fs.path.join(self.alloc, parts);
    }

    pub fn print(self: App, comptime format: Str, args: anytype) !void {
        try self.out.print(format, args);
    }

    pub fn capture(self: App, argv: []const Str) !Str {
        const result = try std.process.run(self.alloc, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(mib),
            .stderr_limit = .limited(mib),
        });
        if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
        return std.mem.trimEnd(u8, result.stdout, "\r\n");
    }

    pub fn version(self: App) !Str {
        const v = try self.capture(&.{ self.zig, "version" });
        _ = std.SemanticVersion.parse(v) catch return error.InvalidZigVersion;
        return v;
    }

    pub fn now(self: App) i64 {
        return std.Io.Timestamp.now(self.io, .real).toSeconds();
    }

    pub fn generations(self: App) !Generations {
        const value = self.env.get("ZCACHE_KEEP_GENERATIONS") orelse return .{};
        const n = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidGenerations;
        if (n == 0) return error.InvalidGenerations;
        return .{ .normal = n, .idle = n };
    }

    pub fn limit(self: App) !u64 {
        const n = std.fmt.parseUnsigned(u64, self.env.get("ZCACHE_MAX_MIB") orelse "2048", 10) catch return error.InvalidBudget;
        if (n == 0 or n > std.math.maxInt(u64) / mib) return error.InvalidBudget;
        return n * mib;
    }

    // Use logical bytes consistently, including in dry runs. Avoid calling du
    // per object or dereferencing a symlink to a directory outside the cache.
    pub fn size(self: App, dir: Dir) !u64 {
        var walker = try dir.walk(self.alloc);
        defer walker.deinit();
        var total: u64 = 0;
        while (try walker.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            const st = try entry.dir.statFile(self.io, entry.basename, .{ .follow_symlinks = false });
            if (st.kind == .file) total += st.size;
        }
        return total;
    }
};

test "only pressure on an idle project relaxes the default generation count" {
    const defaults: Generations = .{};
    try std.testing.expectEqual(2, defaults.keep(hour - 1, true));
    try std.testing.expectEqual(2, defaults.keep(hour, false));
    try std.testing.expectEqual(1, defaults.keep(hour, true));
    const explicit: Generations = .{ .normal = 3, .idle = 3 };
    try std.testing.expectEqual(3, explicit.keep(day, true));
}

test "cache keys are lowercase 128-bit hex" {
    try std.testing.expect(isHash("0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!isHash("../3456789abcdef0123456789abcdef"));
    try std.testing.expect(!isHash("123456789abcdef0123456789abcdef"));
}

pub const DescriptorBudget = struct {
    next_check: usize = 0,

    // Keep every lock until the operation ends. On low-limit shells grow
    // only this process's soft limit as the lock set grows. Keep room for
    // directory handles, inherited files and the output under inspection.
    pub fn prepare(self: *DescriptorBudget, held: usize) void {
        if (held < self.next_check) return;
        const reserve = 32;
        self.next_check = held + 16;
        const builtin = @import("builtin");
        var limit = std.posix.getrlimit(.NOFILE) catch return;
        if (limit.cur == limit.max) {
            self.next_check = std.math.maxInt(usize);
            return;
        }
        if (held + reserve >= limit.cur) {
            const desired = @max(held + reserve * 2, limit.cur *| 2);
            const ceiling = if (builtin.os.tag.isDarwin()) @min(std.c.OPEN_MAX, limit.max) else limit.max;
            if (ceiling <= limit.cur) return;
            limit.cur = @min(ceiling, desired);
            std.posix.setrlimit(.NOFILE, limit) catch return;
        }
        self.next_check = @intCast(limit.cur -| reserve);
    }
};
