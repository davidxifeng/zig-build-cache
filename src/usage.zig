//! Optional 24-hour trace statistics. Managed GC never reads these samples.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const index = @import("index.zig");
const trace = @import("trace.zig");
const Hash = @import("manifest.zig").Hash;
pub const filename = ".zig-cache-usage-v1";

const Sample = struct {
    checkout: Hash,
    bytes: u64,
    keys: []const Hash,
};

const Usage = struct {
    peak: u64 = 0,
    checkouts: std.AutoHashMapUnmanaged(Hash, void) = .empty,
    seen: std.AutoHashMapUnmanaged(Hash, void) = .empty,

    fn add(self: *Usage, a: std.mem.Allocator, sample: Sample) !void {
        self.peak = @max(self.peak, sample.bytes);
        try self.checkouts.put(a, sample.checkout, {});
        for (sample.keys) |key| try self.seen.put(a, key, {});
    }

    fn summary(self: *const Usage) Summary {
        return .{ .objects = self.seen.count(), .checkouts = self.checkouts.count(), .peak = self.peak };
    }
};

pub const Summary = struct {
    objects: u32,
    checkouts: u32,
    peak: u64,

    pub fn report(self: Summary, app: c.App) !void {
        if (self.peak == 0) return;
        try app.print("  Trace (24h): {d} object{s}, {d} checkout{s}, peak {d:.2} MiB\n", .{
            self.objects,         if (self.objects == 1) "" else "s", self.checkouts, if (self.checkouts == 1) "" else "s",
            c.sizeMiB(self.peak),
        });
    }
};

pub fn summarize(app: c.App, local: c.Dir, now: i64) !Summary {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var scratch = app;
    scratch.alloc = arena.allocator();
    return (try load(scratch, local, now)).summary();
}

fn parse(line: c.Str, now: i64) !?Sample {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const time = try std.fmt.parseInt(i64, parts.next() orelse return error.InvalidUsage, 10);
    const checkout = parts.next() orelse return error.InvalidUsage;
    const bytes = try std.fmt.parseUnsigned(u64, parts.next() orelse return error.InvalidUsage, 10);
    const keys = parts.rest();
    if (time <= 0 or time > now +| c.day or !c.isHash(checkout) or bytes == 0 or keys.len == 0 or keys.len % 32 != 0) return error.InvalidUsage;
    const clamped = @min(time, now);
    if (now - clamped >= c.day) return null;
    const hashes = std.mem.bytesAsSlice(Hash, keys);
    for (hashes) |*key| if (!c.isHash(key)) return error.InvalidUsage;
    return .{ .checkout = checkout[0..32].*, .bytes = bytes, .keys = hashes };
}

fn read(app: c.App, local: c.Dir) !c.Str {
    return (index.read(app, local, filename) catch return error.InvalidUsage) orelse "";
}

fn load(app: c.App, local: c.Dir, now: i64) !Usage {
    var result: Usage = .{};
    var lines = std.mem.tokenizeScalar(u8, try read(app, local), '\n');
    while (lines.next()) |line| {
        if (try parse(line, now)) |sample| try result.add(app.alloc, sample);
    }
    return result;
}

fn less(_: void, a: Hash, b: Hash) bool {
    return std.mem.lessThan(u8, &a, &b);
}

pub fn record(app: c.App, lease: c.Dir, checkout: Hash, outputs: *const trace.Outputs) !void {
    if (outputs.count() == 0) return app.print("Trace: no local object directories reported\n", .{});
    const local = try lease.openDir(app.io, "local", c.open_options);
    defer local.close(app.io);
    // Serialize only usage writers. Each still holds the shared build lease.
    try store.lockFile(local).lock(app.io, .exclusive);
    const o = try local.openDir(app.io, "o", c.open_options);
    defer o.close(app.io);
    const keys = try app.alloc.alloc(Hash, outputs.count());
    var iter = outputs.keyIterator();
    var bytes: u64 = 0;
    for (keys) |*key| {
        key.* = iter.next().?.*;
        const dir = try o.openDir(app.io, key, c.open_options);
        defer dir.close(app.io);
        bytes += try app.size(dir);
    }
    if (bytes == 0) return app.print("Trace: no measurable outputs\n", .{});
    std.mem.sort(Hash, keys, {}, less);
    const now = app.now();
    var body: std.ArrayList(u8) = .empty;
    try body.print(app.alloc, "{d} {s} {d} {s}\n", .{ now, &checkout, bytes, std.mem.sliceAsBytes(keys) });
    var lines = std.mem.tokenizeScalar(u8, try read(app, local), '\n');
    while (lines.next()) |line| {
        const old = try parse(line, now) orelse continue;
        if (old.bytes == bytes and c.eq(&checkout, &old.checkout) and
            c.eq(std.mem.sliceAsBytes(old.keys), std.mem.sliceAsBytes(keys))) continue;
        try body.appendSlice(app.alloc, line);
        try body.append(app.alloc, '\n');
    }
    try index.write(app, local, filename, body.items);
    try app.print("Trace: {d} local object director{s}, {d} bytes\n", .{ keys.len, if (keys.len == 1) "y" else "ies", bytes });
    for (keys) |*key| try app.print("  o/{s}\n", .{key});
}

test "count unique objects and checkouts over the last 24h" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const second = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    var usage: Usage = .{};
    try usage.add(a, (try parse("9 " ++ first ++ " 10 " ++ first, 10)).?);
    try usage.add(a, (try parse("8 " ++ first ++ " 30 " ++ second, 10)).?);
    try usage.add(a, (try parse("7 " ++ second ++ " 5 " ++ second, 10)).?);
    try std.testing.expectEqual(Summary{ .objects = 2, .checkouts = 2, .peak = 30 }, usage.summary());
    try std.testing.expect(try parse("1 " ++ first ++ " 100 " ++ second, c.day + 1) == null);
    try std.testing.expectError(error.InvalidUsage, parse("9 " ++ first ++ " 10 short", 10));
}
