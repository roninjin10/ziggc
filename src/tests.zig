const std = @import("std");
const gc = @import("heap.zig");
const expect = std.testing.expect;
const eq = std.testing.expectEqual;

const Node = struct { id: usize, next: ?*Node = null, other: ?*Node = null };
fn manual() gc.Heap {
    return gc.Heap.init(std.testing.allocator, .{ .growth_percent = null });
}

test "rooted cycle survives, unreachable mutual and self edges disappear" {
    var h = manual();
    defer h.deinit();
    var a = try h.create(Node, .{ .id = 1 });
    var b = try h.create(Node, .{ .id = 2, .next = a.ptr });
    h.store(&a.ptr.next, b.ptr);
    h.store(&a.ptr.other, a.ptr);
    const w = b.weak();
    b.release();
    h.collect();
    var observed = w.lock().?;
    try eq(2, observed.ptr.id);
    observed.release();
    a.release();
    h.collect();
    try expect(w.lock() == null);
    try eq(0, h.stats().reserved);
    try eq(0, h.stats().objects);
}

test "interior slice roots retain typed backing and follow nested active payloads" {
    var h = manual();
    defer h.deinit();
    const U = union(enum) { edge: ?*Node, bits: usize };
    var node = try h.create(Node, .{ .id = 77 });
    const w = node.weak();
    var buf = try h.many(U, 400, .{ .bits = @intFromPtr(node.ptr) });
    h.store(&buf.items[250], .{ .edge = node.ptr });
    var sub = try h.create([]const U, buf.items[200..300]);
    buf.release();
    node.release();
    h.collect();
    try eq(77, sub.ptr.*[50].edge.?.id);
    const base: [*]U = @constCast(sub.ptr.*.ptr);
    h.store(&base[50], .{ .bits = w.address });
    h.collect();
    try expect(w.lock() == null);
    sub.release();
    h.collect();
    try eq(0, h.stats().reserved);
}

test "deletion and insertion barriers after a black object is scanned" {
    var h = manual();
    defer h.deinit();
    var old = try h.create(Node, .{ .id = 10 });
    var next = try h.create(Node, .{ .id = 20 });
    var owner = try h.create(Node, .{ .id = 1, .next = old.ptr });
    const w_old = old.weak();
    const w_new = next.weak();
    const target = next.ptr;
    // Leave a white object in the heap to exercise insertion independent
    // of root shading. The test controls every step and no sweep can run.
    next.release();
    old.release();
    h.startCycle();
    try eq(gc.Phase.mark, h.step(2));
    h.store(&owner.ptr.next, target);
    while (h.step(1) != .idle) {}
    var a = w_old.lock().?;
    a.release();
    var b = w_new.lock().?;
    b.release();
    h.collect();
    try expect(w_old.lock() == null);
    try eq(20, owner.ptr.next.?.id);
    owner.release();
}

test "deleting white child of a grey root marks the old value" {
    var h = manual();
    defer h.deinit();
    var child = try h.create(Node, .{ .id = 9 });
    var parent = try h.create(Node, .{ .id = 0, .next = child.ptr });
    const w = child.weak();
    child.release();
    h.startCycle();
    try eq(gc.Phase.mark, h.step(1));
    h.store(&parent.ptr.next, null);
    while (h.step(1) != .idle) {}
    var x = w.lock().?;
    x.release();
    h.collect();
    try expect(w.lock() == null);
    parent.release();
}

test "atomic allocator buffers support stdlib and detached cleanup runs once" {
    var h = manual();
    defer h.deinit();
    const Run = struct {
        fn call(ctx: *anyopaque) void {
            const n: *usize = @ptrCast(@alignCast(ctx));
            n.* += 1;
        }
    };
    var calls: usize = 0;
    var r = try h.create(u64, 42);
    try h.onCleanup(r.ptr, &calls, Run.call);
    try std.testing.expectError(error.AlreadyRegistered, h.onCleanup(r.ptr, &calls, Run.call));
    const a = h.allocator();
    var map = std.AutoHashMap(u64, *u64).init(a);
    var list: std.ArrayList(u64) = .empty;
    for (0..200) |i| {
        try map.put(i, r.ptr);
        try list.append(a, i * i);
    }
    var pinned = h.pin(r.ptr).?;
    r.release();
    h.collect();
    try eq(42, map.get(13).?.*);
    try eq(81, list.items[9]);
    pinned.release();
    h.collect();
    try eq(1, calls);
    // Entries contain stale bits now. Clearing the map never dereferences them.
    map.deinit();
    list.deinit(a);
    h.collect();
    try eq(0, h.stats().objects);
    try eq(1, calls);
}

