//! Workspace macro index: macro name -> where it is defined.
//!
//! lish macro names are flat and global by design (no source-level modules or
//! namespacing; prefix conventions and runtime registry parents fill that role),
//! so a macro called from a `.lish` script is just a bare name. To offer
//! go-to-definition we scan the workspace's `.lishmacro` files and remember each
//! macro's header location. The index also stores a rendered signature so hover
//! and token classification can recognise a user macro without re-parsing its
//! file.
//!
//! The data structure is deliberately dumb: build/clear/lookup plus the source
//! indexers. Freshness policy (when to rebuild) lives in the server. Open
//! documents take precedence over their on-disk copies, so unsaved edits win.

const std = @import("std");
const lish = @import("lish");
const snippet = @import("snippet.zig");
const core = @import("server_core.zig");
const uri = @import("uri.zig");
const document_store = @import("document_store.zig");

const Allocator = std.mem.Allocator;
const DocumentStore = document_store.DocumentStore;

/// Directory names never descended into during a scan.
const SKIP_DIRS = [_][]const u8{ "node_modules", ".git", ".zig-cache", "zig-out" };
/// Maximum directory depth below a root (1 = a direct child).
const MAX_DEPTH = 16;
/// Guardrail against pathological trees: stop a root scan after this many entries.
const MAX_ENTRIES_PER_ROOT = 20_000;

/// Where a macro is defined.
pub const MacroDef = struct {
    /// `file://` URI of the defining document.
    uri: []const u8,
    /// Byte span of the header identifier within that document.
    start: u32,
    end: u32,
    /// Call signature rendered from the head, e.g. `clamp lo hi x`.
    signature: []const u8,
    /// LSP completion snippet, e.g. `clamp ${1:lo} ${2:hi} ${3:x}`.
    snippet: []const u8,
    /// Leading docstring comment run, raw (`## ...` markers intact), or empty.
    description: []const u8,
};

