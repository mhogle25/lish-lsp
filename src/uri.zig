//! Minimal `file://` URI <-> filesystem path conversion.
//!
//! LSP speaks document URIs; the workspace scanner speaks filesystem paths.
//! Editors spell URIs differently, so every incoming one is respelled with
//! `canonical`, the same spelling `fromPath` gives the files the scanner
//! finds. This is intentionally small: it assumes absolute POSIX paths under a
//! `file://` (empty authority) scheme and encodes conservatively. Non-file
//! schemes and Windows drive paths are out of scope for v1.

const std = @import("std");
const Allocator = std.mem.Allocator;

const SCHEME = "file://";

fn staysAsIs(byte: u8) bool {
    // RFC 3986's unreserved set, plus `/` as the path separator.
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '/' => true,
        else => false,
    };
}

/// Every byte outside the unreserved set and `/` is percent-encoded.
pub fn fromPath(allocator: Allocator, path: []const u8) Allocator.Error![]u8 {
    var uri: std.Io.Writer.Allocating = .init(allocator);
    errdefer uri.deinit();
    uri.writer.writeAll(SCHEME) catch return error.OutOfMemory;
    std.Uri.Component.percentEncode(&uri.writer, path, staysAsIs) catch return error.OutOfMemory;
    return uri.toOwnedSlice() catch return error.OutOfMemory;
}

/// null for a non-`file://` URI; a malformed `%` escape is passed through as written.
pub fn toPath(allocator: Allocator, uri: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.startsWith(u8, uri, SCHEME)) return null;
    const path = try allocator.dupe(u8, uri[SCHEME.len..]);
    const decoded = std.Uri.percentDecodeInPlace(path);
    std.mem.copyForwards(u8, path, decoded);
    return try allocator.realloc(path, decoded.len);
}

/// `fromPath`'s spelling of a `file://` URI, so two clients' spellings of one path compare equal (Neovim leaves `(` as is, VS Code encodes it); any other URI is copied as written.
pub fn canonical(allocator: Allocator, uri: []const u8) Allocator.Error![]u8 {
    const path = (try toPath(allocator, uri)) orelse return allocator.dupe(u8, uri);
    defer allocator.free(path);
    return fromPath(allocator, path);
}

// Tests

const testing = std.testing;

test "fromPath prefixes the scheme and leaves a plain path intact" {
    const uri = try fromPath(testing.allocator, "/home/u/a.lishmacro");
    defer testing.allocator.free(uri);
    try testing.expectEqualStrings("file:///home/u/a.lishmacro", uri);
}

test "fromPath percent-encodes spaces and other reserved bytes" {
    const uri = try fromPath(testing.allocator, "/home/my dir/a.lishmacro");
    defer testing.allocator.free(uri);
    try testing.expectEqualStrings("file:///home/my%20dir/a.lishmacro", uri);
}

test "toPath strips the scheme and decodes escapes" {
    const path = (try toPath(testing.allocator, "file:///home/my%20dir/a.lishmacro")).?;
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("/home/my dir/a.lishmacro", path);
}

test "toPath rejects a non-file URI" {
    try testing.expect((try toPath(testing.allocator, "http://example.com")) == null);
}

test "round trip through encode and decode" {
    const original = "/tmp/weird name (1)/m.lishmacro";
    const uri = try fromPath(testing.allocator, original);
    defer testing.allocator.free(uri);
    const path = (try toPath(testing.allocator, uri)).?;
    defer testing.allocator.free(path);
    try testing.expectEqualStrings(original, path);
}

test "toPath decodes lowercase hex and leaves a malformed escape as written" {
    const path = (try toPath(testing.allocator, "file:///tmp/caf%c3%a9/%zz/100%")).?;
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("/tmp/caf\u{e9}/%zz/100%", path);
}

test "canonical spells a file URI the way fromPath does, and copies any other URI as written" {
    const cases = [_]struct { given: []const u8, canonical: []const u8 }{
        .{ .given = "file:///tmp/a(b)%20c.lish", .canonical = "file:///tmp/a%28b%29%20c.lish" },
        .{ .given = "file:///tmp/a%28b%29%20c.lish", .canonical = "file:///tmp/a%28b%29%20c.lish" },
        .{ .given = "file:///tmp/caf%c3%a9.lish", .canonical = "file:///tmp/caf%C3%A9.lish" },
        .{ .given = "untitled:Untitled-1", .canonical = "untitled:Untitled-1" },
    };
    for (cases) |case| {
        const spelled = try canonical(testing.allocator, case.given);
        defer testing.allocator.free(spelled);
        try testing.expectEqualStrings(case.canonical, spelled);
    }
}
