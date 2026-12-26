const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_support = b.dependency("zig_test_support", .{
        .target = target,
        .optimize = optimize,
    });
    const png_mod = test_support.module("png");
    const files_mod = test_support.module("files");

    const module = b.addModule("web_parity", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "png", .module = png_mod },
            .{ .name = "files", .module = files_mod },
        },
    });

    const unit_tests = b.addTest(.{
        .root_module = module,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    run_unit_tests.setCwd(b.path("."));

    const api_test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "web_parity", .module = module },
        },
    });
    const api_tests = b.addTest(.{
        .root_module = api_test_mod,
    });
    const run_api_tests = b.addRunArtifact(api_tests);
    run_api_tests.setCwd(b.path("."));

    const test_step = b.step("test", "Run pixel, casefold, element, and receipt parity tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_api_tests.step);
}
