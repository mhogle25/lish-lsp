//! Ordering helpers shared by the walkers, semantic tokens and folio-lsp.

const std = @import("std");

pub fn sortByStart(comptime T: type, items: []T) void {
    std.mem.sort(T, items, {}, startsBefore(T));
}

fn startsBefore(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn lessThan(_: void, left: T, right: T) bool {
            return left.start < right.start;
        }
    }.lessThan;
}

test "sortByStart orders by start and keeps equal starts in their order" {
    const Span = struct { start: u32, tag: u8 };
    var spans = [_]Span{ .{ .start = 5, .tag = 'a' }, .{ .start = 1, .tag = 'b' }, .{ .start = 5, .tag = 'c' }, .{ .start = 0, .tag = 'd' } };
    sortByStart(Span, &spans);
    var tags: [4]u8 = undefined;
    for (spans, &tags) |span, *tag| tag.* = span.tag;
    try std.testing.expectEqualStrings("dbac", &tags);
}
