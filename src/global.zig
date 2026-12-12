//! Zig's global directory is shared with unrelated processes and compilers.
//! Only inventory regular files. Neither age nor layout authorizes deletion.
const std = @import("std");
const c = @import("common.zig");
const manifest = @import("manifest.zig");
const Dir = c.Dir;

const Group = enum {
    o,
    b,
    z,
    h,
    tmp,
    p,
    other,

    fn classify(path: c.Str) Group {
        const slash = std.mem.findScalar(u8, path, '/') orelse return .other;
        return std.meta.stringToEnum(Group, path[0..slash]) orelse .other;
    }

    fn label(group: Group) c.Str {
        return switch (group) {
            .o => "o/    object outputs",
            .b => "b/    builtin modules",
            .z => "z/    compiler cache",
            .h => "h/    manifests",
            .tmp => "tmp/  temporary files",
            .p => "p/    packages (protected)",
            .other => "other files",
        };
    }
};

const Bucket = struct {
    bytes: u64 = 0,
    older: u64 = 0,
    files: usize = 0,

    fn add(self: *Bucket, bytes: u64, old: bool) void {
        self.bytes += bytes;
        self.files += 1;
        if (old) self.older += bytes;
    }

    fn print(self: Bucket, app: c.App, label: c.Str) !void {
        try app.print("{d:>10.2} MiB  {d:>8}  {d:>10.2} MiB  {s}\n", .{ c.sizeMiB(self.bytes), self.files, c.sizeMiB(self.older), label });
    }
};

pub fn report(app: c.App) !void {
    // Running 'zig env' can create a missing global directory.
    const path = try std.zig.resolveGlobalCacheDir(app.alloc, app.env);
    if (path.len == 0) return error.InvalidGlobalCachePath;
    try app.print("Zig global cache (read only): {s}\n", .{path});
    const dir = c.Dir.cwd().openDir(app.io, path, c.open_options) catch |err| switch (err) {
        error.FileNotFound => return app.print("Global cache does not exist.\n", .{}),
        else => return err,
    };
    defer dir.close(app.io);
    const cutoff = app.now() - 30 * c.day;
    var groups = std.EnumArray(Group, Bucket).initFill(.{});
    var total: Bucket = .{};
    var walker = try dir.walk(app.alloc);
    defer walker.deinit();
    while (try walker.next(app.io)) |entry| {
        if (entry.kind != .file) continue;
        const st = entry.dir.statFile(app.io, entry.basename, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (st.kind != .file) continue;
        const old = st.mtime.toSeconds() <= cutoff;
        groups.getPtr(Group.classify(entry.path)).add(st.size, old);
        total.add(st.size, old);
    }
    try app.print("          Size     Files    mtime >=30d  Group\n", .{});
    var iter = groups.iterator();
    while (iter.next()) |entry| {
        if (entry.value.files > 0) try entry.value.print(app, entry.key.label());
    }
    try total.print(app, "Global total (outside managed budget)");
    try app.print("Logical bytes. Modification age alone cannot establish reclaimable space.\n", .{});
}

pub const legacy_version = "0.17.0-dev.1818+7051f8e73";

pub const Options = struct {
    objects: bool = false,
    apply: bool = false,
    explain: bool = false,
    days: u32 = 30,

    pub fn parse(args: []const c.Str) !Options {
        var opts: Options = .{};
        var days_seen = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (c.eq(arg, "--objects") and !opts.objects) {
                opts.objects = true;
            } else if (c.eq(arg, "--apply") and !opts.apply) {
                opts.apply = true;
            } else if (c.eq(arg, "--explain") and !opts.explain) {
                opts.explain = true;
            } else if (c.eq(arg, "--days") and !days_seen and i + 1 < args.len) {
                i += 1;
                days_seen = true;
                for (args[i]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidGlobalGc;
                opts.days = std.fmt.parseUnsigned(u32, args[i], 10) catch return error.InvalidGlobalGc;
                if (opts.days == 0) return error.InvalidGlobalGc;
            } else return error.InvalidGlobalGc;
        }
        return opts;
    }
};

pub fn detectLegacy(app: c.App, root: Dir) !bool {
    const b = try root.openDir(app.io, "b", c.open_options);
    defer b.close(app.io);
    var iter = b.iterate();
    const marker = "pub const zig_version_string = \"" ++ @import("builtin").zig_version_string ++ "\";";
    const old_marker = "pub const zig_version_string = \"" ++ legacy_version ++ "\";";
    var current = false;
    var legacy = false;
    while (try iter.next(app.io)) |entry| {
        if (entry.kind != .directory or !c.isHash(entry.name)) continue;
        const dir = try b.openDir(app.io, entry.name, c.open_options);
        defer dir.close(app.io);
        const st = dir.statFile(app.io, "builtin.zig", .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file or st.nlink != 1) continue;
        const file = try dir.openFile(app.io, "builtin.zig", .{ .follow_symlinks = false });
        defer file.close(app.io);
        var prefix: [512]u8 = undefined;
        const n = try file.readPositionalAll(app.io, &prefix, 0);
        current = current or std.mem.find(u8, prefix[0..n], marker) != null;
        legacy = legacy or std.mem.find(u8, prefix[0..n], old_marker) != null;
        if (current and legacy) break;
    }
    if (!current) return error.InvalidGlobalLayout;
    return legacy;
}

fn safePath(path: c.Str) bool {
    if (!std.fs.path.isAbsolute(path) or path.len <= 1) return false;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, "p") or std.ascii.eqlIgnoreCase(part, "zig-pkg") or std.ascii.eqlIgnoreCase(part, ".zig-cache") or
            c.eq(part, ".") or c.eq(part, "..")) return false;
    }
    return true;
}

pub const Cache = struct { root: Dir, path: c.Str };

pub fn open(app: c.App) !?Cache {
    const path = try std.zig.resolveGlobalCacheDir(app.alloc, app.env);
    if (!safePath(path)) return error.InvalidGlobalCachePath;
    const io = app.io;
    const root = Dir.cwd().openDir(io, path, c.open_options) catch |err| switch (err) {
        error.FileNotFound => {
            try app.print("Global cache does not exist: {s}\n", .{path});
            return null;
        },
        else => return err,
    };
    errdefer root.close(io);
    const canonical = try Dir.cwd().realPathFileAlloc(io, path, app.alloc);
    if (!c.eq(canonical, path)) return error.InvalidGlobalCachePath;
    if (!manifest.supported(try app.version())) return error.UnsupportedGlobalGc;
    return .{ .root = root, .path = path };
}

test "global cache collection requires a separate absolute cache path" {
    try std.testing.expect(safePath("/home/test/.cache/zig"));
    for ([_]c.Str{ ".", "/", "../cache", "/home/test/.zig-cache", "/cache/p/source", "/a/zig-pkg/lib", "/a/../b" }) |path|
        try std.testing.expect(!safePath(path));
}
