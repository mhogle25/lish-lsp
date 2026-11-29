//! Generic LSP server glue, shared by the lish-lsp binary and a sibling server
//! (folio-lsp). Plain helper functions, no `Server` struct: JSON-RPC response
//! framing, lifecycle gating, JSON field helpers, workspace-root collection, and
//! host-vocabulary file loading. Each language server owns its own `server.zig`
//! (struct + dispatch + handlers) and calls these for the parts that are not
//! language specific.

const std = @import("std");
const protocol = @import("protocol.zig");
const uri_mod = @import("uri.zig");
const lish_registry = @import("lish_registry.zig");
const diagnostics = @import("diagnostics.zig");

const LishRegistry = lish_registry.LishRegistry;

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

// --- JSON-RPC messages ---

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
    try protocol.writeMessage(writer, allocator, ErrorResponse{ .id = id, .@"error" = .{ .code = @backingInt(code), .message = message } });
}

// --- Lifecycle ---

pub const Reject = struct { code: ErrorCode, message: []const u8 };

/// LSP lifecycle gating (uninitialized -> initialized -> shutdown). Returns the
/// rejection (code + message) if `method` may not run in `state`, else null.
pub fn lifecycleReject(state: State, method: []const u8) ?Reject {
    if (state == .uninitialized and !std.mem.eql(u8, method, "initialize") and !std.mem.eql(u8, method, "exit"))
        return .{ .code = .server_not_initialized, .message = "server not initialized" };
    if (state == .shutdown and !std.mem.eql(u8, method, "exit"))
        return .{ .code = .invalid_request, .message = "server has shut down" };
    return null;
}

// --- JSON field helpers ---

pub fn stringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = obj.get(name) orelse return null;
    if (v != .string) return null;
    return v.string;
}

/// The editor's `version`, or null when it sent none (or sent something other than an integer).
pub fn versionField(obj: std.json.ObjectMap) ?i64 {
    const value = obj.get("version") orelse return null;
    if (value != .integer) return null;
    return value.integer;
}

/// Read the `position` object (`{line, character}`) from request params.
pub fn positionOf(params: ?std.json.Value) ?diagnostics.Position {
    const p = params orelse return null;
    if (p != .object) return null;

    const pos = p.object.get("position") orelse return null;
    if (pos != .object) return null;

    const line = pos.object.get("line") orelse return null;
    const character = pos.object.get("character") orelse return null;
    if (line != .integer or character != .integer) return null;
    if (line.integer < 0 or character.integer < 0) return null;

    return .{ .line = @intCast(line.integer), .character = @intCast(character.integer) };
}

// --- Workspace roots ---

/// Record the workspace roots from `initialize` params as filesystem paths into
/// `roots`. Precedence follows the spec: `workspaceFolders` (each folder's
/// `uri`), then the deprecated `rootUri`, then the deprecated `rootPath`. URIs
/// are decoded to paths; a non-`file://` URI is skipped.
pub fn collectRoots(allocator: std.mem.Allocator, roots: *std.ArrayList([]const u8), params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;

    if (p.object.get("workspaceFolders")) |folders| {
        if (folders == .array) {
            for (folders.array.items) |folder| {
                if (folder != .object) continue;
                const folder_uri = stringField(folder.object, "uri") orelse continue;
                try addRootFromUri(allocator, roots, folder_uri);
            }
            return;
        }
    }
    if (stringField(p.object, "rootUri")) |root_uri| {
        try addRootFromUri(allocator, roots, root_uri);
        return;
    }
    if (stringField(p.object, "rootPath")) |root_path| {
        try roots.append(allocator, try allocator.dupe(u8, root_path));
    }
}

fn addRootFromUri(allocator: std.mem.Allocator, roots: *std.ArrayList([]const u8), root_uri: []const u8) !void {
    const path = (try uri_mod.toPath(allocator, root_uri)) orelse return;
    try roots.append(allocator, path);
}

// --- Host vocabulary loading ---