pub const WorkspaceIndex = struct {
    /// name -> def. Keys, URIs, and signatures are owned by `arena`.
    map: std.StringHashMapUnmanaged(MacroDef) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: Allocator) WorkspaceIndex {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *WorkspaceIndex) void {
        self.arena.deinit();
    }

    /// Drop every entry, keeping arena pages for reuse on the next build.
    pub fn clear(self: *WorkspaceIndex) void {
        _ = self.arena.reset(.retain_capacity);
        self.map = .empty;
    }

    pub fn lookup(self: *const WorkspaceIndex, name: []const u8) ?MacroDef {
        return self.map.get(name);
    }

    /// Parse `source` as a macro module and record each macro it defines under
    /// `doc_uri`. `scratch` holds the throwaway parse; kept strings are duped
    /// into the index arena. First definition of a name wins (redefinition is
    /// already a lish error).
    pub fn indexSource(self: *WorkspaceIndex, scratch: Allocator, doc_uri: []const u8, source: []const u8) Allocator.Error!void {
        // WithComments so each macro's leading docstring populates `description`
        // (plain parseMacroModule leaves it empty; see docstringBefore).
        const module = (try lish.macro_parser.parseMacroModuleWithComments(scratch, source)).module;
        const arena = self.arena.allocator();

        for (module.macros) |node| {
            const macro = switch (node) {
                .macro => |m| m,
                .err => continue,
            };
            const id = switch (macro.id) {
                .valid => |d| d,
                .err => continue,
            };

            const gop = try self.map.getOrPut(arena, id.name);
            if (gop.found_existing) continue;
            gop.key_ptr.* = try arena.dupe(u8, id.name);
            gop.value_ptr.* = .{
                .uri = try arena.dupe(u8, doc_uri),
                .start = id.position.start,
                .end = id.position.end,
                .signature = try renderSignature(arena, id.name, macro),
                .snippet = try renderSnippet(arena, id.name, macro),
                .description = try arena.dupe(u8, macro.description),
            };
        }
    }

    /// Index every open `.lishmacro` document in the store (from its live text).
    /// The per-document parse is freed before moving to the next, so peak
    /// transient memory is bounded by the largest single document.
    pub fn indexOpenDocs(self: *WorkspaceIndex, gpa: Allocator, store: *DocumentStore) Allocator.Error!void {
        var transient = std.heap.ArenaAllocator.init(gpa);
        defer transient.deinit();

        var it = store.map.iterator();
        while (it.next()) |entry| {
            const doc_uri = entry.key_ptr.*;
            if (!std.mem.endsWith(u8, doc_uri, lish.MACRO_EXTENSION)) continue;
            try self.indexSource(transient.allocator(), doc_uri, entry.value_ptr.text);
            _ = transient.reset(.retain_capacity);
        }
    }

    /// Rebuild from scratch: open documents first (so unsaved edits win), then
    /// every `.lishmacro` on disk under `roots` that is not already open. `gpa`
    /// is a general allocator; build owns a transient arena it resets per file,
    /// so peak transient memory is one file's parse, not the whole workspace's.
    /// Anything the scan skips (an unreadable file or folder, the depth or entry limit) is logged to `log` under `name`.
    pub fn build(self: *WorkspaceIndex, io: std.Io, gpa: Allocator, roots: []const []const u8, store: *DocumentStore, name: []const u8, log: *std.Io.Writer) Allocator.Error!void {
        self.clear();

        var transient = std.heap.ArenaAllocator.init(gpa);
        defer transient.deinit();

        // Open documents win over their on-disk copies; record their URIs so the
        // disk scan can skip re-reading them.
        var open_uris: std.StringHashMapUnmanaged(void) = .empty;
        defer open_uris.deinit(gpa);

        var it = store.map.iterator();
        while (it.next()) |entry| {
            const doc_uri = entry.key_ptr.*;
            if (!std.mem.endsWith(u8, doc_uri, lish.MACRO_EXTENSION)) continue;
            try self.indexSource(transient.allocator(), doc_uri, entry.value_ptr.text);
            try open_uris.put(gpa, doc_uri, {});
            _ = transient.reset(.retain_capacity);
        }

        for (roots) |root| self.scanRoot(io, gpa, root, &open_uris, name, log) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => core.logLine(log, "{s}: stopped scanning '{s}': {s}\n", .{ name, root, @errorName(err) }),
        };
    }

    /// Walk one root for `.lishmacro` files, skipping files already indexed from
    /// an open document. The walker uses `gpa` directly (its state must persist
    /// across the walk); per-file work goes through a transient arena reset after
    /// each file. Best-effort: a directory or file that fails is skipped rather
    /// than aborting the scan.
    fn scanRoot(
        self: *WorkspaceIndex,
        io: std.Io,
        gpa: Allocator,
        root: []const u8,
        open_uris: *std.StringHashMapUnmanaged(void),
        name: []const u8,
        log: *std.Io.Writer,
    ) !void {
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
            return core.logLine(log, "{s}: cannot scan '{s}': {s}\n", .{ name, root, @errorName(err) });
        };
        defer dir.close(io);

        var walker = try dir.walkSelectively(gpa);
        defer walker.deinit();

        var file_arena = std.heap.ArenaAllocator.init(gpa);
        defer file_arena.deinit();

        var too_deep: usize = 0;
        defer if (too_deep > 0) core.logLine(log, "{s}: {d} folders under '{s}' are deeper than {d} levels and were not scanned\n", .{ name, too_deep, root, MAX_DEPTH });

        var visited: usize = 0;
        while (try walker.next(io)) |entry| {
            visited += 1;
            if (visited > MAX_ENTRIES_PER_ROOT) {
                return core.logLine(log, "{s}: stopped scanning '{s}' after {d} entries; macros past them have no go-to-definition\n", .{ name, root, MAX_ENTRIES_PER_ROOT });
            }

            switch (entry.kind) {
                .directory => {
                    if (shouldSkipDir(entry.basename)) continue;
                    if (entry.depth() >= MAX_DEPTH) {
                        too_deep += 1;
                        continue;
                    }
                    walker.enter(io, entry) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            core.logLine(log, "{s}: cannot open '{s}/{s}': {s}\n", .{ name, root, entry.path, @errorName(err) });
                            continue;
                        },
                    };
                },
                .file => {
                    defer _ = file_arena.reset(.retain_capacity);
                    if (!std.mem.endsWith(u8, entry.basename, lish.MACRO_EXTENSION)) continue;

                    const scratch = file_arena.allocator();
                    const full_path = try std.Io.Dir.path.join(scratch, &.{ root, entry.path });
                    const file_uri = try uri.fromPath(scratch, full_path);
                    if (open_uris.contains(file_uri)) continue;
                    const source = entry.dir.readFileAlloc(io, entry.basename, scratch, .limited(lish.MACRO_FILE_MAX_SIZE)) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            core.logLine(log, "{s}: cannot read '{s}': {s}\n", .{ name, full_path, @errorName(err) });
                            continue;
                        },
                    };
                    try self.indexSource(scratch, file_uri, source);
                },
                else => {},
            }
        }
    }
};

