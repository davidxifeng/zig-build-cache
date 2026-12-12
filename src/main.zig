const std = @import("std");
const c = @import("common.zig");
const objects = @import("objects.zig");
const store = @import("store.zig");
const gc = @import("gc.zig");
const Str = c.Str;
const version = "0.1.0";
const help =
    \\zig-cache 0.1.0  |  Manage local Zig build caches
    \\
    \\  zig-cache build [args...]        Build with a managed cache
    \\  zig-cache zig <command> ...      Forward any Zig invocation (for aliases)
    \\  zig-cache inspect [paths...]     Find existing .zig-cache trees, read only
    \\  zig-cache stats                  List managed projects and logical sizes
    \\  zig-cache gc [--apply]           Preview eviction, or apply it
    \\  zig-cache doctor                 Show compiler and cache configuration
    \\  zig-cache --version              Print wrapper version
    \\
    \\Also wraps test, run, build-exe, build-lib, build-obj and test-obj.
    \\ZCACHE_MAX_MIB=2048  ZCACHE_WORKTREES=0  ZCACHE_HOME=~/.cache/zig-managed
    \\
;

fn manages(args: []const Str) bool {
    if (args.len == 0) return false;
    for (args) |arg| {
        if (c.eq(arg, "--")) break;
        if (c.eq(arg, "--cache-dir") or std.mem.startsWith(u8, arg, "--cache-dir=")) return false;
    }
    for ([_]Str{ "build", "run", "test", "build-exe", "build-obj", "build-lib", "test-obj" }) |name| {
        if (c.eq(args[0], name)) return true;
    }
    return false;
}

fn invoke(app: c.App, args: []const Str) !u8 {
    const argv = try app.alloc.alloc(Str, args.len + 1);
    argv[0] = app.zig;
    @memcpy(argv[1..], args);
    if (!manages(args) or app.env.get("ZIG_LOCAL_CACHE_DIR") != null) {
        return std.process.replace(app.io, .{ .argv = argv });
    }
    _ = try app.limit();
    const compiler = try app.version();
    const desc = try store.describe(app, compiler, try store.project(app, args));
    const key = store.keyFor(desc);
    const term = block: {
        const lease = try store.acquire(app, desc);
        defer lease.close(app.io);
        var env = try app.env.clone(app.alloc);
        try env.put("ZIG_LOCAL_CACHE_DIR", try app.join(&.{ app.root, &key, "local" }));
        var child = try std.process.spawn(app.io, .{
            .argv = argv,
            .environ_map = &env,
            .inherit_dirs = &.{lease},
        });
        const result = try child.wait(app.io);
        store.lockFile(lease).setTimestampsNow(app.io) catch |err| std.log.warn("last use: {s}", .{@errorName(err)});
        break :block result;
    };
    const code: u8 = switch (term) {
        .exited => |n| n,
        .signal => |sig| @intCast(128 + @backingInt(sig)),
        else => 1,
    };
    if (code == 0) gc.run(app, .automatic, compiler) catch |err| {
        std.log.warn("automatic GC skipped ({s})", .{@errorName(err)});
    };
    return code;
}

fn command(app: c.App, args: []const Str) !u8 {
    if (args.len == 0 or c.eq(args[0], "--help") or c.eq(args[0], "-h")) {
        try app.out.writeAll(help);
    } else if (c.eq(args[0], "zig")) {
        return invoke(app, args[1..]);
    } else if (c.eq(args[0], "inspect")) {
        try objects.inspect(app, if (args.len == 1) &.{"."} else args[1..]);
    } else if (c.eq(args[0], "gc")) {
        if (args.len > 2 or (args.len == 2 and !c.eq(args[1], "--apply"))) return error.InvalidGcArguments;
        try gc.run(app, if (args.len == 2) .apply else .preview, try app.version());
    } else if (c.eq(args[0], "stats") and args.len == 1) {
        try gc.run(app, .stats, "");
    } else if (c.eq(args[0], "doctor") and args.len == 1) {
        const ver = try app.version();
        try app.print("zig-cache {s}\nZig {s} ({s})\nManaged root: {s}\nBudget: {d} MiB\nWorktree sharing: {s}\nObject analysis: {s}\n", .{
            version,
            ver,
            app.zig,
            app.root,
            (try app.limit()) / c.mib,
            if (c.eq(app.env.get("ZCACHE_WORKTREES") orelse "0", "1")) "on" else "off",
            if (std.mem.startsWith(u8, ver, "0.17.")) "enabled" else "unsupported",
        });
        if (app.env.get("ZIG_LOCAL_CACHE_DIR") != null) try app.print("ZIG_LOCAL_CACHE_DIR is set. Managed builds are bypassed.\n", .{});
    } else if (c.eq(args[0], "--version") and args.len == 1) {
        try app.print("zig-cache {s}\n", .{version});
    } else if (c.eq(args[0], "stats") or c.eq(args[0], "doctor")) {
        return error.InvalidArguments;
    } else return invoke(app, args);
    return 0;
}

fn run(init: std.process.Init, out: *std.Io.Writer) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const env = init.environ_map;
    const home = env.get("ZCACHE_HOME") orelse try std.fs.path.join(a, &.{ env.get("HOME") orelse return error.HomeNotSet, ".cache/zig-managed" });
    if (!std.fs.path.isAbsolute(home)) return error.ExpectedAbsoluteCacheHome;
    const zig = env.get("ZCACHE_ZIG") orelse "zig";
    if (!c.eq(zig, "zig") and !std.fs.path.isAbsolute(zig)) return error.ExpectedAbsoluteZigPath;
    const app: c.App = .{ .io = init.io, .alloc = a, .env = env, .out = out, .zig = zig, .root = try std.fs.path.join(a, &.{ home, "v1" }) };
    return command(app, args[1..]);
}

pub fn main(init: std.process.Init) u8 {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const code = run(init, &writer.interface) catch |err| {
        const message = switch (err) {
            error.InvalidBudget => "InvalidBudget: ZCACHE_MAX_MIB must be a positive integer",
            error.InvalidGcArguments => "InvalidGcArguments: use gc or gc --apply",
            error.UnownedCache => "cache identity mismatch, refusing to reuse this directory",
            error.ExpectedAbsoluteCacheHome => "ZCACHE_HOME requires an absolute path",
            error.ExpectedAbsoluteZigPath => "ZCACHE_ZIG requires an absolute path",
            error.FileNotFound => "path or compiler not found, check the input and ZCACHE_ZIG",
            error.CollectorBusy => "another cache operation is in progress",
            else => @errorName(err),
        };
        std.debug.print("zig-cache: {s}. See zig-cache --help.\n", .{message});
        return 1;
    };
    writer.interface.flush() catch return 1;
    return code;
}

test "explicit cache settings win but program arguments are opaque" {
    try std.testing.expect(!manages(&.{ "build", "--cache-dir", "custom" }));
    try std.testing.expect(manages(&.{ "build", "run", "--", "--cache-dir", "custom" }));
    try std.testing.expect(!manages(&.{ "fmt", "foo.zig" }));
}

test {
    _ = objects;
    _ = store;
    _ = gc;
    _ = c;
}
