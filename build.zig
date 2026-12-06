const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gc = b.addModule("ziggc", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const unit = b.addTest(.{ .root_module = gc });
    b.step("test", "Run the collector test suite").dependOn(&b.addRunArtifact(unit).step);

    const example = b.step("example", "Run JSON catalogue and C pinning examples");
    inline for (.{ "catalogue", "ffi" }) |name| {
        const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ ".zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ziggc", .module = gc }},
        }) });
        if (comptime std.mem.eql(u8, name, "ffi")) {
            exe.root_module.addCSourceFile(.{ .file = b.path("examples/borrow.c") });
            exe.root_module.link_libc = true;
        }
        example.dependOn(&b.addRunArtifact(exe).step);
    }
    const stress = b.addExecutable(.{ .name = "churn", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/churn.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ziggc", .module = gc }},
    }) });
    const churn = b.addRunArtifact(stress);
    churn.setEnvironmentVariable("GOGC", "off");
    churn.setEnvironmentVariable("GOMEMLIMIT", "4MiB");
    b.step("stress", "Check RSS and automatic reclamation on a 2 GiB stream (Linux)").dependOn(&churn.step);
    const benchmark = b.addExecutable(.{ .name = "ziggc-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ziggc", .module = gc }},
    }) });
    const run_bench = b.addRunArtifact(benchmark);
    if (b.args) |args| run_bench.addArgs(args);
    b.step("bench", "Run the rolling-window benchmark (gc or manual, optional count)").dependOn(&run_bench.step);
}
