//! Explicit, offline collection of rebuildable Zig IR. Shared object files
//! and packages are never candidates, even with missing or mixed manifests.
const std = @import("std");
const c = @import("common.zig");
const manifest = @import("manifest.zig");
const store = @import("store.zig");
const Dir = c.Dir;
const File = std.Io.File;
const Key = store.Key;
const Zir = std.zig.Zir;
const Header = Zir.Header;
const Data = Zir.Inst.Extended.InstData;
const legacy_version = "0.17.0-dev.1818+7051f8e73";
const Decision = enum { recent, referenced, linked, busy, unknown, other_tag, current, legacy };
const endian = @import("builtin").cpu.arch.endian();

const Options = struct {
    apply: bool = false,
    explain: bool = false,
    days: u32 = 30,

    fn parse(args: []const c.Str) !Options {
        var opts: Options = .{};
        var days_seen = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (c.eq(arg, "--apply") and !opts.apply) {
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

// Zig writes a header, a tag array, eight bytes of data per instruction,
// then string bytes and extra words. Never cast arbitrary input to an enum.
fn validHeader(h: Header, size: u64) bool {
    if (h.unused != 0 or h.stat_inode == 0 or h.stat_mtime <= 0 or h.stat_size == 0 or
        h.instructions_len == 0 or h.string_bytes_len == 0 or h.extra_len < 3) return false;
    return size == @sizeOf(Header) + @as(u64, h.instructions_len) * (1 + @sizeOf(Data)) +
        h.string_bytes_len + @as(u64, h.extra_len) * 4;
}

fn classify(app: c.App, file: File, size: u64, legacy: bool) !Decision {
    var header: Header = undefined;
    if (try file.readPositionalAll(app.io, std.mem.asBytes(&header), 0) != @sizeOf(Header) or
        !validHeader(header, size)) return .unknown;
    var tag: [1]u8 = undefined;
    if (try file.readPositionalAll(app.io, &tag, @sizeOf(Header)) != 1) return .unknown;
    if (tag[0] != @backingInt(Zir.Inst.Tag.extended)) return .other_tag;
    const count: u64 = header.instructions_len;
    const start = @sizeOf(Header) + count;
    var data: [@sizeOf(Data)]u8 = undefined;
    if (try file.readPositionalAll(app.io, &data, start) != data.len) return .unknown;
    const opcode = std.mem.readInt(u16, data[@offsetOf(Data, "opcode")..][0..2], endian);
    const operand = std.mem.readInt(u32, data[@offsetOf(Data, "operand")..][0..4], endian);
    if (opcode != @backingInt(Zir.Inst.Extended.struct_decl) or operand < 2 or operand >= header.extra_len) return .unknown;
    const strings = start + count * data.len;
    var first: [1]u8 = undefined;
    if (try file.readPositionalAll(app.io, &first, strings) != 1 or first[0] != 0) return .unknown;
    var extra: [8]u8 = undefined;
    if (try file.readPositionalAll(app.io, &extra, strings + header.string_bytes_len) != extra.len) return .unknown;
    const imports = std.mem.readInt(u32, extra[4..], endian);
    if (std.mem.readInt(u32, extra[0..4], endian) != 0 or
        (imports != 0 and (imports < 2 or imports >= header.extra_len))) return .unknown;
    // AstGen.setStruct serializes four hash words followed by source
    // coordinates. A tag match alone cannot distinguish the two layouts.
    const words = @typeInfo(Zir.Inst.StructDecl).@"struct".field_names.len;
    comptime std.debug.assert(words == 7);
    if (header.extra_len - operand < words) return .unknown;
    const coord_offset = strings + header.string_bytes_len + (@as(u64, operand) + 4) * 4;
    var coords: [12]u8 = undefined;
    if (try file.readPositionalAll(app.io, &coords, coord_offset) != coords.len) return .unknown;
    const line = std.mem.readInt(u32, coords[0..4], endian);
    const second = std.mem.readInt(u32, coords[4..8], endian);
    const third = std.mem.readInt(u32, coords[8..12], endian);
    const root = @backingInt(std.zig.Ast.Node.Index.root);
    if (line == 0 and second == 0 and third == root) return .current;
    // Before src_column, src_node followed src_line immediately. Only
    // accept an unambiguous declaration count after the root node.
    const flags = std.mem.readInt(u16, data[@offsetOf(Data, "small")..][0..2], endian);
    if (legacy and line > 0 and line <= header.stat_size and second == root and
        flags & 3 == 2 and third > 0 and third < count and third <= header.extra_len - operand - words) return .legacy;
    return .unknown;
}

const References = std.AutoHashMapUnmanaged(Key, void);

// Binary and legacy text manifests can coexist. Literal paths are an
// additional veto only. Absence of a match never establishes ownership.
fn protectPaths(refs: *References, alloc: std.mem.Allocator, bytes: c.Str) !void {
    var rest = bytes;
    while (std.mem.find(u8, rest, "z/")) |pos| {
        rest = rest[pos + 2 ..];
        if (rest.len < 32) break;
        if (c.isHash(rest[0..32])) try refs.put(alloc, rest[0..32].*, {});
    }
}

fn references(app: c.App, h: Dir) !References {
    var refs: References = .empty;
    var iter = h.iterate();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(app.alloc);
    while (try iter.next(app.io)) |entry| {
        if (entry.kind != .file) return error.InvalidGlobalLayout;
        if (c.eq(entry.name, "timestamp")) continue;
        const key = std.mem.cutSuffix(u8, entry.name, ".txt") orelse entry.name;
        if (!c.isHash(key)) return error.InvalidGlobalLayout;
        try refs.put(app.alloc, key[0..32].*, {});
        const file = try h.openFile(app.io, entry.name, .{ .follow_symlinks = false, .lock = .exclusive, .lock_nonblocking = true });
        defer file.close(app.io);
        const st = try file.stat(app.io);
        if (st.kind != .file or st.nlink != 1 or st.size > 32 * c.mib) return error.InvalidGlobalLayout;
        try buf.resize(app.alloc, @intCast(st.size));
        if (try file.readPositionalAll(app.io, buf.items, 0) != st.size) return error.GlobalCacheChanged;
        try protectPaths(&refs, app.alloc, buf.items);
    }
    return refs;
}

fn detectLegacy(app: c.App, root: Dir) !bool {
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

const Scan = struct {
    app: c.App,
    root: Dir,
    path: c.Str,
    z: Dir,
    h_stat: File.Stat,
    refs: References,
    legacy: bool,
    cutoff: i64,
    apply: bool,

    fn check(self: Scan, key: Key, before: File.Stat) !void {
        const io = self.app.io;
        const opt = Dir.StatFileOptions{ .follow_symlinks = false };
        const root = try Dir.cwd().statFile(io, self.path, opt);
        const z = try self.root.statFile(io, "z", opt);
        if (root.kind != .directory or root.inode != (try self.root.stat(io)).inode or
            z.kind != .directory or z.inode != (try self.z.stat(io)).inode or
            !c.sameStat(self.h_stat, try self.root.statFile(io, "h", opt)) or
            !c.sameStat(before, try self.z.statFile(io, &key, opt))) return error.GlobalCacheChanged;
    }

    fn process(self: Scan, key: Key, st: File.Stat) !Decision {
        const io = self.app.io;
        if (st.kind != .file or st.nlink != 1) return .linked;
        if (st.mtime.toSeconds() > self.cutoff) return .recent;
        if (self.refs.contains(key)) return .referenced;
        const file = self.z.openFile(io, &key, .{
            .follow_symlinks = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => return .busy,
            else => return err,
        };
        defer file.close(io);
        if (!c.sameStat(st, try file.stat(io))) return error.GlobalCacheChanged;
        const result = try classify(self.app, file, st.size, self.legacy);
        if (result != .current and result != .legacy) return result;
        try self.check(key, st);
        if (self.apply) try self.z.deleteFile(io, &key);
        return result;
    }
};

fn less(_: void, a: Key, b: Key) bool {
    return std.mem.lessThan(u8, &a, &b);
}

pub fn run(app: c.App, args: []const c.Str) !void {
    const opts = try Options.parse(args);
    const path = try std.zig.resolveGlobalCacheDir(app.alloc, app.env);
    if (!safePath(path)) return error.InvalidGlobalCachePath;
    const io = app.io;
    const root = Dir.cwd().openDir(io, path, c.open_options) catch |err| switch (err) {
        error.FileNotFound => return app.print("Global cache does not exist: {s}\n", .{path}),
        else => return err,
    };
    defer root.close(io);
    const canonical = try Dir.cwd().realPathFileAlloc(io, path, app.alloc);
    if (!c.eq(canonical, path)) return error.InvalidGlobalCachePath;
    if (!manifest.supported(try app.version())) return error.UnsupportedGlobalGc;
    try app.print("Zig global cache: {s}\nOnly z/ IR files unchanged for at least {d} days. Packages and shared outputs protected.\n", .{ path, opts.days });
    const z = root.openDir(io, "z", c.open_options) catch |err| switch (err) {
        error.FileNotFound => return app.print("No z/ compiler cache.\n", .{}),
        else => return err,
    };
    defer z.close(io);
    if (!try store.lockFile(z).tryLock(io, .exclusive)) return error.CollectorBusy;
    const legacy = try detectLegacy(app, root);
    const h = try root.openDir(io, "h", c.open_options);
    defer h.close(io);
    const h_stat = try h.stat(io);
    const refs = references(app, h) catch |err| switch (err) {
        error.WouldBlock => return error.GlobalCacheBusy,
        else => return err,
    };
    const scan = Scan{
        .app = app,
        .root = root,
        .path = path,
        .z = z,
        .h_stat = h_stat,
        .refs = refs,
        .legacy = legacy,
        .cutoff = app.now() - @as(i64, opts.days) * c.day,
        .apply = opts.apply,
    };

    // Enumerate first so that removals cannot disturb the directory cursor.
    var keys: std.ArrayList(Key) = .empty;
    var counts = std.EnumArray(Decision, usize).initFill(0);
    var iter = z.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !c.isHash(entry.name)) {
            counts.getPtr(.unknown).* += 1;
            continue;
        }
        try keys.append(app.alloc, entry.name[0..32].*);
    }
    std.mem.sort(Key, keys.items, {}, less);
    var bytes: u64 = 0;
    for (keys.items) |key| {
        const st = try z.statFile(io, &key, .{ .follow_symlinks = false });
        const decision = try scan.process(key, st);
        counts.getPtr(decision).* += 1;
        const eligible = decision == .current or decision == .legacy;
        if (eligible) bytes += st.size;
        if (opts.explain and decision != .recent) {
            const action = if (!eligible) "Keep" else if (opts.apply) "Removed" else "Would remove";
            try app.print("{s} z/{s}  {d} bytes  {s}\n", .{ action, &key, st.size, @tagName(decision) });
        }
    }
    try app.print("Kept: {d} recent, {d} referenced, {d} linked, {d} busy, {d} with other root tags, {d} unrecognized.\n", .{
        counts.get(.recent), counts.get(.referenced), counts.get(.linked), counts.get(.busy), counts.get(.other_tag), counts.get(.unknown),
    });
    try app.print("{s}: {d} ZIR files, {d:.2} MiB ({d} bytes).\n", .{
        if (opts.apply) "Removed" else "Preview", counts.get(.current) + counts.get(.legacy), c.sizeMiB(bytes), bytes,
    });
    if (counts.get(.legacy) > 0)
        try app.print("Includes {d} matching the " ++ legacy_version ++ " layout.\n", .{counts.get(.legacy)});
    if (!opts.apply) try app.print("Stop all Zig builds and editors before using global gc --apply. Files can be regenerated.\n", .{});
}

test "global cache collection requires a separate absolute cache path" {
    try std.testing.expect(safePath("/home/test/.cache/zig"));
    for ([_]c.Str{ ".", "/", "../cache", "/home/test/.zig-cache", "/cache/p/source", "/a/zig-pkg/lib", "/a/../b" }) |path|
        try std.testing.expect(!safePath(path));
}

test "global references are recognized in both binary and text records" {
    const alloc = std.testing.allocator;
    var refs: References = .empty;
    defer refs.deinit(alloc);
    try protectPaths(&refs, alloc, "\x00z/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\x00/data/z/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\nz/bad");
    try std.testing.expectEqual(2, refs.count());
    try std.testing.expect(refs.contains(@splat('b')));
}
