//! Evidence from completed sweeps. Never infer that an existing empty
//! manifest was invalidated by GC. Only the writer can issue that receipt.
const std = @import("std");
const c = @import("common.zig");
const index = @import("index.zig");
const manifest = @import("manifest.zig");
const history = @import("history.zig");
const Payload = @import("global_payload.zig").Payload;
const Usage = @import("usage.zig").Usage;
const Hash = manifest.Hash;
const Mark = struct { identity: Hash, since: i64 };
const Marks = std.AutoHashMapUnmanaged(Hash, Mark);
pub const filename = ".zig-cache-reclaim-v1";

const Digest = std.crypto.hash.sha2.Sha256;
// Persist only content and modification identity across sweeps. Background OS
// scanners (such as macOS provenance/xattr updates) can bump ctime alone.
fn addStat(d: *Digest, st: std.Io.File.Stat) void {
    inline for (.{ st.inode, st.size, st.nlink, st.mtime.nanoseconds }) |value|
        d.update(std.mem.asBytes(&value));
}

fn finishDigest(d: *Digest) Hash {
    var bytes: [32]u8 = undefined;
    d.final(&bytes);
    return std.fmt.bytesToHex(bytes[0..16].*, .lower);
}

fn identity(st: std.Io.File.Stat) Hash {
    var digest = Digest.init(.{});
    addStat(&digest, st);
    return finishDigest(&digest);
}

pub fn fingerprint(payload: *const Payload) Hash {
    var digest = Digest.init(.{});
    addStat(&digest, payload.stat);
    // Directory enumeration order can change between observations.
    const reverse = payload.len == 2 and std.mem.lessThan(u8, payload.parts[1].name, payload.parts[0].name);
    for (0..payload.len) |i| {
        const part = payload.parts[if (reverse) 1 - i else i];
        digest.update(part.name);
        addStat(&digest, part.stat);
    }
    return finishDigest(&digest);
}

// A test retained only by its leaf run needs the same run on both
// observations. A plain orphan receipt cannot authorize invalidating a run.
pub fn testIdentity(pair: Hash, input: Hash, output: Hash, st: std.Io.File.Stat) Hash {
    var digest = Digest.init(.{});
    digest.update("test-run");
    digest.update(&pair);
    digest.update(&input);
    digest.update(&output);
    addStat(&digest, st);
    return finishDigest(&digest);
}

