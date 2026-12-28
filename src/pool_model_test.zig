const std = @import("std");
const pool_mod = @import("pool.zig");
const Pool = pool_mod.Pool;
const Cell = pool_mod.Cell;
const page = pool_mod.page;
const classes = pool_mod.classes;
const smallest = 64;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;

fn destroyAll(pool: *Pool) void {
    while (pool.head) |span| pool.destroySpan(span);
}

/// Every payload byte range resolves to its own cell, and slack resolves to nothing.
fn checkBounds(pool: *Pool, cell: *Cell, address: usize, bytes: usize, capacity: usize) !void {
    const extent = @max(bytes, 1); // Zero-sized objects own their base address.
    try eq(address, @intFromPtr(cell.data()));
    try expect(pool.find(address) == cell);
    try expect(pool.find(address + extent / 2) == cell);
    try expect(pool.find(address + extent - 1) == cell);
    if (extent < capacity) {
        try expect(pool.find(address + extent) == null);
        try expect(pool.find(address + capacity - 1) == null);
    }
}

test "size and alignment boundaries select the slot and bound interior lookup" {
    const Row = struct { bytes: usize, alignment: usize, class: ?usize, capacity: usize };
    const rows = [_]Row{
        .{ .bytes = 0, .alignment = 1, .class = 0, .capacity = 64 },
        .{ .bytes = 64, .alignment = 64, .class = 0, .capacity = 64 },
        .{ .bytes = 65, .alignment = 1, .class = 1, .capacity = 128 },
        .{ .bytes = 1, .alignment = 128, .class = 1, .capacity = 128 },
        .{ .bytes = 1024, .alignment = 8, .class = 4, .capacity = 1024 },
        .{ .bytes = 1025, .alignment = 8, .class = 5, .capacity = 2048 },
        .{ .bytes = 2048, .alignment = 2048, .class = 5, .capacity = 2048 },
        .{ .bytes = 2049, .alignment = 1, .class = null, .capacity = page },
        .{ .bytes = 0, .alignment = page, .class = null, .capacity = page },
        .{ .bytes = page, .alignment = 1, .class = null, .capacity = page },
        .{ .bytes = page + 1, .alignment = 1, .class = null, .capacity = 2 * page },
        .{ .bytes = 9000, .alignment = 2 * page, .class = null, .capacity = 3 * page },
    };
    for (rows) |row| {
        errdefer std.debug.print("failing row: {any}\n", .{row});
        var pool: Pool = .{ .meta = std.testing.allocator };
        defer destroyAll(&pool);
        const alignment: std.mem.Alignment = .fromByteUnits(row.alignment);
        try eq(row.class, Pool.sizeClass(row.bytes, alignment));
        const cell = try pool.alloc(row.bytes, alignment, 1, null);
        const address = @intFromPtr(cell.data());
        try eq(0, address % row.alignment);
        try checkBounds(&pool, cell, address, row.bytes, row.capacity);
        const mapped = if (row.class == null) row.capacity else page;
        try eq(mapped, pool.reserved);
        const start = @intFromPtr(cell.span.memory.ptr);
        try expect(pool.find(start - 1) == null);
        try expect(pool.find(start + mapped) == null);
        pool.freeSlot(cell);
        try expect(pool.find(address) == null);
        pool.destroySpan(cell.span);
        for (0..mapped / page) |i| try expect(pool.find(start + i * page) == null);
        try eq(0, pool.reserved);
        try eq(0, pool.slot_metadata);
    }
}

