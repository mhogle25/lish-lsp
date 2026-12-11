//! The server's view of the lish vocabulary.
//!
//! Wraps a live `lish.Registry` populated with the builtins, the random
//! fragment, and the bundled stdlib macros: exactly the names a plain `lish`
//! host knows out of the box. Tooling (semantic tokens, hover) asks this what a
//! given identifier *is* so highlighting and docs are driven by the real
//! registry rather than a hard-coded keyword list.
//!
//! A custom host with its own DSL would build its own registry the same way and
//! hand it here; nothing below is specific to the standard vocabulary.

const std = @import("std");
const lish = @import("lish");
const snippet = @import("snippet.zig");

const Allocator = std.mem.Allocator;
const Registry = lish.Registry;
const Operation = lish.Operation;
const Macro = lish.Macro;
const OperationEntry = lish.introspect.OperationEntry;

/// Op categories whose members read as control structure rather than function
/// calls, so editors should theme them like language keywords. Derived from the
/// registry's own category stamps, not a name list, so new ops in these groups
/// pick up keyword styling for free.
const KEYWORD_CATEGORIES = [_][]const u8{ "control", "binding", "sequencing" };

/// What an identifier in callable position resolves to. Drives the token type
/// the highlighter emits for an operator.
pub const OperatorClass = enum {
    /// A builtin in a keyword-like category (`if`, `let`, `loop`, ...).
    keyword,
    /// Any other builtin operation.
    function,
    /// A stdlib (or host) macro.
    macro,
    /// Not a known op or macro: a local binding, a user macro defined in the
    /// document, or a typo. Themed like a plain identifier.
    unknown,
};

/// A resolved vocabulary entry, for hover. Signatures for macros are rendered
/// on demand into the owning registry's arena.
pub const Symbol = struct {
    kind: enum { operation, macro },
    name: []const u8,
    signature: []const u8,
    /// One-line summary: an op's metadata description, or a macro's cleaned `##`
    /// docstring. Empty when none.
    description: []const u8,
    category: ?[]const u8,
};

fn classifyOp(op: Operation) OperatorClass {
    if (op.category) |category| {
        for (KEYWORD_CATEGORIES) |keyword_category| {
            if (std.mem.eql(u8, category, keyword_category)) return .keyword;
        }
    }
    return .function;
}

fn vocabularyNoop(args: lish.Args) lish.exec.ExecutionError!?lish.Value {
    // Host vocabulary ops are metadata only: the server reads them and never runs them.
    _ = args;
    return null;
}

fn outOfMemoryOrPanic(registry: *const Registry, err: lish.exec.RegisterOperationError) Allocator.Error {
    // lish's own vocabulary is fixed, so a refused name in it is a bug in lish.
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => |refusal| std.debug.panic("lish's vocabulary was refused: {s} '{s}'", .{ @errorName(refusal), registry.refused_name orelse "" }),
    };
}

/// The core ops and the stdlib, frozen, on the heap: the parent of `initChild` and `initConfigChild`.
pub fn makeShared(allocator: Allocator) Allocator.Error!*Registry {
    const shared = try allocator.create(Registry);
    errdefer allocator.destroy(shared);
    shared.* = Registry.init(allocator);
    errdefer shared.deinit(allocator);

    lish.repl.registerCoreAndStdlib(shared, allocator) catch |err| return outOfMemoryOrPanic(shared, err);
    shared.freeze();
    return shared;
}

pub fn destroyShared(allocator: Allocator, shared: *Registry) void {
    shared.deinit(allocator);
    allocator.destroy(shared);
}

fn childOf(allocator: Allocator, shared: *const Registry) Registry {
    // `makeShared` always freezes, so an unfrozen parent is a bug in lish-lsp.
    return Registry.initChild(allocator, shared) catch |err| switch (err) {
        error.ParentNotFrozen => std.debug.panic("lish-lsp's shared registry was not frozen", .{}),
    };
}

fn renderSignature(allocator: Allocator, op: Operation, name: []const u8) Allocator.Error![]const u8 {
    var signature: std.Io.Writer.Allocating = .init(allocator);
    // The only way writing into an allocating buffer fails is running out of memory.
    op.signature.render(&signature.writer, name, allocator) catch return error.OutOfMemory;
    return signature.written();
}

fn macroSignature(allocator: Allocator, macro: *const Macro) Allocator.Error![]const u8 {
    var signature: std.Io.Writer.Allocating = .init(allocator);
    macro.writeSignature(&signature.writer) catch return error.OutOfMemory;
    return signature.written();
}

