const std = @import("std");
const gc = @import("ziggc");
const alloc = std.heap.c_allocator;
const Node = struct { id: usize, child: ?*Node = null, padding: [48]u8 = @splat(0) };
const window = 512;

const Samples = struct {
    values: []u64,
    used: usize = 0,
    fn pause(context: *anyopaque, ns: u64) void {
        const s: *Samples = @ptrCast(@alignCast(context));
        if (s.used == s.values.len) @panic("pause sample capacity exceeded");
        s.values[s.used] = ns;
        s.used += 1;
    }
};

fn distribution(label: []const u8, samples: []u64) void {
    if (samples.len == 0) return;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    std.debug.print("{s}_ns count={d} p50={d} p95={d} p99={d} max={d}\n", .{
        label,                                 samples.len,              samples[(samples.len * 50 - 1) / 100], samples[(samples.len * 95 - 1) / 100],
        samples[(samples.len * 99 - 1) / 100], samples[samples.len - 1],
    });
}

fn highWaterKiB(io: std.Io) !usize {
    var buf: [8192]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(io, "/proc/self/status", .{});
    defer f.close(io);
    var reader = f.readerStreaming(io, &.{});
    const n = try reader.interface.readSliceShort(&buf);
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmHWM:")) {
            var words = std.mem.tokenizeAny(u8, line[6..], " \t");
            return std.fmt.parseUnsigned(usize, words.next() orelse return error.InvalidProc, 10);
        }
    }
    return error.InvalidProc;
}

fn run(comptime managed: bool, n: usize, worker: bool, io: std.Io) !void {
    const latency = try alloc.alloc(u64, n);
    defer alloc.free(latency);
    var pauses: Samples = .{ .values = try alloc.alloc(u64, n * 3 + 4096) };
    defer alloc.free(pauses.values);
    var h = gc.Heap.init(alloc, .{ .io = io, .pause_observer = .{ .context = &pauses, .record = Samples.pause } });
    defer h.deinit();
    var cache: gc.MCache = undefined;
    if (managed) h.attachThread(&cache);
    defer if (managed) cache.detach();
    if (worker) try h.startBackground();
    const Ref = if (managed) gc.Root(*Node) else *Node;
    var ring: [window]?Ref = @splat(null);
    var checksum: usize = 0;
    var peak_requested: usize = 0;
    var peak_mapped: usize = 0;
    var peak_metadata: usize = 0;
    const started = std.Io.Clock.awake.now(io);
    for (0..n) |i| {
        const at = std.Io.Clock.awake.now(io);
        if (managed) {
            var child = try h.create(Node, .{ .id = i });
            latency[i] = @intCast(at.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
            const parent = try h.create(Node, .{ .id = i, .child = child.ptr });
            child.release();
            if (ring[i % window]) |*old| {
                checksum += old.ptr.child.?.id;
                old.release();
            }
            ring[i % window] = parent;
            if (i % 256 == 0) {
                const s = h.stats();
                peak_requested = @max(peak_requested, s.bytes);
                peak_mapped = @max(peak_mapped, s.reserved);
                peak_metadata = @max(peak_metadata, s.slot_metadata);
            }
        } else {
            const child = try alloc.create(Node);
            child.* = .{ .id = i };
            latency[i] = @intCast(at.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
            const parent = try alloc.create(Node);
            parent.* = .{ .id = i, .child = child };
            if (ring[i % window]) |old| {
                checksum += old.child.?.id;
                alloc.destroy(old.child.?);
                alloc.destroy(old);
            }
            ring[i % window] = parent;
        }
    }
    for (&ring) |*slot| {
        if (slot.*) |*r| {
            if (managed) {
                checksum += r.ptr.child.?.id;
                r.release();
            } else {
                checksum += r.*.child.?.id;
                alloc.destroy(r.*.child.?);
                alloc.destroy(r.*);
            }
        }
    }
    if (managed) h.collect();
    if (worker) h.stopBackground();
    const elapsed: u64 = @intCast(started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
    const rss = try highWaterKiB(io);
    if (checksum != n * (n - 1) / 2) return error.BadChecksum;
    std.debug.print("mode={s} transactions={d} node_bytes={d} elapsed_ns={d} objects_per_s={d} checksum={d} process_hwm_kib={d}\n", .{ if (worker) "gc-bg" else if (managed) "gc" else "manual", n, @sizeOf(Node), elapsed, n * 2 * std.time.ns_per_s / elapsed, checksum, rss });
    distribution("child_alloc", latency);
    if (managed) {
        distribution("gc_exclusion", pauses.values[0..pauses.used]);
        std.debug.print("peak_sampled_requested={d} peak_sampled_mapped={d} peak_sampled_slot_metadata={d} cycles={d} end_mapped={d}\n", .{ peak_requested, peak_mapped, peak_metadata, h.stats().cycles, h.stats().reserved });
    }
}

pub fn main(init: std.process.Init) !void {
    var it = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = it.skip();
    const mode = it.next() orelse "gc";
    const n = if (it.next()) |s| try std.fmt.parseUnsigned(usize, s, 10) else 100000;
    if (n == 0 or n > 1000000) return error.InvalidCount;
    if (std.mem.eql(u8, mode, "gc")) return run(true, n, false, init.io);
    if (std.mem.eql(u8, mode, "gc-bg")) return run(true, n, true, init.io);
    if (std.mem.eql(u8, mode, "manual")) return run(false, n, false, init.io);
    return error.ExpectedGcOrManual;
}
