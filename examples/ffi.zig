const std = @import("std");
const gc = @import("ziggc");
const Sample = extern struct { value: i64 };
extern fn remember(sample: *const Sample) void;
extern fn read_and_forget() i64;

pub fn main() !void {
    var heap = gc.Heap.init(std.heap.smp_allocator, .{});
    defer heap.deinit();
    var s = try heap.create(Sample, .{ .value = 314 });
    var c_lifetime = heap.pin(s.ptr).?;
    remember(s.ptr);
    s.release();
    heap.collect();
    const value = read_and_forget();
    c_lifetime.release();
    heap.collect();
    if (value != 314 or heap.stats().objects != 0) return error.InvalidLifetime;
    std.debug.print("C read {d} across collection\n", .{value});
}
