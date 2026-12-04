//! Generic LSP server glue, shared by the lish-lsp binary and a sibling server
//! (folio-lsp). Plain helper functions, no `Server` struct: JSON-RPC response
//! framing, lifecycle gating, JSON field helpers, workspace-root collection, and
//! host-vocabulary file loading. Each language server owns its own `server.zig`
//! (struct + dispatch + handlers) and calls these for the parts that are not
//! language specific.

const std = @import("std");
const lish = @import("lish");
const protocol = @import("protocol.zig");
const uri_mod = @import("uri.zig");
const lish_registry = @import("lish_registry.zig");
const document_store = @import("document_store.zig");
const diagnostics = @import("diagnostics.zig");

const LishRegistry = lish_registry.LishRegistry;
const DocumentStore = document_store.DocumentStore;
const Position = lish.exec.Position;

pub const State = enum {
    uninitialized,
    initialized,
    shutdown,
};

/// Standard JSON-RPC error codes that a server emits.
pub const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    server_not_initialized = -32002,
};

/// Cap on a single host-vocabulary JSON file (a generous `--dump-ops` is well
/// under this).
pub const VOCABULARY_MAX_SIZE = 8 * 1024 * 1024;

/// Auto-discovered per-project vocabulary file, looked for at each workspace root.
pub const PROJECT_VOCABULARY_FILE = "lish.ops.json";

/// What JSON allows between two tokens.
const JSON_TOKEN_GAP = " \t\r\n,:";

/// An error reply is built here first, so it can still be sent when memory has run out.
const ERROR_REPLY_BUFFER_BYTES = 1024;

/// The LSP methods the servers know; each server answers the ones it doesn't serve with method_not_found.
pub const Method = enum {
    initialize,
    initialized,
    shutdown,
    exit,
    did_open,
    did_change,
    did_close,
    semantic_tokens_full,
    hover,
    definition,
    completion,
    signature_help,
    references,
    document_symbol,
    rename,

    pub fn fromName(name: []const u8) ?Method {
        return METHOD_NAMES.get(name);
    }
};

const METHOD_NAMES = std.StaticStringMap(Method).initComptime(.{
    .{ "initialize", .initialize },
    .{ "initialized", .initialized },
    .{ "shutdown", .shutdown },
    .{ "exit", .exit },
    .{ "textDocument/didOpen", .did_open },
    .{ "textDocument/didChange", .did_change },
    .{ "textDocument/didClose", .did_close },
    .{ "textDocument/semanticTokens/full", .semantic_tokens_full },
    .{ "textDocument/hover", .hover },
    .{ "textDocument/definition", .definition },
    .{ "textDocument/completion", .completion },
    .{ "textDocument/signatureHelp", .signature_help },
    .{ "textDocument/references", .references },
    .{ "textDocument/documentSymbol", .document_symbol },
    .{ "textDocument/rename", .rename },
});

/// A response. Its `result` is always written, even when null, as JSON-RPC requires.
fn Response(comptime Result: type) type {
    return struct {
        id: std.json.Value,
        result: Result,

        pub fn jsonStringify(self: @This(), jws: anytype) !void {
            try jws.beginObject();
            try jws.objectField("jsonrpc");
            try jws.write("2.0");
            try jws.objectField("id");
            try jws.write(self.id);
            try jws.objectField("result");
            try jws.write(self.result);
            try jws.endObject();
        }
    };
}

fn Notification(comptime Params: type) type {
    return struct {
        jsonrpc: []const u8 = "2.0",
        method: []const u8,
        params: Params,
    };
}

const ErrorResponse = struct {
    jsonrpc: []const u8 = "2.0",
    id: std.json.Value,
    @"error": struct {
        code: i32,
        message: []const u8,
    },
};

