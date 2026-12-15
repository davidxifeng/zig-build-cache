//! A single-input, single-output macOS strip step preserves the linked
//! executable's architecture and LC_UUID. Never infer a chain by name alone.
const std = @import("std");
const c = @import("common.zig");
const Payload = @import("global_payload.zig").Payload;
const store = @import("store.zig");
const Identity = struct {
    cpu: [8]u8,
    uuid: [16]u8,
    install_name: ?store.Key = null,
    platform: ?u32 = null,

    // A new link has a new UUID. Compare it only within one strip chain.
    // Retention across tasks also distinguishes CPU subtype, platform and install ID.
    fn family(self: Identity, app: c.App, name: c.Str) !store.Key {
        return store.keyFor(try std.fmt.allocPrint(app.alloc, "{s}{d}:{s}{s}", .{
            &self.cpu, self.platform orelse 0, &(self.install_name orelse @as(store.Key, @splat(0))), name,
        }));
    }
};

fn macho(io: std.Io, file: std.Io.File, library: ?c.Str) !?Identity {
    var header: [32]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != header.len or
        !c.eq(header[0..4], "\xcf\xfa\xed\xfe") or std.mem.readInt(u32, header[12..16], .little) != @as(u32, if (library == null) 2 else 6)) return null;
    const count = std.mem.readInt(u32, header[16..20], .little);
    const size = std.mem.readInt(u32, header[20..24], .little);
    var buf: [32768]u8 = undefined;
    if (size > buf.len or count > size / 8 or try file.readPositionalAll(io, buf[0..size], header.len) != size) return null;
    var commands = buf[0..size];
    var uuid: ?[16]u8 = null;
    var install: ?store.Key = null;
    var platform: ?u32 = null;
    for (0..count) |_| {
        if (commands.len < 8) return null;
        const kind = std.mem.readInt(u32, commands[0..4], .little);
        const len = std.mem.readInt(u32, commands[4..8], .little);
        if (len < 8 or len % 8 != 0 or len > commands.len) return null;
        if (kind == @backingInt(std.macho.LC.UUID)) {
            if (uuid != null or len != 24 or std.mem.allEqual(u8, commands[8..24], 0)) return null;
            uuid = commands[8..24].*;
        } else if (kind == @backingInt(std.macho.LC.BUILD_VERSION)) {
            if (len < 24 or platform != null) return null;
            platform = std.mem.readInt(u32, commands[8..12], .little);
        } else if (kind == @backingInt(std.macho.LC.ID_DYLIB)) {
            const name = library orelse return null;
            if (len < 24 or install != null) return null;
            const offset = std.mem.readInt(u32, commands[8..12], .little);
            if (offset < 24 or offset >= len) return null;
            const bytes = commands[offset..len];
            const end = std.mem.findScalar(u8, bytes, 0) orelse return null;
            if (!c.eq(std.fs.path.basename(bytes[0..end]), name)) return null;
            install = store.keyFor(bytes[0..end]);
        }
        commands = commands[len..];
    }
    if (commands.len != 0 or (library != null and install == null)) return null;
    return .{ .cpu = header[4..12].*, .uuid = uuid orelse return null, .install_name = install, .platform = platform };
}

pub fn stripped(app: c.App, parent: *const Payload, child: *const Payload) !?store.Key {
    if (parent.len != 2 or child.len != 1 or child.parts[0].kind != .executable) return null;
    const output = child.parts[0];
    for (parent.parts[0..parent.len]) |part| {
        if (part.kind != .executable) continue;
        if (!c.eq(part.name, output.name) or output.stat.size >= part.stat.size) return null;
        const before = try macho(app.io, part.file, null) orelse return null;
        const after = try macho(app.io, output.file, null) orelse return null;
        if (!std.meta.eql(before, after) or (before.platform orelse 0) == 0) return null;
        return try before.family(app, part.name);
    }
    return null;
}

pub fn dylib(app: c.App, payload: *const Payload) !?store.Key {
    if (payload.len != 2) return null;
    for (payload.parts[0..payload.len]) |part| {
        if (part.kind != .dylib) continue;
        const image = try macho(app.io, part.file, part.name) orelse return null;
        if ((image.platform orelse 0) == 0) return null;
        return try image.family(app, part.name);
    }
    return null;
}
