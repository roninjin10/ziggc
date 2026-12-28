# ziggc

Write ordinary Zig types, build a cycle with a field assignment, and keep it alive in a list or map. In a `.zgc` module, `gc fn` gives each call an exact shadow-root frame and inserts typed write barriers. A plain `.zig` module can use the same heap with explicit handles. Both compile with stock Zig **0.17.1**.

| Managed Zig (`.zgc`) | Stock Zig (`.zig`) |
| --- | --- |
| `const a = try gc.new(Node, .{ .value = 1 });` | `var a = try heap.create(Node, .{ .value = 1 });` |
| `a.next = a;` | `heap.store(&a.ptr.next, a.ptr);` |
| The local owns its root until scope exit. | `defer a.release();` |

```zig
const gc = @import("ziggc");
const std = @import("std");
const Node = struct { value: u32, next: ?*Node = null };

gc fn run() !void {
    const a = try gc.new(Node, .{ .value = 1 });
    const b = try gc.new(Node, .{ .value = 2, .next = a });
    a.next = b;

    const nodes = try gc.List(*Node).init();
    const by_id = try gc.Map(u32, *Node).init();
    try nodes.append(a);
    try by_id.put(1, a);
    gc.collect();
    std.debug.assert(by_id.get(1).? == nodes.items()[0].next.?.next.?);
}

pub fn main() !void {
    try gc.init(std.heap.smp_allocator, .{});
    defer gc.deinit();
    try run();
}
```

The superset compiler recognizes `gc fn` with Zig's tokenizer, uses `std.zig.Ast` to lower the body and leaves unannotated Zig files byte-for-byte intact. The runtime also supports incremental collection, per-thread span caches, weak handles, detached cleanups and a `std.mem.Allocator` adapter. [Superset build and language guide](docs/superset.md) · [CI](https://github.com/roninjin10/ziggc/actions/workflows/ci.yml)

## Add the package

From a Zig project with a `build.zig.zon`, fetch the package. Zig records its content hash in your manifest. Use a commit SHA in place of `main` to select a specific revision.

```sh
zig fetch --save=ziggc 'git+https://github.com/roninjin10/ziggc#main'
```

In `build.zig`, import the module into the executable that uses it. Here `exe` is your `*std.Build.Step.Compile`.

```zig
const dep = b.dependency("ziggc", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("ziggc", dep.module("ziggc"));
```

## A cycle with one external owner

```zig
const std = @import("std");
const gc = @import("ziggc");
const Node = struct { value: u32, next: ?*Node = null };

pub fn main(init: std.process.Init) !void {
    var heap = gc.Heap.init(std.heap.smp_allocator, try gc.Options.fromEnv(init.environ_map));
    defer heap.deinit();

    var first = try heap.create(Node, .{ .value = 1 });
    var second = try heap.create(Node, .{ .value = 2, .next = first.ptr });
    const observer = second.weak();
    heap.store(&first.ptr.next, second.ptr);
    second.release();

    heap.collect();
    std.debug.assert(first.ptr.next.?.value == 2);
    first.release();
    heap.collect();
    std.debug.assert(observer.lock() == null);
}
```

`create` returns an already-rooted allocation. The runtime publishes its initializer, tracing metadata and first root together. Use `defer root.release()` for a lexical lifetime. `release` drops ownership while graph edges continue to keep the target alive. A bare pointer saved on a stack, in a global or inside foreign storage needs a live owner. Treat each root as a single-owner handle and call `root.clone()` for independent ownership.

## Choosing an allocation API

| Need | Operation | Lifetime and tracing |
| --- | --- | --- |
| One Zig value | `heap.create(T, value)` | Rooted immediately. Fields are traced using a comptime plan. |
| Typed buffer | `heap.many(T, count, initial)` | Returns a root with `.items`. The allocation describes every initialized element, including elements outside a retained subslice. |
| Change a managed edge | `heap.store(&field, value)` | Shades both the outgoing and incoming edges while marking. Also accepts an entire initialized aggregate. |
| Read a shared optional pointer | `heap.acquire(&field)` | Reads and roots the target in one critical section. Keep the containing allocation alive during the call. |
| C or manual owner | `heap.pin(ptr)` | Returns an independent strong handle for a managed address, including an interior address. Release it after the last foreign use. |
| Non-owning cache | `root.weak()`, then `weak.lock()` | Promotion returns an optional strong handle and checks the allocation generation. Release each successful promotion. |
| External resource | `heap.onCleanup(ptr, ctx, callback)` | Runs once after reclamation or at heap teardown. Supply independent context that outlives the callback. |
| Stock Zig allocator API | `heap.allocator()` | Each buffer is rooted until `free` or container `deinit`, and has an opaque payload. Keep separate roots for managed values held only in that buffer. |

