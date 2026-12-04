//! `textDocument/completion`.
//!
//! In callable position, completes *vocabulary names*: builtins, stdlib/host
//! macros, and workspace macros (from the go-to-definition index), by the word
//! prefix under the cursor (pure byte scanning, robust mid-edit), each carrying
//! its kind, signature, and description. Suppressed inside a string/comment.
//!
//! After a `:`, completes the *names in scope* (`scope.zig`): the bindings of the
//! enclosing `let`/`map`/`pipe`/... forms plus, in a `.lishmacro` body, the macro
//! head parameters. After a `~` (a deferred-parameter definition) nothing fires.

const std = @import("std");
const lish = @import("lish");
const lish_registry = @import("lish_registry.zig");
const workspace_index = @import("workspace_index.zig");
const scope = @import("scope.zig");
const macro_walk = @import("macro_walk.zig");

const Allocator = std.mem.Allocator;
const LishRegistry = lish_registry.LishRegistry;
const WorkspaceIndex = workspace_index.WorkspaceIndex;
const Language = @import("semantic_tokens.zig").Language;
const token = lish.token;

/// What a completion item is. The server maps it to an LSP `CompletionItemKind`.
pub const Kind = enum { keyword, function, macro, variable };

/// A completion suggestion. `snippet` is the LSP snippet body inserted on accept
/// (placeholders for parameters); for a binding it is just the bare name.
pub const Item = struct {
    label: []const u8,
    kind: Kind,
    detail: []const u8,
    documentation: []const u8,
    snippet: []const u8,
};

fn kindOf(class: lish_registry.OperatorClass) Kind {
    return switch (class) {
        .keyword => .keyword,
        .function => .function,
        .macro => .macro,
        .unknown => .variable,
    };
}

/// The completions for a request, plus the byte offset where the replaced word
/// begins (the server turns `[replace_start, cursor)` into the edit range so a
/// symbolic name like `?<` is replaced wholesale rather than by the client's
/// own word heuristics).
pub const Result = struct {
    items: []const Item,
    replace_start: u32,
};

/// null where completion shouldn't fire: inside a string or comment, or right after a `~`.
pub fn collect(
    source: []const u8,
    cursor: u32,
    registry: *LishRegistry,
    index: ?*const WorkspaceIndex,
    language: Language,
    allocator: Allocator,
) Allocator.Error!?Result {
    if (inStringOrComment(source, cursor)) return null;

    const replace_start = wordStart(source, cursor);

    // A word behind `~` is a deferred-parameter definition (nothing to suggest);
    // behind `:` it is a scope reference, completed from the names in scope.
    if (replace_start > 0) {
        const before = source[replace_start - 1];
        if (before == token.DEFERRED) return null;
        if (before == token.SCOPE_THUNK) return scopeCompletion(source, cursor, replace_start, registry, language, allocator);
    }

    const prefix = source[replace_start..cursor];

    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(allocator);

    var candidates: std.ArrayList(LishRegistry.Candidate) = .empty;
    defer candidates.deinit(allocator);
    try registry.collectMatching(prefix, &candidates, allocator);

    // Track names already offered so a workspace macro that shadows a vocabulary
    // name is not listed twice (vocabulary wins).
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    for (candidates.items) |candidate| {
        try seen.put(allocator, candidate.name, {});
        try items.append(allocator, .{
            .label = candidate.name,
            .kind = kindOf(candidate.class),
            .detail = candidate.detail,
            .documentation = candidate.documentation,
            .snippet = candidate.snippet,
        });
    }

    if (index) |workspace| {
        var iterator = workspace.map.iterator();
        while (iterator.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            if (seen.contains(name)) continue;
            try seen.put(allocator, name, {});
            try items.append(allocator, .{
                .label = name,
                .kind = .macro,
                .detail = entry.value_ptr.signature,
                .documentation = "",
                .snippet = entry.value_ptr.snippet,
            });
        }
    }

    return .{ .items = try items.toOwnedSlice(allocator), .replace_start = replace_start };
}

