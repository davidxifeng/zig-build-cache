//! Expiry exception for vanished throwaway workspaces only. A missing
//! checkout elsewhere can simply mean an unmounted disk or a moved repo.
const std = @import("std");
const c = @import("common.zig");

fn isSafeToken(token: c.Str, min_len: usize, max_len: usize) bool {
    if (token.len < min_len or token.len > max_len) return false;
    for (token) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn hasRandomMarker(token: c.Str) bool {
    for (token) |ch| if (std.ascii.isUpper(ch) or std.ascii.isDigit(ch)) return true;
    return false;
}

fn generated(component: c.Str) bool {
    if (std.mem.cutPrefix(u8, component, "tmp")) |rest| {
        // Python TemporaryDirectory and the system mktemp -d convention.
        if (std.mem.cutPrefix(u8, rest, ".")) |suffix| {
            if (isSafeToken(suffix, 6, 32)) return true;
        } else if (rest.len == 8 and isSafeToken(rest, 8, 8)) return true;
    }
    // BSD/macOS `mktemp -d -t <prefix>` or `<prefix>.XXXXXXXX` convention.
    const dot = std.mem.findScalarLast(u8, component, '.') orelse return false;
    if (dot == 0) return false;
    const prefix = component[0..dot];
    for (prefix) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    const suffix = component[dot + 1 ..];
    return isSafeToken(suffix, 6, 16) and hasRandomMarker(suffix);
}

fn darwinVarFoldersBase(path: c.Str) ?c.Str {
    const prefix = "/private/var/folders/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    const s1 = std.mem.findScalar(u8, rest, '/') orelse return null;
    if (s1 == 0) return null;
    const after1 = rest[s1 + 1 ..];
    const s2 = std.mem.findScalar(u8, after1, '/') orelse return null;
    if (s2 == 0) return null;
    const after2 = after1[s2 + 1 ..];
    if (!std.mem.startsWith(u8, after2, "T/")) return null;
    return path[0 .. prefix.len + s1 + 1 + s2 + 2];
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
    if (@import("builtin").os.tag.isDarwin()) {
        if (darwinVarFoldersBase(path)) |darwin_base| {
            if (below(app, path, darwin_base)) return true;
        }
    }
    const base = app.env.get("TMPDIR") orelse return false;
    if (!std.fs.path.isAbsolute(base)) return false;
    const real = c.Dir.cwd().realPathFileAlloc(app.io, base, app.alloc) catch return false;
    if (real.len <= 1 or c.eq(real, app.env.get("HOME") orelse "")) return false;
    return below(app, path, real);
}

test "only generated temp components qualify" {
    try std.testing.expect(generated("tmp1234_ab9"));
    try std.testing.expect(generated("tmp.abcDE12345"));
    try std.testing.expect(generated("mecari-port-check.IR7Zx0PPjb"));
    try std.testing.expect(generated("dir.wIukb2"));
    try std.testing.expect(!generated("tmp"));
    try std.testing.expect(!generated("tmp.project-name"));
    try std.testing.expect(!generated("my.workspace"));
    try std.testing.expect(!generated("workspace"));
    try std.testing.expectEqualStrings(
        "/private/var/folders/s_/b_92zy6n4yb5w6s2cfxf4zrr0000gn/T",
        darwinVarFoldersBase("/private/var/folders/s_/b_92zy6n4yb5w6s2cfxf4zrr0000gn/T/mecari-port-check.IR7Zx0PPjb").?,
    );
}
