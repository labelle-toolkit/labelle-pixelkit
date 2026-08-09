const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The pure core (grid snap, palettes) as a reusable module — file I/O
    // and stb stay out of it so other tools (or the assembler, one day)
    // can consume the algorithms without dragging in C.
    const core_module = b.addModule("pixelkit", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "pixelkit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pixelkit", .module = core_module }},
        }),
    });
    // stb_image / stb_image_write do the PNG codec work — the same vendored
    // single-header route the toolkit's bgfx backend takes.
    exe.root_module.addIncludePath(b.path("vendor"));
    exe.root_module.addCSourceFile(.{ .file = b.path("src/stb_impl.c"), .flags = &.{"-std=c99"} });
    exe.root_module.link_libc = true;
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the pixelkit CLI");
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    run_step.dependOn(&run.step);

    const test_step = b.step("test", "Run pixelkit tests");
    const core_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
}