pub fn sendResult(writer: *std.Io.Writer, allocator: std.mem.Allocator, id: std.json.Value, result: anytype) !void {
    if (comptime isString(@TypeOf(result))) @compileError("sendResult takes a value; a string would be sent as a JSON string");
    try protocol.writeMessage(writer, allocator, Response(@TypeOf(result)){ .id = id, .result = result });
}

fn isString(comptime T: type) bool {
    const pointer = switch (@typeInfo(T)) {
        .pointer => |pointer| pointer,
        else => return false,
    };
    if (pointer.child == u8) return true;
    return switch (@typeInfo(pointer.child)) {
        .array => |array| array.child == u8,
        else => false,
    };
}

pub fn sendNull(writer: *std.Io.Writer, allocator: std.mem.Allocator, id: std.json.Value) !void {
    try sendResult(writer, allocator, id, @as(?u8, null));
}

pub fn sendNotification(writer: *std.Io.Writer, allocator: std.mem.Allocator, method: []const u8, params: anytype) !void {
    try protocol.writeMessage(writer, allocator, Notification(@TypeOf(params)){ .method = method, .params = params });
}

pub fn sendError(writer: *std.Io.Writer, allocator: std.mem.Allocator, id: std.json.Value, code: ErrorCode, message: []const u8) !void {
    const reply = ErrorResponse{ .id = id, .@"error" = .{ .code = @backingInt(code), .message = message } };
    writeErrorReply(writer, reply) catch |err| switch (err) {
        error.OutOfMemory => return protocol.writeMessage(writer, allocator, reply),
        else => return err,
    };
}

/// Out of line, so the reply buffer is on the stack only while an error is being sent.
noinline fn writeErrorReply(writer: *std.Io.Writer, reply: ErrorResponse) protocol.Error!void {
    var buffer: [ERROR_REPLY_BUFFER_BYTES]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    return protocol.writeMessage(writer, fixed.allocator(), reply);
}

/// The log is the last place left to report anything, so a failed log write is dropped here and nowhere else.
pub fn logLine(writer: *std.Io.Writer, comptime format: []const u8, args: anytype) void {
    writeLogLine(writer, format, args) catch {};
}

fn writeLogLine(writer: *std.Io.Writer, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
    try writer.print(format, args);
    try writer.flush();
}

/// Read and handle messages until `exit` or the end of input. Errors that leave the stream unreadable are returned.
pub fn serve(server: anytype, input: *std.Io.Reader) !void {
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();

    while (!server.should_exit) {
        defer _ = arena.reset(.retain_capacity);

        const body = protocol.readMessage(input, arena.allocator()) catch |err| switch (err) {
            error.EndOfStream => return,
            error.BodyTooLarge => {
                logLine(server.log, "{s}: skipped a message larger than {d} bytes\n", .{ serverName(server), protocol.MAX_BODY_BYTES });
                try sendError(server.writer, server.allocator, .null, .invalid_request, "message larger than the size limit");
                continue;
            },
            else => return err,
        };
        try handleMessage(server, body, arena.allocator());
    }
}

/// Answers bad JSON, an invalid message, a refused or unknown method and a failed request; logs a failed notification.
pub fn handleMessage(server: anytype, body: []const u8, arena: std.mem.Allocator) !void {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return sendError(server.writer, server.allocator, .null, .parse_error, "message is not valid JSON"),
    };
    const message = switch (root) {
        .object => |object| object,
        else => return sendError(server.writer, server.allocator, .null, .invalid_request, "message is not a JSON object"),
    };

    const id = message.get("id");
    const method_name = switch (message.get("method") orelse .null) {
        .string => |name| name,
        else => {
            if (isClientReply(message)) return;
            return sendError(server.writer, server.allocator, id orelse .null, .invalid_request, "message has no method");
        },
    };

    const method = Method.fromName(method_name);
    if (lifecycleReject(server.state, method)) |rejection| {
        const request_id = id orelse return;
        return sendError(server.writer, server.allocator, request_id, rejection.code, rejection.message);
    }
    const known = method orelse {
        const request_id = id orelse return;
        return sendError(server.writer, server.allocator, request_id, .method_not_found, "method not supported");
    };

    const params = message.get("params");
    try canonicalizeDocumentUri(params, arena);
    server.dispatch(known, id, params) catch |err| {
        if (err == error.WriteFailed) return err;
        const request_id = id orelse return logLine(server.log, "{s}: {s} failed: {s}\n", .{ serverName(server), method_name, @errorName(err) });
        return sendError(server.writer, server.allocator, request_id, .internal_error, @errorName(err));
    };
}

