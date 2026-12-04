//! Walks a lish AST and collects diagnostic spans for LSP publishDiagnostics.
//!
//! The lish parser produces error nodes inline: any subtree may contain an
//! `err` variant or an expression with bracket errors attached. We descend the
//! whole tree and gather every one, then translate byte spans into LSP
//! line/character positions via a precomputed line table.

const std = @import("std");
const lish = @import("lish");
const Allocator = std.mem.Allocator;

const AstNode = lish.ast.AstNode;

/// Bytes `lineBreak` checks at once; a target without vectors gets them one at a time from the compiler.
const BREAK_SEARCH_WIDTH = std.simd.suggestVectorLength(u8) orelse 16;

pub const Severity = enum(u8) {
    err = 1,
    warning = 2,
    info = 3,
    hint = 4,
};

pub const Diagnostic = struct {
    start_byte: u32,
    end_byte: u32,
    severity: Severity,
    message: []const u8,
};

/// Every parse error node and bracket error in the tree.
pub fn collect(node: *const AstNode, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    switch (node.body) {
        .err => |problem| try out.append(allocator, .{
            .start_byte = node.position.start,
            .end_byte = node.position.end,
            .severity = .err,
            .message = problem.message,
        }),
        .expression => |expression| {
            if (expression.open_err) |open_problem| try out.append(allocator, .{
                .start_byte = open_problem.position.start,
                .end_byte = open_problem.position.end,
                .severity = .err,
                .message = open_problem.message,
            });
            if (expression.close_err) |close_problem| try out.append(allocator, .{
                .start_byte = close_problem.position.start,
                .end_byte = close_problem.position.end,
                .severity = .err,
                .message = close_problem.message,
            });
            try collect(expression.id, out, allocator);
            for (expression.args) |arg| try collect(arg, out, allocator);
        },
        .scope_thunk => |id| try collect(id, out, allocator),
        .value_literal => {},
    }
}

/// Every error in a macro module: parse errors, bad heads and parameters, and errors inside each body.
pub fn collectMacro(module: lish.macro_parser.AstMacroModule, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    for (module.macros) |node| {
        switch (node) {
            .err => |problem| try out.append(allocator, macroError(problem)),
            .macro => |macro| {
                switch (macro.id) {
                    .err => |problem| try out.append(allocator, macroError(problem)),
                    .valid => {},
                }
                for (macro.parameters) |param| {
                    switch (param) {
                        .err => |problem| try out.append(allocator, macroError(problem)),
                        .valid => {},
                    }
                }
                try collect(macro.body, out, allocator);
            },
        }
    }
}

fn macroError(problem: lish.macro_parser.MacroError) Diagnostic {
    return .{ .start_byte = problem.start, .end_byte = problem.end, .severity = .err, .message = problem.message };
}

/// Maps byte offsets to LSP positions (line, UTF-16 character) and back, by
/// remembering where each line starts. Built once per document parse, reused for every span.
pub const LineTable = struct {
    source: []const u8,
    /// Index i holds the byte offset where line i begins. Always has at least
    /// one entry (line 0 starts at byte 0).
    line_starts: []const u32,
    /// Index i: line i is all ASCII, so its bytes and UTF-16 units line up.
    ascii_lines: []const bool,

    pub fn build(source: []const u8, allocator: Allocator) Allocator.Error!LineTable {
        var starts: std.ArrayList(u32) = .empty;
        var ascii_lines: std.ArrayList(bool) = .empty;

        var line_start: usize = 0;
        while (true) {
            const line_end = lineBreak(source, line_start);
            try starts.append(allocator, @intCast(line_start));
            try ascii_lines.append(allocator, isAsciiText(source[line_start..line_end]));
            if (line_end == source.len) break;
            line_start = line_end + 1;
        }

        return .{
            .source = source,
            .line_starts = try starts.toOwnedSlice(allocator),
            .ascii_lines = try ascii_lines.toOwnedSlice(allocator),
        };
    }

    /// Translate a byte offset to {line, character}, with `character` in UTF-16
    /// code units, as the LSP spec counts it.
    pub fn position(table: LineTable, byte: u32) Position {
        var low: usize = 0;
        var high: usize = table.line_starts.len;
        while (low < high) {
            const middle = (low + high) / 2;
            if (table.line_starts[middle] <= byte) low = middle + 1 else high = middle;
        }
        const line_index: u32 = @intCast(low - 1);
        const line_start = table.line_starts[line_index];
        const character = if (table.ascii_lines[line_index]) byte - line_start else utf16Length(table.source[line_start..byte]);
        return .{ .line = line_index, .character = character };
    }

    /// The inverse of `position`; a line past the end clamps to the last line and a character past a line's end to its end.
    pub fn byteAt(table: LineTable, line: u32, character: u32) u32 {
        const line_index = @min(line, table.line_starts.len - 1);
        const line_start = table.line_starts[line_index];
        const line_end = table.lineEnd(line_index);
        if (table.ascii_lines[line_index]) return line_start + @min(character, line_end - line_start);
        return line_start + byteOfUnit(table.source[line_start..line_end], character);
    }

    fn lineEnd(table: LineTable, line_index: usize) u32 {
        if (line_index + 1 == table.line_starts.len) return @intCast(table.source.len);

        const newline = table.line_starts[line_index + 1] - 1;
        if (newline > table.line_starts[line_index] and table.source[newline - 1] == '\r') return newline - 1;
        return newline;
    }
};

