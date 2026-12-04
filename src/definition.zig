//! `textDocument/definition`: resolve the name under the cursor to where it is
//! defined.
//!
//! Two entry points, one per document language:
//!
//!   * `defineExpression` (`.lish`): a bare identifier that names a workspace
//!     macro jumps to that macro's header. Builtins, stdlib ops, and unknown
//!     names have no source location, so they resolve to nothing.
//!
//!   * `defineMacro` (`.lishmacro`): inside a macro body, a scope reference
//!     (`:x`) jumps to the head parameter it names, and a bare identifier that
//!     names a macro jumps to that macro's header (a sibling in the same module
//!     first, then the workspace index). Standing on a head name or parameter,
//!     you are already at the definition, so nothing resolves.
//!
//! Locations are byte spans plus a `file://` URI; the server converts them to
//! LSP positions. Resolution is purely structural and does not run any code, so
//! computed scope keys (`:(...)`) and outer bindings are out of scope here.

const std = @import("std");
const lish = @import("lish");
const ast_walk = @import("ast_walk.zig");
const workspace_index = @import("workspace_index.zig");

const Allocator = std.mem.Allocator;
const WorkspaceIndex = workspace_index.WorkspaceIndex;
const Position = lish.ast.Position;

/// A resolved definition site: a byte span within a document.
pub const Location = struct {
    /// `file://` URI of the document the definition lives in.
    uri: []const u8,
    /// Byte span of the defining identifier.
    start: u32,
    end: u32,
};

/// Only a name (bare, or quoted as a call) naming a workspace macro resolves; anything else is null.
pub fn defineExpression(
    source: []const u8,
    cursor: u32,
    index: *const WorkspaceIndex,
    allocator: Allocator,
) Allocator.Error!?Location {
    const root = try lish.parser.parse(allocator, source);
    const name = (ast_walk.nameAt(root, cursor) orelse return null).name;

    const definition = index.lookup(name) orelse return null;
    return .{ .uri = definition.uri, .start = definition.start, .end = definition.end };
}

/// `document_uri` is this document's own URI, for jumps within it (a parameter or a sibling macro).
pub fn defineMacro(
    source: []const u8,
    cursor: u32,
    document_uri: []const u8,
    index: *const WorkspaceIndex,
    allocator: Allocator,
) Allocator.Error!?Location {
    const module = try lish.macro_parser.parseMacroModule(allocator, source);

    for (module.macros) |node| {
        const macro = switch (node) {
            .macro => |parsed| parsed,
            .err => continue,
        };

        // Standing on the definition itself (the head name or a parameter):
        // there is nothing to jump to.
        switch (macro.id) {
            .valid => |id| if (contains(id.position, cursor)) return null,
            .err => {},
        }
        for (macro.parameters) |param_node| {
            switch (param_node) {
                .valid => |param| if (contains(param.position, cursor)) return null,
                .err => {},
            }
        }

        if (!contains(macro.body.position, cursor)) continue;
        return resolveInBody(macro, module, cursor, document_uri, index);
    }
    return null;
}

fn resolveInBody(
    macro: lish.macro_parser.AstMacro,
    module: lish.macro_parser.AstMacroModule,
    cursor: u32,
    document_uri: []const u8,
    index: *const WorkspaceIndex,
) ?Location {
    // A scope reference (`:x`) points at the head parameter it names. An
    // unmatched name is an outer binding or unbound: nothing static to resolve.
    if (ast_walk.scopeReferenceAt(macro.body, cursor)) |reference| {
        const name = ast_walk.bareIdentifierName(reference) orelse return null;
        for (macro.parameters) |param_node| {
            const param = switch (param_node) {
                .valid => |param| param,
                .err => continue,
            };
            if (std.mem.eql(u8, param.id, name))
                return .{ .uri = document_uri, .start = param.position.start, .end = param.position.end };
        }
        return null;
    }

    // A name (bare, or quoted as a call) names a macro: a sibling in this module wins (its source
    // is fresher than the index), then the workspace index.
    const name = (ast_walk.nameAt(macro.body, cursor) orelse return null).name;

    if (siblingMacro(module, name)) |position|
        return .{ .uri = document_uri, .start = position.start, .end = position.end };
    if (index.lookup(name)) |definition|
        return .{ .uri = definition.uri, .start = definition.start, .end = definition.end };
    return null;
}

fn siblingMacro(module: lish.macro_parser.AstMacroModule, name: []const u8) ?Position {
    // The first definition wins, matching the workspace index.
    for (module.macros) |node| {
        const macro = switch (node) {
            .macro => |parsed| parsed,
            .err => continue,
        };
        const id = switch (macro.id) {
            .valid => |data| data,
            .err => continue,
        };
        if (std.mem.eql(u8, id.name, name)) return id.position;
    }
    return null;
}

fn contains(position: Position, byte: u32) bool {
    return byte >= position.start and byte < position.end;
}

// Tests

const testing = std.testing;

fn indexWith(arena: Allocator, definition_uri: []const u8, source: []const u8) !WorkspaceIndex {
    var index = WorkspaceIndex.init(testing.allocator);
    try index.indexSource(arena, definition_uri, source);
    return index;
}

