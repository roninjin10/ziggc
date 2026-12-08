const std = @import("std");
const runtime = @import("heap.zig");
const Layout = @import("layout.zig").Layout;
const Heap = runtime.Heap;

// The collector only sees ordinary counted roots. It never reads a running
// thread's stack. Frames record exact managed addresses obtained from Layout.
threadlocal var heap: Heap = undefined;
threadlocal var cache: runtime.MCache = undefined;
threadlocal var base: Frame = undefined;
threadlocal var top: ?*Frame = null;

pub fn init(allocator: std.mem.Allocator, options: runtime.Options) !void {
    if (top != null) return error.AlreadyInitialized;
    heap = Heap.init(allocator, options);
    heap.attachThread(&cache);
    base.enter();
}
pub fn deinit() void {
    std.debug.assert(top == &base);
    base.leave();
    cache.detach();
    heap.deinit();
}
pub fn currentHeap() *Heap {
    if (top == null) @panic("call gc.init before entering managed code");
    return &heap;
}
pub fn collect() void {
    currentHeap().collect();
}

const Pins = struct {
    small: [8]usize = undefined,
    n: usize = 0,
    extra: std.ArrayList(usize) = .empty,

    fn add(p: *Pins, address: usize) void {
        if (p.n < p.small.len) {
            p.small[p.n] = address;
            p.n += 1;
        } else p.extra.append(std.heap.smp_allocator, address) catch @panic("out of shadow roots");
    }
    fn truncate(p: *Pins, len: usize) void {
        while (p.n + p.extra.items.len > len) {
            const address = p.extra.pop() orelse blk: {
                p.n -= 1;
                break :blk p.small[p.n];
            };
            heap.drop(address);
        }
    }
    fn moveTo(p: *Pins, dst: *Pins) void {
        for (p.small[0..p.n]) |a| dst.add(a);
        for (p.extra.items) |a| dst.add(a);
        p.extra.deinit(std.heap.smp_allocator);
        p.* = .{};
    }
    fn clear(p: *Pins) void {
        for (p.small[0..p.n]) |a| heap.drop(a);
        for (p.extra.items) |a| heap.drop(a);
        p.extra.deinit(std.heap.smp_allocator);
        p.* = .{};
    }
    fn edge(context: *anyopaque, address: usize) void {
        const p: *Pins = @ptrCast(@alignCast(context));
        if (heap.pin(@as(*anyopaque, @ptrFromInt(address)))) |_| p.add(address);
    }
    fn capture(p: *Pins, value: anytype) void {
        const T = @TypeOf(value);
        if (comptime runtimeEdges(T)) Layout(T).trace(&value, .{ .context = p, .visit = edge });
    }
};
pub fn runtimeEdges(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .type, .comptime_int, .comptime_float, .enum_literal, .@"fn", .noreturn => false,
        else => Layout(T).has_edges,
    };
}

pub const Frame = struct {
    parent: ?*Frame,
    temps: Pins = .{},
    slots: ?*Slot = null,
    pub fn enter(f: *Frame) void {
        if (top == null and f != &base) @panic("call gc.init before entering a gc fn");
        f.* = .{ .parent = top };
        top = f;
    }
    pub fn leave(f: *Frame) void {
        std.debug.assert(top == f and f.slots == null);
        f.temps.clear();
        top = f.parent;
    }
    pub fn argument(f: *Frame, value: anytype) void {
        f.temps.capture(value);
    }
    pub fn result(f: *Frame, comptime T: type, value: T) T {
        if (f.parent) |p| p.temps.capture(value);
        return value;
    }
};

