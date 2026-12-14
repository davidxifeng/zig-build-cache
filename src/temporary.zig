//! Expiry exception for vanished throwaway workspaces only. A missing
//! checkout elsewhere can simply mean an unmounted disk or a moved repo.
const std = @import("std");
const c = @import("common.zig");

fn generated(component: c.Str) bool {
    const rest = std.mem.cutPrefix(u8, component, "tmp") orelse return false;
    // Python TemporaryDirectory and the system mktemp -d convention.
    const token = if (std.mem.cutPrefix(u8, rest, ".")) |suffix| suffix else if (rest.len == 8) rest else return false;
    if (token.len < 6 or token.len > 32) return false;
    for (token) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn below(app: c.App, path: c.Str, base: c.Str) bool {
    const relative = std.mem.cutPrefix(u8, path, base) orelse return false;
    if (relative.len < 2 or relative[0] != '/') return false;
    var parts = std.mem.splitScalar(u8, relative[1..], '/');
    const first = parts.next() orelse return false;
    if (!generated(first)) return false;
    while (parts.next()) |part| {
        if (part.len == 0 or c.eq(part, ".") or c.eq(part, "..")) return false;
    }
    // Require the system temp root to be accessible and the entire
    // generated parent to be gone. Even a dangling symlink vetoes expiry.
    const dir = c.Dir.cwd().openDir(app.io, base, c.open_options) catch return false;
    defer dir.close(app.io);
    _ = dir.statFile(app.io, first, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound;
    return false;
}

pub fn vanished(app: c.App, path: c.Str) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    if (below(app, path, "/tmp") or below(app, path, "/private/tmp")) return true;
    const base = app.env.get("TMPDIR") orelse return false;
    if (!std.fs.path.isAbsolute(base)) return false;
    const real = c.Dir.cwd().realPathFileAlloc(app.io, base, app.alloc) catch return false;
    defer app.alloc.free(real);
    if (real.len <= 1 or c.eq(real, app.env.get("HOME") orelse "")) return false;
    return below(app, path, real);
}

test "only generated temp components qualify" {
    try std.testing.expect(generated("tmp1234_ab9"));
    try std.testing.expect(generated("tmp.abcDE12345"));
    try std.testing.expect(!generated("tmp"));
    try std.testing.expect(!generated("tmp.project-name"));
    try std.testing.expect(!generated("workspace"));
}