test "a full span reuses each hole with fresh identity before growing" {
    for (0..classes) |class| {
        errdefer std.debug.print("failing class: {d}\n", .{class});
        var pool: Pool = .{ .meta = std.testing.allocator };
        defer destroyAll(&pool);
        const stride = @as(usize, smallest) << @intCast(class);
        var storage: [page / smallest]*Cell = undefined;
        const cells = storage[0 .. page / stride];
        for (cells) |*cell| cell.* = try pool.alloc(stride, .@"1", 1, null);
        try eq(1, pool.spans);
        const span = cells[0].span;
        for (cells, 0..) |cell, i| {
            const address = @intFromPtr(cell.data());
            const old_serial = cell.serial;
            span.mark(span.valid, 7);
            pool.freeSlot(cell);
            try expect(pool.find(address) == null);
            const reused = try pool.alloc(1, .fromByteUnits(stride), i + 2, null);
            try expect(reused.serial > old_serial);
            try eq(i + 2, reused.count);
            try checkBounds(&pool, reused, address, 1, stride);
            // The new occupant is unmarked, while its neighbours keep their marks.
            try eq(span.valid & ~reused.bit(), span.marks(7));
            for (cells) |other| try expect(pool.find(@intFromPtr(other.data())) == other);
            try eq(1, pool.spans);
        }
        const overflow = try pool.alloc(stride, .@"1", 1, null);
        try expect(overflow.span != span);
        try eq(2, pool.spans);
    }
}

test "seeded allocation and free sequence agrees with an address and capacity model" {
    const Entry = struct { cell: *Cell, address: usize, bytes: usize, capacity: usize, serial: u64, class: ?usize, tag: u8 };
    const seed = if (std.testing.environ.getPosix("ZIGGC_TEST_SEED")) |text| try std.fmt.parseUnsigned(u64, text, 0) else 0x51073a9;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var pool: Pool = .{ .meta = std.testing.allocator };
    defer destroyAll(&pool);
    var entries: [160]?Entry = @splat(null);
    var live: [classes]usize = @splat(0);
    var owned: [classes]usize = @splat(0);
    var spans: usize = 0;
    var last_serial: u64 = 0;
    for (0..3000) |step| {
        errdefer std.debug.print("ZIGGC_TEST_SEED=0x{x} step={d}\n", .{ seed, step });
        const slot = &entries[rand.uintLessThan(usize, entries.len)];
        if (slot.*) |entry| {
            try expect(std.mem.allEqual(u8, entry.cell.data()[0..entry.bytes], entry.tag));
            pool.freeSlot(entry.cell);
            try expect(pool.find(entry.address) == null);
            if (entry.class) |class| {
                live[class] -= 1;
            } else {
                pool.destroySpan(entry.cell.span);
                spans -= 1;
            }
            slot.* = null;
        } else {
            const kind = rand.uintLessThan(usize, classes + 1);
            const stride = @as(usize, smallest) << @intCast(kind);
            var bytes = if (kind == 0) rand.uintAtMost(usize, smallest) else stride / 2 + 1 + rand.uintLessThan(usize, stride / 2);
            if (kind == classes) bytes += page * rand.uintLessThan(usize, 3);
            const alignment = @as(usize, 1) << rand.uintLessThan(u6, @intCast(kind + 7));
            const class: ?usize = if (kind < classes) kind else null;
            // Growth is allowed only when every existing slot of the class is live.
            if (class) |c| {
                if (live[c] == owned[c] * (page / stride)) {
                    owned[c] += 1;
                    spans += 1;
                }
                live[c] += 1;
            } else spans += 1;
            const cell = try pool.alloc(bytes, .fromByteUnits(alignment), step, null);
            const address = @intFromPtr(cell.data());
            try eq(0, address % alignment);
            try eq(step, cell.count);
            try expect(cell.serial > last_serial);
            last_serial = cell.serial;
            const tag: u8 = @truncate(step);
            @memset(cell.data()[0..bytes], tag);
            const capacity = if (class == null) std.mem.alignForward(usize, bytes, page) else stride;
            slot.* = .{ .cell = cell, .address = address, .bytes = bytes, .capacity = capacity, .serial = cell.serial, .class = class, .tag = tag };
        }
        try eq(spans, pool.spans);
        for (entries) |maybe| if (maybe) |entry| {
            try eq(entry.serial, entry.cell.serial);
            try eq(entry.bytes, entry.cell.bytes);
            try checkBounds(&pool, entry.cell, entry.address, entry.bytes, entry.capacity);
        };
    }
}
