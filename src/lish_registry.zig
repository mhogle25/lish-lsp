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

/// Classify an operation by its category stamp: a keyword-category member reads
/// as a keyword, everything else as a function.
fn classifyOp(op: Operation) OperatorClass {
    if (op.category) |category| {
        for (KEYWORD_CATEGORIES) |keyword_category| {
            if (std.mem.eql(u8, category, keyword_category)) return .keyword;
        }
    }
    return .function;
}

/// Registered for host vocabulary ops so their metadata is discoverable; never
/// executed (the server only reads op metadata, it never calls an op).
fn vocabularyNoop(args: lish.Args) lish.exec.ExecError!?lish.Value {
    _ = args;
    return null;
}

/// lish's own vocabulary is fixed, so a refused name in it is a bug in lish.
fn outOfMemoryOrPanic(registry: *const Registry, err: lish.exec.RegisterOperationError) Allocator.Error {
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

/// `makeShared` always freezes, so an unfrozen parent is a bug in lish-lsp.
fn childOf(allocator: Allocator, shared: *const Registry) Registry {
    return Registry.initChild(allocator, shared) catch |err| switch (err) {
        error.ParentNotFrozen => std.debug.panic("lish-lsp's shared registry was not frozen", .{}),
    };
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

    /// Merge a host vocabulary (a `lish --dump-ops` JSON array) into the registry
    /// as metadata-only operations, so completion, hover, snippets and scope
    /// analysis treat host ops exactly like builtins. A name already known is
    /// skipped, so a host vocabulary cannot shadow the core. Returns the count
    /// merged. On a parse error, `failure_offset` gets the byte where it stopped.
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
            if (entry.name.len == 0) continue;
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

    /// Classify a name appearing in callable (operator) position.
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
        /// Call signature, e.g. `clamp lo hi x`.
        detail: []const u8,
        /// One-line summary; empty for macros (which carry none).
        documentation: []const u8,
        /// LSP snippet body, e.g. `clamp ${1:lo} ${2:hi} ${3:x}`.
        snippet: []const u8,
    };

    /// Render an operation's structured signature to its display string,
    /// allocated in the registry's macro arena (lives as long as the registry).
    fn renderSignature(self: *LishRegistry, op: Operation, name: []const u8) Allocator.Error![]const u8 {
        var signature: std.Io.Writer.Allocating = .init(self.registry.macroAllocator());
        op.signature.render(&signature.writer, name) catch return error.OutOfMemory;
        return signature.written();
    }

    /// Build an op's completion snippet: a placeholder per non-optional
    /// parameter (optionals are left for the user to add).
    fn opSnippet(self: *LishRegistry, op: Operation, name: []const u8) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.registry.macroAllocator());
        out.writer.writeAll(name) catch return error.OutOfMemory;
        var n: usize = 1;
        for (op.signature.params) |param| {
            if (param.arity == .optional) continue;
            snippet.writePlaceholder(&out.writer, n, param.name) catch return error.OutOfMemory;
            n += 1;
        }
        return out.written();
    }

    /// Build a macro's completion snippet: a placeholder per parameter.
    fn macroSnippet(self: *LishRegistry, macro: *const Macro, name: []const u8) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.registry.macroAllocator());
        out.writer.writeAll(name) catch return error.OutOfMemory;
        for (macro.parameters, 1..) |param, n| {
            snippet.writePlaceholder(&out.writer, n, param.id) catch return error.OutOfMemory;
        }
        return out.written();
    }

    /// Append every operation and macro whose name starts with `prefix` to
    /// `out`. Macro signatures are rendered into the registry's macro arena
    /// (live as long as the registry); `out`'s storage uses `allocator`.
    pub fn collectMatching(
        self: *LishRegistry,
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
                .detail = try self.renderSignature(op, name),
                .documentation = op.description,
                .snippet = try self.opSnippet(op, name),
            });
        }

        var macro_it = self.registry.macroIterator();
        while (macro_it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            const macro = entry.value_ptr.*;
            var signature: std.Io.Writer.Allocating = .init(self.registry.macroAllocator());
            macro.writeSignature(&signature.writer) catch return error.OutOfMemory;
            try out.append(allocator, .{
                .name = name,
                .class = .macro,
                .detail = signature.written(),
                .documentation = "",
                .snippet = try self.macroSnippet(macro, name),
            });
        }
    }

    /// Resolve a name to its documentation entry, or null if unknown. A rendered
    /// macro signature is allocated into the registry's macro arena (lives as
    /// long as the registry).
    pub fn lookup(self: *LishRegistry, name: []const u8) Allocator.Error!?Symbol {
        if (self.registry.getOperation(name)) |op| {
            return .{
                .kind = .operation,
                .name = name,
                .signature = try self.renderSignature(op, name),
                .description = op.description,
                .category = op.category,
            };
        }
        if (self.registry.getMacro(name)) |macro| {
            var signature: std.Io.Writer.Allocating = .init(self.registry.macroAllocator());
            // The only way writing into an allocating buffer fails is OOM.
            macro.writeSignature(&signature.writer) catch return error.OutOfMemory;
            return .{
                .kind = .macro,
                .name = name,
                .signature = signature.written(),
                .description = macro.description,
                .category = null,
            };
        }
        return null;
    }
};

