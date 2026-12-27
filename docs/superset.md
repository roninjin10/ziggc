# Writing .zgc modules

Use `gc fn` wherever the compiler should manage roots and writes. A plain `fn` uses ordinary Zig semantics, including in the same file. The only new token sequence is the function modifier. `pub gc fn` exports a normal Zig function. An unannotated stock Zig file translates byte for byte. The host tool uses Zig 0.17.1's tokenizer and AST. The target compiler, calling conventions and pointer representation are stock Zig.

```zig
const gc = @import("ziggc");
const std = @import("std");
const Node = struct { value: u32, next: ?*Node = null };

gc fn cycle() !*Node {
    const a = try gc.new(Node, .{ .value = 1 });
    const b = try gc.new(Node, .{ .value = 2, .next = a });
    a.next = b;
    return a;
}

gc fn run() !void {
    const nodes = try gc.List(*Node).init();
    const by_id = try gc.Map(u32, *Node).init();
    const a = try cycle();
    try nodes.append(a);
    try by_id.put(a.value, a);
    gc.collect();
    std.debug.assert(by_id.get(1).? == nodes.items()[0].next.?.next.?);
}

pub fn main() !void {
    try gc.init(std.heap.smp_allocator, .{});
    defer gc.deinit();
    try run();
}
```

### Build and import

After adding the package with `zig fetch --save=ziggc`, use its build helpers. Give `source_dir` the module's source directory, such as `src/`. The build mirrors that tree beside the generated root, including sibling Zig files, subdirectories and embedded assets. Keep build caches and repository metadata outside that directory.

```zig
const ziggc = @import("ziggc");
// Inside build(b), using your target and optimize options
const dep = b.dependency("ziggc", .{ .target = target, .optimize = optimize });
const exe = ziggc.addSupersetExecutable(b, dep, "demo", .{
    .source_dir = b.path("src"), .root = "main.zgc",
    .target = target, .optimize = optimize,
});
b.installArtifact(exe);
```

For tests, pass `ziggc.addSupersetTest(b, dep, options)` to `b.addRunArtifact`. For a library, call `ziggc.addSupersetModule(b, dep, options)` and pass its result to `exe.root_module.addImport("graphs", module)`. Both stock Zig and managed code can then use `@import("graphs")`. Relative imports such as `@import("helper.zig")`, module imports, `@cImport` and `extern fn` follow Zig's rules. Set include directories, C sources and libc on the returned module or executable just as in a Zig project. [Mixed-language executable](../examples/managed/main.zgc) · [Stock Zig consumer](../tools/check-package.sh)

To inspect a translation, run `zig build`, then `zig-out/bin/zgc input.zgc output.zig`. The normal output preserves source line numbers, including in compiler errors from generated Zig. Columns on rewritten lines refer to generated text. `--pretty` writes Zig-formatted output for reading and uses its own line numbers. Parser and lowering errors identify the original file, line and column.

### Roots, calls and writes

- `gc.init(allocator, options)` creates a heap and registers a cache for the current thread. Call it from ordinary Zig before entering the first managed function. `gc.currentHeap()` exposes the same heap for pinning, scheduling, weak references and interop. Values belong to the heap that allocated them.
- A managed function enters a shadow frame. Parameters, initialized locals and block payload captures contribute their typed edges. Only pointers into live GC slots become strong roots. Slots hold snapshots, so background marking never reads a mutator's stack. Lexical defers remove the slots on success and error.
- `gc.new(T, value)` returns `!*T`. `gc.make(T, len, initial)` returns `![]T`. The allocation starts rooted. A declaration installs its local slot before releasing expression temporaries. A successful return pins the result's edges in the caller **before** callee defers run. Calls from stock code receive results in the ambient base frame, which lasts until `gc.deinit()`. Put repeated work in a managed function for shorter lifetimes.
- For `slot = rhs`, the lowerer takes the address of the actual lvalue once. The destination supplies Zig's expected type for literals, optionals and aggregates. A scalar compiles to a direct store. An edge-bearing write into the heap shades both old and new values during marking. A write into a registered stack aggregate refreshes its owning slot, including aliases passed to another managed function. `@memcpy` and `@memset` on traced elements use the same typed store.
- Payload captures support braced blocks and single expressions. Split destructuring writes into separate assignments. Initialize traced locals and fields with real values, such as `null` or an empty tagged-union case. Keep low-level atomic operations in synchronized stock Zig helpers. The compiler diagnoses unsupported capture and store forms at their source line.
- Give borrowed intermediates a name when another operand, a deferred action or foreign code can sever their last owning edge. Named locals have explicit shadow slots across the entire expression. Some temporaries, including edges escaping value-producing blocks, can live to frame exit. Root precision describes which addresses are traced, independently of the last machine instruction that uses a value.
- In a braced loop body, each iteration releases its local roots and call temporaries on fallthrough, plain `break` and `continue`. A jump carrying a value out of the body can keep roots alive until the enclosing statement or frame ends. Temporaries in a loop condition, continue expression or unbraced body may also live that long. Put repeated allocations in the braced body or a separate managed function.
- A `comptime var` counter and direct assignments to it use stock Zig semantics. You can use it in an `inline while` inside a managed function.

### Traced collections

`gc.List(T).init()` returns a managed pointer to a list header. Use `append`, `len`, `items()`, `get(index)`, `set(index, value)`, `ensureTotalCapacity(n)`, `orderedRemove(index)`, `swapRemove(index)`, `clear()` and `pop()`. Read views are borrowed until the next mutation. Removed elements other than those discarded by clear receive temporary roots. A typed backing span traces exactly its initialized prefix. `pop` removes the last edge from the prefix and hands the value to the caller's frame. Growth publishes the initialized replacement before dropping the temporary backing root.

`gc.Map(K,V).init()` returns a managed map with `put`, `get`, `contains`, `remove`, `clear`, `iterator()` and `count`. Call `next()` for a copied key/value pair and avoid mutation during iteration. `gc.StringMap(V)` aliases `gc.Map([]const u8, V)`. String keys compare by content and borrow immutable bytes that must remain valid while stored. The open-addressed table otherwise uses Zig's `AutoContext(K)` hashing and equality, including identity for single-item pointer keys. Its entries are tagged unions. Only occupied entries trace the key and value. An unused bucket terminates a probe and a tombstone preserves the probe chain. Resizing builds a rooted replacement and swaps it with a barrier. Both collections can form cycles and require no `deinit`. Synchronize concurrent application access to a collection.

### Interoperation and ownership

Compiler instrumentation covers the body of each annotated function. Globals, C-owned storage, integer-encoded addresses, opaque allocator buffers and code compiled as ordinary Zig follow the explicit ownership API. Keep a `Root` for an escaping foreign borrow. Route foreign or stock-Zig updates to traced heap fields through `heap.store`. A stock helper that changes an edge-bearing caller local must use `gc.assign` to refresh its shadow slot. When mutators share an edge that another mutator can unlink, use application synchronization or `heap.acquire` to obtain a root while reading it. Inline assembly and pointer casts retain Zig's usual low-level obligations. [Ownership examples](../README.md) · [Heap invariants](../ARCHITECTURE.md)
