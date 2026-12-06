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
            const cell = h.find(w.address) orelse return null;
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

const Lease = struct {
    span: ?*storage.Span = null,
    free: u64 = 0,
    pending: u64 = 0,
    released: u64 = 0,
    serial_base: u64 = 0,
};

threadlocal var local_cache: ?*MCache = null;

/// A registration is thread-affine. Install one in the worker entry point and
/// defer detach before that stack frame exits. The collector never follows TLS.
pub const MCache = struct {
    heap: *Heap,
    lock: std.Thread.Mutex = .{},
    leases: [storage.classes]Lease = @splat(.{}),
    next: ?*MCache = null,
    hits: usize = 0,

    pub fn detach(c: *MCache) void {
        std.debug.assert(local_cache == c);
        const h = c.heap;
        h.mutex.lock();
        defer h.mutex.unlock();
        c.sync(true);
        var link = &h.caches;
        while (link.* != c) link = &link.*.?.next;
        link.* = c.next;
        local_cache = null;
    }

    // Caller owns the cache lock. Only the owning mutator initializes payloads.
    fn take(c: *MCache, class: usize, comptime T: type, n: usize, bytes: usize, initial: T) ?SliceRoot(T) {
        const lease = &c.leases[class];
        if (lease.free == 0) return null;
        const index: u6 = @intCast(@ctz(lease.free));
        const span = lease.span.?;
        const cell = &span.cells[index];
        cell.* = .{ .span = span, .index = index, .bytes = bytes, .count = n, .serial = lease.serial_base + index, .trace = Heap.tracer(T) };
        const ptr: [*]T = @ptrCast(@alignCast(cell.data()));
        if (@sizeOf(T) != 0) @memset(ptr[0..n], initial);
        lease.free &= lease.free - 1;
        lease.pending |= cell.bit();
        return .{ .heap = c.heap, .items = ptr[0..n] };
    }

    // Before publication a new cell has exactly one allocation root. Pin,
    // weak, and cross-thread access all publish first. A release by the
    // allocating thread can therefore cancel that root locally.
    fn releasePending(c: *MCache, address: usize) bool {
        c.lock.lock();
        defer c.lock.unlock();
        for (&c.leases) |*lease| {
            if (lease.pending == 0) continue;
            const s = lease.span.?;
            const offset = address -% @intFromPtr(s.memory.ptr);
            if (offset >= storage.page) continue;
            const bit = @as(u64, 1) << @intCast(offset / s.stride);
            if (lease.pending & bit == 0) return false;
            std.debug.assert(lease.released & bit == 0);
            lease.released |= bit;
            return true;
        }
        return false;
    }

    // Lock order is heap, then cache. Published cells and roots subsequently
    // follow the ordinary heap protocol, even if another thread owns a handle.
    fn publish(c: *MCache, lease: *Lease, revoke: bool) void {
        const s = lease.span orelse return;
        const h = c.heap;
        var bits = lease.pending;
        s.allocated |= bits;
        s.marked &= ~bits;
        while (bits != 0) : (bits &= bits - 1) {
            const cell = &s.cells[@ctz(bits)];
            h.counters.bytes += cell.bytes;
            h.counters.objects += 1;
            h.counters.allocations += 1;
            if (lease.released & cell.bit() == 0) h.retain(cell);
        }
        lease.pending = 0;
        lease.released = 0;
        if (revoke) {
            h.pool.returnLease(s);
            lease.* = .{};
        }
    }
    fn sync(c: *MCache, revoke: bool) void {
        c.lock.lock();
        defer c.lock.unlock();
        for (&c.leases) |*lease| c.publish(lease, revoke);
    }
};

