const std = @import("std");
const layout = @import("layout.zig");
const storage = @import("pool.zig");
const Cell = storage.Cell;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// null corresponds to GOGC=off. The memory limit still applies.
    growth_percent: ?usize = 100,
    memory_limit: usize = std.math.maxInt(usize),
    min_heap: usize = 256 * 1024,
    assist_units: usize = 8,

    /// Called inside the heap mutex after a marking/sweeping slice. The
    /// observer must be bounded and must never call back into the heap.
    pause_observer: ?struct { context: *anyopaque, record: *const fn (*anyopaque, u64) void } = null,

    pub fn fromEnv() !Options {
        var opt: Options = .{};
        if (std.posix.getenv("GOGC")) |s| opt.growth_percent = if (std.ascii.eqlIgnoreCase(s, "off")) null else try std.fmt.parseUnsigned(usize, s, 10);
        if (std.posix.getenv("GOMEMLIMIT")) |s| opt.memory_limit = try parseLimit(s);
        return opt;
    }
    pub fn parseLimit(s: []const u8) !usize {
        const suffix = [_][]const u8{ "TiB", "GiB", "MiB", "KiB", "B" };
        const scale = [_]u64{ 1 << 40, 1 << 30, 1 << 20, 1 << 10, 1 };
        inline for (suffix, scale) |unit, factor| {
            if (std.mem.endsWith(u8, s, unit)) {
                const n = try std.fmt.parseUnsigned(u64, s[0 .. s.len - unit.len], 10);
                return std.math.cast(usize, try std.math.mul(u64, n, factor)) orelse error.Overflow;
            }
        }
        return std.fmt.parseUnsigned(usize, s, 10);
    }
};

pub const Phase = enum { idle, mark, sweep };
pub const Stats = struct {
    phase: Phase = .idle,
    objects: usize = 0,
    bytes: usize = 0,
    rooted_objects: usize = 0,
    cycles: u64 = 0,
    allocations: u64 = 0,
    reclaimed_bytes: u64 = 0,
    last_live: usize = 0,
    goal: usize = 0,
    reserved: usize = 0,
    slot_metadata: usize = 0,
    spans: usize = 0,
    page_index_capacity: usize = 0,
};

pub fn Root(comptime P: type) type {
    return struct {
        heap: *Heap,
        ptr: P,

        pub fn release(r: *@This()) void {
            r.heap.drop(@intFromPtr(r.ptr));
            r.* = undefined;
        }
        pub fn clone(r: @This()) @This() {
            return r.heap.pin(r.ptr).?;
        }
        pub fn weak(r: @This()) Weak(P) {
            return r.heap.weak(r.ptr);
        }
    };
}
pub fn Weak(comptime P: type) type {
    return struct {
        heap: *Heap,
        address: usize,
        serial: u64,

        pub fn lock(w: @This()) ?Root(P) {
            const h = w.heap;
            h.mutex.lock();
            defer h.mutex.unlock();
            const cell = h.pool.find(w.address) orelse return null;
            if (cell.serial != w.serial or !h.accessible(cell)) return null;
            h.retain(cell);
            return .{ .heap = h, .ptr = @ptrFromInt(w.address) };
        }
    };
}
pub fn SliceRoot(comptime T: type) type {
    return struct {
        heap: *Heap,
        items: []T,

        pub fn release(r: *@This()) void {
            r.heap.drop(@intFromPtr(r.items.ptr));
            r.* = undefined;
        }
    };
}