/// Skip hidden directories and the well-known dependency/build dirs.
fn shouldSkipDir(basename: []const u8) bool {
    if (basename.len > 0 and basename[0] == '.') return true;
    for (SKIP_DIRS) |skip| {
        if (std.mem.eql(u8, basename, skip)) return true;
    }
    return false;
}

/// Render a macro's call signature (`name p1 ~p2`) into `arena`.
fn renderSignature(arena: Allocator, name: []const u8, macro: lish.macro_parser.AstMacro) Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, name);
    for (macro.parameters) |param_node| {
        const param = switch (param_node) {
            .valid => |param| param,
            .err => continue,
        };
        try buf.append(arena, ' ');
        if (param.param_type == .deferred) try buf.append(arena, lish.token.DEFERRED);
        try buf.appendSlice(arena, param.id);
    }
    return buf.toOwnedSlice(arena);
}

/// Render a macro's completion snippet (`name ${1:p1} ${2:p2}`) into `arena`.
fn renderSnippet(arena: Allocator, name: []const u8, macro: lish.macro_parser.AstMacro) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.writeAll(name) catch return error.OutOfMemory;
    var n: usize = 1;
    for (macro.parameters) |param_node| {
        const param = switch (param_node) {
            .valid => |param| param,
            .err => continue,
        };
        snippet.writePlaceholder(&out.writer, n, param.id) catch return error.OutOfMemory;
        n += 1;
    }
    return out.written();
}

// Tests

const testing = std.testing;

test "indexSource records a macro's header position and signature" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    // "double x | * :x 2 ;": "double" header id at bytes [0,6).
    try index.indexSource(a, "file:///lib.lishmacro", "double x | * :x 2 ;");

    const def = index.lookup("double") orelse return error.NotFound;
    try testing.expectEqualStrings("file:///lib.lishmacro", def.uri);
    try testing.expectEqual(@as(u32, 0), def.start);
    try testing.expectEqual(@as(u32, 6), def.end);
    try testing.expectEqualStrings("double x", def.signature);
}

test "indexSource renders deferred params with a ~" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    try index.indexSource(a, "file:///m.lishmacro", "run ~body | if :body 1 ;");
    const def = index.lookup("run") orelse return error.NotFound;
    try testing.expectEqualStrings("run ~body", def.signature);
}

test "indexSource is first-wins on a duplicate name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    try index.indexSource(a, "file:///first.lishmacro", "dup x | :x ;");
    try index.indexSource(a, "file:///second.lishmacro", "dup y | :y ;");

    const def = index.lookup("dup") orelse return error.NotFound;
    try testing.expectEqualStrings("file:///first.lishmacro", def.uri);
}

test "lookup of an unknown name returns null" {
    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    try testing.expect(index.lookup("nope") == null);
}

test "clear empties the index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();

    try index.indexSource(a, "file:///m.lishmacro", "foo | 1 ;");
    try testing.expect(index.lookup("foo") != null);
    index.clear();
    try testing.expect(index.lookup("foo") == null);
}

test "indexOpenDocs indexes only .lishmacro documents from the store" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var store = DocumentStore.init(testing.allocator);
    defer store.deinit();
    try store.open("file:///a.lishmacro", "indoc x | :x ;", 1);
    try store.open("file:///b.lish", "(+ 1 2)", 1);

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    try index.indexOpenDocs(a, &store);

    try testing.expect(index.lookup("indoc") != null);
}

test "build scans .lishmacro files on disk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var io_instance: std.Io.Threaded = .init(testing.allocator, .{});
    defer io_instance.deinit();
    const io = io_instance.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lib.lishmacro", .data = "double x | * :x 2 ;" });

    const root = try std.Io.Dir.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });

    var store = DocumentStore.init(testing.allocator);
    defer store.deinit();

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    var test_log_buffer: [1024]u8 = undefined;
    var test_log = std.Io.Writer.fixed(&test_log_buffer);
    try index.build(io, a, &.{root}, &store, "test", &test_log);

    const def = index.lookup("double") orelse return error.NotFound;
    try testing.expect(std.mem.endsWith(u8, def.uri, "lib.lishmacro"));
    try testing.expectEqualStrings("double x", def.signature);
}

