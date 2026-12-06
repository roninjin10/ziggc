#!/usr/bin/env bash
# Exercise the same package-manager and module-import path used by consumers.
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
package="${1:-$project}"
scratch="$(mktemp -d)"
trap 'rm -r -- "$scratch"' EXIT
mkdir "$scratch/consumer"
cd "$scratch/consumer"
zig init >/dev/null
zig fetch --save=ziggc "$package"
cat > build.zig <<'ZIG'
const std = @import("std");
const ziggc = @import("ziggc");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("ziggc", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{ .name = "consumer", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ziggc", .module = dep.module("ziggc") }},
    }) });
    const mod = ziggc.addSupersetModule(b, dep, .{.source_dir=b.path("managed"),.root="answer.zgc",.target=target,.optimize=optimize});
    exe.root_module.addImport("answer",mod);
    const tests = ziggc.addSupersetTest(b, dep, .{.source_dir=b.path("managed"),.root="answer.zgc",.target=target,.optimize=optimize});
    b.default_step.dependOn(&b.addRunArtifact(tests).step);
    b.default_step.dependOn(&b.addRunArtifact(exe).step);
}
ZIG
mkdir managed
cat > managed/answer.zgc <<'ZIG'
const gc = @import("ziggc");
const multiplier = @import("factor.zig");
test "managed consumer" {
    const std = @import("std");
    try gc.init(std.testing.allocator, .{});
    defer gc.deinit();
    try std.testing.expectEqual(42, try compute());
}
pub gc fn compute() !u64 {
    const n = try gc.new(u64, 21);
    gc.collect();
    return multiplier.factor * n.*;
}
ZIG
echo 'pub const factor = 2;' > managed/factor.zig
cat > src/main.zig <<'ZIG'
const std = @import("std");
const gc = @import("ziggc");
pub fn main() !void {
    var heap = gc.Heap.init(std.heap.smp_allocator, .{});
    defer heap.deinit();
    var answer = try heap.create(u64, 42);
    defer answer.release();
    heap.collect();
    try gc.init(std.heap.smp_allocator,.{});
    defer gc.deinit();
    if (answer.ptr.* != 42 or try @import("answer").compute() != 42) return error.BadValue;
}
ZIG
zig build --summary all
cat > invalid.zig <<'ZIG'
const gc = @import("ziggc");
const U = extern union { number: usize, pointer: *u8 };
test "ambiguous storage" {
    var heap = gc.Heap.init(@import("std").testing.allocator, .{});
    defer heap.deinit();
    _ = try heap.create(U, .{ .number = 1 });
}
ZIG
if zig test --dep ziggc -Mroot=invalid.zig "-Mziggc=$project/src/root.zig" >compile.log 2>&1; then
    echo "pointer-bearing untagged union unexpectedly compiled" >&2
    exit 1
fi
grep -F "GC tracing needs a tagged union" compile.log

