//! In-scope binding names for `:`-scope completion.
//!
//! Walks the binding-form ancestors of the cursor (`let`, `map`, `pipe`, ...),
//! reading each op's binding layout from its structured signature (param roles
//! `binding`/`body`, plus `binding_pairs` for `let`). A name introduced at an
//! earlier argument is in scope when the cursor sits in a later argument of the
//! same form, so it is offered there.

const std = @import("std");
const lish = @import("lish");
const ast_walk = @import("ast_walk.zig");
const lish_registry = @import("lish_registry.zig");

const Allocator = std.mem.Allocator;
const AstNode = lish.ast.AstNode;
const Signature = lish.Signature;
const Param = lish.Param;
const LishRegistry = lish_registry.LishRegistry;

/// Deduplicated; a caller may seed `names` first (e.g. with macro head parameters).
pub fn collectInto(
    root: *const AstNode,
    cursor: u32,
    registry: *const LishRegistry,
    names: *std.ArrayList([]const u8),
    allocator: Allocator,
) Allocator.Error!void {
    try walk(root, cursor, registry, names, allocator);
}

pub fn appendUnique(
    names: *std.ArrayList([]const u8),
    name: []const u8,
    allocator: Allocator,
) Allocator.Error!void {
    for (names.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    try names.append(allocator, name);
}

fn walk(
    node: *const AstNode,
    cursor: u32,
    registry: *const LishRegistry,
    names: *std.ArrayList([]const u8),
    allocator: Allocator,
) Allocator.Error!void {
    // End is inclusive: while typing, the cursor sits at the end of the (often
    // unclosed) node it is in.
    if (cursor < node.position.start or cursor > node.position.end) return;

    switch (node.body) {
        .expression => |expression| {
            const cursor_arg = argIndexAt(expression.args, cursor);
            if (ast_walk.callName(expression.id)) |name| {
                if (registry.registry.getOperation(name)) |op| {
                    try collectBindings(op.signature, expression.args, cursor_arg, names, allocator);
                }
            }
            if (cursor_arg) |i| {
                try walk(expression.args[i], cursor, registry, names, allocator);
            } else {
                try walk(expression.id, cursor, registry, names, allocator);
            }
        },
        .scope_thunk => |inner| try walk(inner, cursor, registry, names, allocator),
        else => {},
    }
}

fn argIndexAt(args: []const *const AstNode, cursor: u32) ?usize {
    for (args, 0..) |arg, i| {
        if (cursor >= arg.position.start and cursor <= arg.position.end) return i;
    }
    return null;
}

fn collectBindings(
    signature: Signature,
    args: []const *const AstNode,
    cursor_arg: ?usize,
    names: *std.ArrayList([]const u8),
    allocator: Allocator,
) Allocator.Error!void {
    // A binding at argument `i` is in scope when `i` is before `cursor_arg`.
    const cursor_index = cursor_arg orelse return;
    if (!hasBinding(signature)) return;

    if (signature.binding_pairs) {
        // `let name value ... body`: a name at even index `i` (whose value is at
        // `i + 1`) is in scope in any later argument except its own value slot.
        var i: usize = 0;
        while (i < cursor_index and i + 1 < args.len) : (i += 2) {
            if (i + 1 != cursor_index) try appendArg(args[i], names, allocator);
        }
        return;
    }

    const roles = try allocator.alloc(Param.Role, args.len);
    defer allocator.free(roles);
    assignRoles(signature.params, args.len, roles);
    var i: usize = 0;
    while (i < cursor_index) : (i += 1) {
        if (roles[i] == .binding) try appendArg(args[i], names, allocator);
    }
}

fn hasBinding(signature: Signature) bool {
    for (signature.params) |param| {
        if (param.role == .binding) return true;
    }
    return false;
}

fn assignRoles(params: []const Param, arg_count: usize, roles: []Param.Role) void {
    // Accounts for an absent leading optional and a trailing variadic.
    const count = @min(arg_count, roles.len);
    for (roles[0..count]) |*role| role.* = .value;

    var non_optional: usize = 0;
    for (params) |param| {
        if (param.arity != .optional) non_optional += 1;
    }
    const optional_present = arg_count > non_optional;

    var arg: usize = 0;
    for (params) |param| {
        if (arg >= count) break;
        if (param.arity == .optional and !optional_present) continue;
        roles[arg] = param.role;
        arg += 1;
        if (param.arity == .variadic) {
            while (arg < count) : (arg += 1) roles[arg] = param.role;
        }
    }
}

fn appendArg(
    arg: *const AstNode,
    names: *std.ArrayList([]const u8),
    allocator: Allocator,
) Allocator.Error!void {
    const name = ast_walk.bareIdentifierName(arg) orelse return;
    try appendUnique(names, name, allocator);
}

// Tests

const testing = std.testing;
const parser = lish.parser;

fn namesAt(source: []const u8, cursor: u32, allocator: Allocator) ![]const []const u8 {
    var registry = try LishRegistry.init(allocator);
    defer registry.deinit();
    const root = try parser.parse(allocator, source);
    var names: std.ArrayList([]const u8) = .empty;
    try collectInto(root, cursor, &registry, &names, allocator);
    return names.items;
}

fn has(names: []const []const u8, name: []const u8) bool {
    for (names) |existing| {
        if (std.mem.eql(u8, existing, name)) return true;
    }
    return false;
}

test "let binding is in scope in the body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(let n 5 (+ :n))": cursor inside the body, on the "n" of ":n".
    const source = "(let n 5 (+ :n))";
    const cursor: u32 = @intCast(std.mem.find(u8, source, ":n").? + 1);
    const names = try namesAt(source, cursor, memory);
    try testing.expect(has(names, "n"));
}