test "build prefers an open document over its on-disk copy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var io_instance: std.Io.Threaded = .init(testing.allocator, .{});
    defer io_instance.deinit();
    const io = io_instance.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lib.lishmacro", .data = "onlyondisk | 1 ;" });

    const root = try std.Io.Dir.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    const file_uri = try uri.fromPath(a, try std.Io.Dir.path.join(a, &.{ root, "lib.lishmacro" }));

    var store = DocumentStore.init(testing.allocator);
    defer store.deinit();
    // The open buffer defines a different macro than the saved file.
    try store.open(file_uri, "onlyopen | 2 ;", 2);

    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    var test_log_buffer: [1024]u8 = undefined;
    var test_log = std.Io.Writer.fixed(&test_log_buffer);
    try index.build(io, a, &.{root}, &store, "test", &test_log);

    try testing.expect(index.lookup("onlyopen") != null);
    try testing.expect(index.lookup("onlyondisk") == null);
}

test "build never drops a macro file: it indexes it or fails with OutOfMemory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Big enough that reading it needs fresh memory, not room left in the scan's arena.
    const filler: [70_000]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "combat.lishmacro", .data = "## " ++ filler ++ "\nstrike x | + :x 1 ;\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var store = DocumentStore.init(testing.allocator);
    defer store.deinit();

    var test_log_buffer: [1024]u8 = undefined;
    var test_log = std.Io.Writer.fixed(&test_log_buffer);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var index = WorkspaceIndex.init(testing.allocator);
        defer index.deinit();
        var fail_once = lish.fail_once.FailOnceAllocator.init(testing.allocator, fail_index);
        index.build(io, fail_once.allocator(), &.{root}, &store, "test", &test_log) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expect(index.lookup("strike") != null);
        if (!fail_once.failed) break;
    }
}

test "the scan logs what it skips: a root it can't open, a file too big to read, folders past the depth limit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const oversized = try testing.allocator.alloc(u8, lish.MACRO_FILE_MAX_SIZE + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "huge.lishmacro", .data = oversized });
    var deep_path: std.ArrayList(u8) = .empty;
    defer deep_path.deinit(testing.allocator);
    for (0..MAX_DEPTH + 1) |_| try deep_path.appendSlice(testing.allocator, "d/");
    try tmp.dir.createDirPath(io, deep_path.items);
    const deep_file = try std.mem.concat(testing.allocator, u8, &.{ deep_path.items, "deep.lishmacro" });
    defer testing.allocator.free(deep_file);
    try tmp.dir.writeFile(io, .{ .sub_path = deep_file, .data = "deep x | :x ;\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var store = DocumentStore.init(testing.allocator);
    defer store.deinit();
    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    var log_buffer: [4096]u8 = undefined;
    var log = std.Io.Writer.fixed(&log_buffer);
    try index.build(io, testing.allocator, &.{ "/no/such/root", root }, &store, "test", &log);

    const logged = log.buffered();
    try testing.expect(std.mem.find(u8, logged, "test: cannot scan '/no/such/root': FileNotFound\n") != null);
    try testing.expect(std.mem.find(u8, logged, "huge.lishmacro': StreamTooLong\n") != null);
    try testing.expect(std.mem.find(u8, logged, "test: 1 folders under '") != null);
    try testing.expect(std.mem.find(u8, logged, "are deeper than 16 levels and were not scanned\n") != null);
    try testing.expect(index.lookup("deep") == null);
}

test "the scan logs where it stopped when a root holds more entries than the limit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var name_buffer: [32]u8 = undefined;
    for (0..MAX_ENTRIES_PER_ROOT + 1) |number| {
        const file_name = try std.fmt.bufPrint(&name_buffer, "f{d}", .{number});
        try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "" });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var store = DocumentStore.init(testing.allocator);
    defer store.deinit();
    var index = WorkspaceIndex.init(testing.allocator);
    defer index.deinit();
    var log_buffer: [1024]u8 = undefined;
    var log = std.Io.Writer.fixed(&log_buffer);
    try index.build(io, testing.allocator, &.{root}, &store, "test", &log);

    const expected = try std.fmt.allocPrint(testing.allocator, "test: stopped scanning '{s}' after {d} entries; macros past them have no go-to-definition\n", .{ root, MAX_ENTRIES_PER_ROOT });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, log.buffered());
}
