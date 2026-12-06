const std = @import("std");
const gc = @import("ambient.zig");

pub fn List(comptime T: type) type {
    return struct {
        const Self = @This();
        buffer: []T = &.{},
        len: usize = 0,

        pub fn init() !*Self {
            return gc.new(Self, .{});
        }
        pub fn items(self: *const Self) []const T {
            return self.buffer[0..self.len];
        }
        pub fn append(self: *Self, value: T) !void {
            const h = gc.currentHeap();
            if (self.len == self.buffer.len) {
                const capacity = try std.math.mul(usize, @max(2, self.len), 2);
                var buf = try h.listBuffer(T, capacity);
                defer buf.release();
                for (self.items()) |old| h.appendElement(T, buf.items, old);
                h.store(&self.buffer, buf.items);
            }
            h.appendElement(T, self.buffer, value);
            self.len += 1;
        }
        pub fn set(self: *Self, i: usize, value: T) void {
            gc.assign(&self.buffer[0..self.len][i], value);
        }
        pub fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            // The returned edge must survive a concurrently completed sweep.
            const v = self.buffer[self.len - 1];
            gc.keep(v);
            self.len -= 1;
            return gc.currentHeap().popElement(T, self.buffer);
        }
    };
}

pub fn Map(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        const Entry = union(enum) { empty, deleted, pair: struct { key: K, value: V } };
        const Context = std.hash_map.AutoContext(K);
        entries: []Entry = &.{},
        count: usize = 0,
        used: usize = 0,

        pub fn init() !*Self {
            return gc.new(Self, .{});
        }

        fn index(entries: []Entry, key: K) usize {
            const ctx: Context = .{};
            const mask = entries.len - 1;
            var i: usize = @as(usize, @truncate(ctx.hash(key))) & mask;
            var first: ?usize = null;
            while (true) : (i = (i + 1) & mask) switch (entries[i]) {
                .empty => return first orelse i,
                .deleted => if (first == null) {
                    first = i;
                },
                .pair => |p| if (ctx.eql(p.key, key)) return i,
            };
        }
        pub fn get(self: *const Self, key: K) ?V {
            if (self.entries.len == 0) return null;
            return switch (self.entries[index(self.entries, key)]) {
                .pair => |p| p.value,
                else => null,
            };
        }
        fn grow(self: *Self) !void {
            const h = gc.currentHeap();
            const cap = if (self.count < self.used / 2) self.entries.len else try std.math.mul(usize, @max(4, self.entries.len), 2);
            var buf = try h.many(Entry, cap, .empty);
            defer buf.release();
            for (self.entries) |e| if (e == .pair) h.store(&buf.items[index(buf.items, e.pair.key)], e);
            h.store(&self.entries, buf.items);
            self.used = self.count;
        }
        pub fn put(self: *Self, key: K, value: V) !void {
            if (self.used >= self.entries.len - self.entries.len / 4) try self.grow();
            const slot = &self.entries[index(self.entries, key)];
            if (slot.* == .empty) self.used += 1;
            if (slot.* != .pair) self.count += 1;
            gc.assign(slot, .{ .pair = .{ .key = key, .value = value } });
        }
        pub fn remove(self: *Self, key: K) bool {
            if (self.entries.len == 0) return false;
            const slot = &self.entries[index(self.entries, key)];
            if (slot.* != .pair) return false;
            gc.assign(slot, .deleted);
            self.count -= 1;
            return true;
        }
    };
}