test "later let binding sees earlier ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(let a 1 b (+ :a) :b)": cursor in b's value, should see a (not b).
    const source = "(let a 1 b (+ :a) :b)";
    const cursor: u32 = @intCast(std.mem.find(u8, source, ":a").? + 1);
    const names = try namesAt(source, cursor, memory);
    try testing.expect(has(names, "a"));
    try testing.expect(!has(names, "b"));
}

test "map binds name in its body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(map x [1 2] (* :x 2))": cursor on ":x" inside the body.
    const source = "(map x [1 2] (* :x 2))";
    const cursor: u32 = @intCast(std.mem.find(u8, source, ":x").? + 1);
    const names = try namesAt(source, cursor, memory);
    try testing.expect(has(names, "x"));
}

test "reduce binds both accumulator and item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(reduce acc 0 it [1 2] (+ :acc :it))": both in scope in the body.
    const source = "(reduce acc 0 it [1 2] (+ :acc :it))";
    const cursor: u32 = @intCast(std.mem.find(u8, source, ":acc").? + 1);
    const names = try namesAt(source, cursor, memory);
    try testing.expect(has(names, "acc"));
    try testing.expect(has(names, "it"));
}

test "nested forms accumulate scopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // outer let binds `total`, inner map binds `x`; both visible in the inner body.
    const source = "(let total 0 (map x [1 2] (+ :x :total)))";
    const cursor: u32 = @intCast(std.mem.find(u8, source, ":x").? + 1);
    const names = try namesAt(source, cursor, memory);
    try testing.expect(has(names, "x"));
    try testing.expect(has(names, "total"));
}

test "binding is not in scope in the source argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // In "(map x :here (* 2))" the cursor in arg1 (the list/source) is index 1 >
    // 0, so x is offered, an accepted minor over-offer. But on the name itself
    // (arg0) nothing is in scope.
    const source = "(map x [1] (* 2))";
    const cursor: u32 = @intCast(std.mem.find(u8, source, "x").?); // on the binding name
    const names = try namesAt(source, cursor, memory);
    try testing.expect(!has(names, "x"));
}

test "non-binding op contributes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const source = "(+ 1 (* 2 3))";
    const names = try namesAt(source, 8, memory);
    try testing.expectEqual(@as(usize, 0), names.len);
}

test "a binding past the sixteenth argument is still in scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    var vocabulary: std.Io.Writer.Allocating = .init(memory);
    try vocabulary.writer.writeAll("[{\"name\":\"wide\",\"params\":[");
    for (0..17) |number| try vocabulary.writer.print("{{\"name\":\"v{d}\"}},", .{number});
    try vocabulary.writer.writeAll("{\"name\":\"name\",\"role\":\"binding\"},{\"name\":\"body\",\"role\":\"body\"}]}]");
    _ = try registry.loadVocabulary(vocabulary.written(), null);

    const source = "wide 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 x (+ :x 1)";
    const root = try parser.parse(memory, source);
    const cursor: u32 = @intCast(std.mem.findLast(u8, source, ":x").? + 1);
    var names_list: std.ArrayList([]const u8) = .empty;
    try collectInto(root, cursor, &registry, &names_list, memory);
    const names = names_list.items;
    try testing.expect(has(names, "x"));
}

test "a binding op called by its quoted name still binds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const source = "(\"let\" n 5 (+ :n))";
    const cursor: u32 = @intCast(std.mem.find(u8, source, ":n").? + 1);
    const names = try namesAt(source, cursor, memory);
    try testing.expect(has(names, "n"));
}
