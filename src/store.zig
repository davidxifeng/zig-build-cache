//! Entry directories are permanent lock anchors. Only their local/ child can
//! be evicted, so new builders never lock a replacement inode during GC.
const std = @import("std");
const c = @import("common.zig");
const Str = c.Str;
const Dir = c.Dir;
const path = std.fs.path;
pub const Key = [32]u8;
const magic = "zig-cache-v1\n";

pub fn lockFile(dir: Dir) std.Io.File {
    return .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
}

pub fn project(app: c.App, args: []const Str) !Str {
    const cwd = Dir.cwd();
    for (args, 0..) |arg, i| {
        if (c.eq(arg, "--")) break;
        if (c.eq(arg, "--build-file") and i + 1 < args.len) {
            return cwd.realPathFileAlloc(app.io, path.dirname(args[i + 1]) orelse ".", app.alloc);
        }
    }
    return findProject(app, try std.process.currentPathAlloc(app.io, app.alloc));
}

pub fn findProject(app: c.App, start: Str) !Str {
    const cwd = Dir.cwd();
    var current: Str = start;
    while (true) {
        const file = try app.join(&.{ current, "build.zig" });
        if (cwd.access(app.io, file, .{})) |_| return current else |err| {
            if (err != error.FileNotFound) return err;
        }
        current = path.dirname(current) orelse return start;
    }
}

fn sharedIdentity(app: c.App, base: Str) !Str {
    const output = try app.capture(&.{ "git", "-C", base, "rev-parse", "--path-format=absolute", "--git-common-dir", "--show-toplevel" });
    var lines = std.mem.splitScalar(u8, output, '\n');
    const common = lines.next() orelse return error.NotGit;
    const top = lines.next() orelse return error.NotGit;
    if (lines.next() != null or !path.isAbsolute(common) or !path.isAbsolute(top) or
        !std.mem.startsWith(u8, base, top) or (base.len > top.len and base[top.len] != '/')) return error.NotGit;
    return std.fmt.allocPrint(app.alloc, "git {s}\n{s}", .{ common, base[top.len..] });
}

pub fn describe(app: c.App, version: Str, base: Str) !Str {
    if (std.mem.findAny(u8, base, "\r\n") != null) return error.UnsupportedPath;
    const identity = if (c.eq(app.env.get("ZCACHE_WORKTREES") orelse "0", "1"))
        sharedIdentity(app, base) catch base
    else
        base;
    return std.fmt.allocPrint(app.alloc, magic ++ "{s}\n{s}", .{ version, identity });
}

pub fn keyFor(metadata: Str) Key {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(metadata, &hash, .{});
    return std.fmt.bytesToHex(hash[0..16].*, .lower);
}

pub const Info = struct {
    version: Str,
    label: Str,
    used: std.Io.Timestamp,
};

pub fn verify(app: c.App, dir: Dir, key: Key) !Info {
    const st = try dir.statFile(app.io, "owner", .{ .follow_symlinks = false });
    if (st.kind != .file or st.nlink != 1 or st.size > 16384) return error.UnownedCache;
    const owner = try dir.openFile(app.io, "owner", .{ .follow_symlinks = false });
    defer owner.close(app.io);
    const buf = try app.alloc.alloc(u8, @intCast(st.size));
    const n = try owner.readPositionalAll(app.io, buf, 0);
    if (n != buf.len or !std.mem.startsWith(u8, buf, magic) or !c.eq(&keyFor(buf), &key)) return error.UnownedCache;
    const rest = buf[magic.len..];
    const pos = std.mem.findScalar(u8, rest, '\n') orelse return error.UnownedCache;
    _ = std.SemanticVersion.parse(rest[0..pos]) catch return error.UnownedCache;
    const label = rest[pos + 1 ..];
    for (label) |*ch| if (ch.* < 32 or ch.* == 127) {
        ch.* = ' ';
    };
    return .{ .version = rest[0..pos], .label = label, .used = (try dir.stat(app.io)).mtime };
}

fn initialize(app: c.App, root: Dir, key: Key, metadata: Str) !void {
    // Serialize only the first registration of a project. Never claim an
    // existing directory with missing or mismatched ownership metadata.
    const lock = lockFile(root);
    try lock.lock(app.io, .exclusive);
    defer lock.unlock(app.io);
    root.createDir(app.io, &key, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    const dir = try root.openDir(app.io, &key, c.open_options);
    defer dir.close(app.io);
    var file = try dir.createFileAtomic(app.io, "owner", .{});
    defer file.deinit(app.io);
    try file.file.writeStreamingAll(app.io, metadata);
    try file.link(app.io);
}

// A migration needs the same permanent lock anchor as builds and GC, but
// must never create local/ or update last use while inspecting a destination.
pub fn openEntry(app: c.App, metadata: Str, create: bool) !?Dir {
    const key = keyFor(metadata);
    if (create) _ = try Dir.cwd().createDirPathStatus(app.io, app.root, .fromMode(0o700));
    const root = Dir.cwd().openDir(app.io, app.root, c.open_options) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer root.close(app.io);
    if (create) {
        if (root.access(app.io, try app.join(&.{ &key, "owner" }), .{})) |_| {} else |err| switch (err) {
            error.FileNotFound => try initialize(app, root, key, metadata),
            else => return err,
        }
    }
    return root.openDir(app.io, &key, c.open_options) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub const origin = ".zig-cache-origin-v1";

pub fn acquire(app: c.App, metadata: Str) !Dir {
    const key = keyFor(metadata);
    const dir = try openEntry(app, metadata, true) orelse return error.UnownedCache;
    errdefer dir.close(app.io);
    const lock = lockFile(dir);
    try lock.lock(app.io, .shared);
    _ = try verify(app, dir, key);
    if (dir.createDir(app.io, "local", .fromMode(0o700))) |_| {
        // A newly created cache cannot inherit an evicted cache's origin.
        dir.deleteFile(app.io, origin) catch |err| if (err != error.FileNotFound) return err;
    } else |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    }
    const local = try dir.openDir(app.io, "local", c.open_options);
    local.close(app.io);
    try lock.setTimestampsNow(app.io);
    return dir;
}

test "compiler and project both contribute to identity" {
    const key = keyFor(magic ++ "0.17.1\n/a");
    try std.testing.expect(!c.eq(&key, &keyFor(magic ++ "0.17.1\n/b")));
    try std.testing.expect(!c.eq(&key, &keyFor(magic ++ "0.17.2\n/a")));
}