/// Where the line starting at `start` ends: a `\n` (counting a `\r\n` as one break, at its `\n`), a lone `\r`, or the end of `source`.
fn lineBreak(source: []const u8, start: usize) usize {
    const Block = @Vector(BREAK_SEARCH_WIDTH, u8);
    var index = start;
    while (index + BREAK_SEARCH_WIDTH <= source.len) : (index += BREAK_SEARCH_WIDTH) {
        const block: Block = source[index..][0..BREAK_SEARCH_WIDTH].*;
        const newlines: @Vector(BREAK_SEARCH_WIDTH, u1) = @bitCast(block == @as(Block, @splat('\n')));
        const carriage_returns: @Vector(BREAK_SEARCH_WIDTH, u1) = @bitCast(block == @as(Block, @splat('\r')));
        const breaks: @Vector(BREAK_SEARCH_WIDTH, bool) = @bitCast(newlines | carriage_returns);
        if (std.simd.firstTrue(breaks)) |offset| return crlfEnd(source, index + offset);
    }
    while (index < source.len) : (index += 1) {
        if (source[index] == '\n' or source[index] == '\r') return crlfEnd(source, index);
    }
    return source.len;
}

fn crlfEnd(source: []const u8, break_at: usize) usize {
    if (source[break_at] == '\r' and break_at + 1 < source.len and source[break_at + 1] == '\n') return break_at + 1;
    return break_at;
}

pub const Position = struct {
    line: u32,
    character: u32,
};

fn isAsciiText(text: []const u8) bool {
    // OR-ing every byte, with no early exit, lets the compiler check many bytes at once.
    var bits: u8 = 0;
    for (text) |byte| bits |= byte;
    return std.ascii.isAscii(bits);
}

/// UTF-16 code units in `text`, as the LSP counts a position's `character`.
pub fn utf16Length(text: []const u8) u32 {
    var units: u32 = 0;
    for (text) |byte| units += utf16UnitsStartingAt(byte);
    return units;
}

fn byteOfUnit(line: []const u8, unit: u32) u32 {
    var units: u32 = 0;
    for (line, 0..) |byte, index| {
        const width = utf16UnitsStartingAt(byte);
        if (units + width > unit) return @intCast(index);
        units += width;
    }
    return @intCast(line.len);
}

fn utf16UnitsStartingAt(byte: u8) u32 {
    const sequence_length = std.unicode.utf8ByteSequenceLength(byte) catch |err| switch (err) {
        // A continuation byte is counted with the character it continues.
        error.Utf8InvalidStartByte => return 0,
    };
    return if (sequence_length == 4) 2 else 1;
}

test "collect finds top-level syntax error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const root = try lish.parser.parse(memory, "(+ 1 2");
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try collect(root, &diagnostics, memory);

    try std.testing.expect(diagnostics.items.len >= 1);
}

test "collect finds bracket errors on expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const root = try lish.parser.parse(memory, "+ 1 2)");
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try collect(root, &diagnostics, memory);

    try std.testing.expect(diagnostics.items.len >= 1);
}

test "collect finds nothing for valid input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const root = try lish.parser.parse(memory, "(+ 1 2)");
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try collect(root, &diagnostics, memory);

    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "collectMacro finds a malformed-head error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // A bare `~` with no parameter name is a head error.
    const module = try lish.macro_parser.parseMacroModule(memory, "foo ~ | :foo ;");
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try collectMacro(module, &diagnostics, memory);
    try std.testing.expect(diagnostics.items.len >= 1);
}

test "collectMacro finds a body error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // Unbalanced bracket inside the body.
    const module = try lish.macro_parser.parseMacroModule(memory, "foo x | (+ :x 1 ;");
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try collectMacro(module, &diagnostics, memory);
    try std.testing.expect(diagnostics.items.len >= 1);
}

test "collectMacro finds nothing for a valid module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const module = try lish.macro_parser.parseMacroModule(memory, "double x | * :x 2 ;");
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try collectMacro(module, &diagnostics, memory);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "LineTable maps byte offsets correctly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const source = "abc\ndef\n\nghi";
    const table = try LineTable.build(source, arena.allocator());

    try std.testing.expectEqual(@as(usize, 4), table.line_starts.len);

    // line 0: "abc" at bytes 0..3
    try std.testing.expectEqual(Position{ .line = 0, .character = 0 }, table.position(0));
    try std.testing.expectEqual(Position{ .line = 0, .character = 2 }, table.position(2));

    // line 1: "def" at bytes 4..7
    try std.testing.expectEqual(Position{ .line = 1, .character = 0 }, table.position(4));
    try std.testing.expectEqual(Position{ .line = 1, .character = 2 }, table.position(6));

    // line 2: empty
    try std.testing.expectEqual(Position{ .line = 2, .character = 0 }, table.position(8));

    // line 3: "ghi" at bytes 9..12
    try std.testing.expectEqual(Position{ .line = 3, .character = 0 }, table.position(9));
    try std.testing.expectEqual(Position{ .line = 3, .character = 2 }, table.position(11));
}

