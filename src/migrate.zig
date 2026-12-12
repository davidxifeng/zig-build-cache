//! Move a private Zig project cache on the same filesystem. No merging,
//! overwriting, copying, or persistent symlinks back into a working tree.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const manifest = @import("manifest.zig");
const scratch = @import("scratch.zig");
const discovery = @import("discovery.zig");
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
// links and unrecognized scratch data, and keep locks through the final rename.
fn validate(app: c.App, cache: Dir, locks: *manifest.Locks) !Inventory {
    var bytes: u64 = 0;
    var walker = try cache.walkSelectively(app.alloc);
    defer walker.deinit();
    while (try walker.next(app.io)) |entry| {
        const kind = entry.kind;
        if (kind != .directory and kind != .file) return error.UnsafeCacheLayout;
        if (kind == .file) {
            const st = try entry.dir.statFile(app.io, entry.basename, .{ .follow_symlinks = false });
            if (st.kind != .file or st.nlink != 1) return error.UnsafeCacheLayout;
            bytes += st.size;
        }
        if (kind == .directory and !c.eq(entry.path, "tmp")) try walker.enter(app.io, entry);
        var parts = std.mem.splitScalar(u8, entry.path, '/');
        const group = parts.next().?;
        const hash = parts.next() orelse {
            if (kind != .directory or !(c.eq(group, "h") or c.eq(group, "o") or c.eq(group, "c") or
                c.eq(group, "z") or c.eq(group, "tmp"))) return error.UnsafeCacheLayout;
            continue;
        };
        if (c.eq(group, "o")) {
            if (!c.isHash(hash) or (parts.next() == null and kind != .directory)) return error.UnsafeCacheLayout;
        } else if (kind != .file or parts.next() != null or
            (!c.isHash(hash) and !(c.eq(group, "h") and c.eq(hash, "timestamp")))) return error.UnsafeCacheLayout;
    }
    if (bytes == 0) return error.EmptyCache;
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

const Plan = struct {
    source: discovery.Found,
    key: store.Key,
};

fn migrate(app: c.App, compiler: Str, direction: Direction, apply: bool, path: Str, plan: ?Plan) !u64 {
    const project = try Dir.cwd().openDir(app.io, path, c.open_options);
    defer project.close(app.io);
    const base = try project.realPathFileAlloc(app.io, ".", app.alloc);
    const build = project.statFile(app.io, "build.zig", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.ExpectedProject,
        else => return err,
    };
    if (build.kind != .file) return error.ExpectedProject;
    const source = try app.join(&.{ base, native });
    try checkPaths(app, source);
    const desc = try store.describe(app, compiler, base);
    const key = store.keyFor(desc);
    if (plan) |expected| {
        if (!c.eq(expected.source.project, base) or !c.eq(&expected.key, &key)) return error.SourceChanged;
    }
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
    if (plan) |expected| {
        if (expected.source.inode != (try cache.stat(app.io)).inode) return error.SourceChanged;
    }
    const origin = try std.fmt.allocPrint(app.alloc, "{s}\n{s}\n{d}", .{ &key, &store.keyFor(base), (try cache.stat(app.io)).inode });
    var locks: manifest.Locks = .{};
    defer locks.release(app);
    const before = if (adopting) try state(app, cache) else undefined;
    var temp: scratch.Inventory = .{};
    defer temp.release(app);
    var bytes: u64 = undefined;
    if (adopting) {
        try temp.collect(app, cache);
        locks.additional = temp.items.items.len * 2;
        const info = try validate(app, cache, &locks);
        bytes = info.bytes + temp.bytes;
        if (temp.items.items.len > 0) try app.print("Preserve {d} temporary object{s} ({d:.2} MiB) during adoption.\n", .{ temp.items.items.len, if (temp.items.items.len == 1) "" else "s", c.sizeMiB(temp.bytes) });
        if (info.empty > 0) try app.print("Found {d} empty manifest{s}. Affected outputs will be protected.\n", .{ info.empty, if (info.empty == 1) "" else "s" });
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
    if (plan == null and c.eq(app.env.get("ZCACHE_WORKTREES") orelse "0", "1"))
        try app.print("Worktree sharing requested. In Git, this move affects the shared cache.\n", .{});
    if (!apply) {
        if (plan == null) try app.print(preview, .{});
        return bytes;
    }
    if (adopting) {
        if (entry == null) entry = try lockEntry(app, desc, true) orelse return error.UnownedCache;
        const dir = entry.?;
        try requireAbsent(app, dir, managed);
        _ = try index.read(app, dir, store.origin);
        try index.write(app, dir, store.origin, origin);
        errdefer cleanup(app, dir, store.origin);
        if (!std.meta.eql(before, try state(app, cache))) return error.SourceChanged;
        try temp.check(app);
        try move(app, project, native, cache, dir, managed);
    } else {
        try move(app, entry.?, managed, cache, project, native);
        for (indexes) |name| cleanup(app, cache, name);
        cleanup(app, entry.?, store.origin);
    }
    if (plan == null) try app.print("{s}\n", .{if (adopting) "Adopted. Use zig-cache build for this project." else "Restored the current cache to .zig-cache."});
    return bytes;
}

const preview = "Preview only. Stop builds before using --apply. Requires the same filesystem.\n";

pub fn message(err: anyerror) Str {
    return switch (err) {
        error.InvalidMigrationArguments => "use adopt [dir] [--apply], adopt --all [roots...] [--apply] or restore [dir] [--apply]",
        error.ExpectedProject => "provide a project directory containing build.zig",
        error.NoProjectCache => "project has no .zig-cache to adopt",
        error.UnmanagedMigration => "unset ZIG_LOCAL_CACHE_DIR before moving a cache",
        error.UnsupportedMigration => "cache migration requires Zig " ++ @import("builtin").zig_version_string,
        error.DestinationExists, error.PathAlreadyExists => "destination exists, cannot merge or overwrite caches",
        error.UnsafeCacheLayout => "unexpected files, links or directory layout in .zig-cache",
        error.OverlappingCaches => "project, managed and global cache directories must be separate",
        error.NonemptyScratch => "unrecognized .zig-cache/tmp contents",
        error.RecentScratch => "temporary objects changed within the last hour, stop builds and retry later",
        error.EmptyCache => "no cached files",
        error.SharedDestination => "shared worktree destination, adopt one checkout explicitly",
        error.NoManifests => "no complete manifests",
        error.IncompleteManifest => "incomplete manifests",
        error.NotAdopted => "no adopted cache for this checkout, compiler and sharing mode",
        error.CacheBusy, error.WouldBlock => "cache busy, stop builds before moving the cache",
        error.SourceChanged => "cache changed during migration, stop builds and retry",
        error.NoMatchingObjects => "no Zig objects matched the project manifests",
        error.CrossDevice => "cache moves require the same filesystem",
        else => @errorName(err),
    };
}

// Discover before changing any paths. Never pick a winner for two sources
// sharing one worktree key. Each move then revalidates the checkout under lock.
fn batch(app: c.App, compiler: Str, apply: bool, roots: []const Str) !u8 {
    const limit = try app.limit();
    const found = try discovery.find(app, roots);
    var plans: std.ArrayList(Plan) = .empty;
    var counts: std.AutoHashMapUnmanaged(store.Key, usize) = .empty;
    var blocked: usize = 0;
    var skipped: usize = 0;
    var moved: usize = 0;
    var total: u64 = 0;
    for (found) |candidate| {
        const desc = store.describe(app, compiler, candidate.project) catch |err| {
            if (err == error.OutOfMemory) return err;
            try app.print("Blocked {s}  {s}\n", .{ candidate.project, message(err) });
            blocked += 1;
            continue;
        };
        const key = store.keyFor(desc);
        const count = try counts.getOrPut(app.alloc, key);
        if (!count.found_existing) count.value_ptr.* = 0;
        count.value_ptr.* += 1;
        try plans.append(app.alloc, .{ .source = candidate, .key = key });
    }
    for (plans.items) |plan| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var scoped = app;
        scoped.alloc = arena.allocator();
        const path = plan.source.project;
        const result = if (counts.get(plan.key).? > 1)
            error.SharedDestination
        else
            migrate(scoped, compiler, .adopt, apply, path, plan);
        const bytes = result catch |err| {
            const ignore = switch (err) {
                error.ExpectedProject, error.EmptyCache => true,
                error.OutOfMemory, error.WriteFailed, error.Canceled => return err,
                else => false,
            };
            if (ignore) skipped += 1 else blocked += 1;
            try app.print("{s} {s}  {s}\n", .{ if (ignore) "Skipped" else "Blocked", path, message(err) });
            continue;
        };
        total += bytes;
        moved += 1;
    }
    try app.print("Found {d}. {s}: {d} ({d:.1} MiB). Skipped: {d}. Blocked: {d}.\n", .{
        found.len, if (apply) "Adopted" else "Ready", moved, c.sizeMiB(total), skipped, blocked,
    });
    if (total > limit) try app.print("This batch alone exceeds the {d} MiB managed budget by {d:.1} MiB. Adoption does not run GC.\n", .{
        limit / c.mib, c.sizeMiB(total - limit),
    });
    if (!apply) try app.print(preview, .{});
    return if (apply and blocked > 0) 2 else 0;
}

pub fn run(app: c.App, direction: Direction, args: []const Str) !u8 {
    var apply = false;
    var all = false;
    var paths: std.ArrayList(Str) = .empty;
    for (args) |arg| {
        if (c.eq(arg, "--apply") and !apply) {
            apply = true;
        } else if (c.eq(arg, "--all") and !all and direction == .adopt) {
            all = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            try paths.append(app.alloc, arg);
        } else return error.InvalidMigrationArguments;
    }
    if (!all and paths.items.len > 1) return error.InvalidMigrationArguments;
    if (paths.items.len == 0) try paths.append(app.alloc, ".");
    if (app.env.get("ZIG_LOCAL_CACHE_DIR") != null) return error.UnmanagedMigration;
    const compiler = try app.version();
    if (!manifest.supported(compiler)) return error.UnsupportedMigration;
    if (all) {
        if (c.eq(app.env.get("ZCACHE_WORKTREES") orelse "0", "1"))
            try app.print("Worktree sharing enabled. Conflicting destinations will be blocked.\n", .{});
        return batch(app, compiler, apply, paths.items);
    }
    _ = try migrate(app, compiler, direction, apply, paths.items[0], null);
    return 0;
}
