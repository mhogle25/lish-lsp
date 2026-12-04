//! LSP message framing over stdio.
//!
//! Each message looks like:
//!     Content-Length: <N>\r\n
//!     [optional other headers]\r\n
//!     \r\n
//!     <N bytes of JSON body>
//!
//! We only read `Content-Length`; other headers are tolerated but ignored.

const std = @import("std");

pub const Error = error{
    EndOfStream,
    MalformedHeader,
    MissingContentLength,
    BodyTooLarge,
} || std.mem.Allocator.Error || std.Io.Reader.Error || std.Io.Writer.Error;

/// Hard cap to bound a single message. LSP messages are usually well under
/// 1 MB; large semanticTokens/full payloads can be bigger but should still
/// fit comfortably. If we hit this in practice, raise it.
pub const MAX_BODY_BYTES: usize = 16 * 1024 * 1024;

/// The body is owned by `allocator`; an oversized one is read past before `BodyTooLarge`, so the next message can still be read.
pub fn readMessage(reader: *std.Io.Reader, allocator: std.mem.Allocator) Error![]u8 {
    var content_length: ?usize = null;

    var header_buffer: [256]u8 = undefined;
    while (true) {
        const line = readLine(reader, &header_buffer) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.StreamTooLong => return error.MalformedHeader,
            else => |other| return other,
        };
        if (line.len == 0) break; // blank line terminates header block

        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            const raw = std.mem.trim(u8, line["content-length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, raw, 10) catch return error.MalformedHeader;
        }
        // Other headers (Content-Type, etc.) are deliberately ignored.
    }

    const length = content_length orelse return error.MissingContentLength;
    if (length > MAX_BODY_BYTES) {
        try reader.discardAll(length);
        return error.BodyTooLarge;
    }

    const body = try allocator.alloc(u8, length);
    try reader.readSliceAll(body);
    return body;
}

/// Unset optional fields are left out, as LSP expects.
pub const JSON_OPTIONS: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

/// The JSON is built in memory first, so the Content-Length header states the exact bytes sent.
pub fn writeMessage(writer: *std.Io.Writer, allocator: std.mem.Allocator, message: anytype) Error!void {
    const body = try std.json.Stringify.valueAlloc(allocator, message, JSON_OPTIONS);
    defer allocator.free(body);
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
    try writer.flush();
}

fn readLine(reader: *std.Io.Reader, buffer: []u8) (Error || error{StreamTooLong})![]u8 {
    var i: usize = 0;
    while (true) {
        if (i >= buffer.len) return error.StreamTooLong;
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (i == 0) return error.EndOfStream;
                return error.MalformedHeader;
            },
            else => |other| return other,
        };
        if (byte == '\r') {
            const next = reader.takeByte() catch return error.MalformedHeader;
            if (next != '\n') return error.MalformedHeader;
            return buffer[0..i];
        }
        buffer[i] = byte;
        i += 1;
    }
}

test "writeMessage frames body with Content-Length" {
    var out_buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out_buffer);
    try writeMessage(&writer, std.testing.allocator, .{ .hello = "world" });
    try std.testing.expectEqualStrings(
        "Content-Length: 17\r\n\r\n{\"hello\":\"world\"}",
        writer.buffered(),
    );
}

test "readMessage parses a framed message" {
    const input = "Content-Length: 5\r\n\r\nhello";
    var reader = std.Io.Reader.fixed(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try readMessage(&reader, arena.allocator());
    try std.testing.expectEqualStrings("hello", body);
}

test "readMessage tolerates extra headers" {
    const input = "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\nContent-Length: 2\r\n\r\nhi";
    var reader = std.Io.Reader.fixed(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try readMessage(&reader, arena.allocator());
    try std.testing.expectEqualStrings("hi", body);
}

test "readMessage rejects message missing Content-Length" {
    const input = "Content-Type: text/json\r\n\r\nhi";
    var reader = std.Io.Reader.fixed(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.MissingContentLength, readMessage(&reader, arena.allocator()));
}

test "readMessage signals EOF on empty stream" {
    const input = "";
    var reader = std.Io.Reader.fixed(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.EndOfStream, readMessage(&reader, arena.allocator()));
}

test "an oversized message is read past, so the next one still reads" {
    const oversized = MAX_BODY_BYTES + 1;
    const header = try std.fmt.allocPrint(std.testing.allocator, "Content-Length: {d}\r\n\r\n", .{oversized});
    defer std.testing.allocator.free(header);
    const next = "Content-Length: 2\r\n\r\n{}";

    const input = try std.testing.allocator.alloc(u8, header.len + oversized + next.len);
    defer std.testing.allocator.free(input);
    @memcpy(input[0..header.len], header);
    @memset(input[header.len .. header.len + oversized], 'x');
    @memcpy(input[header.len + oversized ..], next);

    var reader = std.Io.Reader.fixed(input);
    try std.testing.expectError(error.BodyTooLarge, readMessage(&reader, std.testing.allocator));
    const body = try readMessage(&reader, std.testing.allocator);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("{}", body);
}
