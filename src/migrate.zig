//! Move a private Zig project cache on the same filesystem. No merging,
//! overwriting, copying, or persistent symlinks back into a working tree.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const manifest = @import("manifest.zig");
const index = @import("index.zig");
const Dir = c.Dir;
const Str = c.Str;
const native = ".zig-cache";
const managed = "local";
const indexes = [_]Str{ @import("history.zig").filename, @import("usage.zig").filename };

pub const Direction = enum { adopt, restore };

fn requireAbsent(app: c.App, parent: Dir, name: Str) !void {
    _ = parent.statFile(app.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.DestinationExists;
}

fn contains(parent: Str, child: Str) bool {
    return c.eq(parent, child) or (std.mem.startsWith(u8, child, parent) and
        (parent.len == 1 or child[parent.len] == '/'));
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
        return std.fs.path.resolveAlloc(app.alloc, &.{ actual, tail });
    }
}

fn checkPaths(app: c.App, source: Str) !void {
    const root = try canonical(app, app.root);
    const global_path = try std.zig.resolveGlobalCacheDir(app.alloc, app.env);
    const global = try canonical(app, if (std.fs.path.isAbsolute(global_path)) global_path else try app.join(&.{ try std.process.currentPathAlloc(app.io, app.alloc), global_path }));
    if (contains(source, root) or contains(root, source) or
        contains(source, global) or contains(global, source) or
        contains(root, global) or contains(global, root)) return error.OverlappingCaches;
}

// A native build may create a new manifest after the existing files are
// locked. Check directory identities and change times again before moving.
const Stamp = struct {
    inode: std.Io.File.INode,
    changed: i128,
};
const directories = [_]Str{ ".", "h", "o", "c", "z", "tmp" };
const State = [directories.len]?Stamp;

