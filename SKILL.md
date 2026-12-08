---
name: ziggc
description: Integrate or modify the ziggc garbage collector for stock Zig, including typed allocation, barrier-safe graph updates and ownership across allocator or C boundaries.
---

# Working with ziggc

Use Zig 0.17.1 and import the package module named `ziggc`. The downstream smoke test creates a consumer project from scratch. [Package integration](tools/check-package.sh) · [Installation](README.md)

## Managed source modules

Use `addSupersetModule`, `addSupersetTest` or `addSupersetExecutable` with a source directory and a relative root. Initialize the ambient heap in a plain function and call a `gc fn` for managed work. Use native pointer results from `gc.new` and slices from `gc.make`. Write normal field, index and dereference assignments. Use `gc.List(T)` and `gc.Map(K,V)` for dynamic collections with traced keys or elements. [Language guide](docs/superset.md)

## Explicit roots in stock Zig

- Put the heap in stable storage. `try heap.create(T, value)` and `try heap.many(T, n, initial)` return an owned root. Keep initial pointer targets alive across the call. Use `defer root.release()` for scope ownership.
- Pass `root.ptr` to ordinary Zig. For sole ownership by a graph, first publish the edge with `heap.store(&parent.ptr.child, child.ptr)`, then release the child's external root. Use `clone()` when both owners need a release obligation.
- Replace initialized managed fields through `store`, including optional/union transitions and aggregate copies. For shared optional pointers, `heap.acquire(&parent.ptr.child)` combines the read with acquiring a root. Release each successful weak promotion.
- Use `heap.allocator()` for a stock allocator client. Deinitialize that client and separately root GC targets referenced only through its raw buffers. Use `many` for a buffer whose elements need tracing. [JSON and arena example](examples/catalogue.zig)
- Pin a managed pointer before transferring its lifetime to C. Release the pin after the foreign code relinquishes the pointer. A sidecar cleanup context must remain valid after the managed payload dies. [C example](examples/ffi.zig)

## Changing the collector

Trace-layout changes belong in `src/layout.zig`, slot/page ownership in `src/pool.zig`, and synchronization, roots and pacing in `src/heap.zig`. Revoke leases before the root snapshot and at mark termination. Recheck grey work, mark new sweep allocations and revoke each swept span before reclaiming it. Publish before cross-thread lookup and detach registrations on worker exit. Preserve atomic root publication, old/new shading, incremental root cursor on unlink, sweep-phase weak rejection and slot-generation check. [Invariants and failure modes](ARCHITECTURE.md)

Run `zig build test example stress -Doptimize=ReleaseSafe`. Run `zig build test -Dtsan` for synchronization changes. Run `bash tools/check-package.sh` for build or package changes. Replay graph mutations with `ZIGGC_TEST_SEED=42 zig build test`. For changes to pacing or span layout, run both GC benchmark modes and compare the same workload, build mode and percentile definition. [Measurement method](BENCHMARKS.md)
