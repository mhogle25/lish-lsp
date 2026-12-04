//! `textDocument/hover`: documentation for the name under the cursor.
//!
//! We parse the document, locate the deepest node at the cursor (`ast_walk`),
//! and if it is a bare identifier, resolve it against the registry. A known op
//! or macro yields its signature (and description, for ops) as markdown; string
//! and numeric literals, and unknown names, produce no hover.

const std = @import("std");
const lish = @import("lish");
const ast_walk = @import("ast_walk.zig");
const lish_registry = @import("lish_registry.zig");
const workspace_index = @import("workspace_index.zig");

const Allocator = std.mem.Allocator;
const LishRegistry = lish_registry.LishRegistry;
const WorkspaceIndex = workspace_index.WorkspaceIndex;

pub const Hover = struct {
    /// Markdown body for the hover popup.
    markdown: []const u8,
    /// Byte span of the resolved name, so the client can underline it.
    start: u32,
    end: u32,
};

/// Allocations land in `allocator`, the caller's request arena.
pub fn hoverAt(
    source: []const u8,
    cursor: u32,
    registry: *LishRegistry,
    index: ?*const WorkspaceIndex,
    allocator: Allocator,
) Allocator.Error!?Hover {
    const root = try lish.parser.parse(allocator, source);
    const named = ast_walk.nameAt(root, cursor) orelse return null;
    return identifierHover(named, registry, index, allocator);
}

/// A head name shows its derived signature and docstring; a name inside a body resolves as in an expression.
pub fn hoverAtMacro(
    source: []const u8,
    cursor: u32,
    registry: *LishRegistry,
    index: ?*const WorkspaceIndex,
    allocator: Allocator,
) Allocator.Error!?Hover {
    const parsed = try lish.macro_parser.parseMacroModuleWithComments(allocator, source);

    for (parsed.module.macros) |node| {
        const macro = switch (node) {
            .macro => |found| found,
            .err => continue,
        };

        // The head name: show the signature we can recover from the head.
        switch (macro.id) {
            .valid => |id| if (contains(id.position, cursor)) return .{
                .markdown = try renderMacroHead(id.name, macro, allocator),
                .start = id.position.start,
                .end = id.position.end,
            },
            .err => {},
        }

        // Inside the body: same identifier resolution as an expression document.
        if (contains(macro.body.position, cursor)) {
            const named = ast_walk.nameAt(macro.body, cursor) orelse return null;
            return identifierHover(named, registry, index, allocator);
        }
    }
    return null;
}

fn contains(position: lish.ast.Position, byte: u32) bool {
    return byte >= position.start and byte < position.end;
}

fn identifierHover(named: ast_walk.NamedNode, registry: *LishRegistry, index: ?*const WorkspaceIndex, allocator: Allocator) Allocator.Error!?Hover {
    // A registry miss falls back to the workspace index, where user macros live.
    const name = named.name;
    const node = named.node;

    if (try registry.lookup(allocator, name)) |symbol| {
        return .{
            .markdown = try renderMarkdown(symbol, allocator),
            .start = node.position.start,
            .end = node.position.end,
        };
    }

    if (index) |workspace| {
        if (workspace.lookup(name)) |definition| {
            return .{
                .markdown = try renderIndexMacro(definition, allocator),
                .start = node.position.start,
                .end = node.position.end,
            };
        }
    }

    return null;
}

fn renderIndexMacro(definition: workspace_index.MacroDefinition, allocator: Allocator) Allocator.Error![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    const basename = uriBasename(definition.uri);

    try buffer.appendSlice(allocator, "```lish\n");
    try buffer.appendSlice(allocator, definition.signature);
    try buffer.appendSlice(allocator, "\n```");

    if (definition.description.len > 0) {
        try buffer.appendSlice(allocator, "\n\n");
        try appendDocstring(&buffer, allocator, definition.description);
    }

    try buffer.appendSlice(allocator, "\n\ndefined in `");
    try buffer.appendSlice(allocator, basename);
    try buffer.appendSlice(allocator, "`\n\n_macro - ");
    try buffer.appendSlice(allocator, fileCategory(basename));
    try buffer.appendSlice(allocator, "_");
    return buffer.toOwnedSlice(allocator);
}

fn uriBasename(uri: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, uri, '/') orelse return uri;
    return uri[slash + 1 ..];
}

fn fileCategory(basename: []const u8) []const u8 {
    if (std.mem.endsWith(u8, basename, lish.MACRO_EXTENSION))
        return basename[0 .. basename.len - lish.MACRO_EXTENSION.len];
    return basename;
}

fn renderMacroHead(name: []const u8, macro: lish.macro_parser.AstMacro, allocator: Allocator) Allocator.Error![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    try buffer.appendSlice(allocator, "```lish\n");
    try buffer.appendSlice(allocator, name);
    for (macro.parameters) |param_node| {
        const param = switch (param_node) {
            .valid => |param| param,
            .err => continue,
        };
        try buffer.appendSlice(allocator, " ");
        if (param.param_type == .deferred) try buffer.appendSlice(allocator, "~");
        try buffer.appendSlice(allocator, param.id);
    }
    try buffer.appendSlice(allocator, "\n```");

    if (macro.description.len > 0) {
        try buffer.appendSlice(allocator, "\n\n");
        try appendDocstring(&buffer, allocator, macro.description);
    }

    try buffer.appendSlice(allocator, "\n\n_macro_");
    return buffer.toOwnedSlice(allocator);
}

