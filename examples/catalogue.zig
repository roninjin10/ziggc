//! Import a JSON catalogue, build a GC graph, then hand ordinary pointers
//! to a stock Zig function. JSON scratch storage has a shorter lifetime.
const std = @import("std");
const gc = @import("ziggc");
const Entry = struct { price: u32, next: ?*Entry = null };

fn total(first: ?*const Entry) u64 {
    var p = first;
    var sum: u64 = 0;
    while (p) |e| : (p = e.next) sum += e.price;
    return sum;
}

pub fn main(init: std.process.Init) !void {
    var h = gc.Heap.init(std.heap.smp_allocator, try gc.Options.fromEnv(init.environ_map));
    defer h.deinit();
    var head = try h.create(?*Entry, null);
    defer head.release();
    {
        var arena = std.heap.ArenaAllocator.init(h.allocator());
        defer arena.deinit();
        const Row = struct { price: u32 };
        const rows = try std.json.parseFromSliceLeaky([]Row, arena.allocator(), "[{\"price\":125},{\"price\":75},{\"price\":300}]", .{});
        for (rows) |row| {
            var e = try h.create(Entry, .{ .price = row.price, .next = head.ptr.* });
            h.store(head.ptr, e.ptr);
            e.release();
        }
    }
    h.collect();
    const sum = total(head.ptr.*);
    if (sum != 500 or h.stats().objects != 4) return error.UnexpectedCatalogue;
    std.debug.print("catalogue total = {d}\n", .{sum});
}