test "classifyOperator distinguishes keyword, function, macro, unknown" {
    var lr = try LishRegistry.init(std.testing.allocator);
    defer lr.deinit();

    try std.testing.expectEqual(OperatorClass.keyword, lr.classifyOperator("if"));
    try std.testing.expectEqual(OperatorClass.keyword, lr.classifyOperator("let"));
    try std.testing.expectEqual(OperatorClass.function, lr.classifyOperator("+"));
    try std.testing.expectEqual(OperatorClass.unknown, lr.classifyOperator("definitely-not-an-op"));
}

test "lookup returns operation signature and description" {
    var lr = try LishRegistry.init(std.testing.allocator);
    defer lr.deinit();

    const sym = (try lr.lookup("+")) orelse return error.MissingSymbol;
    try std.testing.expectEqual(@as(@TypeOf(sym.kind), .operation), sym.kind);
    try std.testing.expect(sym.signature.len > 0);
    try std.testing.expect(sym.description.len > 0);
}

test "lookup of unknown name returns null" {
    var lr = try LishRegistry.init(std.testing.allocator);
    defer lr.deinit();

    try std.testing.expect((try lr.lookup("definitely-not-an-op")) == null);
}

test "collectMatching returns prefix-matching ops and macros" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lr = try LishRegistry.init(a);
    defer lr.deinit();

    var out: std.ArrayList(LishRegistry.Candidate) = .empty;
    try lr.collectMatching("cl", &out, a);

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
    const a = arena.allocator();

    var lr = try LishRegistry.init(a);
    defer lr.deinit();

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
    const merged = try lr.loadVocabulary(json, null);
    try std.testing.expectEqual(@as(usize, 1), merged);

    // Visible as a known operator (so semantic tokens stop flagging it unknown).
    try std.testing.expectEqual(OperatorClass.function, lr.classifyOperator("each"));

    // Hover re-renders the signature from the structured params + description.
    const sym = (try lr.lookup("each")) orelse return error.MissingSymbol;
    try std.testing.expectEqualStrings("each item list body -> $none", sym.signature);
    try std.testing.expectEqualStrings("Iterate.", sym.description);

    // The fidelity point: param roles survive, so scope/binding analysis works.
    const op = lr.registry.getOperation("each").?;
    try std.testing.expectEqual(lish.Param.Role.binding, op.signature.params[0].role);
    try std.testing.expectEqual(lish.Param.Role.value, op.signature.params[1].role);
    try std.testing.expectEqual(lish.Param.Role.body, op.signature.params[2].role);
}

