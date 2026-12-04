//! `textDocument/signatureHelp`: show the call signature and highlight the
//! parameter the cursor is currently filling.
//!
//! Finds the innermost call expression the cursor sits in (past the op name, in
//! the argument region), reads the op's structured signature, and reports the
//! active parameter as the count of arguments already completed before the
//! cursor (clamped onto the last parameter, so a variadic stays highlighted).

const std = @import("std");
const lish = @import("lish");
const lish_registry = @import("lish_registry.zig");
const ast_walk = @import("ast_walk.zig");
const macro_walk = @import("macro_walk.zig");
const Language = @import("semantic_tokens.zig").Language;

const Allocator = std.mem.Allocator;
const AstNode = lish.ast.AstNode;
const LishRegistry = lish_registry.LishRegistry;

/// Signature help for one call. `params` are the parameter display names (the
/// client highlights `params[active]` within `label`).
pub const Help = struct {
    label: []const u8,
    params: []const []const u8,
    active: u32,
};

const Operation = lish.Operation;
const Macro = lish.Macro;

const Definition = union(enum) {
    operation: Operation,
    macro: *const Macro,
};

const Call = struct {
    name: []const u8,
    definition: Definition,
    active: u32,
};

const Rendered = struct {
    label: []const u8,
    params: []const []const u8,
};

/// null when the cursor isn't inside a known call's arguments.
pub fn at(
    source: []const u8,
    cursor: u32,
    registry: *const LishRegistry,
    language: Language,
    allocator: Allocator,
) Allocator.Error!?Help {
    const found = switch (language) {
        .expression => findCall(try lish.parser.parse(allocator, source), cursor, registry),
        .macro => try findMacroCall(source, cursor, registry, allocator),
    };
    const call = found orelse return null;
    const rendered = switch (call.definition) {
        .operation => |op| try renderOperation(allocator, op, call.name),
        .macro => |macro| try renderMacro(allocator, macro),
    };

    const active: u32 = if (rendered.params.len == 0) 0 else @min(call.active, @as(u32, @intCast(rendered.params.len - 1)));
    return .{ .label = rendered.label, .params = rendered.params, .active = active };
}

fn renderOperation(allocator: Allocator, op: Operation, name: []const u8) Allocator.Error!Rendered {
    var label: std.Io.Writer.Allocating = .init(allocator);
    op.signature.render(&label.writer, name) catch return error.OutOfMemory;
    const params = try allocator.alloc([]const u8, op.signature.params.len);
    for (op.signature.params, 0..) |param, i| params[i] = param.name;
    return .{ .label = label.written(), .params = params };
}

fn renderMacro(allocator: Allocator, macro: *const Macro) Allocator.Error!Rendered {
    var label: std.Io.Writer.Allocating = .init(allocator);
    macro.writeSignature(&label.writer) catch return error.OutOfMemory;
    const params = try allocator.alloc([]const u8, macro.parameters.len);
    for (macro.parameters, 0..) |param, i| params[i] = param.id;
    return .{ .label = label.written(), .params = params };
}

fn definitionOf(registry: *const LishRegistry, name: []const u8) ?Definition {
    if (registry.registry.getOperation(name)) |op| return .{ .operation = op };
    if (registry.registry.getMacro(name)) |macro| return .{ .macro = macro };
    return null;
}

fn findMacroCall(source: []const u8, cursor: u32, registry: *const LishRegistry, allocator: Allocator) Allocator.Error!?Call {
    const module = try lish.macro_parser.parseMacroModule(allocator, source);
    const macro = macro_walk.bodyHolding(module, cursor) orelse return null;
    return findCall(macro.body, cursor, registry);
}

fn findCall(node: *const AstNode, cursor: u32, registry: *const LishRegistry) ?Call {
    if (!containsCursor(node, cursor)) return null;

    switch (node.body) {
        .expression => |expression| {
            // Prefer the innermost call: recurse into the argument holding the
            // cursor, then into the id (a parenthesized call sits in the id slot
            // of its enclosing top-level/single-term expression).
            if (argIndexAt(expression.args, cursor)) |i| {
                if (findCall(expression.args[i], cursor, registry)) |deeper| return deeper;
            }
            if (containsCursor(expression.id, cursor)) {
                if (findCall(expression.id, cursor, registry)) |deeper| return deeper;
            }
            // This call applies once the cursor is past the op name (in the args).
            if (cursor > expression.id.position.end) {
                if (ast_walk.callName(expression.id)) |name| {
                    if (definitionOf(registry, name)) |definition| {
                        return .{ .name = name, .definition = definition, .active = activeParam(expression.args, cursor) };
                    }
                }
            }
            return null;
        },
        .scope_thunk => |inner| return findCall(inner, cursor, registry),
        else => return null,
    }
}

fn containsCursor(node: *const AstNode, cursor: u32) bool {
    // A call closed by the wrong bracket still holds a cursor just past it.
    if (cursor < node.position.start) return false;
    if (cursor <= node.position.end) return true;
    return switch (node.body) {
        .expression => |expression| expression.close_err != null,
        else => false,
    };
}

