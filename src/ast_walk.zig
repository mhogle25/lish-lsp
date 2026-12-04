//! Position-indexed AST traversal shared by the LSP features.
//!
//! `collect` flattens a parse tree into source-ordered, role-tagged byte spans
//! that the semantic-tokens layer turns into LSP tokens. `nameAt` finds the
//! name the cursor is on, a bare word or a quoted call, for hover and
//! go-to-definition.
//!
//! Roles are *structural*: they say where a node sits in the tree (callable
//! position, argument, scope reference, ...), not what it resolves to. Mapping a
//! role to a concrete token type, including asking the registry whether an
//! operator is a keyword or a function, is the consumer's job. That keeps this
//! walker independent of any particular vocabulary.
//!
//! Comments live outside the AST (the lexer discards them), so they are not
//! produced here; callers fold in the spans from `parser.parseWithComments`.

const std = @import("std");
const lish = @import("lish");
const sorting = @import("sorting.zig");

const Allocator = std.mem.Allocator;
const ast = lish.ast;
const AstNode = ast.AstNode;

pub const Role = enum {
    /// Identifier in callable position (the id of an expression).
    operator,
    /// Quoted string literal.
    string,
    /// Numeric literal.
    number,
    /// Bare identifier used as a value (an argument, not a call).
    identifier,
    /// Identifier behind a `:` scope thunk.
    scope_ref,
    /// A leading `$` or `:` sigil. Brackets are intentionally omitted (clients
    /// theme those themselves).
    sigil,
    /// The name a definition introduces (a macro head's identifier). Emitted by
    /// `macro_walk`, not the expression walker.
    definition,
    /// A bound parameter name (a macro head's parameter). Emitted by
    /// `macro_walk`.
    parameter,
};

pub const RoleSpan = struct {
    role: Role,
    start: u32,
    end: u32,
};

/// Role-tagged spans of `root`, sorted by start.
pub fn collect(root: *const AstNode, allocator: Allocator) Allocator.Error![]RoleSpan {
    var spans: std.ArrayList(RoleSpan) = .empty;
    errdefer spans.deinit(allocator);

    try appendInto(root, &spans, allocator);

    const items = try spans.toOwnedSlice(allocator);
    sorting.sortByStart(RoleSpan, items);
    return items;
}

/// Like `collect` but unsorted and appending, so a caller can merge several walks and sort once.
pub fn appendInto(root: *const AstNode, spans: *std.ArrayList(RoleSpan), allocator: Allocator) Allocator.Error!void {
    try walkNode(root, spans, allocator);
}

fn append(spans: *std.ArrayList(RoleSpan), allocator: Allocator, role: Role, node: *const AstNode) Allocator.Error!void {
    try spans.append(allocator, .{ .role = role, .start = node.position.start, .end = node.position.end });
}

fn emitSigil(spans: *std.ArrayList(RoleSpan), allocator: Allocator, from: u32, to: u32) Allocator.Error!void {
    // A well-formed sigil never leaves an empty gap; this guards degenerate positions.
    if (to <= from) return;
    try spans.append(allocator, .{ .role = .sigil, .start = from, .end = to });
}

fn walkNode(node: *const AstNode, spans: *std.ArrayList(RoleSpan), allocator: Allocator) Allocator.Error!void {
    switch (node.body) {
        .expression => |expression| {
            // `[...]` and `{...}` get a synthetic id ("list"/"proc") with no
            // source text: skip the callable entirely, just walk the elements.
            const synthetic = expression.meta.meta_type == .list_literal or expression.meta.meta_type == .block_literal;
            if (!synthetic) {
                // A single-term call (`$id`) carries a leading `$` between the
                // expression start and its id.
                if (expression.meta.meta_type == .single_term)
                    try emitSigil(spans, allocator, node.position.start, expression.id.position.start);
                try walkCallable(expression.id, spans, allocator);
            }
            for (expression.args) |arg| try walkNode(arg, spans, allocator);
        },
        .value_literal => |value| try emitLiteral(node, value, spans, allocator),
        .scope_thunk => |inner| {
            try emitSigil(spans, allocator, node.position.start, inner.position.start);
            try walkScopeReference(inner, spans, allocator);
        },
        .err => {},
    }
}

fn walkCallable(id: *const AstNode, spans: *std.ArrayList(RoleSpan), allocator: Allocator) Allocator.Error!void {
    switch (id.body) {
        .value_literal => |value| switch (value) {
            .string => try append(spans, allocator, .operator, id),
            else => try emitLiteral(id, value, spans, allocator),
        },
        else => try walkNode(id, spans, allocator),
    }
}