fn state(app: c.App, cache: Dir) !State {
    var result: State = @splat(null);
    for (directories, 0..) |name, i| {
        const st = cache.statFile(app.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (st.kind != .directory) return error.UnsafeCacheLayout;
        result[i] = .{ .inode = st.inode, .changed = st.ctime.nanoseconds };
    }
    return result;
}

const Inventory = struct { bytes: u64, empty: usize };

// Only a recognizable Zig cache may become subject to whole-project GC.
// Require a real output matched by a binary manifest, reject foreign files,
// links and build scratch data, and keep locks through the final rename.
fn validate(app: c.App, cache: Dir, locks: *std.ArrayList(std.Io.File)) !Inventory {
    var bytes: u64 = 0;
    var walker = try cache.walk(app.alloc);
    defer walker.deinit();
    while (try walker.next(app.io)) |entry| {
        const kind = entry.kind;
        if (kind != .directory and kind != .file) return error.UnsafeCacheLayout;
        if (kind == .file) {
            const st = try entry.dir.statFile(app.io, entry.basename, .{ .follow_symlinks = false });
            if (st.kind != .file or st.nlink != 1) return error.UnsafeCacheLayout;
            bytes += st.size;
        }
        var parts = std.mem.splitScalar(u8, entry.path, '/');
        const group = parts.next().?;
        const hash = parts.next() orelse {
            if (kind != .directory or !(c.eq(group, "h") or c.eq(group, "o") or c.eq(group, "c") or
                c.eq(group, "z") or c.eq(group, "tmp"))) return error.UnsafeCacheLayout;
            continue;
        };
        if (c.eq(group, "tmp")) return error.NonemptyScratch;
        if (c.eq(group, "o")) {
            if (!c.isHash(hash) or (parts.next() == null and kind != .directory)) return error.UnsafeCacheLayout;
        } else if (kind != .file or parts.next() != null or
            (!c.isHash(hash) and !(c.eq(group, "h") and c.eq(hash, "timestamp")))) return error.UnsafeCacheLayout;
    }
    const snapshot = try manifest.Snapshot.forMove(app, cache, locks);
    const objects = try cache.openDir(app.io, "o", c.open_options);
    defer objects.close(app.io);
    var iter = objects.iterate();
    while (try iter.next(app.io)) |entry| {
        if (entry.kind == .directory and c.isHash(entry.name) and snapshot.live.contains(entry.name[0..32].*))
            return .{ .empty = snapshot.empty, .bytes = bytes };
    }
    return error.NoMatchingObjects;
}

fn lockEntry(app: c.App, desc: Str, create: bool) !?Dir {
    const dir = try store.openEntry(app, desc, create) orelse return null;
    errdefer dir.close(app.io);
    if (!try store.lockFile(dir).tryLock(app.io, .exclusive)) return error.CacheBusy;
    _ = try store.verify(app, dir, store.keyFor(desc));
    return dir;
}

fn move(app: c.App, from: Dir, name: Str, cache: Dir, to: Dir, target: Str) !void {
    const current = try from.statFile(app.io, name, .{ .follow_symlinks = false });
    if (current.kind != .directory or current.inode != (try cache.stat(app.io)).inode) return error.SourceChanged;
    try from.renamePreserve(name, to, target, app.io);
}

fn cleanup(app: c.App, dir: Dir, name: Str) void {
    dir.deleteFile(app.io, name) catch |err| if (err != error.FileNotFound)
        std.log.warn("could not remove {s} ({s})", .{ name, @errorName(err) });
}

fn migrate(app: c.App, direction: Direction, apply: bool, path: Str) !void {
    if (app.env.get("ZIG_LOCAL_CACHE_DIR") != null) return error.UnmanagedMigration;
    const compiler = try app.version();
    if (!manifest.supported(compiler)) return error.UnsupportedMigration;
    const project = try Dir.cwd().openDir(app.io, path, c.open_options);
    defer project.close(app.io);
    const base = try project.realPathFileAlloc(app.io, ".", app.alloc);
    const build = project.statFile(app.io, "build.zig", .{ .follow_symlinks = false }) catch return error.ExpectedProject;
    if (build.kind != .file) return error.ExpectedProject;
    const source = try app.join(&.{ base, native });
    try checkPaths(app, source);
    const desc = try store.describe(app, compiler, base);
    const key = store.keyFor(desc);
    const dest = try app.join(&.{ app.root, &key, managed });
    const adopting = direction == .adopt;
    if (!adopting) try requireAbsent(app, project, native);
    if (!try store.lockFile(project).tryLock(app.io, .exclusive)) return error.CacheBusy;
    var entry = try lockEntry(app, desc, false);
    defer if (entry) |dir| dir.close(app.io);
    if (adopting) {
        if (entry) |dir| try requireAbsent(app, dir, managed);
    } else if (entry == null) return error.NotAdopted;
    const parent = if (adopting) project else entry.?;
    const cache = parent.openDir(app.io, if (adopting) native else managed, c.open_options) catch |err| switch (err) {
        error.FileNotFound => return if (adopting) error.NoProjectCache else error.NotAdopted,
        else => return err,
    };
    defer cache.close(app.io);
    if (!try store.lockFile(cache).tryLock(app.io, .exclusive)) return error.CacheBusy;
    const origin = try std.fmt.allocPrint(app.alloc, "{s}\n{s}\n{d}", .{ &key, &store.keyFor(base), (try cache.stat(app.io)).inode });
    var locks: std.ArrayList(std.Io.File) = .empty;
    defer for (locks.items) |file| file.close(app.io);
    const before = if (adopting) try state(app, cache) else undefined;
    var bytes: u64 = undefined;
    if (adopting) {
        const info = try validate(app, cache, &locks);
        bytes = info.bytes;
        if (info.empty > 0) try app.print("Warning: {d} empty manifest{s}. Object pruning requires complete manifests.\n", .{ info.empty, if (info.empty == 1) "" else "s" });
    } else {
        const saved = (try index.read(app, entry.?, store.origin)) orelse return error.NotAdopted;
        if (!c.eq(saved, origin)) return error.NotAdopted;
        for (indexes) |name| _ = try index.read(app, cache, name);
        bytes = try app.size(cache);
    }
    try app.print("{s} {d:.1} MiB\n  From: {s}\n  To:   {s}\n", .{
        if (apply) "Moving" else "Would move", c.sizeMiB(bytes),
        if (adopting) source else dest,        if (adopting) dest else source,
    });
    if (c.eq(app.env.get("ZCACHE_WORKTREES") orelse "0", "1"))
        try app.print("Worktree sharing requested. In Git, this move affects the shared cache.\n", .{});
    if (!apply) return app.print("Preview only. Stop builds before using --apply. Requires the same filesystem.\n", .{});
    if (adopting) {
        if (entry == null) entry = try lockEntry(app, desc, true) orelse return error.UnownedCache;
        const dir = entry.?;
        try requireAbsent(app, dir, managed);
        _ = try index.read(app, dir, store.origin);
        try index.write(app, dir, store.origin, origin);
        errdefer cleanup(app, dir, store.origin);
        if (!std.meta.eql(before, try state(app, cache))) return error.SourceChanged;
        try move(app, project, native, cache, dir, managed);
    } else {
        try move(app, entry.?, managed, cache, project, native);
        for (indexes) |name| cleanup(app, cache, name);
        cleanup(app, entry.?, store.origin);
    }
    try app.print("{s}\n", .{if (adopting) "Adopted. Use zig-cache build for this project." else "Restored the current cache to .zig-cache."});
}

pub fn run(app: c.App, direction: Direction, args: []const Str) !void {
    var apply = false;
    var path: ?Str = null;
    for (args) |arg| {
        if (c.eq(arg, "--apply") and !apply) {
            apply = true;
        } else if (path == null and arg.len > 0 and arg[0] != '-') {
            path = arg;
        } else return error.InvalidMigrationArguments;
    }
    try migrate(app, direction, apply, path orelse ".");
}