/// Merge host ops into `registry` from two sources, in precedence order (the
/// first to register a given name wins; builtins, registered earlier, always
/// win): explicit `specs`, then per-project `lish.ops.json` at each root.
/// Failures are logged to `log` and skipped; an absent auto-discovered file is
/// normal and silent.
/// Returns the total number of host ops merged across all sources.
pub fn loadVocabularies(
    name: []const u8,
    project_file: []const u8,
    io: std.Io,
    log: *std.Io.Writer,
    allocator: std.mem.Allocator,
    registry: *LishRegistry,
    specs: []const []const u8,
    roots: []const []const u8,
) usize {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var total: usize = 0;

    // 1. Explicit setting: a missing path is a misconfiguration worth logging.
    for (specs) |spec| {
        const path = resolveVocabularyPath(scratch, roots, spec) catch continue orelse {
            log.print("{s}: cannot resolve vocabulary path '{s}' (no workspace root)\n", .{ name, spec }) catch {};
            continue;
        };
        total += mergeVocabularyFile(name, io, log, registry, scratch, path, true);
    }

    // 2. Per-project auto-discovery at each workspace root.
    for (roots) |root| {
        const path = std.Io.Dir.path.join(scratch, &.{ root, project_file }) catch continue;
        total += mergeVocabularyFile(name, io, log, registry, scratch, path, false);
    }

    log.flush() catch {};
    return total;
}

/// Read `path` and merge its ops, returning the count merged. A `required` file
/// (explicit setting) logs on read failure; an optional (auto-discovered) file
/// that is simply absent is skipped silently. Malformed JSON always logs.
pub fn mergeVocabularyFile(name: []const u8, io: std.Io, log: *std.Io.Writer, registry: *LishRegistry, scratch: std.mem.Allocator, path: []const u8, required: bool) usize {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, scratch, .limited(VOCABULARY_MAX_SIZE)) catch |err| {
        if (required) log.print("{s}: cannot read vocabulary '{s}': {s}\n", .{ name, path, @errorName(err) }) catch {};
        return 0;
    };
    const merged = registry.loadVocabulary(bytes) catch |err| {
        log.print("{s}: invalid vocabulary '{s}': {s}\n", .{ name, path, @errorName(err) }) catch {};
        return 0;
    };
    if (merged > 0) log.print("{s}: merged {d} ops from '{s}'\n", .{ name, merged, path }) catch {};
    return merged;
}

/// Record `initializationOptions.vocabulary` (a string or array of strings) as
/// host-vocabulary file specs in `specs`. Anything else is ignored.
pub fn collectVocabularySpecs(allocator: std.mem.Allocator, specs: *std.ArrayList([]const u8), params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;
    const opts = p.object.get("initializationOptions") orelse return;
    if (opts != .object) return;
    const vocab = opts.object.get("vocabulary") orelse return;
    switch (vocab) {
        .string => |s| try appendSpec(allocator, specs, s),
        .array => |arr| for (arr.items) |item| {
            if (item == .string) try appendSpec(allocator, specs, item.string);
        },
        else => {},
    }
}

fn appendSpec(allocator: std.mem.Allocator, specs: *std.ArrayList([]const u8), spec: []const u8) !void {
    if (spec.len == 0) return;
    try specs.append(allocator, try allocator.dupe(u8, spec));
}

/// Resolve a vocabulary spec to an absolute path: returned as-is if already
/// absolute, else joined onto the first workspace root. Null when relative and
/// no root is known.
pub fn resolveVocabularyPath(alloc: std.mem.Allocator, roots: []const []const u8, spec: []const u8) !?[]const u8 {
    if (std.Io.Dir.path.isAbsolute(spec)) return try alloc.dupe(u8, spec);
    if (roots.len == 0) return null;
    return try std.Io.Dir.path.join(alloc, &.{ roots[0], spec });
}

const lsp = @import("lsp_types.zig");

/// The body of one framed message, checked against its Content-Length.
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