/// Every handler then sees one spelling of a document's URI, the one the workspace index uses for files on disk.
fn canonicalizeDocumentUri(params: ?std.json.Value, arena: std.mem.Allocator) std.mem.Allocator.Error!void {
    const text_document = textDocumentOf(params) orelse return;
    const field = text_document.getPtr("uri") orelse return;
    switch (field.*) {
        .string => |raw| field.* = .{ .string = try uri_mod.canonical(arena, raw) },
        else => {},
    }
}

fn isClientReply(message: std.json.ObjectMap) bool {
    return message.get("result") != null or message.get("error") != null;
}

fn serverName(server: anytype) []const u8 {
    return @TypeOf(server.*).NAME;
}

pub const Reject = struct { code: ErrorCode, message: []const u8 };

/// LSP lifecycle gating (uninitialized -> initialized -> shutdown). An unknown method is null.
pub fn lifecycleReject(state: State, method: ?Method) ?Reject {
    switch (state) {
        .uninitialized => if (method != Method.initialize and method != Method.exit)
            return .{ .code = .server_not_initialized, .message = "server not initialized" },
        .initialized => {},
        .shutdown => if (method != Method.exit)
            return .{ .code = .invalid_request, .message = "server has shut down" },
    }
    return null;
}

pub fn asObject(value: ?std.json.Value) ?std.json.ObjectMap {
    return switch (value orelse return null) {
        .object => |object| object,
        else => null,
    };
}

pub fn objectField(object: std.json.ObjectMap, name: []const u8) ?std.json.ObjectMap {
    return asObject(object.get(name));
}

pub fn arrayField(object: std.json.ObjectMap, name: []const u8) ?[]const std.json.Value {
    return switch (object.get(name) orelse return null) {
        .array => |array| array.items,
        else => null,
    };
}

