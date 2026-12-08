//! Linux resident-memory regression test. A 2 GiB stream of touched payload
//! must plateau under automatic collection without explicit collections.
const std = @import("std");
const gc = @import("ziggc");

fn rss(io: std.Io) !usize {
    var buf: [256]u8 = undefined;
    const file = try std.Io.Dir.openFileAbsolute(io, "/proc/self/statm", .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    const n = try reader.interface.readSliceShort(&buf);
    var tokens = std.mem.tokenizeAny(u8, buf[0..n], " \n");
    _ = tokens.next();
    return (try std.fmt.parseInt(usize, tokens.next() orelse return error.InvalidStatm, 10)) * std.heap.pageSize();
}

pub fn main(init: std.process.Init) !void {
    const options = try gc.Options.fromEnv(init.environ_map);
    // CI also checks the actual process environment path, including GOGC=off.
    if (options.growth_percent != null or options.memory_limit != 4 * 1024 * 1024) return error.ExpectedStressEnvironment;
    var h = gc.Heap.init(std.heap.smp_allocator, options);
    defer h.deinit();
    var warm: usize = 0;
    var max_rss: usize = 0;
    var max_bytes: usize = 0;
    var max_spans: usize = 0;
    const bytes = 16 * 1024;
    const iterations = 131072;
    for (0..iterations) |i| {
        var buf = try h.many(u8, bytes, @truncate(i));
        std.mem.doNotOptimizeAway(buf.items[bytes - 1]);
        buf.release();
        if (i % 257 == 0) {
            const sample = try rss(init.io);
            const s = h.stats();
            if (i < iterations / 4) warm = @max(warm, sample) else max_rss = @max(max_rss, sample);
            max_bytes = @max(max_bytes, s.bytes);
            max_spans = @max(max_spans, s.reserved);
        }
    }
    const cycles = h.stats().cycles;
    h.collect();
    std.debug.print("stream_bytes={d} soft_limit={d} warm_peak_rss={d} later_peak_rss={d} peak_allocated={d} peak_mapped={d} automatic_cycles={d} end_mapped={d}\n", .{ iterations * bytes, options.memory_limit, warm, max_rss, max_bytes, max_spans, cycles, h.stats().reserved });
    if (max_rss > warm + 16 * 1024 * 1024 or max_bytes > options.memory_limit * 3 or max_spans > options.memory_limit * 3 or cycles < 100 or h.stats().reserved != 0) return error.UnboundedChurn;
}
