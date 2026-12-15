//! Read-only project routing. Registration and last-use updates belong to
//! store.acquire and must not happen during diagnostics or native builds.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const Dir = c.Dir;
const Str = c.Str;

const Policy = enum {
    managed,
    preserve,

    fn read(app: c.App) !Policy {
        return std.meta.stringToEnum(Policy, app.env.get("ZCACHE_EXISTING") orelse "managed") orelse error.InvalidExistingPolicy;
    }
};

const State = union(enum) {
    missing,
    busy,
    present: u64,

    fn print(self: State, app: c.App, name: Str, path: Str) !void {
        try app.print("{s}: {s}  ", .{ name, path });
        switch (self) {
            .missing => try app.print("(absent)\n", .{}),
            .busy => try app.print("(busy)\n", .{}),
            .present => |bytes| try app.print("({d:.2} MiB, {d} bytes)\n", .{ c.sizeMiB(bytes), bytes }),
        }
    }
};

fn inspect(app: c.App, parent: Dir, name: Str, full: bool) !State {
    const st = parent.statFile(app.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    if (st.kind != .directory) return error.UnsafeProjectCache;
    const dir = try parent.openDir(app.io, name, c.open_options);
    defer dir.close(app.io);
    if (full) return .{ .present = try app.size(dir) };
    // A native test can leave just an empty tmp directory. Stop at the
    // first nonempty regular file instead of walking a warm cache.
    var it = try dir.walk(app.alloc);
    defer it.deinit();
    while (try it.next(app.io)) |entry| {
        if (entry.kind != .file) continue;
        const file = try entry.dir.statFile(app.io, entry.basename, .{ .follow_symlinks = false });
        if (file.kind == .file and file.size > 0) return .{ .present = file.size };
    }
    return .{ .present = 0 };
}

fn managedState(app: c.App, desc: store.Description, full: bool) !State {
    const entry = try store.openEntry(app, desc, false) orelse return .missing;
    defer entry.close(app.io);
    if (full) {
        if (!try store.lockFile(entry).tryLock(app.io, .exclusive)) return .busy;
    } else {
        // A concurrent eviction can remove local/. Wait for it to finish
        // before deciding whether to start a native build.
        try store.lockFile(entry).lock(app.io, .shared);
    }
    _ = try store.verify(app, entry, desc.key);
    if (!full) {
        const st = entry.statFile(app.io, "local", .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .missing,
            else => return err,
        };
        if (st.kind != .directory) return error.UnsafeProjectCache;
        return .{ .present = 0 };
    }
    return inspect(app, entry, "local", true);
}

fn routeNative(policy: Policy, managed: State, native: State) bool {
    return policy == .preserve and managed == .missing and native == .present and native.present > 0;
}

pub fn preserve(app: c.App, base: Str, desc: store.Description) !bool {
    const policy = try Policy.read(app);
    if (policy == .managed) return false;
    const managed = try managedState(app, desc, false);
    if (managed != .missing) return false;
    const path = try app.join(&.{ base, ".zig-cache" });
    return routeNative(policy, managed, try inspect(app, Dir.cwd(), path, false));
}

pub fn report(app: c.App, version: Str, path: Str) !void {
    const dir = try Dir.cwd().openDir(app.io, path, c.open_options);
    defer dir.close(app.io);
    const base = try store.findProject(app, try dir.realPathFileAlloc(app.io, ".", app.alloc));
    const desc = try store.describe(app, version, base);
    const source = try app.join(&.{ base, ".zig-cache" });
    const dest = try app.join(&.{ app.root, desc.name, "local" });
    const policy = try Policy.read(app);
    const native = try inspect(app, Dir.cwd(), source, true);
    const managed = try managedState(app, desc, true);
    try app.print("Project: {s}\nExisting cache policy: {s}\n", .{ base, @tagName(policy) });
    try native.print(app, "Native cache", source);
    try managed.print(app, "Managed cache", dest);
    if (@import("cache_paths.zig").hasExplicitUserLocal(app.env)) {
        try app.print("ZIG_LOCAL_CACHE_DIR is set. Managed builds are bypassed. Path: {s}\n", .{app.env.get("ZIG_LOCAL_CACHE_DIR").?});
    } else if (managed == .busy) {
        try app.print("Managed cache busy. Retry after builds finish.\n", .{});
    } else if (routeNative(policy, managed, native)) {
        try app.print("Build route: native. Preview zig-cache adopt before switching to managed builds.\n", .{});
    } else {
        try app.print("Build route: managed.\n", .{});
        if (native == .present and native.present > 0) {
            if (managed == .missing) {
                try app.print("A first managed build can duplicate cached data. Preview zig-cache adopt first.\n", .{});
            } else try app.print("Both cache directories exist. Managed GC leaves the native cache untouched.\n", .{});
        }
    }
}

test "preserve selects only populated native caches without a managed directory" {
    const populated: State = .{ .present = 10 };
    try std.testing.expect(routeNative(.preserve, .missing, populated));
    try std.testing.expect(!routeNative(.managed, .missing, populated));
    try std.testing.expect(!routeNative(.preserve, .busy, populated));
    try std.testing.expect(!routeNative(.preserve, .{ .present = 0 }, populated));
    try std.testing.expect(!routeNative(.preserve, .missing, .{ .present = 0 }));
}
