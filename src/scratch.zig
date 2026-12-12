//! Only recognize the observed Zig tmp/<16 hex>/<name>_zcu.o layout.
//! Adoption preserves these files. Managed GC can remove an old, unreferenced
//! object by name, but must never recursively delete a scratch directory.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const Dir = c.Dir;
const File = std.Io.File;
pub const Key = [16]u8;

pub fn isKey(name: c.Str) bool {
    if (name.len != 16) return false;
    for (name) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn isObject(header: *const [64]u8) bool {
    // Little-endian Mach-O 64 MH_OBJECT or ELF 32/64 ET_REL.
    if (c.eq(header[0..4], "\xcf\xfa\xed\xfe"))
        return std.mem.readInt(u32, header[12..16], .little) == 1;
    if (!c.eq(header[0..4], "\x7fELF") or (header[4] != 1 and header[4] != 2) or header[6] != 1) return false;
    return switch (header[5]) {
        1 => std.mem.readInt(u16, header[16..18], .little) == 1,
        2 => std.mem.readInt(u16, header[16..18], .big) == 1,
        else => false,
    };
}

fn same(a: File.Stat, b: File.Stat) bool {
    return a.kind == b.kind and a.inode == b.inode and a.size == b.size and a.nlink == b.nlink and
        a.ctime.nanoseconds == b.ctime.nanoseconds and a.mtime.nanoseconds == b.mtime.nanoseconds;
}

pub fn openTmp(app: c.App, cache: Dir) !?Dir {
    const tmp = cache.openDir(app.io, "tmp", c.open_options) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer tmp.close(app.io);
    if (!try store.lockFile(tmp).tryLock(app.io, .exclusive)) return error.CacheBusy;
    return tmp;
}

pub const Item = struct {
    key: Key,
    dir: Dir,
    dir_stat: File.Stat,
    name: c.Str,
    file: File,
    stat: File.Stat,

    pub fn open(app: c.App, tmp: Dir, key: Key) !Item {
        const dir = try tmp.openDir(app.io, &key, c.open_options);
        errdefer dir.close(app.io);
        if (!try store.lockFile(dir).tryLock(app.io, .exclusive)) return error.CacheBusy;
        const dir_stat = try dir.stat(app.io);
        var iter = dir.iterate();
        const first = try iter.next(app.io) orelse return error.NonemptyScratch;
        const suffix = "_zcu.o";
        if (first.kind != .file or first.name.len <= suffix.len or !std.mem.endsWith(u8, first.name, suffix))
            return error.NonemptyScratch;
        const name = try app.alloc.dupe(u8, first.name);
        if (try iter.next(app.io) != null) return error.NonemptyScratch;
        const file = try dir.openFile(app.io, name, .{ .follow_symlinks = false, .lock = .exclusive, .lock_nonblocking = true });
        errdefer file.close(app.io);
        const stat = try file.stat(app.io);
        if (stat.kind != .file or stat.nlink != 1) return error.NonemptyScratch;
        var header: [64]u8 = undefined;
        if (try file.readPositionalAll(app.io, &header, 0) != header.len or !isObject(&header)) return error.NonemptyScratch;
        return .{ .key = key, .dir = dir, .dir_stat = dir_stat, .name = name, .file = file, .stat = stat };
    }

    pub fn close(self: Item, app: c.App) void {
        self.file.close(app.io);
        self.dir.close(app.io);
    }

    pub fn age(self: Item, now: i64) i64 {
        return now - @max(self.dir_stat.mtime.toSeconds(), self.stat.mtime.toSeconds());
    }

    pub fn check(self: Item, app: c.App, tmp: Dir) !void {
        if (!same(self.dir_stat, try tmp.statFile(app.io, &self.key, .{ .follow_symlinks = false })) or
            !same(self.stat, try self.dir.statFile(app.io, self.name, .{ .follow_symlinks = false })))
            return error.SourceChanged;
    }

    pub fn remove(self: Item, app: c.App, tmp: Dir) !void {
        try self.check(app, tmp);
        try self.dir.deleteFile(app.io, self.name);
        // A concurrent addition must survive even if a native tool ignores locks.
        tmp.deleteDir(app.io, &self.key) catch |err| if (err != error.DirNotEmpty) return err;
    }
};

// Hold locks across validation and the final no-replace move.
pub const Inventory = struct {
    tmp: ?Dir = null,
    items: std.ArrayList(Item) = .empty,
    bytes: u64 = 0,

    pub fn collect(self: *Inventory, app: c.App, cache: Dir) !void {
        self.tmp = try openTmp(app, cache);
        const tmp = self.tmp orelse return;
        const now = app.now();
        var iter = tmp.iterate();
        while (try iter.next(app.io)) |entry| {
            if (entry.kind != .directory or !isKey(entry.name)) return error.NonemptyScratch;
            try self.items.ensureUnusedCapacity(app.alloc, 1);
            const item = try Item.open(app, tmp, entry.name[0..16].*);
            self.items.appendAssumeCapacity(item);
            if (item.age(now) < c.hour) return error.RecentScratch;
            self.bytes += item.stat.size;
        }
    }

    pub fn check(self: *const Inventory, app: c.App) !void {
        for (self.items.items) |item| try item.check(app, self.tmp.?);
    }

    pub fn release(self: *Inventory, app: c.App) void {
        for (self.items.items) |item| item.close(app);
        self.items.deinit(app.alloc);
        if (self.tmp) |tmp| tmp.close(app.io);
    }
};

test "scratch paths and object headers are narrowly recognized" {
    try std.testing.expect(isKey("0123456789abcdef"));
    try std.testing.expect(!isKey("0123456789abcdeF"));
    try std.testing.expect(!isKey("0123456789abcdef0"));
    var header: [64]u8 = @splat(0);
    @memcpy(header[0..4], "\xcf\xfa\xed\xfe");
    header[12] = 1;
    try std.testing.expect(isObject(&header));
    header[12] = 2;
    try std.testing.expect(!isObject(&header));
    @memcpy(header[0..7], "\x7fELF\x02\x01\x01");
    header[16] = 1;
    try std.testing.expect(isObject(&header));
    header[16] = 3;
    try std.testing.expect(!isObject(&header));
}
