pub const layout = @import("layout.zig");
const runtime = @import("heap.zig");
pub const Heap = runtime.Heap;
pub const Root = runtime.Root;
pub const Weak = runtime.Weak;
pub const SliceRoot = runtime.SliceRoot;
pub const Options = runtime.Options;
pub const Stats = runtime.Stats;
pub const Phase = runtime.Phase;

test {
    _ = layout;
    _ = @import("tests.zig");
}
