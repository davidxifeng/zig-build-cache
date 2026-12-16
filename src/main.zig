const std = @import("std");
const c = @import("common.zig");
const objects = @import("objects.zig");
const store = @import("store.zig");
const project = @import("project.zig");
const cache_paths = @import("cache_paths.zig");
const manifest = @import("manifest.zig");
const history = @import("history.zig");
const usage = @import("usage.zig");
const trace = @import("trace.zig");
const global = @import("global.zig");
const global_objects = @import("global_objects.zig");
const zir_gc = @import("zir_gc.zig");
const migration = @import("migrate.zig");
const disk = @import("disk.zig");
const gc = @import("gc.zig");
const schedule = @import("schedule.zig");
const Str = c.Str;
const version = "0.19.0";
const help =
    \\zig-cache 0.19.0  |  Manage local Zig build caches
    \\
    \\  zig-cache build [args...]        Build with a managed cache
    \\  zig-cache trace [step] [-D...]   Build and record generated outputs
    \\  zig-cache init <bash|zsh>        Print a shell function for ordinary zig commands
    \\  zig-cache zig <command> ...      Forward any Zig invocation
    \\  zig-cache inspect [paths...]     Find existing .zig-cache trees, read only
    \\  zig-cache adopt [dir] [--apply]  Move an existing project cache into management
    \\  zig-cache adopt --all [roots...] [--apply]  Discover and adopt project caches
    \\  zig-cache restore [dir] [--apply]  Return an adopted cache to its original project
    \\  zig-cache stats [--global]       Rank managed projects by size and share
    \\  zig-cache global                 Analyze Zig's global cache, read only
    \\  zig-cache global objects [--explain]  Match global objects to manifests
    \\  zig-cache global gc [--objects] [--days N] [--reclaim-mib N] [--explain] [--apply]  Prune global ZIR or paired outputs
    \\  zig-cache gc [--explain] [--apply]  Preview or apply eviction
    \\  zig-cache doctor [dir]           Show configuration, project caches and build route
    \\  zig-cache --version              Print wrapper version
    \\
    \\Also wraps test, run, build-exe, build-lib, build-obj and test-obj.
    \\ZCACHE_MAX_MIB=2048  ZCACHE_MIN_FREE_MIB=0  ZCACHE_KEEP_GENERATIONS=1  ZCACHE_WORKTREES=0
    \\ZCACHE_HOME=~/.cache/zig/projects  ZIG_GLOBAL_CACHE_DIR=~/.cache/zig/global
    \\ZCACHE_AUTO_GC=auto|always|off  ZCACHE_EXISTING=managed|preserve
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

fn invoke(app: c.App, args: []const Str, tracing: bool) !u8 {
    const argv = try app.alloc.alloc(Str, args.len + 1);
    argv[0] = app.zig;
    @memcpy(argv[1..], args);
    if (!tracing and !manages(args)) {
        cache_paths.clearInheritedLocal(app.env);
        return std.process.replace(app.io, .{ .argv = argv, .environ_map = app.env });
    }
    if (cache_paths.hasExplicitUserLocal(app.env)) {
        if (tracing) return error.UnmanagedTrace;
        return std.process.replace(app.io, .{ .argv = argv, .environ_map = app.env });
    }
    if (app.env.get("ZIG_LOCAL_CACHE_DIR") != null) {
        const current_base = try store.project(app, args);
        if (cache_paths.resolveInheritedLocal(app.env, current_base) != null) {
            if (tracing) {
                cache_paths.clearInheritedLocal(app.env);
            } else {
                return std.process.replace(app.io, .{ .argv = argv, .environ_map = app.env });
            }
        }
    }
    try cache_paths.check(app, null, args);
    const policy = try schedule.Policy.read(app);
    _ = try app.limit();
    _ = try disk.reserve(app);
    _ = try app.generations();
    const compiler = try app.version();
    if (tracing and !manifest.supported(compiler)) return error.UnsupportedTrace;
    const base = try store.project(app, args);
    const desc = try store.describe(app, compiler, base);
    if (try project.preserve(app, base, desc)) {
        if (tracing) return error.NativeTrace;
        return std.process.replace(app.io, .{ .argv = argv, .environ_map = app.env });
    }
    const started = std.Io.Timestamp.now(app.io, .real);
    const term = block: {
        const lease = try store.acquire(app, desc);
        defer lease.close(app.io);
        var env = try app.env.clone(app.alloc);
        const managed_local = try app.join(&.{ app.root, desc.name, "local" });
        try env.put("ZIG_LOCAL_CACHE_DIR", managed_local);
        try env.put(cache_paths.active_local_env, managed_local);
        try env.put(cache_paths.active_project_env, base);
        var outputs: trace.Outputs = .empty;
        const result = if (tracing) try trace.run(app, &env, args[1..], &outputs) else normal: {
            var child = try std.process.spawn(app.io, .{
                .argv = argv,
                .environ_map = &env,
            });
            break :normal try child.wait(app.io);
        };
        store.lockFile(lease).setTimestampsNow(app.io) catch |err| std.log.warn("last use: {s}", .{@errorName(err)});
        if (result == .exited and result.exited == 0 and manifest.supported(compiler)) {
            if (tracing) try usage.record(app, lease, store.keyFor(base), &outputs);
            history.record(app, lease) catch |err| switch (err) {
                error.FileNotFound, error.NoManifests, error.IncompleteManifest => {},
                else => std.log.warn("cache history skipped ({s})", .{@errorName(err)}),
            };
        }
        break :block result;
    };
    const code: u8 = switch (term) {
        .exited => |n| n,
        .signal => |sig| @intCast(128 + @backingInt(sig)),
        else => 1,
    };
    if (code == 0 and policy != .off) gc.run(app, .{ .automatic = .{ .policy = policy, .started = started } }, compiler, false) catch |err| {
        std.log.warn("automatic GC skipped ({s})", .{@errorName(err)});
    };
    return code;
}