fn appendDocstring(buffer: *std.ArrayList(u8), allocator: Allocator, docstring: []const u8) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, docstring, '\n');
    var first = true;
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        while (line.len > 0 and line[0] == lish.token.COMMENT) line = line[1..];
        line = std.mem.trimStart(u8, line, " ");
        if (line.len == 0) continue;
        if (!first) try buffer.appendSlice(allocator, " ");
        try buffer.appendSlice(allocator, line);
        first = false;
    }
}

fn renderMarkdown(symbol: lish_registry.Symbol, allocator: Allocator) Allocator.Error![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    try buffer.appendSlice(allocator, "```lish\n");
    try buffer.appendSlice(allocator, symbol.signature);
    try buffer.appendSlice(allocator, "\n```");

    if (symbol.description.len > 0) {
        try buffer.appendSlice(allocator, "\n\n");
        try buffer.appendSlice(allocator, symbol.description);
    }

    switch (symbol.kind) {
        .operation => {
            try buffer.appendSlice(allocator, "\n\n_operation");
            if (symbol.category) |category| {
                try buffer.appendSlice(allocator, " - ");
                try buffer.appendSlice(allocator, category);
            }
            try buffer.appendSlice(allocator, "_");
        },
        .macro => try buffer.appendSlice(allocator, "\n\n_macro_"),
    }

    return buffer.toOwnedSlice(allocator);
}

// Tests

const testing = std.testing;

test "hover on a builtin operator shows its signature and description" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // Cursor on "+" at byte 1 in "(+ 1 2)".
    const hover = (try hoverAt("(+ 1 2)", 1, &registry, null, memory)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, hover.markdown, "```lish") != null);
    try testing.expect(std.mem.find(u8, hover.markdown, "_operation") != null);
    try testing.expectEqual(@as(u32, 1), hover.start);
    try testing.expectEqual(@as(u32, 2), hover.end);
}

test "hover on a number yields nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // Cursor on "1" at byte 3.
    try testing.expect((try hoverAt("(+ 1 2)", 3, &registry, null, memory)) == null);
}

test "hover on a string literal yields nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // Cursor inside "hi" at byte 4 in "(f \"hi\")".
    try testing.expect((try hoverAt("(f \"hi\")", 4, &registry, null, memory)) == null);
}

test "hover on an unknown identifier yields nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    try testing.expect((try hoverAt("(nope)", 1, &registry, null, memory)) == null);
}

test "hover falls back to the workspace index for a user macro" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    var index = workspace_index.WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    try index.indexSource(memory, "file:///home/combat.lishmacro", "## Strikes a target.\nstrike target dmg | :target ;");

    // "strike" is unknown to the registry but defined in the workspace.
    const hover = (try hoverAt("(strike a b)", 1, &registry, &index, memory)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, hover.markdown, "strike target dmg") != null);
    // The cross-file hover carries the docstring too (markers stripped), matching
    // the head-name hover in the macro's own file.
    try testing.expect(std.mem.find(u8, hover.markdown, "Strikes a target.") != null);
    try testing.expect(std.mem.find(u8, hover.markdown, "##") == null);
    try testing.expect(std.mem.find(u8, hover.markdown, "defined in `combat.lishmacro`") != null);
    // File-derived category: the basename without the extension.
    try testing.expect(std.mem.find(u8, hover.markdown, "_macro - combat_") != null);
}

test "macro hover on the head name shows its derived signature" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // "## doubles x\ndouble x | * :x 2 ;": cursor on "double" (byte 13).
    const source = "## doubles x\ndouble x | * :x 2 ;";
    const hover = (try hoverAtMacro(source, 13, &registry, null, memory)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, hover.markdown, "double x") != null);
    try testing.expect(std.mem.find(u8, hover.markdown, "_macro_") != null);
    // Docstring markers are stripped.
    try testing.expect(std.mem.find(u8, hover.markdown, "doubles x") != null);
    try testing.expect(std.mem.find(u8, hover.markdown, "##") == null);
}

test "macro hover inside the body resolves a builtin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // "double x | * :x 2 ;": "*" sits at byte 11.
    const hover = (try hoverAtMacro("double x | * :x 2 ;", 11, &registry, null, memory)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, hover.markdown, "_operation") != null);
}

test "macro hover on a parameter yields nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // Cursor on the head parameter "x" at byte 7: not a registry name.
    try testing.expect((try hoverAtMacro("double x | * :x 2 ;", 7, &registry, null, memory)) == null);
}

test "hover on a quoted call name shows that op; a quoted argument is only text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();
    _ = try registry.loadVocabulary(
        \\[ { "name": "two words", "description": "spaced", "returns": "any",
        \\    "params": [ { "name": "x", "type": "any", "role": "value", "arity": "single" } ] } ]
    , null);

    const hover = (try hoverAt("(\"two words\" 5)", 3, &registry, null, memory)) orelse return error.NoHover;
    try testing.expect(std.mem.find(u8, hover.markdown, "spaced") != null);
    try testing.expectEqual(@as(u32, 1), hover.start);
    try testing.expectEqual(@as(u32, 12), hover.end);

    // "map" here is a string handed to `say`, not a call.
    try testing.expect((try hoverAt("(say \"map\")", 7, &registry, null, memory)) == null);
}
