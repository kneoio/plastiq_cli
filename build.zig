const std = @import("std");

fn xiphLib(
    b: *std.Build,
    name: []const u8,
    root: std.Build.LazyPath,
    files: []const []const u8,
    flags: []const []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = name,
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    lib.root_module.addCSourceFiles(.{ .root = root, .files = files, .flags = flags });
    return lib;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ogg_dep = b.dependency("ogg", .{});
    const opusfile_dep = b.dependency("opusfile", .{});
    const opusenc_dep = b.dependency("opusenc", .{});
    const c_optimize: std.builtin.OptimizeMode = if (optimize == .debug) .fast else optimize;
    const opus_dep = b.dependency("opus", .{ .target = target, .optimize = c_optimize });
    const opus_lib = opus_dep.artifact("opus");

    const ogg_cfg = b.addWriteFiles();
    _ = ogg_cfg.add("ogg/config_types.h",
        \\#ifndef __CONFIG_TYPES_H__
        \\#define __CONFIG_TYPES_H__
        \\#include <stdint.h>
        \\typedef int16_t ogg_int16_t;
        \\typedef uint16_t ogg_uint16_t;
        \\typedef int32_t ogg_int32_t;
        \\typedef uint32_t ogg_uint32_t;
        \\typedef int64_t ogg_int64_t;
        \\typedef uint64_t ogg_uint64_t;
        \\#endif
        \\
    );

    const ogg = xiphLib(b, "ogg", ogg_dep.path("."), &.{ "src/bitwise.c", "src/framing.c" }, &.{}, target, c_optimize);
    ogg.root_module.addIncludePath(ogg_dep.path("include"));
    ogg.root_module.addIncludePath(ogg_cfg.getDirectory());

    const opusfile = xiphLib(b, "opusfile", opusfile_dep.path("."), &.{ "src/info.c", "src/internal.c", "src/opusfile.c", "src/stream.c" }, &.{ "-DOP_DISABLE_HTTP", "-DOP_HAVE_LRINTF" }, target, c_optimize);
    opusfile.root_module.addIncludePath(opusfile_dep.path("include"));
    opusfile.root_module.addIncludePath(opusfile_dep.path("src"));
    opusfile.root_module.addIncludePath(ogg_dep.path("include"));
    opusfile.root_module.addIncludePath(ogg_cfg.getDirectory());
    opusfile.root_module.linkLibrary(opus_lib);

    const opusenc = xiphLib(b, "opusenc", opusenc_dep.path("."), &.{
        "src/opusenc.c",   "src/picture.c",         "src/resample.c",
        "src/ogg_packer.c", "src/opus_header.c", "src/unicode_support.c",
    }, &.{
        "-DOUTSIDE_SPEEX",
        "-DRANDOM_PREFIX=libopusenc",
        "-DPACKAGE_NAME=\"libopusenc\"",
        "-DPACKAGE_VERSION=\"0.2.1\"",
        "-DFLOATING_POINT",
        "-DUSE_ALLOCA",
    }, target, c_optimize);
    opusenc.root_module.addIncludePath(opusenc_dep.path("include"));
    opusenc.root_module.addIncludePath(opusenc_dep.path("src"));
    opusenc.root_module.addIncludePath(ogg_dep.path("include"));
    opusenc.root_module.addIncludePath(ogg_cfg.getDirectory());
    opusenc.root_module.linkLibrary(opus_lib);

    const shim = xiphLib(b, "pqshim", b.path("src/core/c"), &.{"shim.c"}, &.{"-fno-sanitize=undefined"}, target, c_optimize);
    shim.root_module.addIncludePath(b.path("src/core/c"));
    shim.root_module.addIncludePath(b.path("third_party/miniaudio"));
    shim.root_module.addIncludePath(opusfile_dep.path("include"));
    shim.root_module.addIncludePath(opusenc_dep.path("include"));
    shim.root_module.addIncludePath(ogg_dep.path("include"));
    shim.root_module.addIncludePath(ogg_cfg.getDirectory());
    shim.root_module.linkLibrary(opus_lib);
    shim.root_module.linkLibrary(opusfile);
    shim.root_module.linkLibrary(opusenc);
    shim.root_module.linkLibrary(ogg);

    const core = b.addModule("plastiq_core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core.addIncludePath(b.path("src/core/c"));
    core.linkLibrary(shim);
    core.linkLibrary(opusfile);
    core.linkLibrary(opusenc);
    core.linkLibrary(ogg);
    core.linkLibrary(opus_lib);
    switch (target.result.os.tag) {
        .macos => {
            core.linkFramework("CoreFoundation", .{});
            core.linkFramework("CoreAudio", .{});
            core.linkFramework("AudioToolbox", .{});
        },
        .windows => {
            core.linkSystemLibrary("ole32", .{});
            core.linkSystemLibrary("winmm", .{});
        },
        else => {},
    }

    const uucode = b.dependency("uucode", .{
        .target = target,
        .optimize = c_optimize,
        .fields = @as([]const []const u8, &.{ "east_asian_width", "grapheme_break", "general_category", "is_emoji_presentation" }),
    });
    const vaxis = b.createModule(.{
        .root_source_file = b.path("third_party/vaxis/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "uucode", .module = uucode.module("uucode") }},
    });

    const exe = b.addExecutable(.{
        .name = "plastiq",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "plastiq_core", .module = core }, .{ .name = "vaxis", .module = vaxis } },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run plastiq").dependOn(&run.step);

    const core_tests = b.addTest(.{ .root_module = core });
    const cli_tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run unit tests");
    const run_core_tests = b.addRunArtifact(core_tests);
    run_core_tests.setCwd(b.path("."));
    const run_cli_tests = b.addRunArtifact(cli_tests);
    run_cli_tests.setCwd(b.path("."));
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_cli_tests.step);
}
