//! A successful, quiescent build can advance an input's output history.
//! GC only reads the resulting evidence. Observing an orphan is insufficient.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const manifest = @import("manifest.zig");
const Hash = manifest.Hash;
const Allocator = std.mem.Allocator;
const filename = ".zig-cache-history-v1";
const max_bytes = 16 * c.mib;

const Version = struct {
    output: Hash,
    replaced: i64 = 0,
};

const Versions = std.ArrayList(Version);
const Tasks = std.AutoHashMapUnmanaged(Hash, Versions);

pub const Proof = struct {
    input: Hash,
    generation: usize,
    replaced: i64,
};
pub const Proofs = std.AutoHashMapUnmanaged(Hash, Proof);

fn checksum(bytes: c.Str) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn decode(a: Allocator, bytes: c.Str) !Tasks {
    if (bytes.len < 65 or bytes[64] != '\n' or !c.eq(&checksum(bytes[65..]), bytes[0..64]))
        return error.InvalidHistory;
    var tasks: Tasks = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes[65..], '\n');
    while (lines.next()) |line| {
        if (line.len < 67 or line[32] != ' ' or line[65] != ' ' or
            !c.isHash(line[0..32]) or !c.isHash(line[33..65])) return error.InvalidHistory;
        const time = std.fmt.parseInt(i64, line[66..], 10) catch return error.InvalidHistory;
        const task = try tasks.getOrPut(a, line[0..32].*);
        if (!task.found_existing) task.value_ptr.* = .empty;
        // The first row per task is current. All other rows have a replacement time.
        if (task.found_existing) {
            if (time <= 0) return error.InvalidHistory;
        } else if (time != 0) return error.InvalidHistory;
        try task.value_ptr.append(a, .{ .output = line[33..65].*, .replaced = time });
    }
    return tasks;
}

fn load(app: c.App, local: c.Dir) !Tasks {
    const st = local.statFile(app.io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .empty,
        else => return err,
    };
    if (st.kind != .file or st.nlink != 1 or st.size > max_bytes) return error.InvalidHistory;
    const file = try local.openFile(app.io, filename, .{ .follow_symlinks = false });
    defer file.close(app.io);
    const bytes = try app.alloc.alloc(u8, @intCast(st.size));
    if (try file.readPositionalAll(app.io, bytes, 0) != bytes.len) return error.InvalidHistory;
    return decode(app.alloc, bytes);
}

fn save(app: c.App, local: c.Dir, tasks: *const Tasks) !void {
    var body: std.ArrayList(u8) = .empty;
    var iter = tasks.iterator();
    while (iter.next()) |task| {
        for (task.value_ptr.items) |item| {
            try body.print(app.alloc, "{s} {s} {d}\n", .{ task.key_ptr, &item.output, item.replaced });
            if (body.items.len + 65 > max_bytes) return error.HistoryTooLarge;
        }
    }
    var file = try local.createFileAtomic(app.io, filename, .{ .replace = true });
    defer file.deinit(app.io);
    try file.file.writeStreamingAll(app.io, &checksum(body.items));
    try file.file.writeStreamingAll(app.io, "\n");
    try file.file.writeStreamingAll(app.io, body.items);
    try file.replace(app.io);
}

fn advance(a: Allocator, versions: *Versions, output: Hash, now: i64) !bool {
    if (versions.items.len > 0) {
        if (c.eq(&versions.items[0].output, &output)) return false;
        // Reverting to a previous revision promotes it, without duplicates.
        for (versions.items, 0..) |v, i| {
            if (c.eq(&v.output, &output)) {
                _ = versions.orderedRemove(i);
                break;
            }
        }
        versions.items[0].replaced = now;
    }
    try versions.insert(a, 0, .{ .output = output });
    return true;
}

fn exists(app: c.App, dir: c.Dir, hash: Hash) !bool {
    const st = dir.statFile(app.io, &hash, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return st.kind == .directory;
}

pub fn record(app: c.App, lease: c.Dir) !void {
    // A concurrent build may still be changing the manifests. Only the last
    // builder to finish needs to snapshot the settled cache.
    const lock = store.lockFile(lease);
    lock.unlock(app.io);
    if (!try lock.tryLock(app.io, .exclusive)) return;
    const local = try lease.openDir(app.io, "local", c.open_options);
    defer local.close(app.io);
    const o = try local.openDir(app.io, "o", c.open_options);
    defer o.close(app.io);
    var snapshot = try manifest.Snapshot.read(app, local);
    var tasks = try load(app, local);
    var changed = false;
    const now = app.now();
    var iter = snapshot.outputs.iterator();
    while (iter.next()) |mapping| {
        const output = mapping.value_ptr.*;
        if (!try exists(app, o, output)) continue;
        const task = try tasks.getOrPut(app.alloc, mapping.key_ptr.*);
        if (!task.found_existing) task.value_ptr.* = .empty;
        if (try advance(app.alloc, task.value_ptr, output, now)) changed = true;
        // Drop metadata for already collected directories on the next build.
        const versions = task.value_ptr;
        var kept: usize = 1;
        for (versions.items[1..]) |v| {
            if (!try exists(app, o, v.output)) {
                changed = true;
                continue;
            }
            versions.items[kept] = v;
            kept += 1;
        }
        versions.shrinkRetainingCapacity(kept);
    }
    if (changed) try save(app, local, &tasks);
}

pub fn proofs(app: c.App, local: c.Dir, o: c.Dir, snapshot: *const manifest.Snapshot) !Proofs {
    var tasks = try load(app, local);
    var result: Proofs = .empty;
    var iter = tasks.iterator();
    while (iter.next()) |task| {
        const input = task.key_ptr.*;
        const versions = task.value_ptr.items;
        const current = snapshot.outputs.get(input) orelse return error.MissingManifest;
        if (!c.eq(&versions[0].output, &current) or !try exists(app, o, current)) return error.HistoryOutOfDate;
        for (versions[1..], 2..) |v, rank| {
            const proof = try result.getOrPut(app.alloc, v.output);
            // Shared outputs get the strongest retention of all their users.
            if (!proof.found_existing) {
                proof.value_ptr.* = .{ .input = input, .generation = rank, .replaced = v.replaced };
            } else {
                if (rank < proof.value_ptr.generation) {
                    proof.value_ptr.input = input;
                    proof.value_ptr.generation = rank;
                }
                proof.value_ptr.replaced = @max(proof.value_ptr.replaced, v.replaced);
            }
        }
    }
    return result;
}

test "hits do not advance a generation and a revert promotes the old output" {
    const a = std.testing.allocator;
    var versions: Versions = .empty;
    defer versions.deinit(a);
    try std.testing.expect(try advance(a, &versions, @splat('a'), 1));
    try std.testing.expect(!try advance(a, &versions, @splat('a'), 2));
    _ = try advance(a, &versions, @splat('b'), 3);
    _ = try advance(a, &versions, @splat('a'), 4);
    try std.testing.expectEqual(2, versions.items.len);
    try std.testing.expectEqual('a', versions.items[0].output[0]);
    try std.testing.expectEqual(4, versions.items[1].replaced);
}

test "truncation and corrupt history cannot authorize deletion" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidHistory, decode(a, "partial"));
    try std.testing.expectError(error.InvalidHistory, decode(a, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\nbad"));
}