fn emitLiteral(node: *const AstNode, value: lish.Value, spans: *std.ArrayList(RoleSpan), allocator: Allocator) Allocator.Error!void {
    // Once parsed, `quote` is the only thing separating a quoted string from a bare identifier.
    if (node.quote != null) {
        // The position already covers the quotes.
        try spans.append(allocator, .{
            .role = .string,
            .start = node.position.start,
            .end = node.position.end,
        });
        return;
    }
    switch (value) {
        .int, .float => try append(spans, allocator, .number, node),
        .string => try append(spans, allocator, .identifier, node),
        else => {},
    }
}

fn walkScopeReference(inner: *const AstNode, spans: *std.ArrayList(RoleSpan), allocator: Allocator) Allocator.Error!void {
    switch (inner.body) {
        .value_literal => |value| {
            if (value == .string and inner.quote == null)
                try append(spans, allocator, .scope_ref, inner)
            else
                try emitLiteral(inner, value, spans, allocator);
        },
        else => try walkNode(inner, spans, allocator),
    }
}

/// The bare identifier behind a `:` at `byte`, so a scope reference (`:x`) can be told from a call name (`x`).
pub fn scopeReferenceAt(root: *const AstNode, byte: u32) ?*const AstNode {
    if (byte < root.position.start or byte >= root.position.end) return null;

    switch (root.body) {
        .expression => |expression| {
            const synthetic = expression.meta.meta_type == .list_literal or expression.meta.meta_type == .block_literal;
            if (!synthetic) {
                if (scopeReferenceAt(expression.id, byte)) |hit| return hit;
            }
            for (expression.args) |arg| {
                if (scopeReferenceAt(arg, byte)) |hit| return hit;
            }
        },
        .scope_thunk => |inner| {
            if (byte >= inner.position.start and byte < inner.position.end and
                bareIdentifierName(inner) != null)
                return inner;
            if (scopeReferenceAt(inner, byte)) |hit| return hit;
        },
        else => {},
    }
    return null;
}

/// The name of an unquoted identifier, the form a scope reference or call name takes; null for any other node.
pub fn bareIdentifierName(node: *const AstNode) ?[]const u8 {
    if (node.quote != null) return null;
    return callName(node);
}

/// The name an expression's head calls, bare or quoted (`"two words" 5` calls `two words`); null for a computed head.
pub fn callName(head: *const AstNode) ?[]const u8 {
    const value = switch (head.body) {
        .value_literal => |value| value,
        else => return null,
    };
    return switch (value) {
        .string => |name| name,
        else => null,
    };
}

/// A name under the cursor and the node it is written in.
pub const NamedNode = struct {
    node: *const AstNode,
    name: []const u8,
};

/// The name at `byte`: a bare identifier anywhere, or a quoted string heading an expression (a quoted argument is text).
pub fn nameAt(root: *const AstNode, byte: u32) ?NamedNode {
    return nameWithin(root, byte, false);
}

fn nameWithin(node: *const AstNode, byte: u32, is_head: bool) ?NamedNode {
    if (byte < node.position.start or byte >= node.position.end) return null;

    switch (node.body) {
        .expression => |expression| {
            const synthetic = expression.meta.meta_type == .list_literal or expression.meta.meta_type == .block_literal;
            if (!synthetic) {
                if (nameWithin(expression.id, byte, true)) |hit| return hit;
            }
            for (expression.args) |arg| {
                if (nameWithin(arg, byte, false)) |hit| return hit;
            }
            return null;
        },
        .scope_thunk => |inner| return nameWithin(inner, byte, false),
        else => {},
    }

    const name = (if (is_head) callName(node) else bareIdentifierName(node)) orelse return null;
    return .{ .node = node, .name = name };
}

// Tests

const parser = lish.parser;

fn collectRoles(source: []const u8, allocator: Allocator) ![]RoleSpan {
    const root = try parser.parse(allocator, source);
    return collect(root, allocator);
}

test "operator, number, and identifier roles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(+ 1 foo)" -> operator "+", number "1", identifier "foo".
    const spans = try collectRoles("(+ 1 foo)", memory);
    try std.testing.expectEqual(@as(usize, 3), spans.len);
    try std.testing.expectEqual(Role.operator, spans[0].role);
    try std.testing.expectEqual(@as(u32, 1), spans[0].start);
    try std.testing.expectEqual(Role.number, spans[1].role);
    try std.testing.expectEqual(Role.identifier, spans[2].role);
    try std.testing.expectEqual(@as(u32, 5), spans[2].start);
}