fn shellInit(app: c.App, args: []const Str) !void {
    if (args.len != 1 or (!c.eq(args[0], "bash") and !c.eq(args[0], "zsh")))
        return error.InvalidShell;
    // Both shells understand this syntax. Quote the absolute wrapper path
    // so changing directories or putting another wrapper on PATH is safe.
    const exe = try std.process.executablePathAlloc(app.io, app.alloc);
    const quoted = try std.mem.replaceOwned(u8, app.alloc, exe, "'", "'\\''");
    try app.print(
        \\if alias zig >/dev/null 2>&1 || typeset -f zig >/dev/null 2>&1; then
        \\  printf '%s\n' 'zig-cache: keeping existing zig alias or function' >&2
        \\else
        \\  function zig {{ command '{s}' zig "$@"; }}
        \\fi
        \\
    , .{quoted});
}

fn command(app: c.App, args: []const Str) !u8 {
    if (args.len == 0 or c.eq(args[0], "--help") or c.eq(args[0], "-h")) {
        try app.out.writeAll(help);
    } else if (c.eq(args[0], "init")) {
        try shellInit(app, args[1..]);
    } else if (c.eq(args[0], "zig")) {
        return invoke(app, args[1..], false);
    } else if (c.eq(args[0], "trace")) {
        return invoke(app, args, true);
    } else if (c.eq(args[0], "adopt") or c.eq(args[0], "restore")) {
        return migration.run(app, if (c.eq(args[0], "adopt")) .adopt else .restore, args[1..]);
    } else if (c.eq(args[0], "inspect")) {
        try objects.inspect(app, if (args.len == 1) &.{"."} else args[1..]);
    } else if (c.eq(args[0], "gc")) {
        var apply = false;
        var explain = false;
        for (args[1..]) |arg| {
            if (c.eq(arg, "--apply") and !apply) {
                apply = true;
            } else if (c.eq(arg, "--explain") and !explain) {
                explain = true;
            } else return error.InvalidGcArguments;
        }
        try gc.run(app, if (apply) .apply else .preview, try app.version(), explain);
    } else if (c.eq(args[0], "global")) {
        if (args.len >= 2 and c.eq(args[1], "objects")) {
            try global_objects.run(app, args[2..]);
            return 0;
        }
        if (args.len >= 2 and c.eq(args[1], "gc")) {
            const opts = try global.Options.parse(args[2..]);
            if (opts.objects) try global_objects.collect(app, opts) else try zir_gc.run(app, opts);
            return 0;
        }
        if (args.len != 1) return error.InvalidGlobalArguments;
        try global.report(app);
    } else if (c.eq(args[0], "stats")) {
        if (args.len > 2 or (args.len == 2 and !c.eq(args[1], "--global"))) return error.InvalidArguments;
        try gc.run(app, .stats, "", false);
        if (args.len == 2) try global.report(app);
    } else if (c.eq(args[0], "doctor") and args.len <= 2) {
        try cache_paths.check(app, null, &.{});
        const ver = try app.version();
        const generations = try app.generations();
        try app.print("zig-cache {s}\nZig {s} ({s})\nManaged root: {s}\nBudget: {d} MiB\nGenerations: {d} per input (including current)\nWorktree sharing: {s}\nObject analysis: {s}\n", .{
            version,
            ver,
            app.zig,
            app.root,
            (try app.limit()) / c.mib,
            generations,
            if (c.eq(app.env.get("ZCACHE_WORKTREES") orelse "0", "1")) "on" else "off",
            if (manifest.supported(ver)) "enabled" else "unsupported",
        });
        try app.print("Automatic GC: {s}\n", .{(try schedule.Policy.read(app)).description()});
        try disk.Space.measure(app, try disk.reserve(app)).report(app);
        try app.print("Global cache (manual global gc only): {s}\n", .{try std.zig.resolveGlobalCacheDir(app.alloc, app.env)});
        try project.report(app, ver, if (args.len == 2) args[1] else ".");
    } else if (c.eq(args[0], "--version") and args.len == 1) {
        try app.print("zig-cache {s}\n", .{version});
    } else if (c.eq(args[0], "doctor")) {
        return error.InvalidArguments;
    } else return invoke(app, args, false);
    return 0;
}