pub fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (object.get(name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

pub fn boolField(object: std.json.ObjectMap, name: []const u8) ?bool {
    return switch (object.get(name) orelse return null) {
        .bool => |flag| flag,
        else => null,
    };
}

/// The editor's `version`, or null when it sent none (or sent something other than an integer).
pub fn versionField(object: std.json.ObjectMap) ?i64 {
    return switch (object.get("version") orelse return null) {
        .integer => |version| version,
        else => null,
    };
}

pub fn textDocumentOf(params: ?std.json.Value) ?std.json.ObjectMap {
    return objectField(asObject(params) orelse return null, "textDocument");
}

/// What a didOpen or didChange notification says a document now is.
pub const DocumentText = struct {
    uri: []const u8,
    text: []const u8,
    version: ?i64,
};

pub fn openedDocument(params: ?std.json.Value) ?DocumentText {
    const text_document = textDocumentOf(params) orelse return null;
    return .{
        .uri = stringField(text_document, "uri") orelse return null,
        .text = stringField(text_document, "text") orelse return null,
        .version = versionField(text_document),
    };
}

/// Full sync (kind 1): the last change's `text` is the whole document.
pub fn changedDocument(params: ?std.json.Value) ?DocumentText {
    const object = asObject(params) orelse return null;
    const text_document = objectField(object, "textDocument") orelse return null;
    const changes = arrayField(object, "contentChanges") orelse return null;
    if (changes.len == 0) return null;
    return .{
        .uri = stringField(text_document, "uri") orelse return null,
        .text = stringField(asObject(changes[changes.len - 1]) orelse return null, "text") orelse return null,
        .version = versionField(text_document),
    };
}

/// A position request's document, its line table, and the cursor as a byte.
pub const DocumentCursor = struct {
    uri: []const u8,
    source: []const u8,
    table: diagnostics.LineTable,
    cursor: u32,
};

/// null when the request names no open document or no usable position.
pub fn documentCursor(documents: *DocumentStore, params: ?std.json.Value, arena: std.mem.Allocator) std.mem.Allocator.Error!?DocumentCursor {
    const uri = stringField(textDocumentOf(params) orelse return null, "uri") orelse return null;
    const document = documents.get(uri) orelse return null;
    const position = positionOf(params) orelse return null;
    const table = try diagnostics.LineTable.build(document.text, arena);
    return .{ .uri = uri, .source = document.text, .table = table, .cursor = table.byteAt(position.line, position.character) };
}

pub fn positionOf(params: ?std.json.Value) ?diagnostics.Position {
    const position = objectField(asObject(params) orelse return null, "position") orelse return null;
    const line = u32Field(position, "line") orelse return null;
    const character = u32Field(position, "character") orelse return null;
    return .{ .line = line, .character = character };
}

fn u32Field(object: std.json.ObjectMap, name: []const u8) ?u32 {
    return switch (object.get(name) orelse return null) {
        .integer => |number| std.math.cast(u32, number),
        else => null,
    };
}

/// Precedence follows the spec: `workspaceFolders`, then `rootUri`, then `rootPath`; a non-`file://` URI is skipped.
pub fn collectRoots(allocator: std.mem.Allocator, roots: *std.ArrayList([]const u8), params: ?std.json.Value) !void {
    const object = asObject(params) orelse return;

    if (arrayField(object, "workspaceFolders")) |folders| {
        for (folders) |folder| {
            const folder_uri = stringField(asObject(folder) orelse continue, "uri") orelse continue;
            try addRootFromUri(allocator, roots, folder_uri);
        }
        return;
    }
    if (stringField(object, "rootUri")) |root_uri| {
        try addRootFromUri(allocator, roots, root_uri);
        return;
    }
    if (stringField(object, "rootPath")) |root_path| {
        try roots.append(allocator, try allocator.dupe(u8, root_path));
    }
}

fn addRootFromUri(allocator: std.mem.Allocator, roots: *std.ArrayList([]const u8), root_uri: []const u8) !void {
    const path = (try uri_mod.toPath(allocator, root_uri)) orelse return;
    try roots.append(allocator, path);
}

/// Explicit `specifications` first, then each root's project file; the first to register a name wins, and builtins always win.
pub fn loadVocabularies(
    name: []const u8,
    project_file: []const u8,
    io: std.Io,
    log: *std.Io.Writer,
    allocator: std.mem.Allocator,
    registry: *LishRegistry,
    specifications: []const []const u8,
    roots: []const []const u8,
) std.mem.Allocator.Error!usize {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var total: usize = 0;

    // 1. Explicit setting: a missing path is a misconfiguration worth logging.
    for (specifications) |specification| {
        const path = (try resolveVocabularyPath(scratch, roots, specification)) orelse {
            logLine(log, "{s}: cannot resolve vocabulary path '{s}' (no workspace root)\n", .{ name, specification });
            continue;
        };
        total += try mergeVocabularyFile(name, io, log, registry, scratch, path, true);
    }

    // 2. Per-project auto-discovery at each workspace root.
    for (roots) |root| {
        const path = try std.Io.Dir.path.join(scratch, &.{ root, project_file });
        total += try mergeVocabularyFile(name, io, log, registry, scratch, path, false);
    }

    return total;
}

/// Returns the count merged; every failure is logged except an auto-discovered file that is simply absent.
pub fn mergeVocabularyFile(name: []const u8, io: std.Io, log: *std.Io.Writer, registry: *LishRegistry, scratch: std.mem.Allocator, path: []const u8, required: bool) std.mem.Allocator.Error!usize {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, scratch, lish.readLimit(VOCABULARY_MAX_SIZE)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (required or err != error.FileNotFound) logLine(log, "{s}: cannot read vocabulary '{s}': {s}\n", .{ name, path, lish.diagnostics.readProblem(err, VOCABULARY_MAX_SIZE) });
            return 0;
        },
    };
    var failure_offset: usize = 0;
    const merged = registry.loadVocabulary(bytes, &failure_offset) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RegistryFrozen => {
            logLine(log, "{s}: invalid vocabulary '{s}': {s}\n", .{ name, path, @errorName(err) });
            return 0;
        },
        else => |problem| {
            const report = try vocabularyReport(scratch, path, bytes, problem, failure_offset);
            logLine(log, "{s}: invalid vocabulary '{s}':\n{s}", .{ name, path, report });
            return 0;
        },
    };
    if (merged > 0) logLine(log, "{s}: merged {d} ops from '{s}'\n", .{ name, merged, path });
    return merged;
}