pub const Heap = struct {
    pool: storage.Pool,
    options: Options,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    worker: ?std.Thread = null,
    stopping: bool = false,
    epoch: u64 = 0,
    roots: ?*Cell = null,
    root_cursor: ?*Cell = null,
    grey: ?*Cell = null,
    sweep_cursor: ?*storage.Span = null,
    pending: ?*storage.Cleanup = null,
    counters: Stats = .{},

    pub fn init(meta: Allocator, options: Options) Heap {
        return .{ .pool = .{ .meta = meta }, .options = options };
    }
    pub fn deinit(h: *Heap) void {
        h.stopBackground();
        while (h.pool.head) |s| {
            var bits = s.allocated;
            while (bits != 0) : (bits &= bits - 1) h.queueCleanup(&s.cells[@ctz(bits)]);
            h.pool.destroySpan(s);
        }
        h.drain();
        h.pool.pages.deinit(h.pool.meta);
        h.* = undefined;
    }

    fn goal(h: *Heap) usize {
        const pct = h.options.growth_percent orelse return std.math.maxInt(usize);
        const growth = @as(u128, h.counters.last_live) * pct / 100;
        return @max(h.options.min_heap, h.counters.last_live +| std.math.lossyCast(usize, growth));
    }
    pub fn stats(h: *Heap) Stats {
        h.mutex.lock();
        defer h.mutex.unlock();
        var s = h.counters;
        s.goal = h.goal();
        s.reserved = h.pool.reserved;
        s.slot_metadata = h.pool.slot_metadata;
        s.page_index_capacity = h.pool.pages.capacity();
        s.spans = h.pool.spans;
        return s;
    }

    fn greyPush(h: *Heap, c: *Cell) void {
        c.grey_next = h.grey;
        h.grey = c;
    }
    fn shade(h: *Heap, c: *Cell) void {
        if (c.span.marks(h.epoch) & c.bit() != 0) return;
        c.span.mark(c.bit(), h.epoch);
        if (c.trace != null and c.count != 0) {
            c.cursor = 0;
            h.greyPush(c);
        }
    }
    fn visit(ctx: *anyopaque, address: usize) void {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        if (h.pool.find(address)) |c| h.shade(c);
    }
    fn visitor(h: *Heap) layout.Visitor {
        return .{ .context = h, .visit = visit };
    }
    fn accessible(h: *Heap, c: *Cell) bool {
        return h.counters.phase != .sweep or c.span.marks(h.epoch) & c.bit() != 0;
    }

    fn retain(h: *Heap, c: *Cell) void {
        if (c.roots == 0) {
            c.root_prev = null;
            c.root_next = h.roots;
            if (h.roots) |r| r.root_prev = c;
            h.roots = c;
            h.counters.rooted_objects += 1;
        }
        c.roots += 1;
        if (h.counters.phase == .mark) h.shade(c);
    }
    fn drop(h: *Heap, address: usize) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.pool.find(address) orelse @panic("invalid GC root");
        std.debug.assert(c.roots > 0);
        if (h.counters.phase == .mark) h.shade(c);
        c.roots -= 1;
        if (c.roots != 0) return;
        if (h.root_cursor == c) h.root_cursor = c.root_next;
        if (c.root_prev) |p| p.root_next = c.root_next else h.roots = c.root_next;
        if (c.root_next) |n| n.root_prev = c.root_prev;
        h.counters.rooted_objects -= 1;
    }
    pub fn pin(h: *Heap, ptr: anytype) ?Root(@TypeOf(ptr)) {
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.pool.find(@intFromPtr(ptr)) orelse return null;
        if (!h.accessible(c)) return null;
        h.retain(c);
        return .{ .heap = h, .ptr = ptr };
    }
    pub fn weak(h: *Heap, ptr: anytype) Weak(@TypeOf(ptr)) {
        h.mutex.lock();
        defer h.mutex.unlock();
        const address = @intFromPtr(ptr);
        const c = h.pool.find(address) orelse @panic("weak expects a live GC pointer");
        return .{ .heap = h, .address = address, .serial = c.serial };
    }

    /// Atomically read an optional managed pointer and acquire its root.
    /// Keep the object containing the field rooted throughout the call.
    pub fn acquire(h: *Heap, field: anytype) ?Root(@typeInfo(@TypeOf(field.*)).optional.child) {
        h.mutex.lock();
        defer h.mutex.unlock();
        const ptr = field.* orelse return null;
        const c = h.pool.find(@intFromPtr(ptr)) orelse return null;
        if (!h.accessible(c)) return null;
        h.retain(c);
        return .{ .heap = h, .ptr = ptr };
    }

    /// Replace an initialized field or aggregate with the collector lock held.
    pub fn store(h: *Heap, dest: anytype, value: @TypeOf(dest.*)) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        if (h.counters.phase == .mark) {
            const T = @TypeOf(value);
            const old = dest.*;
            layout.Layout(T).trace(&old, h.visitor());
            layout.Layout(T).trace(&value, h.visitor());
        }
        dest.* = value;
    }

    fn begin(h: *Heap) void {
        h.epoch += 1;
        h.counters.phase = .mark;
        h.root_cursor = h.roots;
        h.cond.signal();
    }
    pub fn startCycle(h: *Heap) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        if (h.counters.phase == .idle) h.slice(true, 0);
    }
    fn slice(h: *Heap, start: bool, budget: usize) void {
        if (!start and h.counters.phase == .idle) return;
        var timer: ?std.time.Timer = if (h.options.pause_observer != null) std.time.Timer.start() catch null else null;
        if (start) h.begin();
        h.work(budget);
        if (timer) |*t| {
            const observer = h.options.pause_observer.?;
            observer.record(observer.context, t.read());
        }
    }
    fn queueCleanup(h: *Heap, c: *Cell) void {
        if (c.cleanup) |f| {
            f.next = h.pending;
            h.pending = f;
            c.cleanup = null;
        }
    }
    fn work(h: *Heap, budget: usize) void {
        for (0..budget) |_| switch (h.counters.phase) {
            .idle => return,
            .mark => {
                if (h.root_cursor) |root| {
                    h.root_cursor = root.root_next;
                    h.shade(root);
                } else if (h.grey) |c| {
                    h.grey = c.grey_next;
                    c.trace.?(c.data(), c.cursor, h.visitor());
                    c.cursor += 1;
                    if (c.cursor < c.count) h.greyPush(c);
                } else {
                    h.sweep_cursor = h.pool.head;
                    h.counters.phase = .sweep;
                }
            },
            .sweep => {
                if (h.sweep_cursor) |s| {
                    h.sweep_cursor = s.next;
                    var dead = s.allocated & ~s.marks(h.epoch);
                    while (dead != 0) : (dead &= dead - 1) {
                        const c = &s.cells[@ctz(dead)];
                        std.debug.assert(c.roots == 0);
                        h.queueCleanup(c);
                        h.counters.reclaimed_bytes += c.bytes;
                        h.counters.bytes -= c.bytes;
                        h.counters.objects -= 1;
                        h.pool.freeSlot(c);
                    }
                    if (s.allocated == 0) h.pool.destroySpan(s);
                } else {
                    h.counters.phase = .idle;
                    h.counters.cycles += 1;
                    h.counters.last_live = h.counters.bytes;
                }
            },
        };
    }

    fn drain(h: *Heap) void {
        while (true) {
            h.mutex.lock();
            const f = h.pending orelse {
                h.mutex.unlock();
                return;
            };
            h.pending = f.next;
            const action = f.*;
            h.pool.meta.destroy(f);
            h.mutex.unlock();
            action.run(action.context);
        }
    }
    pub fn step(h: *Heap, budget: usize) Phase {
        h.mutex.lock();
        h.slice(false, budget);
        const phase = h.counters.phase;
        const has_cleanup = h.pending != null;
        h.mutex.unlock();
        if (has_cleanup) h.drain();
        return phase;
    }
    /// Complete a cycle whose root snapshot follows this call's entry.
    pub fn collect(h: *Heap) void {
        h.mutex.lock();
        const target = h.counters.cycles + @as(u64, if (h.counters.phase == .idle) 1 else 2);
        while (h.counters.cycles < target) {
            h.slice(h.counters.phase == .idle, 16);
            h.mutex.unlock();
            h.drain();
            h.mutex.lock();
        }
        h.mutex.unlock();
    }

    fn assist(h: *Heap, incoming: usize) void {
        h.mutex.lock();
        const start = h.counters.phase == .idle and
            (h.counters.bytes +| incoming >= h.goal() or
                h.pool.reserved +| h.pool.slot_metadata +| incoming >= h.options.memory_limit);
        h.slice(start, @max(1, h.options.assist_units));
        const has_cleanup = h.pending != null;
        h.mutex.unlock();
        if (has_cleanup) h.drain();
    }
    fn newCell(h: *Heap, len: usize, alignment: std.mem.Alignment, n: usize, trace: ?storage.Trace) !*Cell {
        const c = try h.pool.alloc(len, alignment, n, trace);
        h.counters.bytes += len;
        h.counters.objects += 1;
        h.counters.allocations += 1;
        if (h.counters.phase == .sweep) c.span.mark(c.bit(), h.epoch);
        h.retain(c);
        return c;
    }
    fn tracer(comptime T: type) ?storage.Trace {
        if (!layout.Layout(T).has_edges) return null;
        return struct {
            fn scan(bytes: [*]u8, i: usize, v: layout.Visitor) void {
                const items: [*]const T = @ptrCast(@alignCast(bytes));
                layout.Layout(T).trace(&items[i], v);
            }
        }.scan;
    }
    pub fn many(h: *Heap, comptime T: type, n: usize, initial: T) !SliceRoot(T) {
        const bytes = std.math.mul(usize, n, @sizeOf(T)) catch return error.OutOfMemory;
        h.assist(bytes);
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = try h.newCell(bytes, .of(T), n, tracer(T));
        const ptr: [*]T = @ptrCast(@alignCast(c.data()));
        if (@sizeOf(T) != 0) @memset(ptr[0..n], initial);
        return .{ .heap = h, .items = ptr[0..n] };
    }
    pub fn create(h: *Heap, comptime T: type, initial: T) !Root(*T) {
        const r = try h.many(T, 1, initial);
        return .{ .heap = h, .ptr = @ptrCast(r.items.ptr) };
    }

    /// Detached cleanup has no access to the dead payload. The context must
    /// outlive the callback. Exactly one registration per allocation.
    pub fn onCleanup(h: *Heap, ptr: anytype, context: *anyopaque, run: *const fn (*anyopaque) void) !void {
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.pool.find(@intFromPtr(ptr)) orelse return error.UnknownObject;
        if (!h.accessible(c)) return error.UnknownObject;
        if (c.cleanup != null) return error.AlreadyRegistered;
        const f = try h.pool.meta.create(storage.Cleanup);
        f.* = .{ .context = context, .run = run };
        c.cleanup = f;
    }

    fn allocatorAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        h.assist(len);
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.newCell(len, alignment, 0, null) catch return null;
        return c.data();
    }
    fn allocatorResize(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, len: usize, _: usize) bool {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.pool.find(@intFromPtr(buf.ptr)).?;
        if (len > c.span.stride) return false;
        h.counters.bytes = h.counters.bytes - c.bytes + len;
        c.bytes = len;
        return true;
    }
    fn allocatorRemap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        return if (allocatorResize(ctx, buf, alignment, len, ra)) buf.ptr else null;
    }
    fn allocatorFree(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, _: usize) void {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        h.drop(@intFromPtr(buf.ptr));
    }
    pub fn allocator(h: *Heap) Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = allocatorAlloc, .resize = allocatorResize, .remap = allocatorRemap, .free = allocatorFree } };
    }

    pub fn startBackground(h: *Heap) !void {
        h.mutex.lock();
        defer h.mutex.unlock();
        if (h.worker != null) return error.AlreadyStarted;
        h.stopping = false;
        h.worker = try std.Thread.spawn(.{}, background, .{h});
    }
    fn background(h: *Heap) void {
        while (true) {
            h.mutex.lock();
            while (!h.stopping and h.counters.phase == .idle) h.cond.wait(&h.mutex);
            if (h.stopping) {
                h.mutex.unlock();
                return;
            }
            h.slice(false, 8);
            const has_cleanup = h.pending != null;
            h.mutex.unlock();
            if (has_cleanup) h.drain();
            std.Thread.yield() catch {};
        }
    }
    pub fn stopBackground(h: *Heap) void {
        h.mutex.lock();
        if (h.stopping) {
            while (h.stopping) h.cond.wait(&h.mutex);
            h.mutex.unlock();
            return;
        }
        const t = h.worker orelse {
            h.mutex.unlock();
            return;
        };
        h.stopping = true;
        h.cond.signal();
        h.mutex.unlock();
        t.join();
        h.mutex.lock();
        h.worker = null;
        h.stopping = false;
        h.cond.broadcast();
        h.mutex.unlock();
    }
};
