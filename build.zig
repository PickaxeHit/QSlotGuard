const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.Optimize, "optimize", "Optimization mode") orelse .safe;
    const exe = b.addExecutable(.{
        .name = "qsg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addCSourceFile(.{ .file = b.path("src/linux_abi.c"), .flags = &.{} });
    b.installArtifact(exe);
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    tests.root_module.addCSourceFile(.{ .file = b.path("src/linux_abi.c"), .flags = &.{} });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run qsg").dependOn(&run.step);
}