const VocabularyProblem = struct {
    span: Position,
    message: []const u8,
};

fn vocabularyReport(scratch: std.mem.Allocator, path: []const u8, source: []const u8, problem: LishRegistry.VocabularyError, offset: usize) std.mem.Allocator.Error![]const u8 {
    const described = try describeVocabularyProblem(scratch, source, problem, offset);
    var report: std.Io.Writer.Allocating = .init(scratch);
    lish.diagnostics.writeReport(&report.writer, .{
        .name = path,
        .source = source,
        .span = described.span,
        .message = described.message,
    }, false) catch return error.OutOfMemory;
    return report.written();
}

fn describeVocabularyProblem(scratch: std.mem.Allocator, source: []const u8, problem: LishRegistry.VocabularyError, offset: usize) std.mem.Allocator.Error!VocabularyProblem {
    const at_offset: VocabularyProblem = .{
        .span = .{ .start = @intCast(offset), .end = @intCast(offset) },
        .message = unnamedVocabularyMessage(problem),
    };
    const phrase = namedVocabularyPhrase(problem) orelse return at_offset;
    // std.json stops right after the value or field these errors are about.
    const token = (try jsonTokenEndingAt(scratch, source, offset)) orelse return at_offset;
    return .{
        .span = token,
        .message = try std.fmt.allocPrint(scratch, "{s} {s}", .{ source[token.start..token.end], phrase }),
    };
}

fn namedVocabularyPhrase(problem: LishRegistry.VocabularyError) ?[]const u8 {
    return switch (problem) {
        error.InvalidEnumTag => "is not a known value",
        error.UnknownField => "is not a known field",
        error.DuplicateField => "is given twice",
        else => null,
    };
}

fn unnamedVocabularyMessage(problem: LishRegistry.VocabularyError) []const u8 {
    return switch (problem) {
        error.UnexpectedToken => "this is not the kind of value this field takes",
        error.MissingField => "this object is missing a required field",
        error.SyntaxError => "this is not valid JSON",
        error.UnexpectedEndOfInput => "the JSON ends before it is complete",
        else => @errorName(problem),
    };
}

