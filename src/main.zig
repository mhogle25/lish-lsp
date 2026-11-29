//! lish-lsp entry point. Reads LSP messages from stdin, writes responses to
//! stdout. Each message is framed with a `Content-Length: N\r\n\r\n` header
//! followed by a JSON body of exactly N bytes.
//!
//! See https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/

const std = @import("std");
const lish_lsp = @import("lish_lsp");
const Server = @import("server.zig").Server;

const core = lish_lsp.server_core;

const STDIN_BUFFER_BYTES = 4096;
/// Every message is flushed whole by `protocol.writeMessage`.
const STDOUT_BUFFER_BYTES = 64 * 1024;
/// Every log line is flushed whole by `server_core.logLine`.
const STDERR_BUFFER_BYTES = 4096;

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;

    var stdin_buffer: [STDIN_BUFFER_BYTES]u8 = undefined;
    var stdin_file = std.Io.File.stdin().reader(io, &stdin_buffer);
    var stdout_buffer: [STDOUT_BUFFER_BYTES]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    var stderr_buffer: [STDERR_BUFFER_BYTES]u8 = undefined;
    var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_file.interface;

    var server = Server.init(allocator, &stdout_file.interface, stderr);
    server.io = io;
    defer server.deinit();

    core.logLine(stderr, "{s}: starting\n", .{Server.NAME});
    core.serve(&server, &stdin_file.interface) catch |err| {
        core.logLine(stderr, "{s}: stopped: {s}\n", .{ Server.NAME, @errorName(err) });
        return 1;
    };
    return if (server.exit_was_unclean) 1 else 0;
}

test {
    std.testing.refAllDecls(@This());
}
