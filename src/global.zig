//! Zig's global directory is shared with unrelated processes and compilers.
//! Only inventory regular files. Neither age nor layout authorizes deletion.
const std = @import("std");
const c = @import("common.zig");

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