fn opSnippet(allocator: Allocator, op: Operation, name: []const u8) Allocator.Error![]const u8 {
    // Optional parameters get no placeholder; the user adds them.
    var builder = try snippet.Builder.init(allocator, name);
    for (op.signature.params) |param| {
        if (param.arity == .optional) continue;
        try builder.add(param.name);
    }
    return builder.finish();
}

fn macroSnippet(allocator: Allocator, macro: *const Macro, name: []const u8) Allocator.Error![]const u8 {
    var builder = try snippet.Builder.init(allocator, name);
    for (macro.parameters) |param| try builder.add(param.id);
    return builder.finish();
}

pub const LishRegistry = struct {
    registry: Registry,
    allocator: Allocator,
    /// Throwaway config bound to the repl-config ops in the config-file variant
    /// (their metadata is read; they are never executed). Heap-allocated for a
    /// stable address. Null in the standard variant.
    config: ?*lish.repl.ReplConfig = null,

    /// A standalone registry with lish's script vocabulary.
    pub fn init(allocator: Allocator) Allocator.Error!LishRegistry {
        var registry = Registry.init(allocator);
        errdefer registry.deinit(allocator);

        const standalone = [_]lish.RegistryFragment{&lish.repl.registerCoreAndStdlib} ++ lish.repl.SCRIPT_FRAGMENTS;
        lish.loadFragments(&registry, allocator, &standalone) catch |err| return outOfMemoryOrPanic(&registry, err);

        return .{ .registry = registry, .allocator = allocator };
    }

    /// lish's script vocabulary, as a child of `shared` (from `makeShared`).
    pub fn initChild(allocator: Allocator, shared: *const Registry) Allocator.Error!LishRegistry {
        var registry = childOf(allocator, shared);
        errdefer registry.deinit(allocator);

        lish.loadFragments(&registry, allocator, &lish.repl.SCRIPT_FRAGMENTS) catch |err| return outOfMemoryOrPanic(&registry, err);
        return .{ .registry = registry, .allocator = allocator };
    }

    /// lish's config-file vocabulary, as a child of `shared` (from `makeShared`).
    pub fn initConfigChild(allocator: Allocator, shared: *const Registry) Allocator.Error!LishRegistry {
        var registry = childOf(allocator, shared);
        errdefer registry.deinit(allocator);

        const config = try allocator.create(lish.repl.ReplConfig);
        errdefer allocator.destroy(config);
        config.* = lish.repl.ReplConfig.init(allocator);
        errdefer config.deinit();

        lish.repl.registerConfigOps(&registry, config, allocator) catch |err| return outOfMemoryOrPanic(&registry, err);
        return .{ .registry = registry, .allocator = allocator, .config = config };
    }

    pub fn deinit(self: *LishRegistry) void {
        self.registry.deinit(self.allocator);
        if (self.config) |config| {
            config.deinit();
            self.allocator.destroy(config);
        }
    }

    pub const VocabularyError = std.json.ParseError(std.json.Scanner) || error{RegistryFrozen};

    /// A name already known is skipped, so a host can't shadow the core; on a parse error `failure_offset` gets the byte where it stopped.
    pub fn loadVocabulary(self: *LishRegistry, json_bytes: []const u8, failure_offset: ?*usize) VocabularyError!usize {
        var scanner = std.json.Scanner.initCompleteInput(self.allocator, json_bytes);
        defer scanner.deinit();
        var position: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&position);

        const arena = self.registry.macroAllocator();
        const entries = std.json.parseFromTokenSourceLeaky([]const OperationEntry, arena, &scanner, .{ .allocate = .alloc_always }) catch |err| {
            if (failure_offset) |offset| offset.* = position.getByteOffset();
            return err;
        };

        var count: usize = 0;
        for (entries) |entry| {
            if (self.registry.getOperation(entry.name) != null) continue;
            if (self.registry.getMacro(entry.name) != null) continue;

            const params = try arena.alloc(lish.Param, entry.params.len);
            for (entry.params, params) |source, *param| param.* = .{
                .name = source.name,
                .type = source.type.lish_type,
                .role = source.role,
                .arity = source.arity,
            };

            var op = lish.Operation.fromFn(vocabularyNoop, .{
                .signature = .{
                    .params = params,
                    .returns = entry.returns.lish_type,
                    .binding_pairs = entry.binding_pairs orelse false,
                },
                .description = entry.description,
            });
            op.category = entry.category;

            self.registry.registerOperation(self.allocator, entry.name, op) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.RegistryFrozen => return error.RegistryFrozen,
                error.OperationAlreadyDefined, error.NameIsMacro => continue,
            };
            count += 1;
        }
        return count;
    }

    pub fn classifyOperator(self: *const LishRegistry, name: []const u8) OperatorClass {
        if (self.registry.getOperation(name)) |op| return classifyOp(op);
        if (self.registry.getMacro(name) != null) return .macro;
        return .unknown;
    }

    /// A completion candidate drawn from the vocabulary. `class` is never
    /// `.unknown` (only registered names are enumerated).
    pub const Candidate = struct {
        name: []const u8,
        class: OperatorClass,
        /// Call signature, e.g. `clamp x low high`.
        detail: []const u8,
        /// One-line summary; empty for macros (which carry none).
        documentation: []const u8,
        /// LSP snippet body, e.g. `clamp ${1:x} ${2:low} ${3:high}`.
        snippet: []const u8,
    };

    /// Signatures, snippets and `out`'s storage go in `allocator`, a request's arena.
    pub fn collectMatching(
        self: *const LishRegistry,
        prefix: []const u8,
        out: *std.ArrayList(Candidate),
        allocator: Allocator,
    ) Allocator.Error!void {
        var op_it = self.registry.operationIterator();
        while (op_it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            const op = entry.value_ptr.*;
            try out.append(allocator, .{
                .name = name,
                .class = classifyOp(op),
                .detail = try renderSignature(allocator, op, name),
                .documentation = op.description,
                .snippet = try opSnippet(allocator, op, name),
            });
        }

        var macro_it = self.registry.macroIterator();
        while (macro_it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            const macro = entry.value_ptr.*;
            try out.append(allocator, .{
                .name = name,
                .class = .macro,
                .detail = try macroSignature(allocator, macro),
                .documentation = "",
                .snippet = try macroSnippet(allocator, macro, name),
            });
        }
    }

    /// The signature goes in `allocator`, a request's arena.
    pub fn lookup(self: *const LishRegistry, allocator: Allocator, name: []const u8) Allocator.Error!?Symbol {
        if (self.registry.getOperation(name)) |op| {
            return .{
                .kind = .operation,
                .name = name,
                .signature = try renderSignature(allocator, op, name),
                .description = op.description,
                .category = op.category,
            };
        }
        if (self.registry.getMacro(name)) |macro| {
            return .{
                .kind = .macro,
                .name = name,
                .signature = try macroSignature(allocator, macro),
                .description = macro.description,
                .category = null,
            };
        }
        return null;
    }
};