fn scopeCompletion(
    source: []const u8,
    cursor: u32,
    replace_start: u32,
    registry: *LishRegistry,
    language: Language,
    allocator: Allocator,
) Allocator.Error!?Result {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);

    switch (language) {
        .expression => {
            const root = try lish.parser.parse(allocator, source);
            try scope.collectInto(root, cursor, registry, &names, allocator);
        },
        .macro => {
            const module = try lish.macro_parser.parseMacroModule(allocator, source);
            if (macro_walk.bodyHolding(module, cursor)) |macro| {
                for (macro.parameters) |param_node| {
                    const param = switch (param_node) {
                        .valid => |param| param,
                        .err => continue,
                    };
                    try scope.appendUnique(&names, param.id, allocator);
                }
                try scope.collectInto(macro.body, cursor, registry, &names, allocator);
            }
        },
    }

    const prefix = source[replace_start..cursor];
    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(allocator);
    for (names.items) |name| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        try items.append(allocator, .{ .label = name, .kind = .variable, .detail = "", .documentation = "", .snippet = name });
    }
    return .{ .items = try items.toOwnedSlice(allocator), .replace_start = replace_start };
}

fn wordStart(source: []const u8, cursor: u32) u32 {
    var start = cursor;
    while (start > 0 and isIdentifierByte(source[start - 1])) start -= 1;
    return start;
}

fn isIdentifierByte(character: u8) bool {
    if (character <= ' ') return false; // space and all control bytes
    if (character == token.COMMENT) return false;
    return !token.isReservedCharacter(character);
}

fn inStringOrComment(source: []const u8, cursor: u32) bool {
    // lish strings are single-line and comments run to the line's end, so scanning this line to the cursor is enough.
    var line_start = cursor;
    while (line_start > 0 and source[line_start - 1] != token.NEWLINE) line_start -= 1;

    var in_string = false;
    var quote: u8 = 0;
    var i = line_start;
    while (i < cursor) : (i += 1) {
        const character = source[i];
        if (in_string) {
            if (character == token.BACKSLASH) {
                i += 1; // skip the escaped byte
                continue;
            }
            if (character == quote) in_string = false;
        } else {
            if (character == token.COMMENT) return true; // comment runs to end of line
            if (character == token.QUOTE_DOUBLE or character == token.QUOTE_SINGLE) {
                in_string = true;
                quote = character;
            }
        }
    }
    return in_string;
}

// Tests

const testing = std.testing;

fn labels(result: Result, allocator: Allocator) ![]const []const u8 {
    var out = try allocator.alloc([]const u8, result.items.len);
    for (result.items, 0..) |item, i| out[i] = item.label;
    return out;
}

fn contains(result: Result, name: []const u8) bool {
    for (result.items) |item| {
        if (std.mem.eql(u8, item.label, name)) return true;
    }
    return false;
}

test "completes a builtin prefix in operator position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // "(ma": cursor at end, prefix "ma".
    const result = (try collect("(ma", 3, &registry, null, .expression, memory)) orelse return error.NoCompletion;
    try testing.expectEqual(@as(u32, 1), result.replace_start); // after "("
    try testing.expect(contains(result, "map"));
    try testing.expect(contains(result, "max"));
    // Everything offered matches the prefix.
    for (result.items) |item| try testing.expect(std.mem.startsWith(u8, item.label, "ma"));
}

test "completes after a single-term sigil" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // "$no": single-term call prefix "no".
    const result = (try collect("$no", 3, &registry, null, .expression, memory)) orelse return error.NoCompletion;
    try testing.expectEqual(@as(u32, 1), result.replace_start);
    try testing.expect(std.mem.startsWith(u8, result.items[0].label, "no"));
}

