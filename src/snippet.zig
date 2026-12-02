//! LSP snippet construction for completion items.
//!
//! A completed call expands to `<name> ${1:p1} ${2:p2} ...` so the editor drops
//! the cursor on each parameter in turn. Parameter names are escaped for the
//! snippet grammar (`$`, `}`, `\` are special).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Builds `name ${1:p1} ${2:p2} ...` one parameter at a time, so each caller keeps
/// its own rule for which parameters get a placeholder. With none it is just `name`.
pub const Builder = struct {
    text: std.Io.Writer.Allocating,
    next_number: usize,

    pub fn init(allocator: Allocator, name: []const u8) Allocator.Error!Builder {
        var text: std.Io.Writer.Allocating = .init(allocator);
        text.writer.writeAll(name) catch return error.OutOfMemory;
        return .{ .text = text, .next_number = 1 };
    }

    pub fn add(self: *Builder, param: []const u8) Allocator.Error!void {
        writePlaceholder(&self.text.writer, self.next_number, param) catch return error.OutOfMemory;
        self.next_number += 1;
    }

    pub fn finish(self: *Builder) []const u8 {
        return self.text.written();
    }
};

fn writePlaceholder(writer: *std.Io.Writer, number: usize, param: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(" ${");
    try writer.print("{d}:", .{number});
    try writeEscaped(writer, param);
    try writer.writeByte('}');
}

fn writeEscaped(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |character| {
        switch (character) {
            '$', '}', '\\' => {
                try writer.writeByte('\\');
                try writer.writeByte(character);
            },
            else => try writer.writeByte(character),
        }
    }
}

// Tests

const testing = std.testing;

fn snippetOf(allocator: Allocator, name: []const u8, params: []const []const u8) ![]const u8 {
    var builder = try Builder.init(allocator, name);
    for (params) |param| try builder.add(param);
    return builder.finish();
}

test "a numbered placeholder per added parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("clamp ${1:lo} ${2:hi} ${3:x}", try snippetOf(arena.allocator(), "clamp", &.{ "lo", "hi", "x" }));
}

test "no parameters is the bare name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("now", try snippetOf(arena.allocator(), "now", &.{}));
}

test "snippet metacharacters in parameter names are escaped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("fuel ${1:n|\\$off}", try snippetOf(arena.allocator(), "fuel", &.{"n|$off"}));
}
