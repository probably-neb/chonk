const std = @import("std");

const Module = struct {
    name: []const u8,
    root: ?[]const u8 = null,
    exe: ?[]const u8 = null,
    imports: []const []const u8,
};

const modules = [_]Module{
    .{ .name = "fs-index", .imports = &.{} },
    .{ .name = "text", .imports = &.{
        "freetype",
        "harfbuzz",
        "raylib",
        "FiraSans-Regular.ttf",
        "Fredoka-SemiBold.ttf",
    } },
    .{ .name = "ui", .imports = &.{ "raylib", "text" } },
    .{ .name = "treemap", .imports = &.{ "raylib", "text", "ui" } },
    .{
        .name = "bin",
        .exe = "chonk",
        .imports = &.{ "fs-index", "raylib", "text", "treemap", "ui" },
    },
    .{
        .name = "bench-fs-index",
        .root = "bench/fs_index.zig",
        .exe = "bench-fs-index",
        .imports = &.{"fs-index"},
    },
    .{ .name = "bench-floor", .root = "bench/floor.zig", .exe = "bench-floor", .imports = &.{} },
};

const fonts = [_][]const u8{ "FiraSans-Regular.ttf", "Fredoka-SemiBold.ttf" };

const exe_run_default = "chonk";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_step = b.step("test", "Run all tests");
    const check_step = b.step("check", "Run all checks");

    var registry: std.StringHashMapUnmanaged(*std.Build.Module) = .empty;
    dependencies_register(b, &registry, target, optimize);

    var compiled: [modules.len]*std.Build.Module = undefined;
    for (&modules, &compiled) |*module, *module_compiled| {
        module_compiled.* = b.createModule(.{
            .root_source_file = b.path(module.root orelse b.fmt("src/{s}/{s}.zig", .{
                module.name,
                module.name,
            })),
            .target = target,
            .optimize = optimize,
        });
        registry.put(b.allocator, module.name, module_compiled.*) catch @panic("OOM");
    }

    for (&modules, compiled) |*module, module_compiled| {
        for (module.imports) |import_name| {
            const import = registry.get(import_name) orelse
                std.debug.panic("{s} imports unknown module {s}", .{ module.name, import_name });
            module_compiled.addImport(import_name, import);
        }
        tests_add(b, module, module_compiled, test_step, check_step);
        if (module.exe) |exe_name| {
            exe_add(b, exe_name, module_compiled, check_step);
        } else {
            lib_add(b, module, module_compiled, check_step);
        }
    }
}

fn dependencies_register(
    b: *std.Build,
    registry: *std.StringHashMapUnmanaged(*std.Build.Module),
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    const raylib = b.dependency("raylib-zig", .{
        .target = target,
        .optimize = optimize,
        .linkage = std.builtin.LinkMode.dynamic,
    });
    b.installArtifact(raylib.artifact("raylib"));
    const freetype = b.dependency("mach-freetype", .{
        .target = target,
        .optimize = optimize,
        .enable_brotli = false,
    });
    const entries = [_]struct { []const u8, *std.Build.Module }{
        .{ "raylib", raylib.module("raylib") },
        .{ "freetype", freetype.module("mach-freetype") },
        .{ "harfbuzz", freetype.module("mach-harfbuzz") },
    };
    for (entries) |entry| registry.put(b.allocator, entry[0], entry[1]) catch @panic("OOM");
    for (fonts) |font| {
        const module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/assets/fonts/{s}", .{font})),
        });
        registry.put(b.allocator, font, module) catch @panic("OOM");
    }
}

fn tests_add(
    b: *std.Build,
    module: *const Module,
    module_compiled: *std.Build.Module,
    test_step: *std.Build.Step,
    check_step: *std.Build.Step,
) void {
    const tests = b.addTest(.{ .root_module = module_compiled });
    const tests_run = b.addRunArtifact(tests);
    test_step.dependOn(&tests_run.step);
    check_step.dependOn(&tests_run.step);
    b.step(b.fmt("test:{s}", .{module.name}), b.fmt("Run tests for {s}", .{module.name}))
        .dependOn(&tests_run.step);
}

fn lib_add(
    b: *std.Build,
    module: *const Module,
    module_compiled: *std.Build.Module,
    check_step: *std.Build.Step,
) void {
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = module.name,
        .root_module = module_compiled,
    });
    b.installArtifact(lib);
    check_step.dependOn(&lib.step);
}

fn exe_add(
    b: *std.Build,
    exe_name: []const u8,
    module_compiled: *std.Build.Module,
    check_step: *std.Build.Step,
) void {
    const exe = b.addExecutable(.{
        .name = exe_name,
        .root_module = module_compiled,
    });
    exe.root_module.addRPathSpecial("$ORIGIN/../lib");
    const exe_install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&exe_install.step);
    check_step.dependOn(&exe.step);

    const exe_run = b.addRunArtifact(exe);
    exe_run.step.dependOn(&exe_install.step);
    exe_run.addPassthruArgs();
    b.step(b.fmt("run:{s}", .{exe_name}), b.fmt("Run {s}", .{exe_name})).dependOn(&exe_run.step);
    if (std.mem.eql(u8, exe_name, exe_run_default)) {
        b.step("run", b.fmt("Run {s}", .{exe_name})).dependOn(&exe_run.step);
    }
}