test "growth policy, unit parsing, and memory limit drive automatic collections" {
    try eq(3 * 1024 * 1024, try gc.Options.parseLimit("3MiB"));
    try std.testing.expectError(error.InvalidCharacter, gc.Options.parseLimit("3MB"));
    var h = gc.Heap.init(std.testing.allocator, .{ .growth_percent = null, .memory_limit = 16000 });
    defer h.deinit();
    for (0..2000) |_| {
        var block = try h.create([1200]u8, @splat(5));
        block.release();
    }
    const s = h.stats();
    try expect(s.cycles > 10 and s.bytes < 64000);
    h.collect();
    try eq(0, h.stats().reserved);
}

test "large alignment and weak handle address reuse" {
    var h = manual();
    defer h.deinit();
    var keep = try h.create(u8, 1);
    var dead = try h.create(u8, 2);
    const w = dead.weak();
    dead.release();
    h.startCycle();
    while (h.step(1) == .mark) {}
    try expect(w.lock() == null);
    while (h.step(1) != .idle) {}
    var reuse = try h.create(u8, 3);
    try eq(w.address, @intFromPtr(reuse.ptr));
    try expect(w.lock() == null);
    const a = h.allocator();
    const aligned = try a.alignedAlloc(u8, .fromByteUnits(8192), 9000);
    try eq(0, @intFromPtr(aligned.ptr) % 8192);
    var interior = h.pin(&aligned[8888]).?;
    a.free(aligned);
    h.collect();
    interior.ptr.* = 9;
    interior.release();
    keep.release();
    reuse.release();
    h.collect();
    try eq(0, h.stats().spans);
}

test "nonrecursive marking walks a deep binary tree, a DAG, and a doubly linked chain" {
    var h = manual();
    defer h.deinit();
    var root = try h.create(Node, .{ .id = 0 });
    const leaf = root.weak();
    for (1..24001) |i| {
        const parent = try h.create(Node, .{ .id = i, .next = root.ptr, .other = root.ptr });
        root.release();
        root = parent;
    }
    h.collect();
    try eq(24001, h.stats().objects);
    var p = root.ptr;
    while (p.next) |child| {
        try expect(p.other.? == child);
        p = child;
    }
    try eq(0, p.id);
    root.release();
    h.collect();
    try expect(leaf.lock() == null);

    // Complete binary tree of depth ten.
    var top = try h.create(Node, .{ .id = 0 });
    var tree: [1023]*Node = undefined;
    tree[0] = top.ptr;
    for (1..tree.len) |i| {
        var n = try h.create(Node, .{ .id = i });
        tree[i] = n.ptr;
        const parent = tree[(i - 1) / 2];
        if (i % 2 == 1) h.store(&parent.next, n.ptr) else h.store(&parent.other, n.ptr);
        n.release();
    }
    h.collect();
    try eq(tree.len, h.stats().objects);
    // Convert to a doubly linked list while every object is still reachable.
    var pins: [tree.len]gc.Root(*Node) = undefined;
    for (tree, &pins) |n, *r| r.* = h.pin(n).?;
    for (tree, 0..) |n, i| {
        h.store(&n.other, if (i == 0) null else tree[i - 1]);
        h.store(&n.next, if (i + 1 == tree.len) null else tree[i + 1]);
    }
    for (&pins) |*r| r.release();
    h.collect();
    try eq(tree.len, h.stats().objects);
    top.release();
    h.collect();
    try eq(0, h.stats().objects);
}