pub const Heap = struct {
    pool: storage.Pool,
    options: Options,
    caches: ?*MCache = null,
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
        if (local_cache) |c| if (c.heap == h) c.detach();
        std.debug.assert(h.caches == null);
        while (h.pool.head) |s| {
            var bits = s.allocated;
            while (bits != 0) : (bits &= bits - 1) h.queueCleanup(&s.cells[@ctz(bits)]);
            h.pool.destroySpan(s);
        }
        h.drain();
        h.pool.pages.deinit(h.pool.meta);
        h.* = undefined;
    }

    pub fn attachThread(h: *Heap, cache: *MCache) void {
        if (local_cache != null) @panic("thread already has a GC allocation cache");
        h.mutex.lock();
        defer h.mutex.unlock();
        cache.* = .{ .heap = h, .next = h.caches };
        h.caches = cache;
        local_cache = cache;
    }

    fn syncCaches(h: *Heap, revoke: bool) void {
        var p = h.caches;
        while (p) |c| : (p = c.next) c.sync(revoke);
    }

    fn find(h: *Heap, address: usize) ?*Cell {
        const span = h.pool.pages.get(address / storage.page) orelse return null;
        if (span.lease_owner) |owner| {
            const cache: *MCache = @ptrCast(@alignCast(owner));
            cache.lock.lock();
            cache.publish(&cache.leases[span.class.?], false);
            cache.lock.unlock();
        }
        return storage.Pool.findIn(span, address);
    }

    fn goal(h: *Heap) usize {
        const pct = h.options.growth_percent orelse return std.math.maxInt(usize);
        const growth = @as(u128, h.counters.last_live) * pct / 100;
        return @max(h.options.min_heap, h.counters.last_live +| std.math.lossyCast(usize, growth));
    }
    pub fn stats(h: *Heap) Stats {
        h.mutex.lock();
        defer h.mutex.unlock();
        h.syncCaches(false);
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
        if (h.find(address)) |c| h.shade(c);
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
    pub fn drop(h: *Heap, address: usize) void {
        if (local_cache) |c| if (c.heap == h and c.releasePending(address)) return;
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.find(address) orelse @panic("invalid GC root");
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
        const c = h.find(@intFromPtr(ptr)) orelse return null;
        if (!h.accessible(c)) return null;
        h.retain(c);
        return .{ .heap = h, .ptr = ptr };
    }
    pub fn weak(h: *Heap, ptr: anytype) Weak(@TypeOf(ptr)) {
        h.mutex.lock();
        defer h.mutex.unlock();
        const address = @intFromPtr(ptr);
        const c = h.find(address) orelse @panic("weak expects a live GC pointer");
        return .{ .heap = h, .address = address, .serial = c.serial };
    }

    /// Atomically read an optional managed pointer and acquire its root.
    /// Keep the object containing the field rooted throughout the call.
    pub fn acquire(h: *Heap, field: anytype) ?Root(@typeInfo(@TypeOf(field.*)).optional.child) {
        h.mutex.lock();
        defer h.mutex.unlock();
        const ptr = field.* orelse return null;
        const c = h.find(@intFromPtr(ptr)) orelse return null;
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

    /// Classify and update under the same mutex as the marker. Unmanaged
    /// destinations may be uninitialized, so never read their previous bits.
    pub fn assign(h: *Heap, dest: anytype, value: @TypeOf(dest.*)) bool {
        h.mutex.lock();
        defer h.mutex.unlock();
        // Opaque allocator buffers can contain uninitialized bytes. They
        // have no outgoing collector edges even when viewed through a cast.
        const managed = if (h.find(@intFromPtr(dest))) |c| c.trace != null else false;
        if (managed and h.counters.phase == .mark) {
            const old = dest.*;
            layout.Layout(@TypeOf(value)).trace(&old, h.visitor());
            layout.Layout(@TypeOf(value)).trace(&value, h.visitor());
        }
        dest.* = value;
        return managed;
    }

    /// A typed allocation with an initially empty initialized prefix.
    pub fn listBuffer(h: *Heap, comptime T: type, capacity: usize) !SliceRoot(T) {
        const bytes = std.math.mul(usize, capacity, @sizeOf(T)) catch return error.OutOfMemory;
        h.assist(bytes);
        h.mutex.lock();
        defer h.mutex.unlock();
        const cell = try h.newCell(bytes, .of(T), 0, tracer(T));
        const ptr: [*]T = @ptrCast(@alignCast(cell.data()));
        return .{ .heap = h, .items = ptr[0..capacity] };
    }

    pub fn appendElement(h: *Heap, comptime T: type, buf: []T, value: T) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.find(@intFromPtr(buf.ptr)).?;
        std.debug.assert(c.count < buf.len);
        if (h.counters.phase == .mark) layout.Layout(T).trace(&value, h.visitor());
        buf[c.count] = value;
        c.count += 1;
    }
    pub fn popElement(h: *Heap, comptime T: type, buf: []T) T {
        h.mutex.lock();
        defer h.mutex.unlock();
        const c = h.find(@intFromPtr(buf.ptr)).?;
        c.count -= 1;
        const value = buf[c.count];
        if (h.counters.phase == .mark) layout.Layout(T).trace(&value, h.visitor());
        return value;
    }

    fn begin(h: *Heap) void {
        h.syncCaches(true);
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
                    if (c.cursor >= c.count) continue;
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
        const class = storage.Pool.sizeClass(bytes, .of(T));
        const cache = if (local_cache) |c| if (c.heap == h) c else null else null;
        if (cache) |c| if (class) |k| {
            c.lock.lock();
            const result = c.take(k, T, n, bytes, initial);
            const exhausted = c.leases[k].span != null;
            if (result != null) c.hits += 1;
            c.lock.unlock();
            if (result) |r| return r;
            if (exhausted) {
                h.mutex.lock();
                c.lock.lock();
                c.publish(&c.leases[k], true);
                c.lock.unlock();
                h.mutex.unlock();
            }
        };
        h.assist(bytes);
        h.mutex.lock();
        defer h.mutex.unlock();
        if (h.counters.phase == .idle) {
            if (cache) |c| if (class) |k| {
                const span = try h.pool.lease(k, c);
                const serial = std.math.add(u64, h.pool.serial, 64) catch @panic("GC generation counter exhausted");
                c.lock.lock();
                defer c.lock.unlock();
                c.leases[k] = .{ .span = span, .free = span.valid & ~span.allocated, .serial_base = h.pool.serial + 1 };
                h.pool.serial = serial;
                return c.take(k, T, n, bytes, initial).?;
            };
        }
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
        const c = h.find(@intFromPtr(ptr)) orelse return error.UnknownObject;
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
        const c = h.find(@intFromPtr(buf.ptr)).?;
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
