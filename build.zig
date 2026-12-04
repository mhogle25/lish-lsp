const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lish_dependency = b.dependency("lish", .{
        .target = target,
        .optimize = optimize,
    });
    const lish_mod = lish_dependency.module("lish");

    // Reusable library surface (src/root.zig): the LSP analysis engines +
    // plumbing that a sibling server (folio-lsp) imports as `lish_lsp`. Excludes
    // server.zig / main.zig, which are private to this binary. The binary itself
    // also imports it, so the library compiles exactly once.
    const library_module = b.addModule("lish_lsp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "lish", .module = lish_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "lish-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lish", .module = lish_mod },
                .{ .name = "lish_lsp", .module = library_module },
            },
        }),
    });
    b.installArtifact(exe);

    const run_command = b.addRunArtifact(exe);
    run_command.step.dependOn(b.getInstallStep());
    run_command.addPassthruArgs();
    const run_step = b.step("run", "Run the lish LSP server (stdio)");
    run_step.dependOn(&run_command.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lish", .module = lish_mod },
                .{ .name = "lish_lsp", .module = library_module },
            },
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run lish-lsp tests");
    test_step.dependOn(&run_tests.step);

    // The reusable library's tests, run through root.zig.
    const library_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lish", .module = lish_mod },
            },
        }),
    });
    const run_library_tests = b.addRunArtifact(library_tests);
    test_step.dependOn(&run_library_tests.step);
}