/// A compiled local owns snapshots of its edges. Refresh the whole aggregate
/// after a write through an alias, including out-parameters in nested calls.
pub const Slot = struct {
    next: ?*Slot,
    owner: *Frame,
    address: usize,
    size: usize,
    pins: Pins,
    refresh: *const fn (*Slot) void,

    pub fn bind(s: *Slot, ptr: anytype) void {
        const T = @typeInfo(@TypeOf(ptr)).pointer.child;
        if (comptime !runtimeEdges(T)) return;
        const frame = top.?;
        s.* = .{ .next = frame.slots, .owner = frame, .address = @intFromPtr(ptr), .size = @sizeOf(T), .pins = .{}, .refresh = struct {
            fn scan(slot: *Slot) void {
                var fresh: Pins = .{};
                const src: @TypeOf(ptr) = @ptrFromInt(slot.address);
                fresh.capture(src.*);
                slot.pins.clear();
                slot.pins = fresh;
            }
        }.scan };
        frame.slots = s;
        s.refresh(s);
    }

    pub fn unbind(s: *Slot, comptime T: type, comptime block_has_break: bool) void {
        if (comptime !runtimeEdges(T)) return;
        std.debug.assert(s.owner.slots == s);
        s.owner.slots = s.next;
        // A labeled break can carry this value past its lexical slot.
        // The surrounding expression owns it until its result is rooted.
        if (block_has_break) s.pins.moveTo(&s.owner.temps) else s.pins.clear();
    }
};
pub fn new(comptime T: type, initial: T) !*T {
    const r = try currentHeap().create(T, initial);
    top.?.temps.add(@intFromPtr(r.ptr));
    return r.ptr;
}
pub fn make(comptime T: type, len: usize, initial: T) ![]T {
    const r = try currentHeap().many(T, len, initial);
    top.?.temps.add(@intFromPtr(r.items.ptr));
    return r.items;
}
pub fn assign(dest: anytype, value: @TypeOf(dest.*)) void {
    if (comptime !runtimeEdges(@TypeOf(value))) {
        dest.* = value;
        return;
    }
    if (currentHeap().assign(dest, value)) return;
    const addr = @intFromPtr(dest);
    var f = top;
    while (f) |frame| : (f = frame.parent) {
        var slot = frame.slots;
        while (slot) |s| : (slot = s.next) {
            if (addr >= s.address and addr - s.address < s.size) {
                s.refresh(s);
                return;
            }
        }
    }
}

pub fn keep(value: anytype) void {
    top.?.temps.capture(value);
}
fn Delta(comptime T: type) type {
    return if (@typeInfo(T) == .pointer) usize else T;
}
pub fn addAssign(dest: anytype, value: Delta(@TypeOf(dest.*))) void {
    if (comptime @typeInfo(@TypeOf(dest.*)) == .pointer) assign(dest, dest.* + value) else dest.* += value;
}
pub fn subAssign(dest: anytype, value: Delta(@TypeOf(dest.*))) void {
    if (comptime @typeInfo(@TypeOf(dest.*)) == .pointer) assign(dest, dest.* - value) else dest.* -= value;
}

pub fn tempMark() usize {
    const p = &top.?.temps;
    return p.n + p.extra.items.len;
}
pub fn finishTemps(mark: usize) void {
    top.?.temps.truncate(mark);
}

pub inline fn held(value: anytype) @TypeOf(value) {
    if (!@inComptime() and comptime runtimeEdges(@TypeOf(value))) keep(value);
    return value;
}
fn hasLength(comptime P: type) bool {
    return switch (@typeInfo(P)) {
        .pointer => |p| p.size == .slice or (p.size == .one and @typeInfo(p.child) == .array),
        .array => true,
        else => false,
    };
}
pub inline fn copy(dest: anytype, src: anytype) void {
    if (comptime !runtimeEdges(@TypeOf(dest[0]))) return @memcpy(dest, src);
    const n = if (comptime hasLength(@TypeOf(dest))) dest.len else src.len;
    if (comptime hasLength(@TypeOf(src))) std.debug.assert(src.len == n);
    for (0..n) |i| assign(&dest[i], src[i]);
}
pub inline fn fill(dest: anytype, value: @TypeOf(dest[0])) void {
    if (comptime !runtimeEdges(@TypeOf(value))) return @memset(dest, value);
    for (0..dest.len) |i| assign(&dest[i], value);
}
