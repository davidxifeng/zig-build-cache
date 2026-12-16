//! A successful, quiescent build advances an input's output history.
//! Under an exclusive project lock, GC can sync settled outputs and retire vanished tasks.
const std = @import("std");
const c = @import("common.zig");
const store = @import("store.zig");
const manifest = @import("manifest.zig");
const Hash = manifest.Hash;
const Usage = @import("usage.zig").Usage;
const Allocator = std.mem.Allocator;
pub const filename = ".zig-cache-history-v1";
const index = @import("index.zig");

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
    shared: bool = false,
};
pub const Proofs = struct {
    repaired: usize = 0,
    synced: usize = 0,
    current: std.AutoHashMapUnmanaged(Hash, void) = .empty,
    has_previous: std.AutoHashMapUnmanaged(Hash, void) = .empty,
    replaced: std.AutoHashMapUnmanaged(Hash, Proof) = .empty,
    protected: std.AutoHashMapUnmanaged(Hash, Hash) = .empty,
};

fn decode(a: Allocator, bytes: c.Str) !Tasks {
    var tasks: Tasks = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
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
    const bytes = (index.read(app, local, filename) catch return error.InvalidHistory) orelse return .empty;
    return decode(app.alloc, bytes);
}

fn save(app: c.App, local: c.Dir, tasks: *const Tasks) !void {
    var body: std.ArrayList(u8) = .empty;
    var iter = tasks.iterator();
    while (iter.next()) |task| {
        for (task.value_ptr.items) |item| {
            try body.print(app.alloc, "{s} {s} {d}\n", .{ task.key_ptr, &item.output, item.replaced });
            if (body.items.len + 65 > index.max_bytes) return error.HistoryTooLarge;
        }
    }
    try index.write(app, local, filename, body.items);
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
    if (!try lock.tryLock(app.io, .exclusive)) return;
    const local = try lease.openDir(app.io, "local", c.open_options);
    defer local.close(app.io);
    const o = try local.openDir(app.io, "o", c.open_options);
    defer o.close(app.io);
    var locks: manifest.Locks = .{};
    defer locks.release(app);
    var snapshot = try manifest.Snapshot.read(app, local, &locks);
    var tasks = try load(app, local);
    var changed = false;
    const now = app.now();
    // Only finalized tasks can advance. Preserve every row for unfinished
    // inputs until Zig writes a valid replacement.
    var iter = snapshot.outputs.iterator();
    while (iter.next()) |mapping| {
        const input = mapping.key_ptr.*;
        const output = mapping.value_ptr.*;
        if (!try exists(app, o, output)) {
            if (tasks.get(input)) |versions| {
                if (c.eq(&versions.items[0].output, &output) and try absent(app, o, input)) {
                    var all_absent = true;
                    for (versions.items) |v| {
                        if (!try absent(app, o, v.output)) {
                            all_absent = false;
                            break;
                        }
                    }
                    if (all_absent) {
                        _ = tasks.remove(input);
                        changed = true;
                    }
                }
            }
            continue;
        }
        const task = try tasks.getOrPut(app.alloc, input);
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

// A partial cache reset can remove h/ and o/ while leaving our history.
// Only forget completely vanished tasks. A missing manifest with even one
// possible survivor is still an error and blocks the entire object pass.
fn gone(app: c.App, o: c.Dir, key: Hash, snapshot: *const manifest.Snapshot, traces: *const Usage, result: *const Proofs) !bool {
    return !snapshot.live.contains(key) and !result.protected.contains(key) and
        !traces.seen.contains(key) and try absent(app, o, key);
}

pub fn proofs(app: c.App, entry_dir: c.Dir, local: c.Dir, o: c.Dir, snapshot: *const manifest.Snapshot, traces: *const Usage, now: i64, apply: bool) !Proofs {
    var tasks = try load(app, local);
    var result: Proofs = .{};
    var missing: std.ArrayList(Hash) = .empty;
    var vanished_outputs: std.ArrayList(Hash) = .empty;
    var dirty = false;
    // Some steps use the input key directly. An unfinished task may also
    // share any historical output with a task that has a valid replacement.
    // Keep these vetoes separate from proofs so iteration order is irrelevant.
    var unfinished = snapshot.unfinished.keyIterator();
    while (unfinished.next()) |input| {
        try result.protected.put(app.alloc, input.*, input.*);
        if (tasks.get(input.*)) |versions| {
            for (versions.items) |v| try result.protected.put(app.alloc, v.output, input.*);
        }
    }
    // An adopted cache has no managed history until its first successful
    // build. Its imported manifests alone cannot establish that baseline.
    if (tasks.count() == 0) {
        if (entry_dir.statFile(app.io, store.origin, .{ .follow_symlinks = false })) |_| {
            return result;
        } else |err| if (err != error.FileNotFound) return err;
    }
    var iter = tasks.iterator();
    while (iter.next()) |task| {
        const input = task.key_ptr.*;
        const versions = task.value_ptr;
        if (snapshot.unfinished.contains(input)) continue;
        const current = snapshot.outputs.get(input) orelse {
            try missing.append(app.alloc, input);
            continue;
        };
        if (try exists(app, o, current)) {
            if (!c.eq(&versions.items[0].output, &current)) {
                _ = try advance(app.alloc, versions, current, now);
                var kept: usize = 1;
                for (versions.items[1..]) |v| {
                    if (!try exists(app, o, v.output)) continue;
                    versions.items[kept] = v;
                    kept += 1;
                }
                versions.shrinkRetainingCapacity(kept);
                dirty = true;
                result.synced += 1;
            }
        } else {
            var all_gone = try absent(app, o, input) and !result.protected.contains(input) and !traces.seen.contains(input);
            if (all_gone) {
                for (versions.items) |v| {
                    if (!try absent(app, o, v.output) or result.protected.contains(v.output) or traces.seen.contains(v.output)) {
                        all_gone = false;
                        break;
                    }
                }
            }
            if (all_gone) {
                try vanished_outputs.append(app.alloc, input);
                continue;
            }
            if (!c.eq(&versions.items[0].output, &current)) return error.HistoryOutOfDate;
            for (versions.items) |v| try result.protected.put(app.alloc, v.output, input);
            continue;
        }
        try result.current.put(app.alloc, input, {});
        for (versions.items[1..], 2..) |v, rank| {
            if (try exists(app, o, v.output)) try result.has_previous.put(app.alloc, input, {});
            const proof = try result.replaced.getOrPut(app.alloc, v.output);
            // Shared outputs get the strongest retention of all their users.
            if (!proof.found_existing) {
                proof.value_ptr.* = .{ .input = input, .generation = rank, .replaced = v.replaced };
            } else {
                proof.value_ptr.shared = true;
                if (rank < proof.value_ptr.generation) {
                    proof.value_ptr.input = input;
                    proof.value_ptr.generation = rank;
                }
                proof.value_ptr.replaced = @max(proof.value_ptr.replaced, v.replaced);
            }
        }
    }
    if (missing.items.len != 0) {
        const h = try local.openDir(app.io, "h", c.open_options);
        defer h.close(app.io);
        for (missing.items) |key| {
            if (!try absent(app, h, key) or !try gone(app, o, key, snapshot, traces, &result)) return error.MissingManifest;
            for (tasks.get(key).?.items) |v| {
                if (!try gone(app, o, v.output, snapshot, traces, &result)) return error.MissingManifest;
            }
            _ = tasks.remove(key);
        }
    }
    // A build may finish a brand-new compiler task before a later step
    // fails or another builder prevents recording. Seed its current output
    // exactly as record() would. A first observation proves no replacement.
    var finalized = snapshot.outputs.iterator();
    while (finalized.next()) |mapping| {
        const input = mapping.key_ptr.*;
        const output = mapping.value_ptr.*;
        if (tasks.contains(input) or !try exists(app, o, output)) continue;
        var versions: Versions = .empty;
        _ = try advance(app.alloc, &versions, output, now);
        try tasks.put(app.alloc, input, versions);
        try result.current.put(app.alloc, input, {});
        result.synced += 1;
        dirty = true;
    }
    for (vanished_outputs.items) |key| _ = tasks.remove(key);
    result.repaired = missing.items.len + vanished_outputs.items.len;
    // The caller holds the exclusive project lock. Commit only after
    // validating all tasks and never write during stats or a preview.
    if (apply and (dirty or result.repaired != 0)) try save(app, local, &tasks);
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

// A GC-invalidated task may be forgotten only after all of its outputs
// are gone. Commit history first so a crash cannot create MissingManifest.
pub fn retire(app: c.App, local: c.Dir, o: c.Dir, keys: []Hash, apply: bool) ![]Hash {
    var tasks = try load(app, local);
    var changed = false;
    var count: usize = 0;
    next: for (keys) |key| {
        if (!try absent(app, o, key)) continue;
        if (tasks.get(key)) |versions| {
            for (versions.items) |v| {
                if (!try absent(app, o, v.output)) continue :next;
            }
            _ = tasks.remove(key);
            changed = true;
        }
        keys[count] = key;
        count += 1;
    }
    if (apply and changed) try save(app, local, &tasks);
    return keys[0..count];
}

fn absent(app: c.App, o: c.Dir, key: Hash) !bool {
    _ = o.statFile(app.io, &key, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    return false;
}
