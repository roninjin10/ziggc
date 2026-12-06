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
    b.default_step.dependOn(&b.addRunArtifact(exe).step);
}
ZIG
cat > src/main.zig <<'ZIG'
const std = @import("std");
const gc = @import("ziggc");
pub fn main() !void {
    var heap = gc.Heap.init(std.heap.smp_allocator, .{});
    defer heap.deinit();
    var answer = try heap.create(u64, 42);
    defer answer.release();
    heap.collect();
    if (answer.ptr.* != 42) return error.BadValue;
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

