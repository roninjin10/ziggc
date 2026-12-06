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
        pub fn get(self: *const Self, i: usize) ?T {
            return if (i < self.len) self.buffer[i] else null;
        }
        pub fn ensureTotalCapacity(self: *Self, minimum: usize) !void {
            if (minimum > self.buffer.len) {
                const h = gc.currentHeap();
                const capacity = @max(minimum, @max(4, self.buffer.len *| 2));
                var buf = try h.listBuffer(T, capacity);
                defer buf.release();
                for (self.items()) |old| h.appendElement(T, buf.items, old);
                h.store(&self.buffer, buf.items);
            }
        }
        pub fn append(self: *Self, value: T) !void {
            try self.ensureTotalCapacity(std.math.add(usize, self.len, 1) catch return error.OutOfMemory);
            gc.currentHeap().appendElement(T, self.buffer, value);
            self.len += 1;
        }
        pub fn set(self: *Self, i: usize, value: T) void {
            gc.assign(&self.buffer[0..self.len][i], value);
        }
        pub fn clear(self: *Self) void {
            while (self.len != 0) {
                _ = gc.currentHeap().popElement(T, self.buffer);
                self.len -= 1;
            }
        }
        pub fn orderedRemove(self: *Self, i: usize) T {
            return self.removeAt(i, true);
        }
        pub fn swapRemove(self: *Self, i: usize) T {
            return self.removeAt(i, false);
        }
        fn removeAt(self: *Self, i: usize, ordered: bool) T {
            const value = self.items()[i];
            gc.keep(value);
            if (ordered) {
                for (i..self.len - 1) |j| self.set(j, self.buffer[j + 1]);
            } else if (i != self.len - 1) self.set(i, self.buffer[self.len - 1]);
            _ = gc.currentHeap().popElement(T, self.buffer);
            self.len -= 1;
            return value;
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

pub fn StringMap(comptime V: type) type {
    return Map([]const u8, V);
}

pub fn Map(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        const Entry = union(enum) { empty, deleted, pair: struct { key: K, value: V } };
        const Context = if (K == []const u8) std.hash_map.StringContext else std.hash_map.AutoContext(K);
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
        pub fn contains(self: *const Self, key: K) bool {
            return self.entries.len != 0 and self.entries[index(self.entries, key)] == .pair;
        }
        pub fn clear(self: *Self) void {
            for (self.entries) |*slot| if (slot.* != .empty) {
                gc.assign(slot, .empty);
            };
            self.used = 0;
            self.count = 0;
        }
        pub const Iterator = struct {
            map: *const Self,
            cursor: usize = 0,
            pub fn next(it: *Iterator) ?@FieldType(Entry, "pair") {
                while (it.cursor < it.map.entries.len) {
                    const slot = &it.map.entries[it.cursor];
                    it.cursor += 1;
                    if (slot.* == .pair) return slot.pair;
                }
                return null;
            }
        };
        pub fn iterator(self: *const Self) Iterator {
            return .{ .map = self };
        }
        fn grow(self: *Self) !void {
            const h = gc.currentHeap();
            const cap = if (self.count <= self.entries.len / 2 and self.entries.len != 0) self.entries.len else try std.math.mul(usize, @max(4, self.entries.len), 2);
            var buf = try h.many(Entry, cap, .empty);
            defer buf.release();
            for (self.entries) |e| if (e == .pair) h.store(&buf.items[index(buf.items, e.pair.key)], e);
            h.store(&self.entries, buf.items);
            self.used = self.count;
        }
        pub fn put(self: *Self, key: K, value: V) !void {
            if (self.entries.len == 0) try self.grow();
            var slot = &self.entries[index(self.entries, key)];
            if (slot.* == .empty and self.used >= self.entries.len - self.entries.len / 4) {
                try self.grow();
                slot = &self.entries[index(self.entries, key)];
            }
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