test "scope completion offers nothing with no bindings in scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // ":ma" is a scope reference but nothing is bound at top level: a result with
    // no items (not the vocabulary, and not null).
    const result = (try collect(":ma", 3, &registry, null, .expression, memory)) orelse return error.NoResult;
    try testing.expectEqual(@as(usize, 0), result.items.len);
}

test "scope completion offers a let binding after a colon" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // "(let total 0 (+ :t": completing ":t" inside the body offers `total`.
    const source = "(let total 0 (+ :t";
    const cursor: u32 = @intCast(source.len);
    const result = (try collect(source, cursor, &registry, null, .expression, memory)) orelse return error.NoResult;
    try testing.expect(contains(result, "total"));
    for (result.items) |item| try testing.expectEqual(Kind.variable, item.kind);
}

test "scope completion offers macro head params in a body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // "double x | (* :x": completing ":x" in the body offers the head param.
    // The body is EOF-terminated (a trailing `;` is optional), so source.len
    // sits right after ":x".
    const source = "double x | (* :x";
    const cursor: u32 = @intCast(source.len);
    const result = (try collect(source, cursor, &registry, null, .macro, memory)) orelse return error.NoResult;
    try testing.expect(contains(result, "x"));
}

test "scope completion in one macro's body doesn't offer a later macro's params" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // Nothing is typed after the ":" in double's body, so every name in scope is
    // offered; triple's `y` isn't in scope there.
    const source = "double x | * : 2 ;\ntriple y | * :y 3 ;";
    const cursor: u32 = 14;
    const result = (try collect(source, cursor, &registry, null, .macro, memory)) orelse return error.NoResult;
    try testing.expect(contains(result, "x"));
    try testing.expect(!contains(result, "y"));
}

test "suppresses completion inside a string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // Cursor inside the open string literal.
    try testing.expect((try collect("(f \"ma", 6, &registry, null, .expression, memory)) == null);
}

test "suppresses completion inside a comment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    try testing.expect((try collect("# ma", 4, &registry, null, .expression, memory)) == null);
}

test "empty prefix after an open paren offers the vocabulary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const result = (try collect("(", 1, &registry, null, .expression, memory)) orelse return error.NoCompletion;
    try testing.expectEqual(@as(u32, 1), result.replace_start);
    try testing.expect(result.items.len > 50); // the whole vocabulary
    try testing.expect(contains(result, "if"));
}

test "includes a workspace macro and dedupes against the vocabulary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    try index.indexSource(memory, "file:///lib.lishmacro", "myhelper x | :x ;");

    const result = (try collect("(my", 3, &registry, &index, .expression, memory)) orelse return error.NoCompletion;
    try testing.expect(contains(result, "myhelper"));

    // No label appears twice.
    for (result.items, 0..) |item, i| {
        for (result.items[i + 1 ..]) |other| {
            try testing.expect(!std.mem.eql(u8, item.label, other.label));
        }
    }
}

test "symbolic operator name is part of the prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    // "(?": prefix "?" should reach the random ops "?" and "?<".
    const result = (try collect("(?", 2, &registry, null, .expression, memory)) orelse return error.NoCompletion;
    try testing.expectEqual(@as(u32, 1), result.replace_start);
    try testing.expect(contains(result, "?"));
    try testing.expect(contains(result, "?<"));
}

test "a name that needs quotes is offered by its bare prefix and inserted quoted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();
    _ = try registry.loadVocabulary(
        \\[ { "name": "two words", "description": "spaced", "returns": "any",
        \\    "params": [ { "name": "x", "type": "any", "role": "value", "arity": "single" } ] } ]
    , null);

    const result = (try collect("(tw", 3, &registry, null, .expression, memory)) orelse return error.NoCompletion;
    for (result.items) |item| {
        if (!std.mem.eql(u8, item.label, "two words")) continue;
        try testing.expectEqualStrings("\"two words\" ${1:x}", item.snippet);
        return;
    }
    return error.TestExpectedItem;
}
