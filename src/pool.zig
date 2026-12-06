//! Slot metadata is outside the payload. Both small and oversized objects
//! participate in the same interior-pointer page index.
const std = @import("std");
const Visitor = @import("layout.zig").Visitor;
pub const page = 4096;
const smallest = 64;
pub const classes = 6; // 64, 128, 256, 512, 1024, 2048
pub const Trace = *const fn ([*]u8, usize, Visitor) void;
pub const Cleanup = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) void,
    next: ?*Cleanup = null,
};

pub const Cell = struct {
    span: *Span,
    index: u6,
    bytes: usize,
    serial: u64,
    count: usize,
    trace: ?Trace,
    cursor: usize = 0,
    roots: usize = 0,
    root_prev: ?*Cell = null,
    root_next: ?*Cell = null,
    grey_next: ?*Cell = null,
    cleanup: ?*Cleanup = null,

    pub fn releaseInitial(cell: *Cell) void {
        // The allocation may disappear immediately after the RMW.
        const mask = cell.bit();
        const old = cell.span.initial.fetchAnd(~mask, .acq_rel);
        std.debug.assert(old & mask != 0);
    }

    pub fn data(cell: *Cell) [*]u8 {
        return cell.span.memory.ptr + @as(usize, cell.index) * cell.span.stride;
    }
    pub fn bit(cell: *const Cell) u64 {
        return @as(u64, 1) << cell.index;
    }
};

pub const Span = struct {
    memory: []u8,
    alignment: std.mem.Alignment,
    stride: usize,
    cells: []Cell,
    class: ?usize,
    valid: u64,
    lease_owner: ?*anyopaque = null,
    allocated: u64 = 0,
    // Allocation handles from a lease have a dedicated root bit. Additional
    // pins are counted separately on the intrusive root list.
    initial: std.atomic.Value(u64) = .init(0),
    snapshot: u64 = 0,
    occupied_bytes: usize = 0,
    cleanups: usize = 0,
    marked: u64 = 0,
    epoch: u64 = 0,
    prev: ?*Span = null,
    next: ?*Span = null,
    free_prev: ?*Span = null,
    free_next: ?*Span = null,

    pub fn marks(s: *const Span, epoch: u64) u64 {
        return if (s.epoch == epoch) s.marked else 0;
    }
    pub fn mark(s: *Span, bit: u64, epoch: u64) void {
        s.marked = s.marks(epoch) | bit;
        s.epoch = epoch;
    }
};

