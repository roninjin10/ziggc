const std = @import("std");
const layout = @import("layout.zig");
const storage = @import("pool.zig");
const Cell = storage.Cell;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// The clock and synchronization backend must be usable from all mutator threads.
    /// By default use blocking platform primitives without an asynchronous worker pool.
    io: std.Io = std.Io.Threaded.global_single_threaded.io(),
    /// null corresponds to GOGC=off. The memory limit still applies.
    growth_percent: ?usize = 100,
    memory_limit: usize = std.math.maxInt(usize),
    /// Minimum growth goal per registered mutator (at least one).
    min_heap: usize = 512 * 1024,
    assist_units: usize = 8,

    /// Called inside the heap mutex after a marking/sweeping slice. The
    /// observer must be bounded and must never call back into the heap.
    pause_observer: ?struct { context: *anyopaque, record: *const fn (*anyopaque, u64) void } = null,

    pub fn fromEnv(environ: *const std.process.Environ.Map) !Options {
        var opt: Options = .{};
        if (environ.get("GOGC")) |s| opt.growth_percent = if (std.ascii.eqlIgnoreCase(s, "off")) null else try std.fmt.parseUnsigned(usize, s, 10);
        if (environ.get("GOMEMLIMIT")) |s| opt.memory_limit = try parseLimit(s);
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
        initial: ?*Cell = null,

        pub fn release(r: *@This()) void {
            if (r.initial) |cell| cell.releaseInitial() else r.heap.drop(@intFromPtr(r.ptr));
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
            h.mutex.lockUncancelable(h.options.io);
            defer h.mutex.unlock(h.options.io);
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
        initial: ?*Cell = null,

        pub fn release(r: *@This()) void {
            if (r.initial) |cell| cell.releaseInitial() else r.heap.drop(@intFromPtr(r.items.ptr));
            r.* = undefined;
        }
    };
}

const Lease = struct {
    span: ?*storage.Span = null,
    free: u64 = 0,
    pending: u64 = 0,
    bytes: usize = 0,
    serial_base: u64 = 0,
};

threadlocal var local_cache: ?*MCache = null;

/// A registration is thread-affine. Install one in the worker entry point and
/// defer detach before that stack frame exits. The collector never follows TLS.
pub const MCache = struct {
    heap: *Heap,
    lock: std.Io.Mutex = .init,
    leases: [storage.classes]Lease = @splat(.{}),
    // Only prefetch mappings already available for reuse. Never map an
    // extra page or turn a successful allocation into an OOM for prefetch.
    spare: [storage.classes][7]Lease = @splat(@splat(.{})),
    next: ?*MCache = null,
    hits: usize = 0,
    pub fn detach(c: *MCache) void {
        std.debug.assert(local_cache == c);
        const h = c.heap;
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        c.sync(true);
        var link = &h.caches;
        while (link.* != c) link = &link.*.?.next;
        link.* = c.next;
        local_cache = null;
        h.registered -= 1;
    }

    // Caller owns the cache lock. Only the owning mutator initializes payloads.
    fn take(c: *MCache, class: usize, comptime T: type, n: usize, bytes: usize, initial: T) ?SliceRoot(T) {
        const lease = &c.leases[class];
        if (lease.free == 0) {
            for (&c.spare[class]) |*candidate| {
                if (candidate.free != 0) {
                    std.mem.swap(Lease, lease, candidate);
                    break;
                }
            } else return null;
        }
        const index: u6 = @intCast(@ctz(lease.free));
        const span = lease.span.?;
        const cell = &span.cells[index];
        cell.* = .{ .span = span, .index = index, .bytes = bytes, .count = n, .serial = lease.serial_base + index, .trace = Heap.tracer(T) };
        const ptr: [*]T = @ptrCast(@alignCast(cell.data()));
        if (@sizeOf(T) != 0) @memset(ptr[0..n], initial);
        lease.free &= lease.free - 1;
        lease.pending |= cell.bit();
        lease.bytes += bytes;

        return .{ .heap = c.heap, .items = ptr[0..n], .initial = cell };
    }

    // Lock order is heap, then cache. The initial root lives in the span
    // bitmap even after publication. Pin and weak promotion use counted roots.
    fn publish(c: *MCache, lease: *Lease, revoke: bool) void {
        const s = lease.span orelse return;
        const h = c.heap;
        var bits = lease.pending;
        s.allocated |= bits;
        s.marked &= ~bits;
        const count = @popCount(bits);
        h.counters.bytes += lease.bytes;
        s.occupied_bytes += lease.bytes;
        h.counters.objects += count;
        h.counters.allocations += count;
        switch (h.counters.phase) {
            .idle => {},
            .sweep => s.mark(bits, h.epoch),
            .mark => while (bits != 0) : (bits &= bits - 1) h.shade(&s.cells[@ctz(bits)]),
        }
        lease.pending = 0;
        lease.bytes = 0;
        if (revoke) {
            // Reserved bits outside allocated are invisible to lookup/stats.
            // Clear unused reservations before taking a cycle snapshot.
            _ = s.initial.fetchAnd(~lease.free, .acq_rel);
            h.pool.returnLease(s);
            lease.* = .{};
        }
    }
    fn publishClass(c: *MCache, k: usize) void {
        c.lock.lockUncancelable(c.heap.options.io);
        defer c.lock.unlock(c.heap.options.io);
        c.publish(&c.leases[k], true);
        for (&c.spare[k]) |*lease| c.publish(lease, true);
    }

    fn publishSpan(c: *MCache, span: *storage.Span, revoke: bool) void {
        const k = span.class.?;
        if (c.leases[k].span == span) return c.publish(&c.leases[k], revoke);
        for (&c.spare[k]) |*lease| if (lease.span == span) return c.publish(lease, revoke);
        unreachable;
    }

    fn setLease(c: *MCache, lease: *Lease, span: *storage.Span) void {
        const pool = &c.heap.pool;
        const serial = std.math.add(u64, pool.serial, 64) catch @panic("GC generation counter exhausted");
        lease.* = .{ .span = span, .free = span.valid & ~span.allocated, .serial_base = pool.serial + 1 };
        _ = span.initial.fetchOr(lease.free, .monotonic);
        pool.serial = serial;
    }

    fn sync(c: *MCache, revoke: bool) void {
        c.lock.lockUncancelable(c.heap.options.io);
        for (&c.leases) |*lease| c.publish(lease, revoke);
        for (&c.spare) |*group| for (group) |*lease| c.publish(lease, revoke);
        c.lock.unlock(c.heap.options.io);
    }
};