pub const State = struct {
    now: i64,
    old: Marks = .empty,
    observed: Marks = .empty,
    empty: Marks = .empty,
    retire: std.ArrayList(Hash) = .empty,
    dirty: bool = false,

    pub fn load(app: c.App, local: c.Dir, now: i64) !State {
        var self = State{ .now = now };
        const body = try index.read(app, local, filename) orelse return self;
        var lines = std.mem.tokenizeScalar(u8, body, '\n');
        while (lines.next()) |line| {
            var parts = std.mem.splitScalar(u8, line, ' ');
            const kind = parts.next().?;
            const map = if (c.eq(kind, "orphan")) &self.old else if (c.eq(kind, "empty")) &self.empty else return error.InvalidIndex;
            const key = parts.next() orelse return error.InvalidIndex;
            const id = parts.next() orelse return error.InvalidIndex;
            const since = try std.fmt.parseInt(i64, parts.next() orelse return error.InvalidIndex, 10);
            if (!c.isHash(key) or !c.isHash(id) or since <= 0 or parts.next() != null) return error.InvalidIndex;
            if (try map.fetchPut(app.alloc, key[0..32].*, .{ .identity = id[0..32].*, .since = since }) != null) return error.InvalidIndex;
        }
        return self;
    }

    pub fn due(self: *const State) bool {
        var marks = self.empty.valueIterator();
        while (marks.next()) |mark| {
            if (self.now - mark.since >= c.grace) return true;
        }
        return false;
    }

    pub fn observe(self: *State, app: c.App, key: Hash, id: Hash) !bool {
        if (self.old.get(key)) |prev| {
            if (c.eq(&prev.identity, &id) and prev.since <= self.now) {
                try self.observed.put(app.alloc, key, prev);
                return self.now - prev.since >= c.grace;
            }
        }
        self.dirty = true;
        try self.observed.put(app.alloc, key, .{ .identity = id, .since = self.now });
        return false;
    }

    pub fn invalidated(self: *State, app: c.App, key: Hash, st: std.Io.File.Stat) !void {
        if (st.kind != .file or st.nlink != 1 or st.size != 0) return error.SourceChanged;
        try self.empty.put(app.alloc, key, .{ .identity = identity(st), .since = self.now });
        self.dirty = true;
    }

    // Only consider receipts from earlier sweeps. Rewrites (including
    // another truncation to zero) permanently cancel the old receipt.
    pub fn prepare(self: *State, app: c.App, snap: *const manifest.Snapshot, traces: *const Usage) !void {
        var discard: std.ArrayList(Hash) = .empty;
        var it = self.empty.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const mark = entry.value_ptr.*;
            const st = snap.unfinished.get(key);
            if (st == null or !c.eq(&identity(st.?), &mark.identity)) {
                try discard.append(app.alloc, key);
                self.dirty = true;
                continue;
            }
            if (self.now - mark.since >= c.grace and !snap.live.contains(key) and !traces.seen.contains(key))
                try self.retire.append(app.alloc, key);
        }
        for (discard.items) |key| _ = self.empty.remove(key);
    }

    fn checkEmpty(self: *const State, io: std.Io, h: c.Dir, key: Hash) !void {
        const st = try h.statFile(io, &key, .{ .follow_symlinks = false });
        if (st.kind != .file or st.nlink != 1 or st.size != 0 or
            !c.eq(&identity(st), &self.empty.get(key).?.identity)) return error.SourceChanged;
    }

    pub fn prune(self: *State, app: c.App, local: c.Dir, o: c.Dir, locks: *const manifest.Locks) !usize {
        if (self.retire.items.len == 0) return 0;
        const io = app.io;
        const h = try local.openDir(io, "h", c.open_options);
        defer h.close(io);
        const opt = c.Dir.StatFileOptions{ .follow_symlinks = false };
        if (!c.sameStat(locks.h_stat.?, try h.stat(io)) or
            (try local.statFile(io, "o", opt)).inode != (try o.stat(io)).inode) return error.SourceChanged;
        for (self.retire.items) |key| try self.checkEmpty(io, h, key);
        const ready = try history.retire(app, local, o, self.retire.items, locks.apply);
        if (locks.apply) for (ready) |key| {
            try self.checkEmpty(io, h, key);
            try h.deleteFile(io, &key);
            _ = self.empty.remove(key);
            self.dirty = true;
        };
        return ready.len;
    }

    pub fn save(self: *State, app: c.App, local: c.Dir) !void {
        if (!self.dirty and self.old.count() == self.observed.count()) return;
        var body: std.ArrayList(u8) = .empty;
        inline for (.{ &self.observed, &self.empty }, .{ "orphan", "empty" }) |map, kind| {
            var it = map.iterator();
            while (it.next()) |entry| {
                const mark = entry.value_ptr.*;
                try body.print(app.alloc, "{s} {s} {s} {d}\n", .{ kind, entry.key_ptr, &mark.identity, mark.since });
                if (body.items.len + 65 > index.max_bytes) return error.IndexTooLarge;
            }
        }
        try index.write(app, local, filename, body.items);
    }
};

test "persistent receipt identity ignores ctime-only metadata refreshes" {
    var a = std.mem.zeroes(std.Io.File.Stat);
    a.kind = .file;
    a.inode = 42;
    a.nlink = 1;
    a.mtime = .fromNanoseconds(1000);
    a.ctime = .fromNanoseconds(1000);
    var b = a;
    b.ctime = .fromNanoseconds(9999);
    try std.testing.expectEqualSlices(u8, &identity(a), &identity(b));
    b.mtime = .fromNanoseconds(1001);
    try std.testing.expect(!c.eq(&identity(a), &identity(b)));
}
