//! Never recursively remove an output tree. Only a single compiler output
//! or a matching pair with a ZCU object can pass this check.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const scratch = @import("scratch.zig");
const File = std.Io.File;
const Dir = c.Dir;

const Kind = enum { object, archive, executable, dylib, wasm };

fn identify(name: c.Str, buf: *const [68]u8) ?Kind {
    const wasm = c.eq(buf[0..8], "\x00asm\x01\x00\x00\x00");
    if (std.mem.endsWith(u8, name, ".o") and name.len > 2)
        return if (scratch.isObject(buf[0..64]) or wasm) .object else null;
    if (std.mem.endsWith(u8, name, ".a") and name.len > 2)
        return if (c.eq(buf[0..8], "!<arch>\n") and c.eq(buf[66..68], "\x60\n")) .archive else null;
    if (wasm and std.mem.endsWith(u8, name, ".wasm")) return .wasm;
    if (c.eq(buf[0..4], "\xcf\xfa\xed\xfe")) {
        const kind = std.mem.readInt(u32, buf[12..16], .little);
        if (kind == 2) return .executable;
        if (kind == 6 and std.mem.endsWith(u8, name, ".dylib")) return .dylib;
    }
    if (c.eq(buf[0..4], "\x7fELF") and (buf[4] == 1 or buf[4] == 2) and buf[6] == 1) {
        const typ = switch (buf[5]) {
            1 => std.mem.readInt(u16, buf[16..18], .little),
            2 => std.mem.readInt(u16, buf[16..18], .big),
            else => return null,
        };
        if (typ == 2 or typ == 3) return .executable;
    }
    return null;
}

const Part = struct {
    name: c.Str,
    file: File,
    stat: File.Stat,
    kind: Kind,

    fn matches(obj: Part, output: Part) bool {
        if (obj.kind != .object) return false;
        const stem = std.mem.cutSuffix(u8, obj.name, "_zcu.o") orelse return false;
        if (stem.len == 0) return false;
        switch (output.kind) {
            .object => return false,
            .executable => return c.eq(output.name, stem),
            .wasm => return c.eq(std.mem.cutSuffix(u8, output.name, ".wasm") orelse return false, stem),
            .dylib => {
                const lib = std.mem.cutSuffix(u8, output.name, ".dylib") orelse return false;
                return c.eq(std.mem.cutPrefix(u8, lib, "lib") orelse return false, stem);
            },
            .archive => {
                const lib = std.mem.cutSuffix(u8, output.name, ".a") orelse return false;
                return c.eq(lib, stem) or c.eq(std.mem.cutPrefix(u8, lib, "lib") orelse return false, stem);
            },
        }
    }
};

pub const Payload = struct {
    key: store.Key,
    dir: Dir,
    stat: File.Stat,
    parts: [2]Part = undefined,
    len: usize = 0,
    bytes: u64 = 0,

    pub fn open(app: c.App, o: Dir, key: store.Key, cutoff: i64) !Payload {
        return openChecked(app, o, key, cutoff, false);
    }

    // Managed builds on Linux may produce a single ELF executable.
    pub fn openManaged(app: c.App, o: Dir, key: store.Key) !Payload {
        return openChecked(app, o, key, std.math.maxInt(i64), true);
    }

    fn openChecked(app: c.App, o: Dir, key: store.Key, cutoff: i64, managed: bool) !Payload {
        const io = app.io;
        const dir = try o.openDir(io, &key, c.open_options);
        errdefer dir.close(io);
        if (!try store.lockFile(dir).tryLock(io, .exclusive)) return error.WouldBlock;
        var self = Payload{ .dir = dir, .key = key, .stat = try dir.stat(io) };
        errdefer self.closeParts(io);
        if (self.stat.mtime.toSeconds() > cutoff) return error.RecentObject;
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file or self.len == self.parts.len) return error.UnknownOutput;
            const file = try dir.openFile(io, entry.name, .{
                .follow_symlinks = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
            });
            errdefer file.close(io);
            const st = try file.stat(io);
            if (st.kind != .file or st.nlink != 1) return error.UnknownOutput;
            if (st.mtime.toSeconds() > cutoff) return error.RecentObject;
            var buf: [68]u8 = undefined;
            if (try file.readPositionalAll(io, &buf, 0) != buf.len) return error.UnknownOutput;
            const kind = identify(entry.name, &buf) orelse return error.UnknownOutput;
            if (kind == .dylib and !managed) return error.UnknownOutput;
            self.parts[self.len] = .{ .name = try app.alloc.dupe(u8, entry.name), .kind = kind, .stat = st, .file = file };
            self.len += 1;
            self.bytes += st.size;
        }
        switch (self.len) {
            1 => if (self.parts[0].kind != .object and self.parts[0].kind != .archive and !(managed and self.parts[0].kind == .executable)) return error.UnknownOutput,
            2 => if (!self.parts[0].matches(self.parts[1]) and !self.parts[1].matches(self.parts[0])) return error.UnknownOutput,
            else => return error.UnknownOutput,
        }
        return self;
    }

    fn closeParts(self: *const Payload, io: std.Io) void {
        for (self.parts[0..self.len]) |part| part.file.close(io);
    }

    pub fn close(self: *const Payload, io: std.Io) void {
        self.closeParts(io);
        self.dir.close(io);
    }

    pub fn check(self: *const Payload, io: std.Io, o: Dir) !void {
        if (!c.sameStat(self.stat, try o.statFile(io, &self.key, .{ .follow_symlinks = false })))
            return error.GlobalCacheChanged;
        for (self.parts[0..self.len]) |part| {
            if (!c.sameStat(part.stat, try self.dir.statFile(io, part.name, .{ .follow_symlinks = false })))
                return error.GlobalCacheChanged;
        }
    }

    // The owning manifest must already be invalidated and locked.
    pub fn remove(self: *const Payload, io: std.Io, o: Dir) !void {
        try self.check(io, o);
        for (self.parts[0..self.len]) |part| {
            if (!c.sameStat(part.stat, try self.dir.statFile(io, part.name, .{ .follow_symlinks = false })))
                return error.GlobalCacheChanged;
            try self.dir.deleteFile(io, part.name);
        }
        const current = try o.statFile(io, &self.key, .{ .follow_symlinks = false });
        if (current.kind != .directory or current.inode != self.stat.inode) return error.GlobalCacheChanged;
        try o.deleteDir(io, &self.key);
    }
};

test "archive and object names must agree with file headers" {
    var bytes: [68]u8 = @splat(0);
    @memcpy(bytes[0..8], "!<arch>\n");
    try std.testing.expect(identify("lib.a", &bytes) == null);
    @memcpy(bytes[66..68], "\x60\n");
    try std.testing.expect(identify("lib.a", &bytes) == .archive);
    try std.testing.expect(identify("lib.o", &bytes) == null);
    @memcpy(bytes[0..8], "\x00asm\x01\x00\x00\x00");
    try std.testing.expect(identify("unit.wasm", &bytes) == .wasm);
    try std.testing.expect(identify("data", &bytes) == null);
}
