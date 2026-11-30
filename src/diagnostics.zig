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

/// Walk the AST and append every error node (and bracket error) found.
pub fn collect(node: *const AstNode, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    switch (node.body) {
        .err => |e| try out.append(allocator, .{
            .start_byte = node.position.start,
            .end_byte = node.position.end,
            .severity = .err,
            .message = e.message,
        }),
        .expression => |expr| {
            if (expr.open_err) |oe| try out.append(allocator, .{
                .start_byte = oe.position.start,
                .end_byte = oe.position.end,
                .severity = .err,
                .message = oe.message,
            });
            if (expr.close_err) |ce| try out.append(allocator, .{
                .start_byte = ce.position.start,
                .end_byte = ce.position.end,
                .severity = .err,
                .message = ce.message,
            });
            try collect(expr.id, out, allocator);
            for (expr.args) |arg| try collect(arg, out, allocator);
        },
        .scope_thunk => |id| try collect(id, out, allocator),
        .value_literal => {},
    }
}

/// Walk a parsed macro module and append every error: module-level parse
/// errors, malformed heads (bad id or parameter), and errors inside each
/// macro's body expression (via `collect`).
pub fn collectMacro(module: lish.macro_parser.AstMacroModule, out: *std.ArrayList(Diagnostic), allocator: Allocator) Allocator.Error!void {
    for (module.macros) |node| {
        switch (node) {
            .err => |e| try out.append(allocator, macroError(e)),
            .macro => |macro| {
                switch (macro.id) {
                    .err => |e| try out.append(allocator, macroError(e)),
                    .valid => {},
                }
                for (macro.parameters) |param| {
                    switch (param) {
                        .err => |e| try out.append(allocator, macroError(e)),
                        .valid => {},
                    }
                }
                try collect(macro.body, out, allocator);
            },
        }
    }
}

fn macroError(e: lish.macro_parser.MacroError) Diagnostic {
    return .{ .start_byte = e.start, .end_byte = e.end, .severity = .err, .message = e.message };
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
            const line_end = std.mem.findScalarPos(u8, source, line_start, '\n') orelse source.len;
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
        var lo: usize = 0;
        var hi: usize = table.line_starts.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (table.line_starts[mid] <= byte) lo = mid + 1 else hi = mid;
        }
        const line_index: u32 = @intCast(lo - 1);
        const line_start = table.line_starts[line_index];
        const character = if (table.ascii_lines[line_index]) byte - line_start else utf16Length(table.source[line_start..byte]);
        return .{ .line = line_index, .character = character };
    }

    /// Translate an LSP {line, character} back to a byte offset. The inverse of
    /// `position`. A line past the end clamps to the last line, and a character
    /// past the line's end to its end, as the LSP spec says. A character inside
    /// an emoji's surrogate pair lands on the emoji's start.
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
    const a = arena.allocator();

    const root = try lish.parser.parse(a, "(+ 1 2");
    var diags: std.ArrayList(Diagnostic) = .empty;
    try collect(root, &diags, a);

    try std.testing.expect(diags.items.len >= 1);
}

test "collect finds bracket errors on expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try lish.parser.parse(a, "+ 1 2)");
    var diags: std.ArrayList(Diagnostic) = .empty;
    try collect(root, &diags, a);

    try std.testing.expect(diags.items.len >= 1);
}

test "collect finds nothing for valid input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try lish.parser.parse(a, "(+ 1 2)");
    var diags: std.ArrayList(Diagnostic) = .empty;
    try collect(root, &diags, a);

    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "collectMacro finds a malformed-head error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A bare `~` with no parameter name is a head error.
    const module = try lish.macro_parser.parseMacroModule(a, "foo ~ | :foo ;");
    var diags: std.ArrayList(Diagnostic) = .empty;
    try collectMacro(module, &diags, a);
    try std.testing.expect(diags.items.len >= 1);
}

test "collectMacro finds a body error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Unbalanced bracket inside the body.
    const module = try lish.macro_parser.parseMacroModule(a, "foo x | (+ :x 1 ;");
    var diags: std.ArrayList(Diagnostic) = .empty;
    try collectMacro(module, &diags, a);
    try std.testing.expect(diags.items.len >= 1);
}

test "collectMacro finds nothing for a valid module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const module = try lish.macro_parser.parseMacroModule(a, "double x | * :x 2 ;");
    var diags: std.ArrayList(Diagnostic) = .empty;
    try collectMacro(module, &diags, a);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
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
