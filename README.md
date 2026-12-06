# ziggc

A non-moving, incremental garbage collector for stock Zig. Allocate ordinary structs, pass ordinary pointers to Zig or C, and let the collector reclaim unreachable graphs, including cycles. The application explicitly roots values it wants to keep and uses a write barrier to change traced fields.

Tested with Zig **0.15.2 on x86_64 Linux**. The package includes an optional background collector, allocation assists, weak handles, detached cleanups and a `std.mem.Allocator` adapter. [CI runs](https://github.com/roninjin10/ziggc/actions/workflows/ci.yml)

## Add the package

From a Zig project with a `build.zig.zon`, fetch a tested revision. Zig records its content hash.

```sh
zig fetch --save=ziggc 'git+https://github.com/roninjin10/ziggc#432c28de25aa0df3b9fa939e3ba0c31e1e48628d'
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

pub fn main() !void {
    var heap = gc.Heap.init(std.heap.smp_allocator, try gc.Options.fromEnv());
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

`create` returns an already-rooted allocation. The initial store, tracing metadata and root publication are one operation under the collector lock. Use `defer root.release()` for a lexical lifetime. `release` drops ownership while graph edges continue to keep the target alive. A bare pointer saved on a stack, in a global or inside foreign storage needs a live owner. Treat each root as a single-owner handle and call `root.clone()` for independent ownership.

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

Passing `try gc.Options.fromEnv()` reads `GOGC` and `GOMEMLIMIT`. Defaults are 100 percent growth, a 256 KiB minimum heap goal, and an unlimited soft memory budget. `GOGC=off` disables the growth trigger. `GOMEMLIMIT` accepts bytes or a `B`, `KiB`, `MiB`, `GiB` or `TiB` suffix. A memory limit can start a collection even with growth disabled. An application can also pass explicit options to `Heap.init`.

Allocating threads assist active collections. `try heap.startBackground()` adds a worker that advances the same mark and sweep queues. `startCycle()` and `step(units)` expose deterministic scheduling. `collect()` finishes a cycle whose root scan begins after the call starts. `stats()` reports phase, goals, occupied bytes, rooted objects, spans, mapped bytes, slot metadata and collection totals.

Ordinary Zig assignments remain ordinary assignments. Use `heap.store` for mutations of traced data, provide normal application synchronization for racing reads, and root each borrowed target across calls that can collect. The README example works with the stock compiler because it makes these operations explicit. A syntax-only preprocessor cannot instrument aliases, FFI stores and arbitrary Zig imports reliably. [Architecture and safety contract](ARCHITECTURE.md)

## Verify and measure

```sh
zig build test
zig build test example stress -Doptimize=ReleaseSafe
bash tools/check-package.sh
zig build bench -Doptimize=ReleaseFast -- gc 100000
zig build bench -Doptimize=ReleaseFast -- gc-bg 100000
zig build bench -Doptimize=ReleaseFast -- manual 100000
```

On a four-vCPU Cloudflare Sandbox, median throughput over three rolling-window runs was **5.13 million objects/s** with allocation assists, **2.77 million** with the optional worker, **30.38 million** with manual Zig using libc, and **12.05 million** with Go. The assist-only median-throughput run had a **31.48 µs p99** collector critical section. A separate 2 GiB churn run completed **520 automatic cycles** with a 4 MiB soft limit and ended with **zero mapped payload bytes**. [Method and measurements](BENCHMARKS.md) · [Raw output](benchmarks/linux-amd64.txt)
