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
    _ = @import("pool_model_test.zig");
}

pub const MCache = runtime.MCache;
const ambient = @import("ambient.zig");
pub const init = ambient.init;
pub const deinit = ambient.deinit;
pub const currentHeap = ambient.currentHeap;
pub const new = ambient.new;
pub const make = ambient.make;
pub const collect = ambient.collect;
pub const assign = ambient.assign;
pub const Frame = ambient.Frame;
pub const Slot = ambient.Slot;
pub const List = @import("collections.zig").List;
pub const Map = @import("collections.zig").Map;
pub const needsRoot = ambient.runtimeEdges;
pub const addAssign = ambient.addAssign;
pub const subAssign = ambient.subAssign;
pub const tempMark = ambient.tempMark;
pub const finishTemps = ambient.finishTemps;
pub const held = ambient.held;
pub const copy = ambient.copy;
pub const fill = ambient.fill;
pub const StringMap = @import("collections.zig").StringMap;
