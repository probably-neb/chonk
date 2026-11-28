const std = @import("std");

pub fn build(b: *std.Build) !void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});
    const use_system_zlib = b.option(bool, "use_system_zlib", "Use system zlib") orelse false;
    const enable_brotli = b.option(bool, "enable_brotli", "Build brotli") orelse false;

    const freetype_module = b.addModule("mach-freetype", .{
        .root_source_file = b.path("src/freetype.zig"),
        .target = target,
        .optimize = optimize,
    });
    const harfbuzz_module = b.addModule("mach-harfbuzz", .{
        .root_source_file = b.path("src/harfbuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "freetype", .module = freetype_module }},
    });

    const freetype_c = b.addTranslateC(.{
        .root_source_file = b.path("src/freetype_c.h"),
        .target = target,
        .optimize = optimize,
    });
    const harfbuzz_c = b.addTranslateC(.{
        .root_source_file = b.path("src/harfbuzz_c.h"),
        .target = target,
        .optimize = optimize,
    });

    if (b.lazyDependency("freetype", .{
        .target = target,
        .optimize = optimize,
        .use_system_zlib = use_system_zlib,
        .enable_brotli = enable_brotli,
    })) |dep| {
        const freetype_lib = dep.artifact("freetype");
        freetype_c.addIncludePath(freetype_lib.getEmittedIncludeTree());
        harfbuzz_c.addIncludePath(freetype_lib.getEmittedIncludeTree());
        freetype_module.linkLibrary(freetype_lib);
        harfbuzz_module.linkLibrary(freetype_lib);
    }
    if (b.lazyDependency("harfbuzz", .{
        .target = target,
        .optimize = optimize,
        .enable_freetype = true,
        .freetype_use_system_zlib = use_system_zlib,
        .freetype_enable_brotli = enable_brotli,
    })) |dep| {
        const harfbuzz_lib = dep.artifact("harfbuzz");
        harfbuzz_c.addIncludePath(harfbuzz_lib.getEmittedIncludeTree());
        harfbuzz_module.linkLibrary(harfbuzz_lib);
    }

    freetype_module.addImport("freetype_c", freetype_c.createModule());
    harfbuzz_module.addImport("harfbuzz_c", harfbuzz_c.createModule());

    const freetype_tests = b.addTest(.{ .name = "freetype-tests", .root_module = freetype_module });
    const harfbuzz_tests = b.addTest(.{ .name = "harfbuzz-tests", .root_module = harfbuzz_module });
    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&b.addRunArtifact(freetype_tests).step);
    test_step.dependOn(&b.addRunArtifact(harfbuzz_tests).step);
}
