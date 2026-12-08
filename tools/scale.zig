const std = @import("std");
const gc = @import("ziggc");
const Node = struct { i: usize, child: ?*Node = null, pad: [48]u8 = @splat(0) };
const alloc = std.heap.c_allocator;
const Context = struct { heap: *gc.Heap, n: usize, sum: usize align(128) = 0 };
fn run(comptime managed: bool, c: *Context) void {
    const Ref = if (managed) gc.Root(*Node) else *Node;
    var cache: if (@hasDecl(gc, "MCache")) gc.MCache else void = undefined;
    if (managed and @hasDecl(gc, "MCache")) c.heap.attachThread(&cache);
    defer if (managed and @hasDecl(gc, "MCache")) cache.detach();
    var ring: [512]?Ref = @splat(null);
    var sum: usize = 0;
    for (0..c.n) |i| {
        if (managed) {
            var child = c.heap.create(Node, .{ .i = i }) catch @panic("allocation");
            const parent = c.heap.create(Node, .{ .i = i, .child = child.ptr }) catch @panic("allocation");
            child.release();
            if (ring[i % ring.len]) |*r| {
                sum += r.ptr.child.?.i;
                r.release();
            }
            ring[i % ring.len] = parent;
        } else {
            const child = alloc.create(Node) catch @panic("allocation");
            child.* = .{ .i = i };
            const parent = alloc.create(Node) catch @panic("allocation");
            parent.* = .{ .i = i, .child = child };
            if (ring[i % ring.len]) |r| {
                sum += r.child.?.i;
                alloc.destroy(r.child.?);
                alloc.destroy(r);
            }
            ring[i % ring.len] = parent;
        }
    }
    for (&ring) |*slot| if (slot.*) |*r| {
        if (managed) {
            sum += r.ptr.child.?.i;
            r.release();
        } else {
            sum += r.*.child.?.i;
            alloc.destroy(r.*.child.?);
            alloc.destroy(r.*);
        }
    };
    c.sum = sum;
}
pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    const mode = args.next() orelse "gc";
    const threads = try std.fmt.parseUnsigned(usize, args.next() orelse "1", 10);
    const n = try std.fmt.parseUnsigned(usize, args.next() orelse "100000", 10);
    if (threads < 1 or threads > 4 or n == 0 or n > 1000000) return error.BadArguments;
    var h = gc.Heap.init(alloc, .{ .io = init.io });
    defer h.deinit();
    const worker = std.mem.eql(u8, mode, "gc-bg");
    const managed = worker or std.mem.eql(u8, mode, "gc");
    if (!managed and !std.mem.eql(u8, mode, "manual")) return error.BadArguments;
    if (worker) try h.startBackground();
    var th: [4]std.Thread = undefined;
    var ctx: [4]Context = undefined;
    const started_at = std.Io.Clock.awake.now(init.io);
    {
        var started: usize = 0;
        errdefer for (th[0..started]) |t| t.join();
        for (0..threads) |i| {
            ctx[i] = .{ .heap = &h, .n = n };
            th[i] = if (managed) try std.Thread.spawn(.{}, run, .{ true, &ctx[i] }) else try std.Thread.spawn(.{}, run, .{ false, &ctx[i] });
            started += 1;
        }
    }
    for (th[0..threads]) |t| t.join();
    for (0..threads) |i| {
        if (ctx[i].sum != n * (n - 1) / 2) return error.Checksum;
    }
    if (managed) h.collect();
    if (worker) h.stopBackground();
    const ns: u64 = @intCast(started_at.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
    std.debug.print("mode={s} mutators={d} pairs_per_thread={d} elapsed_ns={d} objects_per_s={d}\n", .{ mode, threads, n, ns, n * threads * 2 * std.time.ns_per_s / ns });
}