test "defineExpression jumps a macro call to its workspace definition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = try indexWith(memory, "file:///lib.lishmacro", "double x | * :x 2 ;");
    defer index.deinit();

    // "(double 5)": cursor on "double" at byte 1.
    const location = (try defineExpression("(double 5)", 1, &index, memory)) orelse return error.NoDef;
    try testing.expectEqualStrings("file:///lib.lishmacro", location.uri);
    try testing.expectEqual(@as(u32, 0), location.start); // "double" header id
    try testing.expectEqual(@as(u32, 6), location.end);
}

test "defineExpression resolves a macro used as an argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = try indexWith(memory, "file:///lib.lishmacro", "helper | 1 ;");
    defer index.deinit();

    // "(f helper)": "helper" as a bare-identifier argument at byte 3.
    const location = (try defineExpression("(f helper)", 3, &index, memory)) orelse return error.NoDef;
    try testing.expectEqualStrings("file:///lib.lishmacro", location.uri);
}

test "defineExpression returns null for a builtin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // "+" is a builtin, not a workspace macro.
    try testing.expect((try defineExpression("(+ 1 2)", 1, &index, memory)) == null);
}

test "defineExpression returns null on a numeric literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    try testing.expect((try defineExpression("(+ 1 2)", 3, &index, memory)) == null);
}

test "defineMacro jumps a scope ref to its head parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // "double x | * :x 2 ;": param "x" at byte 7; ":x" body ref names it.
    const source = "double x | * :x 2 ;";
    const reference_byte: u32 = @intCast(std.mem.find(u8, source, ":x").? + 1); // on the "x"
    const location = (try defineMacro(source, reference_byte, "file:///m.lishmacro", &index, memory)) orelse return error.NoDef;
    try testing.expectEqualStrings("file:///m.lishmacro", location.uri);
    try testing.expectEqual(@as(u32, 7), location.start); // the head "x"
    try testing.expectEqual(@as(u32, 8), location.end);
}

test "defineMacro resolves a body call to a sibling macro in the same module" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // "a x | :x ; b y | a :y ;": "a" called inside b's body resolves to a's head.
    const source = "a x | :x ; b y | a :y ;";
    const call_byte: u32 = @intCast(std.mem.findScalarLast(u8, source, 'a').?); // the call in b's body
    const location = (try defineMacro(source, call_byte, "file:///m.lishmacro", &index, memory)) orelse return error.NoDef;
    try testing.expectEqualStrings("file:///m.lishmacro", location.uri);
    try testing.expectEqual(@as(u32, 0), location.start); // a's head id at byte 0
}

test "defineMacro falls back to the workspace index for a cross-file macro" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = try indexWith(memory, "file:///other.lishmacro", "shared | 1 ;");
    defer index.deinit();

    // "wrap | shared ;": "shared" is defined in another file.
    const source = "wrap | shared ;";
    const call_byte: u32 = @intCast(std.mem.find(u8, source, "shared").?);
    const location = (try defineMacro(source, call_byte, "file:///m.lishmacro", &index, memory)) orelse return error.NoDef;
    try testing.expectEqualStrings("file:///other.lishmacro", location.uri);
}

test "defineMacro returns null on the head name itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // Cursor on "double" (byte 0): already at the definition.
    try testing.expect((try defineMacro("double x | :x ;", 0, "file:///m.lishmacro", &index, memory)) == null);
}

test "defineMacro returns null on a head parameter itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // Cursor on the head "x" (byte 7): already at the definition.
    try testing.expect((try defineMacro("double x | :x ;", 7, "file:///m.lishmacro", &index, memory)) == null);
}

test "defineMacro returns null for a builtin called in a body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // "*" is a builtin; nothing to jump to.
    const source = "double x | * :x 2 ;";
    const star_byte: u32 = @intCast(std.mem.findScalar(u8, source, '*').?);
    try testing.expect((try defineMacro(source, star_byte, "file:///m.lishmacro", &index, memory)) == null);
}

test "defineMacro returns null for a scope ref with no matching parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // ":outer" names no head parameter (it would be an outer binding at runtime).
    const source = "double x | :outer ;";
    const reference_byte: u32 = @intCast(std.mem.find(u8, source, "outer").?);
    try testing.expect((try defineMacro(source, reference_byte, "file:///m.lishmacro", &index, memory)) == null);
}

test "a quoted macro call jumps to its definition, in an expression and in a macro body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var index = try indexWith(memory, "file:///lib.lishmacro", "\"two words\" x | * :x 2 ;");
    defer index.deinit();

    const location = (try defineExpression("(\"two words\" 5)", 3, &index, memory)) orelse return error.NoDef;
    try testing.expectEqualStrings("file:///lib.lishmacro", location.uri);
    // A quoted name's place is its text, inside the quotes.
    try testing.expectEqual(@as(u32, 1), location.start);

    const module = "\"two words\" x | * :x 2 ;\nuse y | \"two words\" :y ;";
    const call = std.mem.lastIndexOf(u8, module, "two words") orelse return error.TestExpectedCall;
    const sibling = (try defineMacro(module, @intCast(call), "file:///this.lishmacro", &index, memory)) orelse return error.NoDef;
    try testing.expectEqualStrings("file:///this.lishmacro", sibling.uri);
    try testing.expectEqual(@as(u32, 1), sibling.start);

    try testing.expect((try defineExpression("(say \"two words\")", 7, &index, memory)) == null);
}