test "classifyOperator distinguishes keyword, function, macro, unknown" {
    var registry = try LishRegistry.init(std.testing.allocator);
    defer registry.deinit();

    try std.testing.expectEqual(OperatorClass.keyword, registry.classifyOperator("if"));
    try std.testing.expectEqual(OperatorClass.keyword, registry.classifyOperator("let"));
    try std.testing.expectEqual(OperatorClass.function, registry.classifyOperator("+"));
    try std.testing.expectEqual(OperatorClass.unknown, registry.classifyOperator("definitely-not-an-op"));
}

test "lookup returns operation signature and description" {
    var registry = try LishRegistry.init(std.testing.allocator);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const symbol = (try registry.lookup(arena.allocator(), "+")) orelse return error.MissingSymbol;
    try std.testing.expectEqual(@as(@TypeOf(symbol.kind), .operation), symbol.kind);
    try std.testing.expect(symbol.signature.len > 0);
    try std.testing.expect(symbol.description.len > 0);
}

test "lookup of unknown name returns null" {
    var registry = try LishRegistry.init(std.testing.allocator);
    defer registry.deinit();

    try std.testing.expect((try registry.lookup(std.testing.allocator, "definitely-not-an-op")) == null);
}

test "collectMatching returns prefix-matching ops and macros" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    var out: std.ArrayList(LishRegistry.Candidate) = .empty;
    try registry.collectMatching("cl", &out, memory);

    // "clamp" / "clamp01" are stdlib macros; everything returned starts with "cl".
    try std.testing.expect(out.items.len > 0);
    var saw_clamp = false;
    for (out.items) |candidate| {
        try std.testing.expect(std.mem.startsWith(u8, candidate.name, "cl"));
        if (std.mem.eql(u8, candidate.name, "clamp")) saw_clamp = true;
    }
    try std.testing.expect(saw_clamp);
}

