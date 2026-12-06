# Collector architecture

## Why a library

The public representation of a managed `T` is a Zig `T` at a stable address. Existing functions can take `*T`, `[]T` and ABI-compatible C pointers without translation. The package uses the stock compiler for type specialization and a linked runtime for allocation, reachability and synchronization. The supported build is Zig 0.15.2 on x86_64 Linux. [Zig language reference](https://ziglang.org/documentation/0.15.2/)

| Approach considered | What it can implement | Cost that determined the decision |
| --- | --- | --- |
| Comptime plans and explicit runtime calls | Native types, precise heap edges, scoped roots, instrumented mutations, incremental marking | Callers must establish lifetimes and route writes through the API. This is the implementation in this repository. |
| Opt-in `.zgc` source transform | Shorthand for recognizable allocations, local roots and simple member assignments | Aliased stores, copies, comptime-generated code, imported Zig and C require semantic knowledge or explicit contracts. A partial transform would add a build language while leaving the hardest stores manual. |
| Compiler and runtime fork | Liveness maps, safepoints and barriers after semantic analysis, including many implicit moves | Requires owning code generation, thread coordination, compiler upgrades and ABI boundaries. Its integration and test surface exceed the need for an explicitly managed Zig library. |

Compiler support would be justified for transparent collection of arbitrary, unmodified mutator code. Neither a local type descriptor nor a heap walk reveals which registers contain live pointers. Conservative stack scanning would require register capture, coordination across threads, stack bounds and false-retention semantics. This runtime uses explicit handles and synchronized collector operations. A process can use manual and collected storage side by side.

## From a type to an edge

`Layout(T)` derives `has_edges`, `is_static` and a bitmap at comptime. For fixed layouts, bit `k` selects the native word at `k * @sizeOf(usize)`. Nested arrays and structs compose using element strides and actual Zig field offsets. A nullable, non-allowzero single or many pointer can occupy a single bitmap word. Scalars and function pointers contribute no edges. The scanner reads selected words, including null checks. A numeric value equal to a heap address has no effect.

For conditional layouts, Zig instantiates a visitor that branches on runtime values. It handles active union tags, optional and error payloads, nonempty slice bases, arrays, vectors and nested structs. Seeing a pointer ends compile-time descent, so recursive node types have finite plans. Each edge goes through the heap's page index. The identified allocation supplies its own type and extent. Scanning an interior slice of a typed buffer therefore retains the whole buffer and traces its elements once per cycle. The implementation never dereferences a foreign address during heap lookup. [Tracing implementation](src/layout.zig)

Pointer-bearing untagged unions need an explicit application representation with a tag. The library rejects them at compile time. Integers, encoded addresses, empty slices and one-past-end pointers cannot own a managed allocation. Keep a base handle when an empty view may later be expanded. Initialize all traced fields and active payloads before publication. Pointers embedded solely in foreign memory or another managed heap require a separate root in the target heap.

## Heap and scheduling

Small objects occupy 4 KiB spans in six power-of-two classes from 64 to 2,048 bytes. Alignment participates in class selection. Each span has up to 64 slots, an allocation bitmap, an epoch-tagged mark bitmap and off-payload cell metadata. Per-class non-full lists give constant-time access to a span with space. A global list supplies sweep order. Larger or over-aligned payloads receive a dedicated mapping indexed at every covered page. Empty spans are returned to the page allocator. An empty pool also releases the page index. [Span allocator](src/pool.zig)

All heap mutations and collector slices use one mutex per heap. Central non-full lists provide immediate reuse of space across mutators. Thread-local caches would need ownership transfer and invalidation when sweeping unmaps a span. They would also retain the allocation publication lock in this design. The current cost is visible in the multi-threaded test and background-worker benchmark. Simultaneous mutators can execute ordinary Zig code between collector operations.

A collection increments the epoch and sets a cursor to the root list head. Each mark work unit shades one root or scans one typed-buffer element of a grey object. A root removed at the cursor advances it before unlinking. Insertions and removals during marking shade their targets immediately. Pointer-free marked cells become black immediately. For traced cells, the mark bit and an intrusive worklist distinguish discovered objects with pending scan work from fully scanned objects. The worklist avoids recursion and allocation failure during traversal.

After the root cursor and grey list are empty, work switches to sweeping. A sweep unit processes one span. Unmarked allocated slots are reclaimed, and allocations made while sweeping receive the current mark. Sweeping captures the next span before unlinking the current one. A new span added ahead of the cursor contains current-cycle allocations and can wait until the following cycle.

## Why a barrier is necessary

During marking, `store` traces both the old and the new value under the heap lock, then performs the assignment. The deletion half preserves an edge removed from a grey object's unscanned fields. The insertion half protects a newly published target even when its parent was already scanned. The runtime shades the incoming target unconditionally during marking, avoiding a stack-color test. Typed allocations created during marking enter the grey list before the lock is released, so their initialized children receive a scan. This adapts Go's hybrid-barrier reasoning to explicit roots. [Go runtime barrier commentary](https://go.dev/src/runtime/mbarrier.go)

At the transition to sweep, every remaining strong root and every reachable edge has either been visited by the marker or shaded by a barrier. All those targets carry the epoch mark. Weak promotion checks both slot generation and sweep eligibility under the same mutex as reclamation. Thus a weak handle cannot resurrect a white object during sweep or silently target the next occupant of its address. The deletion barrier can retain floating garbage for the current cycle. A fresh, quiescent collection removes it.

The argument depends on three caller obligations. Keep targets alive while passing pointers between operations. Use `store` for writes to traced data, including bulk replacements. Synchronize mutator reads and writes using normal Zig ownership rules. `acquire` handles the common shared optional-pointer load and pin atomically. A plain write, `@memcpy` into a published graph, or an uninstrumented C pointer-field write can invalidate reachability and result in use-after-free. A stored root handle has one release obligation, including when passed across a C or thread boundary.

## Growth and pause boundaries

The growth goal is `max(min_heap, last_live + last_live * GOGC / 100)` using saturating arithmetic. `last_live` is occupied requested bytes at sweep completion and can include floating garbage and concurrent allocations. Allocation checks the incoming bytes against this goal and checks mapped payload plus span/cell metadata plus incoming bytes against the soft limit. Defaults give eight work units per allocation assist and worker slice. A synchronous collection advances in groups of sixteen. [Go pacing background](https://go.dev/doc/gc-guide) · [Runtime implementation](src/heap.zig)

The limit covers a heap estimate. Live roots, application allocations, allocator slack, thread stacks and page-index capacity affect process RSS. A live set larger than the budget remains live. A large allocation can overshoot the trigger. A large inline aggregate is one tracing unit. Initializing a large buffer, growing the index, or unmapping a large span can also hold the mutex longer. A work-unit budget is a scheduling knob, with no elapsed-time guarantee.

`pause_observer` measures the duration of a collector slice while the mutex is held. Its callback also executes under the mutex and must be bounded and non-reentrant. The recorded interval excludes the callback, mutex wait time, ordinary allocations and application work. Cleanup callbacks run outside the mutex. The background thread wakes on collection and sleeps while idle. Plain computation has no polling or stack-suspension requirement.

## Ownership across interfaces

- **Handles.** Keep the heap at one address after first use. Keep every handle, worker, allocator and weak lookup within its lifetime. Use `defer release()` for a local, a long-lived handle for a global and `clone()` before giving another owner an independent release obligation.
- **Allocator clients.** Raw allocation creates an opaque rooted cell. Resize can succeed in place within its slot. The allocator can fall back to allocate/copy/free. Free drops the buffer's root. Standard containers still need normal `deinit` calls. Keep typed roots for managed targets held only in opaque bytes. Raw bytes can be mutated by ordinary library code because the marker never examines them.
- **Foreign code.** A pin is a strong root and keeps an interior pointer's whole allocation alive. Root the target for the complete lifetime of a foreign borrow. For foreign writes that change graph edges, expose a Zig setter that calls `store`.
- **Cleanups.** One detached callback can own an independent resource token for an allocation. Sweep unlinks it before delivering it outside the lock. Teardown delivers any remaining callbacks. The context must outlive delivery and must never dereference a dead managed object. Callbacks may run on different threads. Synchronize shared resources and avoid dependencies on ordering or heap reentry during teardown. There is no resurrection protocol.
- **Teardown.** Join mutators, end external borrows and stop using handles before `deinit`. It joins the background worker and releases the pool. A cleanup running on the worker must never join that worker.

## Evidence

The tests distinguish old-edge deletion from new-edge insertion, allocate during both mark and sweep, check stale weak handles after exact-address reuse, and compare graph reachability against an independent oracle. They also cover a 24,001-node chain with shared edges, binary trees, bidirectional links, cycles, allocator exhaustion, large alignment, zero-sized values and competing mutators. A separate churn executable samples Linux RSS while touching 2 GiB of payload. [Tests](src/tests.zig) · [Churn executable](tools/churn.zig) · [Measurements](BENCHMARKS.md)
