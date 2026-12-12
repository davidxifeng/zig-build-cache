//! Share the same discovery boundaries between inspect and bulk adoption.
//! Finish walking before moving any directory.
const std = @import("std");
const c = @import("common.zig");
const Str = c.Str;

pub const Found = struct {
    project: Str,
    display: Str,
    inode: std.Io.File.INode,

    fn earlier(_: void, a: Found, b: Found) bool {
        return std.mem.lessThan(u8, a.project, b.project);
    }
};

const Scan = struct {
    seen: std.StringHashMapUnmanaged(void) = .empty,
    results: std.ArrayList(Found) = .empty,

    fn add(self: *Scan, app: c.App, cache: c.Dir, display: Str) !void {
        const path = try cache.realPathFileAlloc(app.io, ".", app.alloc);
        if ((try self.seen.getOrPut(app.alloc, path)).found_existing) return;
        try self.results.append(app.alloc, .{
            .project = std.fs.path.dirname(path) orelse return error.ExpectedProject,
            .display = display,
            .inode = (try cache.stat(app.io)).inode,
        });
    }
};

pub fn find(app: c.App, roots: []const Str) ![]Found {
    var scan: Scan = .{};
    for (roots) |path| {
        const dir = try c.Dir.cwd().openDir(app.io, path, c.open_options);
        defer dir.close(app.io);
        const actual = try dir.realPathFileAlloc(app.io, ".", app.alloc);
        if (c.eq(std.fs.path.basename(actual), ".zig-cache")) {
            try scan.add(app, dir, path);
            continue;
        }
        var walker = try dir.walkSelectively(app.alloc);
        defer walker.deinit();
        while (try walker.next(app.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (c.eq(entry.basename, ".zig-cache")) {
                const cache = try entry.dir.openDir(app.io, entry.basename, c.open_options);
                defer cache.close(app.io);
                try scan.add(app, cache, try app.join(&.{ path, entry.path }));
                continue;
            }
            if (entry.basename[0] == '.' or c.eq(entry.basename, "zig-out") or c.eq(entry.basename, "zig-pkg") or
                c.eq(entry.basename, "node_modules") or c.eq(entry.basename, "target")) continue;
            try walker.enter(app.io, entry);
        }
    }
    std.mem.sort(Found, scan.results.items, {}, Found.earlier);
    return scan.results.items;
}
