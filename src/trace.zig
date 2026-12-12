//! Single-build client for the Zig build system protocol. The pipes belong
//! to the protocol, so normal invocations never enter this code path.
const std = @import("std");
const c = @import("common.zig");
const Config = std.Build.Configuration;
const Message = std.zig.Server.Message;
const Hash = @import("manifest.zig").Hash;
pub const Outputs = std.AutoHashMapUnmanaged(Hash, void);

fn output(prefix: u8, path: c.Str) ?Hash {
    if (prefix != @backingInt(Message.PathPrefix.local_cache) or
        path.len < 34 or !std.mem.startsWith(u8, path, "o/") or
        (path.len > 34 and path[34] != '/') or !c.isHash(path[2..34])) return null;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (c.eq(part, "..")) return null;
    return path[2..34].*;
}

fn select(config: *const Config, name: ?c.Str) !Config.Step.Index {
    const wanted = name orelse return config.default_step;
    for (config.steps, 0..) |*step, i| {
        if (step.owner == .root and step.flags(config).tag == .top_level and
            c.eq(step.name.slice(config), wanted)) return @fromBackingInt(@intCast(i));
    }
    std.debug.print("zig-cache: unknown build step '{s}'\n", .{wanted});
    return error.UnknownStep;
}

fn diagnostics(app: c.App, r: *std.Io.Reader, hdr: Message.ErrorBundle) !void {
    if (@as(u64, hdr.extra_len) * 4 + hdr.string_bytes_len > r.bufferedLen()) return error.InvalidFrame;
    const eb = try std.zig.ErrorBundle.readAlloc(r, app.alloc, hdr.extra_len, hdr.string_bytes_len);
    if (eb.errorMessageCount() != 0) try eb.renderToStderr(app.io, .{}, .off);
}

fn exchange(app: c.App, client: std.zig.Client, name: ?c.Str, outputs: *Outputs) !bool {
    var config: Config = undefined;
    var target: Config.Step.Index = undefined;
    var state: enum { handshake, configure, ready, building } = .handshake;
    var success = true;
    var finished = false;
    var frame: std.ArrayList(u8) = .empty;
    while (true) {
        const header = try client.receiveMessage();
        if (header.bytes_len > 64 * c.mib) return error.FrameTooLarge;
        try frame.resize(app.alloc, header.bytes_len);
        try client.in.readSliceAll(frame.items);
        var r: std.Io.Reader = .fixed(frame.items);
        switch (header.tag) {
            .bsp_handshake => {
                if (state != .handshake) return error.InvalidFrame;
                const hello = try r.takeStruct(Message.Handshake, .little);
                if (hello.version != std.zig.Server.build_system_version) return error.UnsupportedProtocol;
                state = .configure;
            },
            .bsp_configuration_failed => {
                try diagnostics(app, &r, try r.takeStruct(Message.ErrorBundle, .little));
                return error.ConfigurationFailed;
            },
            .bsp_configuration => {
                if (state != .configure) return error.InvalidFrame;
                const path = try r.take(header.bytes_len);
                const file = try c.Dir.cwd().openFile(app.io, path, .{ .follow_symlinks = false });
                defer file.close(app.io);
                config = try Config.loadFile(app.alloc, app.io, file);
                target = try select(&config, name);
                try client.serveBuildSteps(&.{target}, .{ .watch = false });
                state = .ready;
            },
            .bsp_build_started => {
                if (state != .ready) return error.InvalidFrame;
                state = .building;
            },
            .bsp_step_started => {
                if (state != .building or try r.takeInt(u32, .little) >= config.steps.len) return error.InvalidFrame;
            },
            .bsp_step_completed => {
                if (state != .building) return error.InvalidFrame;
                const msg = try r.takeStruct(Message.BuildStepCompleted, .little);
                if (@backingInt(msg.step_index) >= config.steps.len) return error.InvalidFrame;
                if (msg.step_index == target and msg.status == .success) finished = true;
                if (msg.status == .failure or msg.status == .skipped_oom) {
                    success = false;
                    std.debug.print("zig-cache: {s} ({s})\n", .{ msg.step_index.ptr(&config).name.slice(&config), @tagName(msg.status) });
                }
                try diagnostics(app, &r, msg.error_bundle);
                const n: usize = msg.generated_files_len;
                if (n > r.bufferedLen() / @sizeOf(Message.GeneratedFile)) return error.InvalidFrame;
                var files: std.Io.Reader = .fixed(try r.take(n * @sizeOf(Message.GeneratedFile)));
                for (0..n) |_| {
                    const file = try files.takeStruct(Message.GeneratedFile, .little);
                    const prefix = try r.takeByte();
                    if (output(prefix, try r.take(file.path_len))) |key| try outputs.put(app.alloc, key, {});
                }
            },
            .bsp_build_completed => {
                if (state != .building or header.bytes_len != 0) return error.InvalidFrame;
                try client.serveBodylessMessage(.exit);
                return success and finished;
            },
            else => return error.InvalidFrame,
        }
        if (r.bufferedLen() != 0) return error.InvalidFrame;
    }
}

pub fn run(app: c.App, env: *std.process.Environ.Map, lease: c.Dir, args: []const c.Str, outputs: *Outputs) !std.process.Child.Term {
    var argv: std.ArrayList(c.Str) = .empty;
    try argv.appendSlice(app.alloc, &.{ app.zig, "build", "--listen=-" });
    var name: ?c.Str = null;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "-D") and arg.len > 2) {
            try argv.append(app.alloc, arg);
        } else if (name == null and arg.len > 0 and arg[0] != '-' and !c.eq(arg, "run")) {
            name = arg;
        } else return error.InvalidTraceArguments;
    }
    var child = try std.process.spawn(app.io, .{
        .argv = argv.items,
        .environ_map = env,
        .inherit_dirs = &.{lease},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    errdefer child.kill(app.io);
    var inbuf: [8192]u8 = undefined;
    var outbuf: [1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(app.io, &inbuf);
    var writer = child.stdin.?.writerStreaming(app.io, &outbuf);
    const ok = try exchange(app, .{ .in = &reader.interface, .out = &writer.interface }, name, outputs);
    const term = try child.wait(app.io);
    if (!ok and term == .exited and term.exited == 0) return .{ .exited = 1 };
    return term;
}

test "only local generated object paths count" {
    const prefix = @backingInt(Message.PathPrefix.local_cache);
    const hash = "0123456789abcdef0123456789abcdef";
    try std.testing.expectEqual(hash.*, output(prefix, "o/" ++ hash ++ "/demo").?);
    try std.testing.expect(output(prefix, "o/" ++ hash ++ "0/demo") == null);
    try std.testing.expect(output(prefix, "o/" ++ hash ++ "/../demo") == null);
    try std.testing.expect(output(@backingInt(Message.PathPrefix.global_cache), "o/" ++ hash) == null);
}
