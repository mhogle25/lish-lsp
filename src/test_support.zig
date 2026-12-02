//! Test-only JSON-RPC read and compare helpers shared with folio-lsp.

const std = @import("std");
const protocol = @import("protocol.zig");

/// Read one framed message; the reader may hold several replies.
pub fn nextMessage(reader: *std.Io.Reader, arena: std.mem.Allocator) !std.json.Value {
    const body = try protocol.readMessage(reader, arena);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
}

pub fn firstMessage(arena: std.mem.Allocator, out: []const u8) !std.json.Value {
    var reader = std.Io.Reader.fixed(out);
    return nextMessage(&reader, arena);
}

pub fn resultOf(arena: std.mem.Allocator, out: []const u8) !std.json.Value {
    return (try firstMessage(arena, out)).object.get("result") orelse error.TestExpectedField;
}

pub fn expectJson(expected: []const u8, value: ?std.json.Value) !void {
    const present = value orelse return error.TestExpectedField;
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(present, .{}, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

const testing = std.testing;

fn framed(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

test "resultOf reads a framed reply's result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try framed(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":7}");
    try expectJson("7", try resultOf(arena.allocator(), out));
}

test "nextMessage reads replies in order from one reader" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const out = try std.mem.concat(memory, u8, &.{
        try framed(memory, "{\"n\":1}"),
        try framed(memory, "{\"n\":2}"),
    });
    var reader = std.Io.Reader.fixed(out);
    const first = try nextMessage(&reader, memory);
    const second = try nextMessage(&reader, memory);
    try expectJson("1", first.object.get("n"));
    try expectJson("2", second.object.get("n"));
}

test "expectJson rejects a missing field" {
    try testing.expectError(error.TestExpectedField, expectJson("1", null));
}

test "expectJson keeps nested values and escapes exact" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const json = "{\"a\":\"x\\n\\\"y\",\"b\":[1,2]}";
    const value = try std.json.parseFromSliceLeaky(std.json.Value, memory, json, .{});
    try expectJson(json, value);
}

test "expectJson handles a value larger than the old 1024-byte buffer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const letters = try memory.alloc(u8, 1200);
    @memset(letters, 'x');
    const json = try std.fmt.allocPrint(memory, "\"{s}\"", .{letters});
    const value = try std.json.parseFromSliceLeaky(std.json.Value, memory, json, .{});
    try expectJson(json, value);
}