fn argIndexAt(args: []const *const AstNode, cursor: u32) ?usize {
    for (args, 0..) |arg, i| {
        if (containsCursor(arg, cursor)) return i;
    }
    return null;
}

fn activeParam(args: []const *const AstNode, cursor: u32) u32 {
    // An argument ending at the cursor is still being typed.
    var count: u32 = 0;
    for (args) |arg| {
        if (arg.position.end < cursor) count += 1;
    }
    return count;
}

// Tests

const testing = std.testing;

fn helpAt(source: []const u8, cursor: u32, allocator: Allocator) !?Help {
    var registry = try LishRegistry.init(allocator);
    defer registry.deinit();
    return at(source, cursor, &registry, .expression, allocator);
}

test "active parameter advances with the cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(clamp 0 10 )": `clamp x low high`; cursor in the third argument slot.
    const source = "(clamp 0 10 ";
    const help = (try helpAt(source, @intCast(source.len), memory)) orelse return error.NoHelp;
    try testing.expectEqualStrings("clamp x low high", help.label);
    try testing.expectEqual(@as(u32, 2), help.active); // on "high"
}

test "first parameter right after the op name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const source = "(clamp ";
    const help = (try helpAt(source, @intCast(source.len), memory)) orelse return error.NoHelp;
    try testing.expectEqual(@as(u32, 0), help.active);
    try testing.expectEqual(@as(usize, 3), help.params.len);
}

test "innermost call wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(+ 1 (clamp 0 ": cursor inside the inner clamp call (`clamp x low high`).
    const source = "(+ 1 (clamp 0 ";
    const help = (try helpAt(source, @intCast(source.len), memory)) orelse return error.NoHelp;
    try testing.expectEqualStrings("clamp x low high", help.label);
    try testing.expectEqual(@as(u32, 1), help.active); // on "low"
}

test "variadic parameter stays highlighted past the named ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(+ 1 2 3 ": `+ a b ...`; the 3rd+ args clamp onto the last param.
    const source = "(+ 1 2 3 ";
    const help = (try helpAt(source, @intCast(source.len), memory)) orelse return error.NoHelp;
    try testing.expectEqual(@as(u32, 1), help.active); // clamped onto "b"
}

test "cursor on the op name yields no help" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // "(clam": still typing the op name.
    try testing.expect((try helpAt("(clam", 5, memory)) == null);
}

test "unknown op yields no help" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    try testing.expect((try helpAt("(nope 1 ", 8, memory)) == null);
}

test "help stays on a call closed by the wrong bracket while the cursor sits in the space after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const help = (try helpAt("(f (clamp 0 10 ]  3)", 17, arena.allocator())) orelse return error.NoHelp;
    try testing.expectEqualStrings("clamp x low high", help.label);
    try testing.expectEqual(@as(u32, 2), help.active);
}

test "in a macro module, help comes from the macro whose body holds the cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const source = "first x | + :x 1 ;\nsecond y | clamp :y 0 1 ;";
    const cursor: u32 = @intCast((std.mem.find(u8, source, ":y 0") orelse return error.TestPieceMissing) + 3);
    const help = (try at(source, cursor, &registry, .macro, memory)) orelse return error.NoHelp;
    try testing.expectEqualStrings("clamp x low high", help.label);
    try testing.expectEqual(@as(u32, 1), help.active);
}

test "findCall returns the operation it matched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const source = "(+ 1 ";
    const root = try lish.parser.parse(memory, source);
    const call = findCall(root, @intCast(source.len), &registry) orelse return error.NoCall;
    try testing.expectEqualStrings("+", call.name);
    try testing.expectEqual(@as(u32, 1), call.active);
    try testing.expect(call.definition == .operation);
    const op = registry.registry.getOperation("+").?;
    try testing.expectEqualStrings(op.description, call.definition.operation.description);
}

test "findCall returns the macro it matched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const source = "(clamp 0 10 ";
    const root = try lish.parser.parse(memory, source);
    const call = findCall(root, @intCast(source.len), &registry) orelse return error.NoCall;
    try testing.expect(call.definition == .macro);
    try testing.expectEqual(registry.registry.getMacro("clamp").?, call.definition.macro);
    const help = (try at(source, @intCast(source.len), &registry, .expression, memory)) orelse return error.NoHelp;
    try testing.expectEqualStrings("clamp x low high", help.label);
}

test "a quoted call name gets its signature help" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();
    _ = try registry.loadVocabulary(
        \\[ { "name": "two words", "description": "spaced", "returns": "any",
        \\    "params": [ { "name": "x", "type": "any", "role": "value", "arity": "single" } ] } ]
    , null);

    const source = "(\"two words\" ";
    const help = (try at(source, @intCast(source.len), &registry, .expression, memory)) orelse return error.NoHelp;
    try testing.expectEqual(@as(u32, 0), help.active);
    try testing.expectEqual(@as(usize, 1), help.params.len);
}
