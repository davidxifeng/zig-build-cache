//! A single-input, single-output macOS strip step preserves the linked
//! executable's architecture and LC_UUID. Never infer a chain by name alone.
const std = @import("std");
const c = @import("common.zig");
const Payload = @import("global_payload.zig").Payload;
const Identity = struct { cpu: [8]u8, uuid: [16]u8 };

fn macho(io: std.Io, file: std.Io.File) !?Identity {
    var header: [32]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != header.len or
        !c.eq(header[0..4], "\xcf\xfa\xed\xfe") or std.mem.readInt(u32, header[12..16], .little) != 2) return null;
    const count = std.mem.readInt(u32, header[16..20], .little);
    const size = std.mem.readInt(u32, header[20..24], .little);
    var buf: [32768]u8 = undefined;
    if (size > buf.len or count > size / 8 or try file.readPositionalAll(io, buf[0..size], header.len) != size) return null;
    var commands = buf[0..size];
    var result: ?Identity = null;
    for (0..count) |_| {
        if (commands.len < 8) return null;
        const kind = std.mem.readInt(u32, commands[0..4], .little);
        const len = std.mem.readInt(u32, commands[4..8], .little);
        if (len < 8 or len % 8 != 0 or len > commands.len) return null;
        if (kind == @backingInt(std.macho.LC.UUID)) {
            if (result != null or len != 24 or std.mem.allEqual(u8, commands[8..24], 0)) return null;
            result = .{ .cpu = header[4..12].*, .uuid = commands[8..24].* };
        }
        commands = commands[len..];
    }
    return if (commands.len == 0) result else null;
}

pub fn matches(io: std.Io, parent: *const Payload, child: *const Payload) !bool {
    if (parent.len != 2 or child.len != 1 or child.parts[0].kind != .executable) return false;
    const output = child.parts[0];
    for (parent.parts[0..parent.len]) |part| {
        if (part.kind != .executable) continue;
        if (!c.eq(part.name, output.name) or output.stat.size >= part.stat.size) return false;
        const before = try macho(io, part.file) orelse return false;
        const after = try macho(io, output.file) orelse return false;
        return std.meta.eql(before, after);
    }
    return false;
}
