//! Type-directed tracing. A static bitmap uses native-word offsets. Values
//! with conditional layouts use a specialized visitor for the active payload.
const std = @import("std");

pub const Visitor = struct {
    context: *anyopaque,
    visit: *const fn (*anyopaque, usize) void,

    fn edge(v: Visitor, address: usize) void {
        if (address != 0) v.visit(v.context, address);
    }
};

fn containsEdges(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| @typeInfo(p.child) != .@"fn",
        .array => |a| a.len != 0 and containsEdges(a.child),
        .vector => |a| containsEdges(a.child),
        .optional => |o| containsEdges(o.child),
        .error_union => |e| containsEdges(e.payload),
        .@"struct" => |s| blk: {
            for (s.field_types, s.field_attrs) |Field, attrs| if (!attrs.@"comptime" and containsEdges(Field)) break :blk true;
            break :blk false;
        },
        .@"union" => |u| blk: {
            for (u.field_types) |Field| if (containsEdges(Field)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

const word = @sizeOf(usize);

fn hasStaticMap(comptime T: type, comptime offset: usize) bool {
    if (!containsEdges(T)) return true;
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size != .slice and offset % word == 0 and @sizeOf(T) == word,
        .optional => |o| switch (@typeInfo(o.child)) {
            .pointer => |p| !p.attrs.@"allowzero" and (p.size == .one or p.size == .many) and
                @sizeOf(T) == word and hasStaticMap(o.child, offset),
            else => false,
        },
        .array => |a| hasStaticMap(a.child, offset) and (a.len <= 1 or @sizeOf(a.child) % word == 0),
        .@"struct" => |s| blk: {
            if (s.layout == .@"packed") break :blk false;
            for (s.field_types, s.field_names, s.field_attrs) |Field, name, attrs| if (!attrs.@"comptime" and !hasStaticMap(Field, offset + @offsetOf(T, name))) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

fn fill(comptime T: type, comptime offset: usize, bits: anytype) void {
    if (!containsEdges(T)) return;
    switch (@typeInfo(T)) {
        .pointer => bits[(offset / word) / 64] |= @as(u64, 1) << @intCast((offset / word) % 64),
        .optional => |o| fill(o.child, offset, bits),
        .array => |a| for (0..a.len) |i| fill(a.child, offset + i * @sizeOf(a.child), bits),
        .@"struct" => |s| {
            for (s.field_types, s.field_names, s.field_attrs) |Field, name, attrs| if (!attrs.@"comptime") fill(Field, offset + @offsetOf(T, name), bits);
        },
        else => unreachable,
    }
}

// Walk only edge-bearing subobjects. In particular, a slice-bearing struct
// can have scalar fields that the mutator updates without a write barrier.
fn active(comptime T: type, ptr: anytype, v: Visitor) void {
    if (comptime !containsEdges(T)) return;
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .slice) {
                if (p.sentinel_ptr != null or ptr.len != 0) v.edge(@intFromPtr(ptr.ptr));
            } else v.edge(@intFromPtr(ptr.*));
        },
        .array => |a| for (0..a.len) |i| active(a.child, &ptr[i], v),
        .vector => |a| for (0..a.len) |i| {
            const value = ptr.*[i];
            active(a.child, &value, v);
        },
        .optional => |o| if (ptr.*) |*x| active(o.child, x, v),
        .error_union => |e| if (ptr.*) |*x| active(e.payload, x, v) else |_| {},
        .@"struct" => |s| inline for (s.field_types, s.field_names, s.field_attrs) |Field, name, attrs| {
            if (!attrs.@"comptime" and comptime containsEdges(Field)) active(Field, &@field(ptr.*, name), v);
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("GC tracing needs a tagged union for pointer-bearing variants: " ++ @typeName(T));
            switch (ptr.*) {
                inline else => |*x| active(@TypeOf(x.*), x, v),
            }
        },
        else => unreachable,
    }
}

pub fn Layout(comptime T: type) type {
    return struct {
        pub const has_edges = containsEdges(T);
        pub const is_static = hasStaticMap(T, 0);
        pub const bitmap = blk: {
            @setEvalBranchQuota(10000000);
            const n = if (has_edges and is_static) std.math.divCeil(usize, @sizeOf(T), word * 64) catch unreachable else 0;
            var bits: [n]u64 = @splat(0);
            if (is_static and has_edges) fill(T, 0, &bits);
            break :blk bits;
        };
        pub fn trace(ptr: *const T, v: Visitor) void {
            if (!has_edges) return;
            if (!is_static) return active(T, ptr, v);
            const bytes: [*]const u8 = @ptrCast(ptr);
            for (bitmap, 0..) |mask, i| {
                var remaining = mask;
                while (remaining != 0) : (remaining &= remaining - 1) {
                    const slot = i * 64 + @as(usize, @ctz(remaining));
                    const p: *align(1) const usize = @ptrCast(bytes + slot * word);
                    v.edge(p.*);
                }
            }
        }
    };
}

test "fixed maps select pointer words and dynamic plans select active payloads" {
    const Sink = struct {
        sum: usize = 0,
        fn add(ctx: *anyopaque, n: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sum += n;
        }
    };
    var a: u8 = 0;
    var sink: Sink = .{};
    const v = Visitor{ .context = &sink, .visit = Sink.add };
    const Fixed = extern struct { number: usize, edges: [2]*u8 };
    const fixed = Fixed{ .number = @intFromPtr(&a), .edges = .{ &a, &a } };
    try std.testing.expectEqual(@as(u64, 6), Layout(Fixed).bitmap[0]);
    Layout(Fixed).trace(&fixed, v);
    const U = union(enum) { absent: usize, pair: [2]?*u8 };
    var u = U{ .absent = @intFromPtr(&a) };
    Layout(U).trace(&u, v);
    u = .{ .pair = .{ null, &a } };
    Layout(U).trace(&u, v);
    try std.testing.expectEqual(3 * @intFromPtr(&a), sink.sum);
}