test "randomized graph edits agree with an independent reachability oracle" {
    const N = 64;
    var h = manual();
    defer h.deinit();
    const seed = if (std.testing.environ.getPosix("ZIGGC_TEST_SEED")) |text| try std.fmt.parseUnsigned(u64, text, 0) else 0xeb394d09;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var retained: [N]?gc.Root(*Node) = @splat(null);
    var refs: [N]gc.Weak(*Node) = undefined;
    var edges: [N][2]?usize = @splat(.{ null, null });
    for (0..N) |i| {
        retained[i] = try h.create(Node, .{ .id = i });
        refs[i] = retained[i].?.weak();
    }
    for (0..160) |_| {
        h.startCycle();
        for (0..48) |_| {
            const a = rand.uintLessThan(usize, N);
            const b = rand.uintLessThan(usize, N);
            var src = refs[a].lock() orelse blk: {
                const n = try h.create(Node, .{ .id = a });
                refs[a] = n.weak();
                edges[a] = .{ null, null };
                break :blk n;
            };
            var dst = refs[b].lock();
            const k = rand.uintLessThan(usize, 2);
            const ptr = if (dst) |d| d.ptr else null;
            h.store(if (k == 0) &src.ptr.next else &src.ptr.other, ptr);
            edges[a][k] = if (ptr != null) b else null;
            if (dst) |*d| d.release();
            if (rand.boolean()) {
                if (retained[a]) |*r| {
                    r.release();
                    retained[a] = null;
                } else retained[a] = src.clone();
            }
            src.release();
            _ = h.step(rand.uintLessThan(usize, 4));
        }
        h.collect();
        var reachable: [N]bool = @splat(false);
        for (retained, 0..) |r, i| reachable[i] = r != null;
        var changed = true;
        while (changed) {
            changed = false;
            for (edges, 0..) |pair, i| {
                if (!reachable[i]) continue;
                for (pair) |edge| if (edge) |j| {
                    if (!reachable[j]) {
                        reachable[j] = true;
                        changed = true;
                    }
                };
            }
        }
        for (refs, reachable, 0..) |w, live, i| {
            var hold = w.lock();
            try eq(live, hold != null);
            if (hold) |*r| {
                try eq(i, r.ptr.id);
                for (edges[i], [2]?*Node{ r.ptr.next, r.ptr.other }) |e, actual| try eq(e, if (actual) |p| @as(?usize, p.id) else null);
                r.release();
            }
        }
    }
    for (&retained) |*r| if (r.*) |*owned| owned.release();
}

test "four allocating mutators exchange edges with the background collector" {
    const Worker = struct {
        fn run(h: *gc.Heap, shared: *Node, id: usize) void {
            var cache: gc.MCache = undefined;
            h.attachThread(&cache);
            defer cache.detach();
            for (0..3000) |i| {
                var item = h.create(Node, .{ .id = id * 3000 + i }) catch @panic("allocation");
                h.store(&shared.next, item.ptr);
                item.release();
                var observed = h.acquire(&shared.next).?;
                std.debug.assert(observed.ptr.id < 12000);
                if (i % 7 == 0) h.store(&shared.other, observed.ptr);
                observed.release();
                if (i % 107 == 0) h.startCycle();
            }
        }
    };
    var h = gc.Heap.init(std.testing.allocator, .{ .min_heap = 4096 });
    defer h.deinit();
    var shared = try h.create(Node, .{ .id = 0 });
    try h.startBackground();
    try std.testing.expectError(error.AlreadyStarted, h.startBackground());
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &h, shared.ptr, i });
    for (threads) |t| t.join();
    h.collect();
    try expect(h.stats().objects <= 3);
    const before = h.stats().cycles;
    h.startCycle();
    for (0..2000) |_| {
        if (h.stats().cycles > before) break;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(h.stats().cycles > before);
    h.stopBackground();
    shared.release();
    h.collect();
    try eq(0, h.stats().objects);
}

test "GOGC follows the last surviving heap and auto-assists without a worker" {
    var h = gc.Heap.init(std.testing.allocator, .{ .min_heap = 1024, .growth_percent = 50 });
    defer h.deinit();
    var live = try h.many(u8, 8000, 4);
    h.collect();
    try eq(12000, h.stats().goal);
    const n = h.stats().cycles;
    for (0..3000) |_| {
        var r = try h.create([64]u8, @splat(0));
        r.release();
    }
    try expect(h.stats().cycles > n);
    h.collect();
    try eq(8000, h.stats().bytes);
    live.release();
}