fn run(init: std.process.Init, out: *std.Io.Writer) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const env = init.environ_map;
    const root = try cache_paths.configure(a, env);
    const zig = env.get("ZCACHE_ZIG") orelse "zig";
    if (!c.eq(zig, "zig") and !std.fs.path.isAbsolute(zig)) return error.ExpectedAbsoluteZigPath;
    const app: c.App = .{ .io = init.io, .alloc = a, .env = env, .out = out, .zig = zig, .root = root };
    return command(app, args[1..]);
}

pub fn main(init: std.process.Init) u8 {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const code = run(init, &writer.interface) catch |err| {
        const message = switch (err) {
            error.InvalidExistingPolicy => "ZCACHE_EXISTING must be managed or preserve",
            error.UnsafeProjectCache => "expected a plain cache directory without a symbolic link",
            error.NativeTrace => "preserving a native cache, adopt it before tracing or set ZCACHE_EXISTING=managed",
            error.InvalidShell => "use init bash or init zsh",
            error.AmbiguousCachePath => "use a cache path without '..' after a missing directory",
            error.InvalidAutoGc => "ZCACHE_AUTO_GC must be auto, always or off",
            error.InvalidTraceArguments => "use trace [non-interactive step] [-D...], use build for run or other flags",
            error.UnmanagedTrace => "trace requires a managed cache, unset ZIG_LOCAL_CACHE_DIR",
            error.UnsupportedTrace => "trace requires Zig " ++ @import("builtin").zig_version_string,
            error.InvalidReserve => "ZCACHE_MIN_FREE_MIB must be a nonnegative integer in MiB",
            error.InvalidGlobalArguments => "global is read only, use global gc to preview ZIR cleanup",
            error.InvalidGlobalManifest => "unrecognized global manifest, object analysis stopped",
            error.InvalidGlobalObjects => "use global objects [--explain]",
            error.InvalidGlobalGc => "use global gc [--objects] [--days N] [--reclaim-mib N] [--explain] [--apply] with positive integer values",
            error.UnsupportedGlobalGc => "global gc requires Zig " ++ @import("builtin").zig_version_string,
            error.InvalidGlobalLayout => "unrecognized global cache or manifest layout",
            error.InvalidGlobalCachePath => "use a canonical absolute global cache path outside project and package directories",
            error.GlobalCacheChanged => "global cache changed, stop writers and preview again",
            error.GlobalLockLimit => "too many global manifests for this process file limit, no outputs removed",
            error.GlobalCacheBusy => "global manifests in use, stop Zig processes and retry",
            error.InvalidBudget => "InvalidBudget: ZCACHE_MAX_MIB must be a positive integer",
            error.InvalidGcArguments => "InvalidGcArguments: use gc [--explain] [--apply]",
            error.InvalidGenerations => "ZCACHE_KEEP_GENERATIONS must be a positive integer",
            error.UnownedCache => "cache identity mismatch, refusing to reuse this directory",
            error.ExpectedAbsoluteCacheHome => "ZCACHE_HOME requires an absolute path",
            error.ExpectedAbsoluteZigPath => "ZCACHE_ZIG requires an absolute path",
            error.FileNotFound => "path or compiler not found, check the input and ZCACHE_ZIG",
            error.CollectorBusy => "another cache operation is in progress",
            else => migration.message(err),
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
    _ = @import("global_payload.zig");
    _ = @import("macho.zig");
    _ = @import("pressure.zig");
    _ = @import("reclaim.zig");
    _ = @import("temporary.zig");
    _ = project;
    _ = cache_paths;
    _ = global_objects;
    _ = global;
    _ = zir_gc;
    _ = schedule;
    _ = disk;
    _ = @import("scratch.zig");
    _ = usage;
    _ = trace;
    _ = manifest;
    _ = history;
    _ = objects;
    _ = store;
    _ = gc;
    _ = c;
}
