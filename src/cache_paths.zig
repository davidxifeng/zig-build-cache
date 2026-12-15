//! A managed local tree can be evicted in its entirety. Global files
//! must never be placed inside that tree or vice versa.
const std = @import("std");
const c = @import("common.zig");
const Dir = c.Dir;
const Str = c.Str;
pub const active_local_env = "ZCACHE_ACTIVE_LOCAL";
pub const active_project_env = "ZCACHE_ACTIVE_PROJECT";

pub fn hasExplicitUserLocal(env: *const std.process.Environ.Map) bool {
    const val = env.get("ZIG_LOCAL_CACHE_DIR") orelse return false;
    const active = env.get(active_local_env) orelse return true;
    return !c.eq(val, active);
}

pub fn clearInheritedLocal(env: *std.process.Environ.Map) void {
    if (env.get("ZIG_LOCAL_CACHE_DIR")) |val| {
        if (env.get(active_local_env)) |active| {
            if (c.eq(val, active)) _ = env.swapRemove("ZIG_LOCAL_CACHE_DIR");
        }
    }
    _ = env.swapRemove(active_local_env);
    _ = env.swapRemove(active_project_env);
}

pub fn resolveInheritedLocal(env: *std.process.Environ.Map, project_base: ?Str) ?Str {
    const val = env.get("ZIG_LOCAL_CACHE_DIR") orelse return null;
    const active = env.get(active_local_env) orelse return val;
    if (!c.eq(val, active)) return val;
    if (project_base) |base| {
        if (env.get(active_project_env)) |proj| {
            if (c.eq(base, proj)) return val;
        }
    }
    clearInheritedLocal(env);
    return null;
}

// Configure the child compiler and all read-only reports from the same
// environment. Never use the shared parent as a target for either collector.
pub fn configure(a: std.mem.Allocator, env: *std.process.Environ.Map) !Str {
    const join = std.fs.path.join;
    if (env.get("ZCACHE_HOME") == null or env.get("ZIG_GLOBAL_CACHE_DIR") == null) {
        const xdg = env.get("XDG_CACHE_HOME") orelse "";
        const base = if (xdg.len > 0)
            try join(a, &.{ xdg, "zig" })
        else
            try join(a, &.{ env.get("HOME") orelse return error.HomeNotSet, ".cache", "zig" });
        if (env.get("ZIG_GLOBAL_CACHE_DIR") == null)
            try env.put("ZIG_GLOBAL_CACHE_DIR", try join(a, &.{ base, "global" }));
        if (env.get("ZCACHE_HOME") == null)
            try env.put("ZCACHE_HOME", try join(a, &.{ base, "projects" }));
    }
    const home = env.get("ZCACHE_HOME").?;
    if (!std.fs.path.isAbsolute(home)) return error.ExpectedAbsoluteCacheHome;
    return join(a, &.{ home, "v1" });
}

fn contains(parent: Str, child: Str) bool {
    if (parent.len > child.len) return false;
    if (parent.len != child.len and parent.len != 1 and child[parent.len] != '/') return false;
    const prefix = child[0..parent.len];
    // Missing suffixes have no canonical case yet on common macOS volumes.
    if (@import("builtin").os.tag.isDarwin()) return std.ascii.eqlIgnoreCase(parent, prefix);
    return c.eq(parent, prefix);
}

// Resolve existing ancestors as well, so a symlink into the source cannot
// redirect initial registration into the very directory being adopted.
fn canonical(app: c.App, path: Str) !Str {
    var prefix = path;
    while (true) {
        const actual = Dir.cwd().realPathFileAlloc(app.io, prefix, app.alloc) catch |err| switch (err) {
            error.FileNotFound => {
                prefix = std.fs.path.dirname(prefix) orelse return err;
                continue;
            },
            else => return err,
        };
        const tail = std.mem.trimStart(u8, path[prefix.len..], "/");
        // A missing component followed by ".." can hide a later symlink
        // from realpath. Do not guess where a writer would create it.
        var parts = std.mem.tokenizeScalar(u8, tail, '/');
        while (parts.next()) |part| if (c.eq(part, "..")) return error.AmbiguousCachePath;
        return std.fs.path.resolveAlloc(app.alloc, &.{ actual, tail });
    }
}

fn overlaps(a: Str, b: Str) bool {
    return contains(a, b) or contains(b, a);
}

fn checkGlobal(app: c.App, root: Str, path: Str, project_cache: ?Str) !void {
    const absolute = if (std.fs.path.isAbsolute(path)) path else try app.join(&.{
        try std.process.currentPathAlloc(app.io, app.alloc), path,
    });
    const global = try canonical(app, absolute);
    if (overlaps(root, global)) return error.OverlappingCaches;
    if (project_cache) |local| if (overlaps(local, global)) return error.OverlappingCaches;
}

pub fn check(app: c.App, project_cache: ?Str, args: []const Str) !void {
    const root = try canonical(app, app.root);
    if (project_cache) |local| if (overlaps(root, local)) return error.OverlappingCaches;
    try checkGlobal(app, root, try std.zig.resolveGlobalCacheDir(app.alloc, app.env), project_cache);
    // Check every explicit compiler override. Program arguments are opaque.
    for (args, 0..) |arg, i| {
        if (c.eq(arg, "--")) break;
        if (c.eq(arg, "--global-cache-dir") and i + 1 < args.len) {
            try checkGlobal(app, root, args[i + 1], project_cache);
        } else if (std.mem.cutPrefix(u8, arg, "--global-cache-dir=")) |path| {
            try checkGlobal(app, root, path, project_cache);
        }
    }
}

test "root boundaries include descendants but exclude similarly named siblings" {
    try std.testing.expect(overlaps("/a/managed", "/a/managed"));
    try std.testing.expect(overlaps("/a/managed/v1", "/a/managed"));
    try std.testing.expect(overlaps("/", "/a"));
    try std.testing.expect(!overlaps("/a/zig", "/a/zig-managed/v1"));
}