test "metadata allocation failures unwind small and multi-page allocations" {
    const Case = struct {
        fn run(a: std.mem.Allocator) !void {
            var h = gc.Heap.init(a, .{});
            defer h.deinit();
            var x = try h.create(usize, 1);
            defer x.release();
            var big = try h.many(u8, 200000, 0);
            defer big.release();
            var ran = false;
            try h.onCleanup(x.ptr, &ran, struct {
                fn clean(ctx: *anyopaque) void {
                    const value: *bool = @ptrCast(ctx);
                    value.* = true;
                }
            }.clean);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "new grey allocation traces its initializer and sweep preserves new slots" {
    var h = manual();
    defer h.deinit();
    var anchor = try h.create(Node, .{ .id = 0 });
    var roots: [32]gc.SliceRoot(u8) = undefined;
    for (&roots) |*r| r.* = try h.many(u8, 5000, 1);
    var old = try h.create(Node, .{ .id = 33 });
    const old_addr = old.ptr;
    const w = old.weak();
    old.release();
    h.startCycle();
    var new = try h.create(Node, .{ .id = 11, .next = old_addr });
    try eq(gc.Phase.mark, h.stats().phase);
    while (h.step(1) == .mark) {}
    var same = try h.create(Node, .{ .id = 12 });
    var big = try h.many(u8, 16000, 3);
    try eq(gc.Phase.sweep, h.stats().phase);
    while (h.step(1) != .idle) {}
    var alive = w.lock().?;
    try eq(33, alive.ptr.id);
    try eq(12, same.ptr.id);
    try eq(3, big.items[1234]);
    alive.release();
    anchor.release();
    new.release();
    big.release();
    same.release();
    for (&roots) |*r| r.release();
}

test "zero size, empty slices, errors, scalar lookalikes and C pointers" {
    var h = manual();
    defer h.deinit();
    var z = try h.create(void, {});
    var empty = try h.many(u32, 0, 9);
    var child = try h.create(u32, 10);
    const w = child.weak();
    const T = struct { slot: error{Bad}![2]?[*c]u32, empty: []const u32, bits: usize };
    var owner = try h.create(T, .{ .slot = .{ null, @as([*c]u32, child.ptr) }, .empty = @as([*]u32, @ptrCast(child.ptr))[0..0], .bits = w.address });
    child.release();
    h.collect();
    try eq(10, (try owner.ptr.slot)[1].?[0]);
    h.store(&owner.ptr.slot, error.Bad);
    h.collect();
    try expect(w.lock() == null);
    z.release();
    empty.release();
    owner.release();
    h.collect();
    try eq(0, h.stats().page_index_capacity);
}

test "concurrent stop callers can join the worker and restart" {
    var h = manual();
    defer h.deinit();
    try h.startBackground();
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, gc.Heap.stopBackground, .{&h});
    for (threads) |t| t.join();
    try h.startBackground();
    h.startCycle();
    h.stopBackground();
}

test "idle lease hits need no heap mutex and publish before a weak lookup or collection" {
    var h = manual();
    defer h.deinit();
    var cache: gc.MCache = undefined;
    h.attachThread(&cache);
    defer cache.detach();
    var first = try h.create(Node, .{ .id = 1 });
    // An accidental global lock acquisition here would deadlock this test.
    h.mutex.lockUncancelable(h.options.io);
    var second = h.create(Node, .{ .id = 2, .next = first.ptr }) catch unreachable;
    first.release();
    h.mutex.unlock(h.options.io);
    try eq(1, cache.hits);
    const w = second.weak();
    h.collect();
    try eq(2, h.stats().objects);
    try eq(1, h.stats().rooted_objects);
    second.release();
    h.collect();
    try expect(w.lock() == null);
    try eq(0, h.stats().reserved);
}

test "detaching on worker exit publishes live allocations for another thread" {
    const Producer = struct {
        fn run(h: *gc.Heap, output: *[130]gc.Root(*usize)) void {
            var cache: gc.MCache = undefined;
            h.attachThread(&cache);
            defer cache.detach();
            for (output, 0..) |*r, i| r.* = h.create(usize, i) catch @panic("allocation");
            std.debug.assert(cache.hits > 100);
        }
    };
    var h = manual();
    defer h.deinit();
    var objects: [130]gc.Root(*usize) = undefined;
    const worker = try std.Thread.spawn(.{}, Producer.run, .{ &h, &objects });
    worker.join();
    h.collect();
    try eq(objects.len, h.stats().objects);
    for (&objects, 0..) |*r, i| {
        try eq(i, r.ptr.*);
        r.release();
    }
    h.collect();
    try eq(0, h.stats().spans);
}

test "zero length sentinel slice owns its terminator through nested layouts" {
    var h = manual();
    defer h.deinit();
    const U = union(enum) { text: ?[:0]u8, none };
    const Box = struct { data: [2]?U align(64), extra: ?[*]u8 align(16) = null };
    var bytes = try h.many(u8, 1, 0);
    const w = h.weak(bytes.items.ptr);
    var box = try h.create(Box, .{ .data = .{ null, .{ .text = bytes.items[0..0 :0] } } });
    bytes.release();
    h.collect();
    var check = w.lock().?;
    check.release();
    try eq(0, box.ptr.data[1].?.text.?[0]);
    h.store(&box.ptr.data[1], .none);
    h.collect();
    try expect(w.lock() == null);
    box.release();
}

test "raw shrink cannot strand an interior root" {
    var h = manual();
    defer h.deinit();
    const a = h.allocator();
    const buf = try a.alloc(u8, 64);
    var pin = h.pin(&buf[48]).?;
    try expect(!a.resize(buf, 8));
    pin.release();
    try expect(a.resize(buf, 8));
    a.free(buf[0..8]);
    h.collect();
    try eq(0, h.stats().objects);
}

test "detached cleanup can allocate and collect during teardown" {
    const Ctx = struct {
        h: *gc.Heap,
        calls: usize = 0,
        fn call(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            ctx.calls += 1;
            var root = ctx.h.create(usize, 99) catch unreachable;
            ctx.h.collect();
            std.debug.assert(root.ptr.* == 99);
            root.release();
        }
    };
    var h = manual();
    var ctx: Ctx = .{ .h = &h };
    const n = try h.create(Node, .{ .id = 2 });
    try h.onCleanup(n.ptr, &ctx, Ctx.call);
    h.startCycle();
    _ = h.step(1);
    h.deinit();
    try eq(1, ctx.calls);
}

test "cache batches published releases and flushes before the next snapshot" {
    var h = manual();
    defer h.deinit();
    var cache: gc.MCache = undefined;
    h.attachThread(&cache);
    defer cache.detach();
    var roots: [64]gc.Root(*Node) = undefined;
    for (&roots, 0..) |*r, i| r.* = try h.create(Node, .{ .id = i });
    try eq(64, h.stats().rooted_objects);
    h.mutex.lockUncancelable(h.options.io);
    for (&roots) |*r| r.release();
    h.mutex.unlock(h.options.io);
    h.collect();
    try eq(0, h.stats().objects);
}

test "cached metadata failures unwind leases and preserve earlier roots" {
    const Case = struct {
        fn run(a: std.mem.Allocator) !void {
            var h = gc.Heap.init(a, .{});
            defer h.deinit();
            var cache: gc.MCache = undefined;
            h.attachThread(&cache);
            defer cache.detach();
            var anchor = try h.create(Node, .{ .id = 11 });
            defer anchor.release();
            for (0..250) |i| {
                var x = try h.create(Node, .{ .id = i, .next = anchor.ptr });
                x.release();
            }
            h.collect();
            try eq(1, h.stats().objects);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "leased initializers survive mark termination, sweep and remote release" {
    var h = manual();
    defer h.deinit();
    var cache: gc.MCache = undefined;
    h.attachThread(&cache);
    defer cache.detach();
    // Keep the collector busy across a refill.
    h.options.assist_units = 1;
    var pad = try h.many(?*Node, 512, null);
    defer pad.release();

    var live = try h.create(Node, .{ .id = 17 });
    const w = live.weak();
    const ptr = live.ptr;
    live.release();
    h.startCycle();
    var parent = try h.create(Node, .{ .id = 10, .next = ptr });
    try eq(gc.Phase.mark, h.stats().phase);
    while (h.step(1) == .mark) {}
    var mid = try h.create(Node, .{ .id = 1, .next = parent.ptr });
    const t = try std.Thread.spawn(.{}, gc.Root(*Node).release, .{&parent});
    t.join();
    h.collect();
    var pinned = w.lock().?;
    try eq(17, mid.ptr.next.?.next.?.id);
    pinned.release();
    mid.release();
    h.collect();
    try expect(w.lock() == null);
}

test "concurrent cache refill, release, snapshot and detachment under churn" {
    const Worker = struct {
        fn run(h: *gc.Heap) void {
            var cache: gc.MCache = undefined;
            h.attachThread(&cache);
            defer cache.detach();
            var ring: [127]?gc.Root(*Node) = @splat(null);
            for (0..16384) |i| {
                var child = h.create(Node, .{ .id = i }) catch unreachable;
                const parent = h.create(Node, .{ .id = i, .next = child.ptr }) catch unreachable;
                child.release();
                const slot = &ring[i % ring.len];
                if (slot.*) |*old| {
                    if (old.ptr.next.?.id != i - ring.len) @panic("lost child");
                    old.release();
                }
                slot.* = parent;
                if (i % 1019 == 0) _ = h.stats();
            }
            for (&ring) |*slot| if (slot.*) |*r| r.release();
        }
    };
    var h = gc.Heap.init(std.testing.allocator, .{ .min_heap = 65536 });
    defer h.deinit();
    try h.startBackground();
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    {
        errdefer for (threads[0..started]) |thread| thread.join();
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Worker.run, .{&h});
            started += 1;
        }
    }
    for (threads) |t| t.join();
    h.collect();
    try eq(0, h.stats().objects);
    try eq(0, h.stats().reserved);
    try eq(4 * 16384 * 2, h.stats().allocations);
}

test "packed, extern and mutually recursive layout paths" {
    const Types = struct {
        const A = struct { b: ?*B = null };
        const B = extern struct { a: *A };
        const P = packed struct { flag: bool, address: usize };
    };
    var h = manual();
    defer h.deinit();
    var a = try h.create(Types.A, .{});
    var b = try h.create(Types.B, .{ .a = a.ptr });
    h.store(&a.ptr.b, b.ptr);
    var p = try h.create(Types.P, .{ .flag = false, .address = @intFromPtr(b.ptr) });
    b.release();
    h.collect();
    try eq(3, h.stats().objects);
    try eq(p.ptr.address, @intFromPtr(a.ptr.b.?.a.b.?));
    a.release();
    h.collect();
    try eq(1, h.stats().objects);
    p.release();
}

test "managed map retains live values across deletions, rehash and collection" {
    const ambient = @import("ambient.zig");
    const Map = @import("collections.zig").Map(usize, *Node);
    try ambient.init(std.testing.allocator, .{ .growth_percent = null });
    defer ambient.deinit();

    const map = try Map.init();
    const mark = ambient.tempMark();
    for (0..64) |i| try map.put(i, try ambient.new(Node, .{ .id = i }));
    const removed = ambient.currentHeap().weak(map.get(0).?);
    for (0..32) |i| try expect(map.remove(2 * i));
    ambient.finishTemps(mark);
    ambient.collect();
    try expect(removed.lock() == null);
    try eq(32, map.count);

    for (64..160) |i| try map.put(i, try ambient.new(Node, .{ .id = i }));
    ambient.finishTemps(mark);
    ambient.collect();
    try eq(128, map.count);
    for (0..160) |i| {
        if (i < 64 and i % 2 == 0) {
            try expect(map.get(i) == null);
        } else {
            const value = map.get(i) orelse return error.MissingMapValue;
            try eq(i, value.id);
        }
    }
}

test "managed list keeps a popped edge until the expression ends and reuses the slot" {
    const ambient = @import("ambient.zig");
    const List = @import("collections.zig").List(*Node);
    try ambient.init(std.testing.allocator, .{ .growth_percent = null });
    defer ambient.deinit();

    const list = try List.init();
    const mark = ambient.tempMark();
    const first = try ambient.new(Node, .{ .id = 1 });
    const second = try ambient.new(Node, .{ .id = 2 });
    const left = ambient.currentHeap().weak(first);
    const right = ambient.currentHeap().weak(second);
    try list.append(first);
    try list.append(second);
    // From here on the list is the only root for its elements.
    ambient.finishTemps(mark);
    ambient.collect();

    const popped = list.pop().?;
    try eq(1, list.items().len);
    ambient.collect();
    var held = right.lock() orelse return error.PoppedValueLost;
    try eq(popped, held.ptr);
    try eq(2, held.ptr.id);
    held.release();
    ambient.finishTemps(mark);
    ambient.collect();
    try expect(right.lock() == null);

    const replacement = try ambient.new(Node, .{ .id = 3 });
    const last = ambient.currentHeap().weak(replacement);
    try list.append(replacement);
    ambient.finishTemps(mark);
    ambient.collect();
    try eq(2, list.items().len);
    try eq(1, list.items()[0].id);
    try eq(3, list.items()[1].id);
    try expect(right.lock() == null);
    list.clear();
    ambient.collect();
    try expect(left.lock() == null);
    try expect(last.lock() == null);
    try expect(list.pop() == null);
}