pub const Pool = struct {
    meta: std.mem.Allocator,
    pages: std.AutoHashMapUnmanaged(usize, *Span) = .empty,
    head: ?*Span = null,
    available: [classes]?*Span = @splat(null),
    reserved: usize = 0,
    spans: usize = 0,
    slot_metadata: usize = 0,
    serial: u64 = 0,

    fn linkFree(p: *Pool, s: *Span) void {
        const c = s.class orelse return;
        s.free_prev = null;
        s.free_next = p.available[c];
        if (s.free_next) |next| next.free_prev = s;
        p.available[c] = s;
    }
    fn unlinkFree(p: *Pool, s: *Span) void {
        const c = s.class orelse return;
        if (s.free_prev) |prev| prev.free_next = s.free_next else p.available[c] = s.free_next;
        if (s.free_next) |next| next.free_prev = s.free_prev;
        s.free_prev = null;
        s.free_next = null;
    }

    fn newSpan(p: *Pool, stride: usize, alignment: std.mem.Alignment, class: ?usize) !*Span {
        const length = if (class != null) page else (std.math.add(usize, stride, page - 1) catch return error.OutOfMemory) & ~@as(usize, page - 1);
        const n = if (class != null) page / stride else 1;
        const s = try p.meta.create(Span);
        errdefer p.meta.destroy(s);
        const cells = try p.meta.alloc(Cell, n);
        errdefer p.meta.free(cells);
        const boundary = alignment.max(.fromByteUnits(page));
        const memory = (std.heap.page_allocator.rawAlloc(length, boundary, @returnAddress()) orelse return error.OutOfMemory)[0..length];
        errdefer std.heap.page_allocator.rawFree(memory, boundary, @returnAddress());
        const entries = std.math.cast(u32, length / page) orelse return error.OutOfMemory;
        if (p.pages.count() > std.math.maxInt(u32) / 2 -| entries or entries > std.math.maxInt(u32) / 2) return error.OutOfMemory;
        try p.pages.ensureUnusedCapacity(p.meta, entries);
        s.* = .{ .cells = cells, .stride = stride, .class = class, .memory = memory, .alignment = boundary, .next = p.head, .valid = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - n)) };
        if (p.head) |h| h.prev = s;
        p.head = s;
        for (0..entries) |i| p.pages.putAssumeCapacity(@intFromPtr(memory.ptr) / page + i, s);
        p.reserved += length;
        p.slot_metadata += n * @sizeOf(Cell) + @sizeOf(Span);
        p.spans += 1;
        p.linkFree(s);
        return s;
    }

    pub fn sizeClass(bytes: usize, alignment: std.mem.Alignment) ?usize {
        const size = @max(smallest, bytes, alignment.toByteUnits());
        if (size > page / 2) return null;
        return std.math.log2_int(usize, std.math.ceilPowerOfTwoAssert(usize, size) / smallest);
    }

    pub fn lease(p: *Pool, class: usize, owner: *anyopaque) !*Span {
        const stride = @as(usize, smallest) << @intCast(class);
        const s = p.available[class] orelse try p.newSpan(stride, .fromByteUnits(stride), class);
        p.unlinkFree(s);
        s.lease_owner = owner;
        return s;
    }

    pub fn returnLease(p: *Pool, s: *Span) void {
        s.lease_owner = null;
        if (s.allocated != s.valid) p.linkFree(s);
    }

    pub fn alloc(p: *Pool, bytes: usize, alignment: std.mem.Alignment, count: usize, trace: ?Trace) !*Cell {
        const size = @max(smallest, bytes, alignment.toByteUnits());
        const s = if (size <= page / 2) blk: {
            const stride = std.math.ceilPowerOfTwoAssert(usize, size);
            const c = std.math.log2_int(usize, stride / smallest);
            break :blk p.available[c] orelse try p.newSpan(stride, alignment, c);
        } else try p.newSpan(@max(bytes, 1), alignment, null);
        const index: u6 = @intCast(@ctz(s.valid & ~s.allocated));
        const cell = &s.cells[index];
        p.serial = std.math.add(u64, p.serial, 1) catch @panic("GC generation counter exhausted");
        cell.* = .{ .span = s, .index = index, .bytes = bytes, .serial = p.serial, .trace = trace, .count = count };
        s.allocated |= cell.bit();
        s.occupied_bytes += bytes;
        // A reused slot can still carry the previous occupant's mark.
        s.marked &= ~cell.bit();
        if (s.allocated == s.valid) p.unlinkFree(s);
        return cell;
    }

    pub fn find(p: *Pool, address: usize) ?*Cell {
        return findIn(p.pages.get(address / page) orelse return null, address);
    }
    pub fn findIn(s: *Span, address: usize) ?*Cell {
        const offset = address - @intFromPtr(s.memory.ptr);
        const i = offset / s.stride;
        if (i >= s.cells.len or s.allocated & (@as(u64, 1) << @intCast(i)) == 0) return null;
        const cell = &s.cells[i];
        return if (offset % s.stride < @max(cell.bytes, 1)) cell else null;
    }

    pub fn emptySpan(p: *Pool, s: *Span) void {
        if (s.allocated == s.valid) p.linkFree(s);
        s.allocated = 0;
        s.occupied_bytes = 0;
    }

    pub fn freeSlot(p: *Pool, cell: *Cell) void {
        const s = cell.span;
        if (s.allocated == s.valid) p.linkFree(s);
        s.allocated &= ~cell.bit();
        s.occupied_bytes -= cell.bytes;
    }
    pub fn destroySpan(p: *Pool, s: *Span) void {
        if (s.allocated != s.valid) p.unlinkFree(s);
        if (s.prev) |prev| prev.next = s.next else p.head = s.next;
        if (s.next) |next| next.prev = s.prev;
        for (0..s.memory.len / page) |i| std.debug.assert(p.pages.remove(@intFromPtr(s.memory.ptr) / page + i));
        p.reserved -= s.memory.len;
        p.slot_metadata -= s.cells.len * @sizeOf(Cell) + @sizeOf(Span);
        p.spans -= 1;
        if (p.spans == 0) {
            p.pages.deinit(p.meta);
            p.pages = .empty;
        }
        std.heap.page_allocator.rawFree(s.memory, s.alignment, @returnAddress());
        p.meta.free(s.cells);
        p.meta.destroy(s);
    }
};