pub const Heap = struct {
    pool: storage.Pool,
    options: Options,
    caches: ?*MCache = null,
    registered: usize = 0,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    worker: ?std.Thread = null,
    stopping: bool = false,
    epoch: u64 = 0,
    recycle: bool = false,
    roots: ?*Cell = null,
    root_cursor: ?*Cell = null,
    snapshot_cursor: ?*storage.Span = null,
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
        while (h.pool.head != null or h.pending != null) {
            while (h.pool.head) |s| {
                var bits = s.allocated;
                while (bits != 0) : (bits &= bits - 1) h.queueCleanup(&s.cells[@ctz(bits)]);
                h.pool.destroySpan(s);
            }
            // A detached callback may query the heap or allocate recursively.
            h.roots = null;
            h.root_cursor = null;
            h.snapshot_cursor = null;
            h.sweep_cursor = null;
            h.grey = null;
            h.counters = .{};
            h.drain();
        }
        h.pool.pages.deinit(h.pool.meta);
        h.* = undefined;
    }

    pub fn attachThread(h: *Heap, cache: *MCache) void {
        if (local_cache != null) @panic("thread already has a GC allocation cache");
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        cache.* = .{ .heap = h, .next = h.caches };
        h.caches = cache;
        h.registered += 1;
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
            cache.lock.lockUncancelable(cache.heap.options.io);
            cache.publishSpan(span, false);
            cache.lock.unlock(cache.heap.options.io);
        }
        return storage.Pool.findIn(span, address);
    }

    fn goal(h: *Heap) usize {
        const pct = h.options.growth_percent orelse return std.math.maxInt(usize);
        const growth = @as(u128, h.counters.last_live) * pct / 100;
        return @max(h.options.min_heap *| @max(1, h.registered), h.counters.last_live +| std.math.lossyCast(usize, growth));
    }
    pub fn stats(h: *Heap) Stats {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        h.syncCaches(false);
        var s = h.counters;
        var span = h.pool.head;
        while (span) |sp| : (span = sp.next) {
            var bits = sp.initial.load(.acquire) & sp.allocated;
            while (bits != 0) : (bits &= bits - 1) {
                if (sp.cells[@ctz(bits)].roots == 0) s.rooted_objects += 1;
            }
        }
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
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const c = h.find(address) orelse @panic("invalid GC root");
        if (c.roots == 0) return c.releaseInitial();
        if (h.counters.phase == .mark) h.shade(c);
        c.roots -= 1;
        if (c.roots != 0) return;
        if (h.root_cursor == c) h.root_cursor = c.root_next;
        if (c.root_prev) |p| p.root_next = c.root_next else h.roots = c.root_next;
        if (c.root_next) |n| n.root_prev = c.root_prev;
        h.counters.rooted_objects -= 1;
    }
    pub fn pin(h: *Heap, ptr: anytype) ?Root(@TypeOf(ptr)) {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const c = h.find(@intFromPtr(ptr)) orelse return null;
        if (!h.accessible(c)) return null;
        h.retain(c);
        return .{ .heap = h, .ptr = ptr };
    }
    pub fn weak(h: *Heap, ptr: anytype) Weak(@TypeOf(ptr)) {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const address = @intFromPtr(ptr);
        const c = h.find(address) orelse @panic("weak expects a live GC pointer");
        return .{ .heap = h, .address = address, .serial = c.serial };
    }

    /// Atomically read an optional managed pointer and acquire its root.
    /// Keep the object containing the field rooted throughout the call.
    pub fn acquire(h: *Heap, field: anytype) ?Root(@typeInfo(@TypeOf(field.*)).optional.child) {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const ptr = field.* orelse return null;
        const c = h.find(@intFromPtr(ptr)) orelse return null;
        if (!h.accessible(c)) return null;
        h.retain(c);
        return .{ .heap = h, .ptr = ptr };
    }

    /// Replace an initialized field or aggregate with the collector lock held.
    pub fn store(h: *Heap, dest: anytype, value: @TypeOf(dest.*)) void {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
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
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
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
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const cell = try h.newCell(bytes, .of(T), 0, tracer(T));
        const ptr: [*]T = @ptrCast(@alignCast(cell.data()));
        return .{ .heap = h, .items = ptr[0..capacity] };
    }

    pub fn appendElement(h: *Heap, comptime T: type, buf: []T, value: T) void {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const c = h.find(@intFromPtr(buf.ptr)).?;
        std.debug.assert(c.count < buf.len);
        if (h.counters.phase == .mark) layout.Layout(T).trace(&value, h.visitor());
        buf[c.count] = value;
        c.count += 1;
    }
    pub fn popElement(h: *Heap, comptime T: type, buf: []T) T {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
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
        // Leases are closed. A concurrent release linearizes on one side
        // of this load. Once captured, the bit survives until it is shaded.
        h.snapshot_cursor = h.pool.head;
        var span = h.pool.head;
        while (span) |sp| : (span = sp.next) sp.snapshot = sp.initial.load(.acquire);
        h.cond.signal(h.options.io);
    }
    pub fn startCycle(h: *Heap) void {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        if (h.counters.phase == .idle) h.slice(true, 0);
    }
    fn slice(h: *Heap, start: bool, budget: usize) void {
        if (!start and h.counters.phase == .idle) return;
        const start_time = if (h.options.pause_observer != null) std.Io.Clock.awake.now(h.options.io) else null;
        if (start) h.begin();
        h.work(budget);
        if (start_time) |timestamp| {
            const observer = h.options.pause_observer.?;
            const elapsed = timestamp.durationTo(std.Io.Clock.awake.now(h.options.io));
            observer.record(observer.context, @intCast(elapsed.toNanoseconds()));
        }
    }
    fn queueCleanup(h: *Heap, c: *Cell) void {
        if (c.cleanup) |f| {
            f.next = h.pending;
            h.pending = f;
            c.cleanup = null;
            c.span.cleanups -= 1;
        }
    }
    fn work(h: *Heap, budget: usize) void {
        for (0..budget) |_| switch (h.counters.phase) {
            .idle => return,
            .mark => {
                if (h.root_cursor) |root| {
                    h.root_cursor = root.root_next;
                    h.shade(root);
                } else if (h.snapshot_cursor) |sp| {
                    if (sp.snapshot != 0) {
                        h.shade(&sp.cells[@ctz(sp.snapshot)]);
                        sp.snapshot &= sp.snapshot - 1;
                    }
                    if (sp.snapshot == 0) h.snapshot_cursor = sp.next;
                } else if (h.grey) |c| {
                    h.grey = c.grey_next;
                    if (c.cursor >= c.count) continue;
                    c.trace.?(c.data(), c.cursor, h.visitor());
                    c.cursor += 1;
                    if (c.cursor < c.count) h.greyPush(c);
                } else {
                    // New leases can contain marked parents whose initializers
                    // still need scanning. Close publication before testing grey.
                    h.syncCaches(true);
                    if (h.grey != null) continue;
                    h.sweep_cursor = h.pool.head;
                    h.counters.phase = .sweep;
                }
            },
            .sweep => {
                if (h.sweep_cursor) |s| {
                    h.sweep_cursor = s.next;
                    if (s.lease_owner) |owner| {
                        const cache: *MCache = @ptrCast(@alignCast(owner));
                        cache.lock.lockUncancelable(cache.heap.options.io);
                        cache.publishSpan(s, true);
                        cache.lock.unlock(cache.heap.options.io);
                    }
                    var dead = s.allocated & ~s.marks(h.epoch);
                    if (dead == s.allocated and s.cleanups == 0) {
                        h.counters.objects -= @popCount(dead);
                        h.counters.reclaimed_bytes += s.occupied_bytes;
                        h.counters.bytes -= s.occupied_bytes;
                        h.pool.emptySpan(s);
                        dead = 0;
                    }
                    while (dead != 0) : (dead &= dead - 1) {
                        const c = &s.cells[@ctz(dead)];
                        std.debug.assert(c.roots == 0);
                        h.queueCleanup(c);
                        h.counters.reclaimed_bytes += c.bytes;
                        h.counters.bytes -= c.bytes;
                        h.counters.objects -= 1;
                        h.pool.freeSlot(c);
                    }
                    // Reuse small mappings between automatic cycles. An explicit
                    // cycle or finite memory limit always returns empty spans.
                    if (s.allocated == 0 and (!h.recycle or s.class == null or h.pool.reserved > h.goal() +| h.goal() / 4)) h.pool.destroySpan(s);
                } else {
                    h.syncCaches(false);
                    h.recycle = false;
                    h.counters.phase = .idle;
                    h.counters.cycles += 1;
                    h.counters.last_live = h.counters.bytes;
                }
            },
        };
    }

    fn drain(h: *Heap) void {
        while (true) {
            h.mutex.lockUncancelable(h.options.io);
            const f = h.pending orelse {
                h.mutex.unlock(h.options.io);
                return;
            };
            h.pending = f.next;
            const action = f.*;
            h.pool.meta.destroy(f);
            h.mutex.unlock(h.options.io);
            action.run(action.context);
        }
    }
    pub fn step(h: *Heap, budget: usize) Phase {
        h.mutex.lockUncancelable(h.options.io);
        h.slice(false, budget);
        const phase = h.counters.phase;
        const has_cleanup = h.pending != null;
        h.mutex.unlock(h.options.io);
        if (has_cleanup) h.drain();
        return phase;
    }
    /// Complete a cycle whose root snapshot follows this call's entry.
    pub fn collect(h: *Heap) void {
        h.mutex.lockUncancelable(h.options.io);
        const target = h.counters.cycles + @as(u64, if (h.counters.phase == .idle) 1 else 2);
        while (h.counters.cycles < target) {
            h.slice(h.counters.phase == .idle, 16);
            h.mutex.unlock(h.options.io);
            h.drain();
            h.mutex.lockUncancelable(h.options.io);
        }
        h.mutex.unlock(h.options.io);
    }

    fn assist(h: *Heap, incoming: usize) void {
        h.mutex.lockUncancelable(h.options.io);
        h.assistLocked(incoming, 1);
        const cleanup = h.pending != null;
        h.mutex.unlock(h.options.io);
        if (cleanup) h.drain();
    }
    fn assistLocked(h: *Heap, incoming: usize, weight: usize) void {
        const start = h.counters.phase == .idle and
            (h.counters.bytes +| incoming >= h.goal() or
                h.pool.reserved +| h.pool.slot_metadata +| incoming >= h.options.memory_limit);
        if (start) h.recycle = h.registered != 0 and h.options.memory_limit == std.math.maxInt(usize);
        // One refill may publish 64 new grey objects. Even with a
        // one-unit assist, allow progress past the newly published work.
        h.slice(start, if (weight > 1) @max(2, h.options.assist_units) *| weight else @max(1, h.options.assist_units));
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
            c.lock.lockUncancelable(c.heap.options.io);
            const result = c.take(k, T, n, bytes, initial);
            if (result != null) c.hits += 1;
            c.lock.unlock(c.heap.options.io);
            if (result) |r| return r;
        };
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        if (cache) |c| if (class) |k| c.publishClass(k);
        h.assistLocked(bytes, if (cache != null and class != null) 64 else 1);
        if (h.pending != null) {
            h.mutex.unlock(h.options.io);
            h.drain();
            h.mutex.lockUncancelable(h.options.io);
            // A reentrant cleanup may have refilled this class.
            if (cache) |c| if (class) |k| c.publishClass(k);
        }
        if (cache) |c| if (class) |k| {
            const span = try h.pool.lease(k, c);
            c.lock.lockUncancelable(c.heap.options.io);
            defer c.lock.unlock(c.heap.options.io);
            c.setLease(&c.leases[k], span);
            if (h.registered > 1 and h.counters.phase == .idle and h.options.memory_limit == std.math.maxInt(usize)) {
                for (&c.spare[k]) |*lease| {
                    if (h.pool.available[k] == null) break;
                    c.setLease(lease, h.pool.lease(k, c) catch unreachable);
                }
            }
            return c.take(k, T, n, bytes, initial).?;
        };
        const c = try h.newCell(bytes, .of(T), n, tracer(T));
        const ptr: [*]T = @ptrCast(@alignCast(c.data()));
        if (@sizeOf(T) != 0) @memset(ptr[0..n], initial);
        return .{ .heap = h, .items = ptr[0..n] };
    }
    pub fn create(h: *Heap, comptime T: type, initial: T) !Root(*T) {
        const r = try h.many(T, 1, initial);
        return .{ .heap = h, .ptr = @ptrCast(r.items.ptr), .initial = r.initial };
    }

    /// Detached cleanup has no access to the dead payload. The context must
    /// outlive the callback. Exactly one registration per allocation.
    pub fn onCleanup(h: *Heap, ptr: anytype, context: *anyopaque, run: *const fn (*anyopaque) void) !void {
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const c = h.find(@intFromPtr(ptr)) orelse return error.UnknownObject;
        if (!h.accessible(c)) return error.UnknownObject;
        if (c.cleanup != null) return error.AlreadyRegistered;
        const f = try h.pool.meta.create(storage.Cleanup);
        f.* = .{ .context = context, .run = run };
        c.cleanup = f;
        c.span.cleanups += 1;
    }

    fn allocatorAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        h.assist(len);
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const c = h.newCell(len, alignment, 0, null) catch return null;
        return c.data();
    }
    fn allocatorResize(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, len: usize, _: usize) bool {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        const c = h.find(@intFromPtr(buf.ptr)).?;
        // Shrinking would make an outstanding interior root impossible to
        // release by address. Let the allocator move the buffer instead.
        if (len > c.span.stride or (len < c.bytes and c.roots > 1)) return false;
        h.counters.bytes = h.counters.bytes - c.bytes + len;
        c.span.occupied_bytes = c.span.occupied_bytes - c.bytes + len;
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
        h.mutex.lockUncancelable(h.options.io);
        defer h.mutex.unlock(h.options.io);
        if (h.worker != null) return error.AlreadyStarted;
        h.stopping = false;
        h.worker = try std.Thread.spawn(.{}, background, .{h});
    }
    fn background(h: *Heap) void {
        while (true) {
            h.mutex.lockUncancelable(h.options.io);
            while (!h.stopping and h.counters.phase == .idle) h.cond.waitUncancelable(h.options.io, &h.mutex);
            if (h.stopping) {
                h.mutex.unlock(h.options.io);
                return;
            }
            h.slice(false, 8);
            const has_cleanup = h.pending != null;
            h.mutex.unlock(h.options.io);
            if (has_cleanup) h.drain();
            std.Thread.yield() catch {};
        }
    }
    pub fn stopBackground(h: *Heap) void {
        h.mutex.lockUncancelable(h.options.io);
        if (h.stopping) {
            while (h.stopping) h.cond.waitUncancelable(h.options.io, &h.mutex);
            h.mutex.unlock(h.options.io);
            return;
        }
        const t = h.worker orelse {
            h.mutex.unlock(h.options.io);
            return;
        };
        h.stopping = true;
        h.cond.signal(h.options.io);
        h.mutex.unlock(h.options.io);
        t.join();
        h.mutex.lockUncancelable(h.options.io);
        h.worker = null;
        h.stopping = false;
        h.cond.broadcast(h.options.io);
        h.mutex.unlock(h.options.io);
    }
};