fn jsonTokenEndingAt(scratch: std.mem.Allocator, source: []const u8, end: usize) std.mem.Allocator.Error!?Position {
    var scanner = std.json.Scanner.initCompleteInput(scratch, source);
    defer scanner.deinit();
    while (scanner.cursor < end) {
        const before = scanner.cursor;
        _ = scanner.nextAlloc(scratch, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (scanner.cursor == end) {
            const start = std.mem.findNonePos(u8, source, before, JSON_TOKEN_GAP) orelse before;
            return .{ .start = @intCast(start), .end = @intCast(end) };
        }
    }
    return null;
}

/// A string or an array of strings; anything else is ignored.
pub fn collectVocabularySpecifications(allocator: std.mem.Allocator, specifications: *std.ArrayList([]const u8), params: ?std.json.Value) !void {
    const options = objectField(asObject(params) orelse return, "initializationOptions") orelse return;
    switch (options.get("vocabulary") orelse return) {
        .string => |specification| try appendSpecification(allocator, specifications, specification),
        .array => |array| for (array.items) |item| switch (item) {
            .string => |specification| try appendSpecification(allocator, specifications, specification),
            else => {},
        },
        else => {},
    }
}

fn appendSpecification(allocator: std.mem.Allocator, specifications: *std.ArrayList([]const u8), specification: []const u8) !void {
    if (specification.len == 0) return;
    try specifications.append(allocator, try allocator.dupe(u8, specification));
}

/// As-is if absolute, else joined onto the first workspace root; null when relative with no root.
pub fn resolveVocabularyPath(allocator: std.mem.Allocator, roots: []const []const u8, specification: []const u8) !?[]const u8 {
    if (std.Io.Dir.path.isAbsolute(specification)) return try allocator.dupe(u8, specification);
    if (roots.len == 0) return null;
    return try std.Io.Dir.path.join(allocator, &.{ roots[0], specification });
}

const lsp = @import("lsp_types.zig");

fn framedBody(written: []const u8) ![]const u8 {
    const header_end = std.mem.find(u8, written, "\r\n\r\n") orelse return error.TestNoHeader;
    const prefix = "Content-Length: ";
    const length = try std.fmt.parseInt(usize, written[prefix.len..header_end], 10);
    const body = written[header_end + 4 ..];
    try std.testing.expectEqual(length, body.len);
    return body;
}

test "versionField reads an integer version and reports anything else as unknown" {
    const cases = [_]struct { json: []const u8, expected: ?i64 }{
        .{ .json = "{\"version\":3}", .expected = 3 },
        .{ .json = "{\"version\":0}", .expected = 0 },
        .{ .json = "{}", .expected = null },
        .{ .json = "{\"version\":\"3\"}", .expected = null },
        .{ .json = "{\"version\":null}", .expected = null },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, versionField(parsed.value.object));
    }
}

test "messages: a result is framed with its exact length and parses back, strings included" {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const markdown = "a \x01 \"quoted\" \\ back\nslash";
    const position: lsp.Position = .{ .line = 0, .character = 1 };
    try sendResult(&writer, std.testing.allocator, .{ .integer = 7 }, lsp.Hover{ .contents = .{ .value = markdown }, .range = .{ .start = position, .end = position } });

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, try framedBody(writer.buffered()), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("2.0", parsed.value.object.get("jsonrpc").?.string);
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("id").?.integer);
    const contents = parsed.value.object.get("result").?.object.get("contents").?.object;
    try std.testing.expectEqualStrings(markdown, contents.get("value").?.string);
}

test "messages: a null result is written as null, not left out" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try sendNull(&writer, std.testing.allocator, .{ .string = "request-1" });
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"request-1\",\"result\":null}", try framedBody(writer.buffered()));
}

test "messages: unset capabilities are left out" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try sendResult(&writer, std.testing.allocator, .{ .integer = 1 }, lsp.InitializeResult{
        .capabilities = .{ .hoverProvider = true },
        .serverInfo = .{ .name = "test", .version = "0" },
    });
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"textDocumentSync\":1,\"hoverProvider\":true},\"serverInfo\":{\"name\":\"test\",\"version\":\"0\"}}}",
        try framedBody(writer.buffered()),
    );
}

test "messages: errors and notifications carry their fields" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try sendError(&writer, std.testing.allocator, .null, .method_not_found, "no \"such\" method");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32601,\"message\":\"no \\\"such\\\" method\"}}", try framedBody(writer.buffered()));

    writer = std.Io.Writer.fixed(&buffer);
    try sendNotification(&writer, std.testing.allocator, "textDocument/publishDiagnostics", lsp.PublishDiagnosticsParams{ .uri = "file:///x.lish", .version = 3, .diagnostics = &.{} });
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///x.lish\",\"version\":3,\"diagnostics\":[]}}", try framedBody(writer.buffered()));
}