test "LineTable handles single-line source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const table = try LineTable.build("hello", arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), table.line_starts.len);
    try std.testing.expectEqual(Position{ .line = 0, .character = 4 }, table.position(4));
}

test "LineTable handles empty source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const table = try LineTable.build("", arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), table.line_starts.len);
    try std.testing.expectEqual(Position{ .line = 0, .character = 0 }, table.position(0));
}

test "byteAt clamps a character past the line's end to the end, before a newline or a CRLF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const table = try LineTable.build("ab\ncd\r\nef", arena.allocator());

    try std.testing.expectEqual(@as(u32, 1), table.byteAt(0, 1));
    try std.testing.expectEqual(@as(u32, 2), table.byteAt(0, 2));
    try std.testing.expectEqual(@as(u32, 2), table.byteAt(0, 3));
    try std.testing.expectEqual(@as(u32, 5), table.byteAt(1, 2));
    try std.testing.expectEqual(@as(u32, 5), table.byteAt(1, 3));
    try std.testing.expectEqual(@as(u32, 9), table.byteAt(2, 7));
    try std.testing.expectEqual(@as(u32, 7), table.byteAt(9, 0));
    try std.testing.expectEqual(@as(u32, 2), table.byteAt(0, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(u32, 9), table.byteAt(std.math.maxInt(u32), std.math.maxInt(u32)));
}

test "LineTable ends a line at a \\n, a \\r\\n or a lone \\r, as the LSP spec does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const table = try LineTable.build("a\nb\r\nc\rd\r\r\ne\r", arena.allocator());

    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 5, 7, 9, 11, 13 }, table.line_starts);
    try std.testing.expectEqual(Position{ .line = 3, .character = 0 }, table.position(7));
    try std.testing.expectEqual(Position{ .line = 5, .character = 1 }, table.position(12));
    try std.testing.expectEqual(@as(u32, 6), table.byteAt(2, 9));
    try std.testing.expectEqual(@as(u32, 3), table.byteAt(1, 9));
    try std.testing.expectEqual(@as(u32, 9), table.byteAt(4, 9));
    try std.testing.expectEqual(@as(u32, 13), table.byteAt(6, 0));
}

test "LineTable finds a lone \\r past the first block of a long line, and a \\r\\n split across blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    for ([_]usize{ 1, 15, 16, 31, 32, 63, 64, 100 }) |length| {
        const lone = try std.mem.concat(memory, u8, &.{ try filled(memory, length), "\rnext" });
        const lone_table = try LineTable.build(lone, memory);
        try std.testing.expectEqualSlices(u32, &.{ 0, @intCast(length + 1) }, lone_table.line_starts);

        const pair = try std.mem.concat(memory, u8, &.{ try filled(memory, length), "\r\nnext" });
        const pair_table = try LineTable.build(pair, memory);
        try std.testing.expectEqualSlices(u32, &.{ 0, @intCast(length + 2) }, pair_table.line_starts);
        try std.testing.expectEqual(@as(u32, @intCast(length)), pair_table.byteAt(0, std.math.maxInt(u32)));
    }
}

fn filled(allocator: Allocator, length: usize) Allocator.Error![]u8 {
    const text = try allocator.alloc(u8, length);
    @memset(text, 'x');
    return text;
}

test "position and byteAt count UTF-16 units: an accented letter and a CJK character are one, an emoji is two" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = "\u{e9}\u{4e2d}\u{1f600}x\nab";
    const table = try LineTable.build(source, arena.allocator());

    const positions = [_]struct { byte: u32, character: u32 }{
        .{ .byte = 0, .character = 0 },
        .{ .byte = 2, .character = 1 },
        .{ .byte = 5, .character = 2 },
        .{ .byte = 9, .character = 4 },
        .{ .byte = 10, .character = 5 },
    };
    for (positions) |expected| {
        try std.testing.expectEqual(Position{ .line = 0, .character = expected.character }, table.position(expected.byte));
        try std.testing.expectEqual(expected.byte, table.byteAt(0, expected.character));
    }
    try std.testing.expectEqual(Position{ .line = 1, .character = 1 }, table.position(12));

    try std.testing.expectEqual(@as(u32, 5), table.byteAt(0, 3));
    try std.testing.expectEqual(@as(u32, 10), table.byteAt(0, 99));
    try std.testing.expectEqual(@as(u32, 12), table.byteAt(1, 1));
    try std.testing.expectEqual(@as(u32, 4), utf16Length(source[0..9]));
}
