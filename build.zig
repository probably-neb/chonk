const std = @import("std");

const Module = struct {
    name: []const u8,
    exe_name: ?[]const u8 = null,
    mod: ?*std.Build.Module = null,
    exe: ?*std.Build.Step.Compile = null,
    /// Standalone modules import nothing, so they build, test and benchmark
    /// without the UI stack.
    standalone: bool = false,
};

const mod_defs = [_]Module{
    .{ .name = "base" },
    .{ .name = "text" },
    .{ .name = "bin", .exe_name = "chonk" },
    .{ .name = "fs-index", .standalone = true },
    .{ .name = "ui" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const optimize = b.standardOptimizeOption(.{});
    // Zig 0.15's self-hosted linker rejects the R_X86_64_PC64 relocations in
    // current glibc startup objects, so every artifact links with LLD.
    const use_llvm = true;

    const test_step = b.step("test", "Run all tests");
    const check_step = b.step("check", "Run all checks");

    var modules: [mod_defs.len]*std.Build.Module = undefined;
    var exes: [mod_defs.len]?*std.Build.Step.Compile = .{null} ** mod_defs.len;

    for (&mod_defs, 0..) |*mod_def, i| {
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}/{s}.zig", .{ mod_def.name, mod_def.name })),
            .target = target,
            .optimize = optimize,
        });
        modules[i] = mod;
        exes[i] = if (mod_def.exe_name) |name| b.addExecutable(.{
            .name = name,
            .root_module = mod,
            .use_llvm = use_llvm,
            .use_lld = use_llvm,
        }) else null;
        const mod_test_step = b.addTest(.{
            .root_module = mod,
            .use_llvm = use_llvm,
            .use_lld = use_llvm,
        });
        const run_test_cmd = b.addRunArtifact(mod_test_step);
        test_step.dependOn(&run_test_cmd.step);
        check_step.dependOn(&run_test_cmd.step);

        const test_mod = b.step(
            b.fmt("test:{s}", .{mod_def.name}),
            b.fmt("Run tests for {s}", .{mod_def.name}),
        );
        test_mod.dependOn(&run_test_cmd.step);

        const check_exe = b.addExecutable(.{
            .name = b.fmt("check-{s}", .{mod_def.name}),
            .root_module = mod,
            .use_llvm = use_llvm,
            .use_lld = use_llvm,
        });
        check_step.dependOn(&check_exe.step);
    }

    const fs_index_mod = modules[3];
    std.debug.assert(std.mem.eql(u8, mod_defs[3].name, "fs-index"));
    const bench_index_mod = b.createModule(.{
        .root_source_file = b.path("bench/fs_index.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_index_mod.addImport("fs-index", fs_index_mod);
    const bench_index_exe = b.addExecutable(.{
        .name = "bench-fs-index",
        .root_module = bench_index_mod,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    const bench_index_install = b.addInstallArtifact(bench_index_exe, .{});
    b.step("bench-index", "Build the index benchmark").dependOn(&bench_index_install.step);

    const bench_floor_exe = b.addExecutable(.{
        .name = "bench-floor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/floor.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    const bench_floor_install = b.addInstallArtifact(bench_floor_exe, .{});
    b.step("bench-floor", "Build the scan floor benchmark").dependOn(&bench_floor_install.step);

    for (modules, 0..) |mod, i| {
        if (mod_defs[i].standalone) continue;
        for (modules, mod_defs, 0..) |other_mod, other_mod_def, j| {
            if (i == j) {
                continue;
            }
            mod.addImport(other_mod_def.name, other_mod);
        }
    }

    {
        const raylib_dep = b.dependency("raylib-zig", .{
            .target = target,
            .optimize = optimize,
            // A static raylib archive picks up the system .so files it links,
            // which makes LLD warn and the first link of every build fail.
            .linkage = std.builtin.LinkMode.dynamic,
        });

        const raylib = raylib_dep.module("raylib"); // main raylib module
        const raygui = raylib_dep.module("raygui"); // raygui module
        const raylib_artifact = raylib_dep.artifact("raylib"); // raylib C library
        b.installArtifact(raylib_artifact);

        for (modules, mod_defs) |mod, mod_def| {
            if (mod_def.standalone) continue;
            mod.linkLibrary(raylib_artifact);
            mod.addImport("raylib", raylib);
            mod.addImport("raygui", raygui);
        }
    }
    {
        const zclay_dep = b.dependency("clay", .{
            .target = target,
            .optimize = optimize,
        });

        for (modules, mod_defs) |mod, mod_def| {
            if (mod_def.standalone) continue;
            mod.addImport("clay", zclay_dep.module("zclay"));
        }
    }
    {
        const freetype_dep = b.dependency("mach-freetype", .{
            .target = target,
            .optimize = optimize,
            .enable_brotli = false,
        });

        for (modules, mod_defs) |mod, mod_def| {
            if (mod_def.standalone) continue;
            mod.addImport("freetype", freetype_dep.module("mach-freetype"));
            mod.addImport("harfbuzz", freetype_dep.module("mach-harfbuzz"));
        }
    }
    for (modules, mod_defs) |mod, mod_def| {
        if (mod_def.standalone) continue;
        mod.addAnonymousImport("FiraSans-Regular.ttf", .{
            .root_source_file = b.path("src/assets/fonts/FiraSans-Regular.ttf"),
        });
    }

    for (exes) |exe| {
        if (exe) |executable| {
            // libraylib.so installs to zig-out/lib, beside zig-out/bin.
            executable.root_module.addRPathSpecial("$ORIGIN/../lib");
            const install_step = b.addInstallArtifact(executable, .{});
            const run_cmd = b.addRunArtifact(executable);

            run_cmd.step.dependOn(&install_step.step);
            b.installArtifact(executable);

            if (b.args) |args| {
                run_cmd.addArgs(args);
            }

            const run_step = b.step("run", "Run the app");
            run_step.dependOn(&run_cmd.step);
        }
    }
}
