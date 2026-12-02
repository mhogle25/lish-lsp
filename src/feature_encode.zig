//! LSP response encoders for hover/completion/signature help/diagnostics.
//! Positions are resolved by the caller, so these are document- and
//! language-agnostic: both lish-lsp and folio-lsp share them.

const std = @import("std");
const completion = @import("completion.zig");
const signature_help = @import("signature_help.zig");
const diagnostics_mod = @import("diagnostics.zig");
const lsp = @import("lsp_types.zig");

const Allocator = std.mem.Allocator;
const Position = diagnostics_mod.Position;

/// Map a completion kind to an LSP `CompletionItemKind`. Macros share the
/// `Function` icon (LSP has no macro kind); in-scope bindings read as `Variable`.
fn completionKind(kind: completion.Kind) u32 {
    return switch (kind) {
        .keyword => lsp.COMPLETION_KIND_KEYWORD,
        .function, .macro => lsp.COMPLETION_KIND_FUNCTION,
        .variable => lsp.COMPLETION_KIND_VARIABLE,
    };
}

/// `textDocument/hover`: a markdown popup underlining `[start, end)`.
pub fn hover(markdown: []const u8, start: Position, end: Position) lsp.Hover {
    return .{ .contents = .{ .value = markdown }, .range = .{ .start = start, .end = end } };
}

/// `textDocument/completion`: the item list. Every item replaces the same range
/// `[range_start, range_end)` (the word under the cursor), so a symbolic name
/// like `?<` is replaced wholesale rather than by the client's word heuristics.
pub fn completionList(allocator: Allocator, items: []const completion.Item, range_start: Position, range_end: Position) ![]const lsp.CompletionItem {
    const list = try allocator.alloc(lsp.CompletionItem, items.len);
    for (items, list) |item, *entry| entry.* = .{
        .label = item.label,
        .kind = completionKind(item.kind),
        .detail = item.detail,
        .documentation = item.documentation,
        .textEdit = .{ .range = .{ .start = range_start, .end = range_end }, .newText = item.snippet },
    };
    return list;
}

/// The `diagnostics` array of a `publishDiagnostics` notification. `source`
/// labels the producing server (e.g. "lish", "folio").
pub fn diagnostics(allocator: Allocator, diags: []const diagnostics_mod.Diagnostic, line_table: diagnostics_mod.LineTable, source: []const u8) ![]const lsp.Diagnostic {
    const list = try allocator.alloc(lsp.Diagnostic, diags.len);
    for (diags, list) |diagnostic, *entry| entry.* = .{
        .range = .{ .start = line_table.position(diagnostic.start_byte), .end = line_table.position(diagnostic.end_byte) },
        .severity = @backingInt(diagnostic.severity),
        .source = source,
        .message = diagnostic.message,
    };
    return list;
}

/// `textDocument/signatureHelp`: one signature with its parameters; the client
/// highlights `params[active]` within the label.
pub fn signatureHelp(allocator: Allocator, help: signature_help.Help) !lsp.SignatureHelp {
    const parameters = try allocator.alloc(lsp.ParameterInformation, help.params.len);
    for (help.params, parameters) |param, *entry| entry.* = .{ .label = param };
    const signatures = try allocator.alloc(lsp.SignatureInformation, 1);
    signatures[0] = .{ .label = help.label, .parameters = parameters };
    return .{ .signatures = signatures, .activeParameter = help.active };
}

const testing = std.testing;
const protocol = @import("protocol.zig");

fn jsonOf(buffer: []u8, value: anytype) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try std.json.Stringify.value(value, protocol.JSON_OPTIONS, &writer);
    return writer.buffered();
}

test "hover encodes markdown contents and range" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "{\"contents\":{\"kind\":\"markdown\",\"value\":\"**doc**\"},\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":7}}}",
        try jsonOf(&buf, hover("**doc**", .{ .line = 1, .character = 2 }, .{ .line = 1, .character = 7 })),
    );
}

test "completionList encodes one item with a shared edit range" {
    const items = [_]completion.Item{.{
        .label = "map",
        .kind = .function,
        .detail = "binding form",
        .documentation = "",
        .snippet = "map ",
    }};
    const list = try completionList(testing.allocator, &items, .{ .line = 0, .character = 1 }, .{ .line = 0, .character = 2 });
    defer testing.allocator.free(list);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "[{\"label\":\"map\",\"kind\":3,\"insertTextFormat\":2,\"detail\":\"binding form\",\"documentation\":\"\"," ++
            "\"textEdit\":{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":2}},\"newText\":\"map \"}}]",
        try jsonOf(&buf, list),
    );
}

test "completion kinds go out as the LSP numbers: keyword 14, function and macro 3, variable 6" {
    const kinds = [_]completion.Kind{ .keyword, .function, .macro, .variable };
    const expected = [_]u32{ 14, 3, 3, 6 };
    var items: [kinds.len]completion.Item = undefined;
    for (kinds, &items) |kind, *item| item.* = .{ .label = "x", .kind = kind, .detail = "", .documentation = "", .snippet = "x" };
    const list = try completionList(testing.allocator, &items, .{ .line = 0, .character = 0 }, .{ .line = 0, .character = 1 });
    defer testing.allocator.free(list);
    for (expected, list) |kind, entry| try testing.expectEqual(kind, entry.kind);
}

test "diagnostics encodes each range, severity, and source" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source = "ab\ncd";
    const line_table = try diagnostics_mod.LineTable.build(source, arena.allocator());
    const diags = [_]diagnostics_mod.Diagnostic{.{ .start_byte = 1, .end_byte = 4, .severity = .warning, .message = "spans a line" }};
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":1,\"character\":1}},\"severity\":2,\"source\":\"lish\",\"message\":\"spans a line\"}]",
        try jsonOf(&buf, try diagnostics(arena.allocator(), &diags, line_table, "lish")),
    );
}

test "signatureHelp encodes label, params, and active index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const params = [_][]const u8{ "a", "b" };
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "{\"signatures\":[{\"label\":\"+ a b\",\"parameters\":[{\"label\":\"a\"},{\"label\":\"b\"}]}],\"activeSignature\":0,\"activeParameter\":1}",
        try jsonOf(&buf, try signatureHelp(arena.allocator(), .{ .label = "+ a b", .params = &params, .active = 1 })),
    );
}