test "loadVocabularies returns OutOfMemory instead of skipping a vocabulary" {
    var registry = try LishRegistry.init(std.testing.allocator);
    defer registry.deinit();
    var log_buffer: [256]u8 = undefined;
    var log = std.Io.Writer.fixed(&log_buffer);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, loadVocabularies("test", PROJECT_VOCABULARY_FILE, std.testing.io, &log, failing.allocator(), &registry, &.{"/no/such/vocabulary.json"}, &.{}));
}

test "mergeVocabularyFile merges a file's ops or fails with OutOfMemory, never a silent zero" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(io, .{ .sub_path = "host.ops.json", .data = "[{\"name\":\"blast\",\"params\":[{\"name\":\"power\"}]}]" });
    const path = try temporary.dir.realPathFileAlloc(io, "host.ops.json", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var log_buffer: [512]u8 = undefined;

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var fail_once = lish.fail_once.FailOnceAllocator.init(std.testing.allocator, std.math.maxInt(usize));
        var registry = try LishRegistry.init(fail_once.allocator());
        defer registry.deinit();
        fail_once.fail_index = fail_once.allocation_index + fail_index;

        var log = std.Io.Writer.fixed(&log_buffer);
        var arena = std.heap.ArenaAllocator.init(fail_once.allocator());
        defer arena.deinit();
        const merged = mergeVocabularyFile("test", io, &log, &registry, arena.allocator(), path, true) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expectEqual(@as(usize, 1), merged);
        if (!fail_once.failed) break;
    }
}

test "an auto-discovered vocabulary that is missing stays quiet; one that exists but can't be read is logged" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(io, PROJECT_VOCABULARY_FILE);
    const directory = try temporary.dir.realPathFileAlloc(io, PROJECT_VOCABULARY_FILE, std.testing.allocator);
    defer std.testing.allocator.free(directory);

    var registry = try LishRegistry.init(std.testing.allocator);
    defer registry.deinit();
    var log_buffer: [512]u8 = undefined;
    var log = std.Io.Writer.fixed(&log_buffer);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectEqual(@as(usize, 0), try mergeVocabularyFile("test", io, &log, &registry, arena.allocator(), "/no/such/lish.ops.json", false));
    try std.testing.expectEqualStrings("", log.buffered());

    try std.testing.expectEqual(@as(usize, 0), try mergeVocabularyFile("test", io, &log, &registry, arena.allocator(), directory, false));
    const expected = try std.fmt.allocPrint(arena.allocator(), "test: cannot read vocabulary '{s}': is a directory\n", .{directory});
    try std.testing.expectEqualStrings(expected, log.buffered());
}

test "a vocabulary of exactly its size limit is read, and one byte more is logged as too long" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    // An empty JSON array padded with spaces.
    const padded = try memory.alloc(u8, VOCABULARY_MAX_SIZE + 1);
    @memset(padded, ' ');
    padded[0] = '[';
    padded[VOCABULARY_MAX_SIZE - 1] = ']';
    try temporary.dir.writeFile(io, .{ .sub_path = "at.json", .data = padded[0..VOCABULARY_MAX_SIZE] });
    try temporary.dir.writeFile(io, .{ .sub_path = "over.json", .data = padded });

    var registry = try LishRegistry.init(std.testing.allocator);
    defer registry.deinit();
    var log_buffer: [512]u8 = undefined;
    var log = std.Io.Writer.fixed(&log_buffer);

    _ = try mergeVocabularyFile("test", io, &log, &registry, memory, try temporary.dir.realPathFileAlloc(io, "at.json", memory), true);
    try std.testing.expectEqualStrings("", log.buffered());
    _ = try mergeVocabularyFile("test", io, &log, &registry, memory, try temporary.dir.realPathFileAlloc(io, "over.json", memory), true);
    try std.testing.expect(std.mem.endsWith(u8, log.buffered(), ": larger than the 8 MB limit\n"));
}

