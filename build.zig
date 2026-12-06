const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gc = b.addModule("ziggc", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const unit = b.addTest(.{ .root_module = gc });
    const run = b.addRunArtifact(unit);
    b.step("test", "Run the collector test suite").dependOn(&run.step);
}
