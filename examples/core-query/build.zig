const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sql = b.dependency("sql_pipe", .{
        .target = target,
        .optimize = optimize,
        .@"bundle-sqlite" = true,
    });
    const exe = b.addExecutable(.{
        .use_llvm = if (optimize == .debug) null else true,
        .name = "core-query",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "sql_pipe", .module = sql.module("sql_pipe") }},
        }),
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Query one JSON API").dependOn(&run.step);
}
