const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gc = b.addModule("ziggc", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const tsan = b.option(bool, "tsan", "Instrument runtime and generated tests with ThreadSanitizer") orelse false;
    gc.sanitize_thread = tsan;
    if (tsan) gc.link_libc = true;
    const host = b.graph.host.result;
    // On native GNU/Linux x86_64 the direct backend can link this host tool
    // with system libc alone. Keep target modules on the user's chosen backend.
    const direct = host.cpu.arch == .x86_64 and host.os.tag == .linux and host.abi == .gnu;
    const zgc = b.addExecutable(.{ .name = "zgc", .use_llvm = if (direct) false else null, .root_module = b.createModule(.{
        .root_source_file = b.path("src/superset.zig"),
        .target = b.graph.host,
        .optimize = if (direct) .ReleaseSafe else .Debug,
        .link_libc = if (direct) true else null,
        .strip = if (direct) true else null,
    }) });
    if (direct) zgc.bundle_compiler_rt = false;
    b.installArtifact(zgc);
    var self: std.Build.Dependency = .{ .builder = b };
    const suite = addSupersetModule(b, &self, .{ .source_dir = b.path("examples/managed"), .root = "graphs.zgc", .target = target, .optimize = optimize });
    suite.sanitize_thread = tsan;
    if (tsan) suite.link_libc = true;
    const generated = b.addTest(.{ .root_module = suite });
    const run_generated = b.addRunArtifact(generated);
    b.step("superset", "Run generated Zig tests").dependOn(&run_generated.step);
    const interop = addSupersetExecutable(b, &self, "managed", .{ .source_dir = b.path("examples/managed"), .root = "main.zgc", .target = target, .optimize = optimize });
    interop.root_module.addImport("graphs", suite);
    interop.root_module.addCSourceFile(.{ .file = b.path("examples/borrow.c") });
    interop.root_module.link_libc = true;
    const unit = b.addTest(.{ .root_module = gc });
    const tests = b.step("test", "Run the collector test suite");
    tests.dependOn(&b.addRunArtifact(unit).step);

    tests.dependOn(&run_generated.step);
    const example = b.step("example", "Run JSON catalogue and C pinning examples");
    example.dependOn(&b.addRunArtifact(interop).step);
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
    const scale = b.addExecutable(.{ .name = "ziggc-scale", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/scale.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ziggc", .module = gc }},
    }) });
    const scale_run = b.addRunArtifact(scale);
    if (b.args) |args| scale_run.addArgs(args);
    b.step("scale", "Shared heap rolling windows: gc|gc-bg|manual, threads, pairs per thread").dependOn(&scale_run.step);
    const run_bench = b.addRunArtifact(benchmark);
    if (b.args) |args| run_bench.addArgs(args);
    b.step("bench", "Run the rolling-window benchmark (gc or manual, optional count)").dependOn(&run_bench.step);
}

pub const SupersetOptions = struct {
    /// Module source tree (including ordinary Zig siblings and embedded assets).
    source_dir: std.Build.LazyPath,
    /// Path relative to source_dir.
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
};

pub fn addSupersetModule(b: *std.Build, dep: *std.Build.Dependency, options: SupersetOptions) *std.Build.Module {
    const tool = dep.artifact("zgc");
    const run = b.addRunArtifact(tool);
    run.addFileArg(options.source_dir.path(b, options.root));
    const emitted = run.addOutputFileArg("lowered.zig");
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(options.source_dir, "module", .{});
    const root = files.addCopyFile(emitted, b.fmt("module/{s}.zig", .{options.root}));
    return b.createModule(.{ .root_source_file = root, .target = options.target, .optimize = options.optimize, .imports = &.{.{ .name = "ziggc", .module = dep.module("ziggc") }} });
}

pub fn addSupersetExecutable(b: *std.Build, dep: *std.Build.Dependency, name: []const u8, options: SupersetOptions) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = addSupersetModule(b, dep, options) });
}

pub fn addSupersetTest(b: *std.Build, dep: *std.Build.Dependency, options: SupersetOptions) *std.Build.Step.Compile {
    return b.addTest(.{ .root_module = addSupersetModule(b, dep, options) });
}