test "loadVocabulary merges host ops with structured param roles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const json =
        \\[
        \\  { "name": "each", "category": "host", "description": "Iterate.",
        \\    "signature": "each item list body -> $none", "returns": "none",
        \\    "params": [
        \\      { "name": "item", "role": "binding", "arity": "single" },
        \\      { "name": "list", "role": "value", "arity": "single" },
        \\      { "name": "body", "role": "body", "arity": "single" }
        \\    ] }
        \\]
    ;
    const merged = try registry.loadVocabulary(json, null);
    try std.testing.expectEqual(@as(usize, 1), merged);

    // Visible as a known operator (so semantic tokens stop flagging it unknown).
    try std.testing.expectEqual(OperatorClass.function, registry.classifyOperator("each"));

    // Hover re-renders the signature from the structured params + description.
    const symbol = (try registry.lookup(memory, "each")) orelse return error.MissingSymbol;
    try std.testing.expectEqualStrings("each item list body -> $none", symbol.signature);
    try std.testing.expectEqualStrings("Iterate.", symbol.description);

    // The fidelity point: param roles survive, so scope/binding analysis works.
    const op = registry.registry.getOperation("each").?;
    try std.testing.expectEqual(lish.Param.Role.binding, op.signature.params[0].role);
    try std.testing.expectEqual(lish.Param.Role.value, op.signature.params[1].role);
    try std.testing.expectEqual(lish.Param.Role.body, op.signature.params[2].role);
}

test "loadVocabulary round-trips param and return types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const json =
        \\[
        \\  { "name": "clampish", "category": "host", "description": "Clamp.",
        \\    "signature": "x", "returns": { "one_of": [ { "name": "number", "one_of": [ "int", "float" ] }, "none" ] },
        \\    "params": [
        \\      { "name": "lo", "type": { "name": "number", "one_of": [ "int", "float" ] }, "role": "value", "arity": "single" },
        \\      { "name": "x", "type": { "name": "any", "one_of": [ "string", "int", "float", "list" ] }, "role": "value", "arity": "single" }
        \\    ] }
        \\]
    ;
    try std.testing.expectEqual(@as(usize, 1), try registry.loadVocabulary(json, null));

    // Structured types survive the dump -> parse -> render round-trip.
    const symbol = (try registry.lookup(memory, "clampish")) orelse return error.MissingSymbol;
    try std.testing.expectEqualStrings("clampish lo:number x -> number|$none", symbol.signature);

    const op = registry.registry.getOperation("clampish").?;
    const low_type = op.signature.params[0].type.one_of;
    try std.testing.expectEqualStrings("number", low_type.name.?);
    try std.testing.expectEqualSlices(lish.LishType, &.{ .int, .float }, low_type.members);
    try std.testing.expect(try op.signature.params[1].type.sameAs(.any, std.testing.allocator));
}

test "loadVocabulary does not shadow a builtin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const merged = try registry.loadVocabulary(
        \\[ { "name": "map", "description": "evil override", "params": [] } ]
    , null);
    try std.testing.expectEqual(@as(usize, 0), merged);
    const symbol = (try registry.lookup(memory, "map")).?;
    try std.testing.expect(!std.mem.eql(u8, symbol.description, "evil override"));
}

test "loadVocabulary loads every name, since a script can call any name by quoting it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    const merged = try registry.loadVocabulary(
        \\[ { "name": "", "description": "empty", "params": [] },
        \\  { "name": "two words", "description": "spaced", "params": [] } ]
    , null);
    try std.testing.expectEqual(@as(usize, 2), merged);
    const empty = (try registry.lookup(memory, "")) orelse return error.MissingSymbol;
    try std.testing.expectEqualStrings("empty", empty.description);
    const spaced = (try registry.lookup(memory, "two words")) orelse return error.MissingSymbol;
    try std.testing.expectEqualStrings("spaced", spaced.description);
}

test "completion and hover render into the request's memory, so the registry's arena doesn't grow with each request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try LishRegistry.init(arena.allocator());
    defer registry.deinit();

    var request = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer request.deinit();
    const before = registry.registry.macro_arena.queryCapacity();
    for (0..50) |_| {
        var candidates: std.ArrayList(LishRegistry.Candidate) = .empty;
        try registry.collectMatching("", &candidates, request.allocator());
        try std.testing.expect(candidates.items.len > 100);
        for (0..40) |_| {
            _ = try registry.lookup(request.allocator(), "map");
            _ = try registry.lookup(request.allocator(), "kvget");
        }
        _ = request.reset(.retain_capacity);
    }
    try std.testing.expectEqual(before, registry.registry.macro_arena.queryCapacity());
}

test "loadVocabulary rejects malformed JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    try std.testing.expectError(error.SyntaxError, registry.loadVocabulary("[{\"name\" \"x\"}]", null));
}