test "loadVocabulary round-trips param and return types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lr = try LishRegistry.init(a);
    defer lr.deinit();

    const json =
        \\[
        \\  { "name": "clampish", "category": "host", "description": "Clamp.",
        \\    "signature": "x", "returns": { "one_of": [ "number", "none" ] },
        \\    "params": [
        \\      { "name": "lo", "type": "number", "role": "value", "arity": "single" },
        \\      { "name": "x", "type": "any", "role": "value", "arity": "single" }
        \\    ] }
        \\]
    ;
    try std.testing.expectEqual(@as(usize, 1), try lr.loadVocabulary(json, null));

    // Structured types survive the dump -> parse -> render round-trip.
    const sym = (try lr.lookup("clampish")) orelse return error.MissingSymbol;
    try std.testing.expectEqualStrings("clampish lo:number x -> number|$none", sym.signature);

    const op = lr.registry.getOperation("clampish").?;
    try std.testing.expectEqual(lish.LishType.number, op.signature.params[0].type);
    try std.testing.expectEqual(lish.LishType.any, op.signature.params[1].type);
}

test "loadVocabulary does not shadow a builtin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lr = try LishRegistry.init(a);
    defer lr.deinit();

    const merged = try lr.loadVocabulary(
        \\[ { "name": "map", "description": "evil override", "returns": "any", "params": [] } ]
    , null);
    try std.testing.expectEqual(@as(usize, 0), merged);
    const sym = (try lr.lookup("map")).?;
    try std.testing.expect(!std.mem.eql(u8, sym.description, "evil override"));
}

test "loadVocabulary rejects malformed JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lr = try LishRegistry.init(a);
    defer lr.deinit();

    try std.testing.expectError(error.SyntaxError, lr.loadVocabulary("[{\"name\" \"x\"}]", null));
}

test "loadVocabulary refuses an unknown role, arity, type or field, and says where it stopped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lr = try LishRegistry.init(arena.allocator());
    defer lr.deinit();

    const cases = [_]struct { json: []const u8, expected: anyerror, stopped_after: []const u8 }{
        .{ .json = "[{\"name\":\"each\",\"params\":[{\"name\":\"item\",\"role\":\"bindng\"}]}]", .expected = error.InvalidEnumTag, .stopped_after = "\"bindng\"" },
        .{ .json = "[{\"name\":\"each\",\"params\":[{\"name\":\"item\",\"arity\":\"varidic\"}]}]", .expected = error.InvalidEnumTag, .stopped_after = "\"varidic\"" },
        .{ .json = "[{\"name\":\"each\",\"returns\":\"nonee\"}]", .expected = error.InvalidEnumTag, .stopped_after = "\"nonee\"" },
        .{ .json = "[{\"name\":\"each\",\"params\":[{\"name\":\"item\",\"arty\":\"single\"}]}]", .expected = error.UnknownField, .stopped_after = "\"arty\"" },
    };
    for (cases) |case| {
        var failure_offset: usize = 0;
        try std.testing.expectError(case.expected, lr.loadVocabulary(case.json, &failure_offset));
        try std.testing.expect(std.mem.endsWith(u8, case.json[0..failure_offset], case.stopped_after));
    }
    try std.testing.expect(lr.registry.getOperation("each") == null);
}

test "loadVocabulary keeps its strings after the file's bytes are gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lr = try LishRegistry.init(arena.allocator());
    defer lr.deinit();

    const bytes = try std.testing.allocator.dupe(u8, "[{\"name\":\"each\",\"category\":\"host\",\"description\":\"Iterate.\",\"returns\":{\"literal\":\"done\"},\"params\":[{\"name\":\"item\",\"role\":\"binding\"}]}]");
    _ = try lr.loadVocabulary(bytes, null);
    @memset(bytes, 'x');
    std.testing.allocator.free(bytes);

    const op = lr.registry.getOperation("each") orelse return error.MissingOperation;
    try std.testing.expectEqualStrings("host", op.category orelse "");
    try std.testing.expectEqualStrings("Iterate.", op.description);
    try std.testing.expectEqualStrings("item", op.signature.params[0].name);
    try std.testing.expectEqualStrings("done", op.signature.returns.literal);
    try std.testing.expect(lr.registry.getOperation("each") != null);
}

test "collectMatching classifies a keyword-category op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lr = try LishRegistry.init(a);
    defer lr.deinit();

    var out: std.ArrayList(LishRegistry.Candidate) = .empty;
    try lr.collectMatching("if", &out, a);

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