A `std.ArrayList(*Node)` or `std.AutoHashMap(Key, *Node)` may store managed pointers. Its backing buffer holds addresses the collector cannot interpret. Keep a root for each otherwise-unreachable target for the entire time the collection may dereference it. Another option is a rooted typed graph that owns those targets while a stock collection indexes them. Raw buffers are reclaimed by a subsequent sweep after their allocator ownership ends. A `Heap`, its handles, its adapters and its background worker must share a stable heap address.

The JSON example uses a normal `ArenaAllocator` backed by the GC allocator and copies parsed prices into an independently traced graph. The C example lets compiled C retain a pointer across a collection and releases the pin when C hands back the value. [JSON catalogue](examples/catalogue.zig) · [C pinning](examples/ffi.zig) · [C implementation](examples/borrow.c)

## Pacing and concurrency

Passing `try gc.Options.fromEnv(init.environ_map)` reads `GOGC` and `GOMEMLIMIT`. Defaults are 100 percent growth, a 512 KiB minimum heap goal per registered mutator (at least one), and an unlimited soft memory budget. `GOGC=off` disables the growth trigger. `GOMEMLIMIT` accepts bytes or a `B`, `KiB`, `MiB`, `GiB` or `TiB` suffix. A memory limit can start a collection even with growth disabled. An application can also pass explicit options to `Heap.init`.

Allocating threads assist active collections. `try heap.startBackground()` adds a worker that advances the same mark and sweep queues. `startCycle()` and `step(units)` expose deterministic scheduling. `collect()` finishes a cycle whose root scan begins after the call starts. `stats()` reports phase, goals, occupied bytes, rooted objects, spans, mapped bytes, slot metadata and collection totals.

An ambient heap registers its allocating thread automatically. To register a worker on a shared low-level heap, put this at its entry point.

```zig
var cache: gc.MCache = undefined;
heap.attachThread(&cache);
defer cache.detach();
```

Small allocations use thread-owned span slots in all phases. Refills take the heap mutex. The initial handle releases its root with an atomic bitmap update. A cycle revokes leases before taking its root snapshot. Automatic cycles can reuse empty small spans. An explicit collection returns unused mappings. Unregistered clients keep the synchronized API. Use `heap.store` in stock Zig for changes to traced data. [Architecture](ARCHITECTURE.md)

## Verify and measure

```sh
zig build test
zig build test example -Doptimize=ReleaseSafe
bash tools/check-package.sh
```

Run the stress test and benchmarks on Linux with procfs mounted at `/proc`. The stress test reads `/proc/self/statm` and the benchmarks read `/proc/self/status` to measure memory use.

```sh
zig build stress -Doptimize=ReleaseSafe
zig build bench -Doptimize=ReleaseFast -- gc 100000
zig build bench -Doptimize=ReleaseFast -- gc-bg 100000
zig build bench -Doptimize=ReleaseFast -- manual 100000
```

See [Linux measurements](BENCHMARKS.md) for throughput, collector exclusion, memory use and [raw observations](benchmarks/linux-amd64.txt).

## Verifying cycle collection

Run `zig build test` with Zig 0.17.1. The [collector tests](src/tests.zig) keep one external root to a two-node cycle. After the first collection a weak handle can still acquire the second node. After releasing both the acquired handle and the last root, another collection makes `lock()` return `null` and the heap reports zero live objects.

Update this guide when a linked test changes. [Smithers dependency checks](https://github.com/smithersai/action/blob/201f5da6e2334d60b13ad220f33c391a5403cbab/docs/impact.md)