test "loadVocabulary refuses an unknown role, arity, type or field, and says where it stopped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try LishRegistry.init(arena.allocator());
    defer registry.deinit();

    const cases = [_]struct { json: []const u8, expected: anyerror, stopped_after: []const u8 }{
        .{ .json = "[{\"name\":\"each\",\"params\":[{\"name\":\"item\",\"role\":\"bindng\"}]}]", .expected = error.InvalidEnumTag, .stopped_after = "\"bindng\"" },
        .{ .json = "[{\"name\":\"each\",\"params\":[{\"name\":\"item\",\"arity\":\"varidic\"}]}]", .expected = error.InvalidEnumTag, .stopped_after = "\"varidic\"" },
        .{ .json = "[{\"name\":\"each\",\"returns\":\"nonee\"}]", .expected = error.InvalidEnumTag, .stopped_after = "\"nonee\"" },
        .{ .json = "[{\"name\":\"each\",\"params\":[{\"name\":\"item\",\"arty\":\"single\"}]}]", .expected = error.UnknownField, .stopped_after = "\"arty\"" },
    };
    for (cases) |case| {
        var failure_offset: usize = 0;
        try std.testing.expectError(case.expected, registry.loadVocabulary(case.json, &failure_offset));
        try std.testing.expect(std.mem.endsWith(u8, case.json[0..failure_offset], case.stopped_after));
    }
    try std.testing.expect(registry.registry.getOperation("each") == null);
}

test "loadVocabulary keeps its strings after the file's bytes are gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try LishRegistry.init(arena.allocator());
    defer registry.deinit();

    const bytes = try std.testing.allocator.dupe(u8, "[{\"name\":\"each\",\"category\":\"host\",\"description\":\"Iterate.\",\"returns\":{\"literal\":{\"string\":\"done\"}},\"params\":[{\"name\":\"item\",\"role\":\"binding\"}]}]");
    _ = try registry.loadVocabulary(bytes, null);
    @memset(bytes, 'x');
    std.testing.allocator.free(bytes);

    const op = registry.registry.getOperation("each") orelse return error.MissingOperation;
    try std.testing.expectEqualStrings("host", op.category orelse "");
    try std.testing.expectEqualStrings("Iterate.", op.description);
    try std.testing.expectEqualStrings("item", op.signature.params[0].name);
    try std.testing.expectEqualStrings("done", op.signature.returns.literal.string);
    try std.testing.expect(registry.registry.getOperation("each") != null);
}

test "collectMatching classifies a keyword-category op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    var registry = try LishRegistry.init(memory);
    defer registry.deinit();

    var out: std.ArrayList(LishRegistry.Candidate) = .empty;
    try registry.collectMatching("if", &out, memory);

    var found_if = false;
    for (out.items) |candidate| {
        if (std.mem.eql(u8, candidate.name, "if")) {
            try std.testing.expectEqual(OperatorClass.keyword, candidate.class);
            found_if = true;
        }
    }
    try std.testing.expect(found_if);
}

test "shared registry: config files get the config ops and the stdlib but not say or error; scripts get say and random" {
    const allocator = std.testing.allocator;
    const shared = try makeShared(allocator);
    defer destroyShared(allocator, shared);
    var scripts = try LishRegistry.initChild(allocator, shared);
    defer scripts.deinit();
    var config = try LishRegistry.initConfigChild(allocator, shared);
    defer config.deinit();

    try std.testing.expect(config.registry.getOperation("prompt") != null);
    try std.testing.expect(config.registry.getMacro("on") != null);
    try std.testing.expect(config.registry.getMacro("clamp") != null);
    try std.testing.expect(config.registry.getOperation("say") == null);
    try std.testing.expect(config.registry.getOperation("error") == null);

    try std.testing.expect(scripts.registry.getOperation("say") != null);
    try std.testing.expect(scripts.registry.getOperation("?") != null);
    try std.testing.expect(scripts.registry.getMacro("clamp") != null);
    try std.testing.expect(scripts.registry.getOperation("prompt") == null);
}

test "shared registry: a standalone registry has exactly the script child's vocabulary" {
    const allocator = std.testing.allocator;
    const shared = try makeShared(allocator);
    defer destroyShared(allocator, shared);
    var scripts = try LishRegistry.initChild(allocator, shared);
    defer scripts.deinit();
    var standalone = try LishRegistry.init(allocator);
    defer standalone.deinit();

    try std.testing.expectEqual(standalone.registry.operationCount(), scripts.registry.operationCount());
    try std.testing.expectEqual(standalone.registry.macroCount(), scripts.registry.macroCount());
    var operations = standalone.registry.operationIterator();
    while (operations.next()) |entry| try std.testing.expect(scripts.registry.getOperation(entry.key_ptr.*) != null);
}