test "string literal distinguished from identifier by quote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const spans = try collectRoles("(f \"hi\" bye)", memory);
    try std.testing.expectEqual(@as(usize, 3), spans.len);
    try std.testing.expectEqual(Role.operator, spans[0].role);
    try std.testing.expectEqual(Role.string, spans[1].role);
    try std.testing.expectEqual(Role.identifier, spans[2].role);
}

test "bareIdentifierName names an unquoted word and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try lish.parser.parse(arena.allocator(), "f \"hi\" bye 3");
    const expression = switch (root.body) {
        .expression => |expression| expression,
        else => return error.TestExpectedExpression,
    };
    try std.testing.expectEqualStrings("f", bareIdentifierName(expression.id) orelse return error.TestExpectedName);
    try std.testing.expectEqual(@as(?[]const u8, null), bareIdentifierName(expression.args[0]));
    try std.testing.expectEqualStrings("bye", bareIdentifierName(expression.args[1]) orelse return error.TestExpectedName);
    try std.testing.expectEqual(@as(?[]const u8, null), bareIdentifierName(expression.args[2]));
}

test "scope thunk emits a sigil then a scope_ref" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const spans = try collectRoles("(when :hp)", memory);
    // operator "when", sigil ":", scope_ref "hp"
    try std.testing.expectEqual(@as(usize, 3), spans.len);
    try std.testing.expectEqual(Role.operator, spans[0].role);
    try std.testing.expectEqual(Role.sigil, spans[1].role);
    try std.testing.expectEqual(@as(u32, 6), spans[1].start);
    try std.testing.expectEqual(@as(u32, 7), spans[1].end);
    try std.testing.expectEqual(Role.scope_ref, spans[2].role);
    try std.testing.expectEqual(@as(u32, 7), spans[2].start);
}

test "list-literal sugar emits no operator for its synthetic id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "[1 2]" is sugar for (list 1 2): the synthetic "list" id must not appear.
    const spans = try collectRoles("[1 2]", memory);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqual(Role.number, spans[0].role);
    try std.testing.expectEqual(Role.number, spans[1].role);
}

test "single-term call emits a sigil then an operator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const spans = try collectRoles("$now", memory);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqual(Role.sigil, spans[0].role);
    try std.testing.expectEqual(@as(u32, 0), spans[0].start);
    try std.testing.expectEqual(@as(u32, 1), spans[0].end);
    try std.testing.expectEqual(Role.operator, spans[1].role);
    try std.testing.expectEqual(@as(u32, 1), spans[1].start);
}

test "nameAt finds a call's name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const root = try parser.parse(memory, "(foo bar)");
    const hit = nameAt(root, 2) orelse return error.NoName; // inside "foo"
    try std.testing.expectEqualStrings("foo", hit.name);
    try std.testing.expectEqual(@as(u32, 1), hit.node.position.start);
}

test "nameAt finds a bare argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const root = try parser.parse(memory, "(foo bar)");
    const hit = nameAt(root, 6) orelse return error.NoName; // inside "bar"
    try std.testing.expectEqualStrings("bar", hit.name);
}

test "nameAt takes a quoted call name, but a quoted argument is only text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const root = try parser.parse(memory, "(\"foo\" \"bar\")");
    const hit = nameAt(root, 3) orelse return error.NoName; // inside "foo"
    try std.testing.expectEqualStrings("foo", hit.name);
    try std.testing.expect(nameAt(root, 9) == null); // inside "bar"
}

test "nameAt outside the tree, or on a bracket, returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const root = try parser.parse(memory, "(foo)");
    try std.testing.expect(nameAt(root, 99) == null);
    try std.testing.expect(nameAt(root, 0) == null);
}

test "scopeReferenceAt returns the bare identifier behind a colon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(when :hp)": ":" at 6, "hp" at [7,9).
    const root = try parser.parse(memory, "(when :hp)");
    const hit = scopeReferenceAt(root, 7) orelse return error.NoScopeRef; // inside "hp"
    try std.testing.expect(hit.body == .value_literal);
    try std.testing.expectEqualStrings("hp", hit.body.value_literal.string);
}

test "scopeReferenceAt is null on a bare identifier with no colon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(foo bar)": "bar" is a plain argument, not a scope reference.
    const root = try parser.parse(memory, "(foo bar)");
    try std.testing.expect(scopeReferenceAt(root, 6) == null);
}

test "scopeReferenceAt is null on a computed key but still descends into it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // ":(f x)": the ":" key is computed; the "f"/"x" inside are not scope refs.
    const root = try parser.parse(memory, ":(f x)");
    try std.testing.expect(scopeReferenceAt(root, 2) == null); // on "f"
    try std.testing.expect(scopeReferenceAt(root, 4) == null); // on "x"
}