test "a bad vocabulary is reported with its position and line, naming an unknown value or field" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var registry = try LishRegistry.init(std.testing.allocator);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { contents: []const u8, report: []const u8 }{
        .{
            .contents = "[\n  {\n    \"name\": \"each\",\n    \"params\": [\n      {\n        \"name\": \"item\",\n        \"role\": \"bindng\"\n      }\n    ]\n  }\n]\n",
            .report = "7:17: \"bindng\" is not a known value\n  \"role\": \"bindng\"\n          ^^^^^^^^\n",
        },
        .{
            .contents = "[\n  {\n    \"name\": \"each\",\n    \"arty\": \"single\"\n  }\n]\n",
            .report = "4:5: \"arty\" is not a known field\n  \"arty\": \"single\"\n  ^^^^^^\n",
        },
        .{
            .contents = "[\n  {\n    \"name\": \"each\",\n    \"params\": \"item\"\n  }\n]\n",
            .report = "4:15: this is not the kind of value this field takes\n  \"params\": \"item\"\n            ^\n",
        },
        .{
            .contents = "[\n  {\n    \"category\": \"host\"\n  }\n]\n",
            .report = "4:4: this object is missing a required field\n  }\n   ^\n",
        },
        .{
            .contents = "[\n  {\n    \"name\" \"each\"\n  }\n]\n",
            .report = "3:12: this is not valid JSON\n  \"name\" \"each\"\n         ^\n",
        },
    };
    for (cases) |case| {
        try temporary.dir.writeFile(io, .{ .sub_path = PROJECT_VOCABULARY_FILE, .data = case.contents });
        const path = try temporary.dir.realPathFileAlloc(io, PROJECT_VOCABULARY_FILE, arena.allocator());
        var log_buffer: [1024]u8 = undefined;
        var log = std.Io.Writer.fixed(&log_buffer);

        try std.testing.expectEqual(@as(usize, 0), try mergeVocabularyFile("test", io, &log, &registry, arena.allocator(), path, true));
        const expected = try std.fmt.allocPrint(arena.allocator(), "test: invalid vocabulary '{s}':\n{s}:{s}", .{ path, path, case.report });
        try std.testing.expectEqualStrings(expected, log.buffered());
    }
}

test "positionOf refuses a line or character that doesn't fit in u32" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { json: []const u8, expected: ?diagnostics.Position }{
        .{ .json = "{\"position\":{\"line\":4294967295,\"character\":4294967295}}", .expected = .{ .line = 4294967295, .character = 4294967295 } },
        .{ .json = "{\"position\":{\"line\":4294967296,\"character\":0}}", .expected = null },
        .{ .json = "{\"position\":{\"line\":0,\"character\":4294967296}}", .expected = null },
        .{ .json = "{\"position\":{\"line\":-1,\"character\":0}}", .expected = null },
        .{ .json = "{\"position\":{\"line\":0,\"character\":1.5}}", .expected = null },
    };
    for (cases) |case| {
        const params = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), case.json, .{});
        try std.testing.expectEqual(case.expected, positionOf(params));
    }
}

test "collectRoots skips a workspace folder that isn't an object and keeps the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"workspaceFolders\":[5,{\"uri\":\"file:///a\"},{\"name\":\"no uri\"},{\"uri\":\"file:///b\"}]}", .{});
    var roots: std.ArrayList([]const u8) = .empty;
    try collectRoots(arena.allocator(), &roots, params);
    try std.testing.expectEqual(@as(usize, 2), roots.items.len);
    try std.testing.expectEqualStrings("/a", roots.items[0]);
    try std.testing.expectEqualStrings("/b", roots.items[1]);
}
