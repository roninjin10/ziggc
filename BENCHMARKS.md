# Benchmark results

Each trial ran in a fresh process on a four-vCPU, x86_64 Linux Cloudflare Sandbox with an AMD EPYC CPU. Zig used ReleaseFast with libc for the manual allocator and the GC metadata allocator. Go used GOMAXPROCS=4 and GOGC=100. There were three trials per mode on the same sandbox. The table uses the **median-throughput trial for each mode**, with all latency and memory figures taken from that same trial. [Raw output, versions and runtime revision](benchmarks/linux-amd64.txt)

## Rolling window of object pairs

A single mutator allocates 100,000 pairs of 64-byte nodes. A ring keeps the newest 512 parents and each parent points to its child. Replacing a ring entry drops a root, manually frees the pair, or releases the Go reference. All implementations verify the same checksum, 4,999,950,000. The throughput interval includes construction, replacement, clock sampling, teardown and final collection. Timing one child allocation measures initialized allocation, including its initial root in ziggc. It excludes construction of the parent. There is no warm-up or subtraction of clock overhead.

| Mode | Million objects/s | Child alloc p50 | p95 | p99 | Max | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ziggc, assists | 5.13 | 40 ns | 201 ns | 4,367 ns | 90,176 ns | 2,980 KiB |
| ziggc, assists + worker | 2.77 | 50 ns | 320 ns | 5,378 ns | 328,353 ns | 2,936 KiB |
| Manual Zig, libc | 30.38 | 30 ns | 31 ns | 40 ns | 18,177 ns | 2,304 KiB |
| Go | 12.05 | 40 ns | 61 ns | 170 ns | 118,218 ns | 7,320 KiB |

## Collector exclusion

ziggc records elapsed time inside each collector slice while the heap mutex excludes other collector operations. This is the pause seen at the managed-heap boundary. Native application code continues to run. Mutator queueing, ordinary allocation/initialization and callback execution are outside this measurement. Allocation-latency and pause maxima can consequently differ. The default assist and background slices process eight work units. Synchronous collection processes sixteen units per slice.

| Mode | Slices | p50 | p95 | p99 | Max |
| --- | ---: | ---: | ---: | ---: | ---: |
| ziggc, assists | 14,404 | 0.11 µs | 0.18 µs | 31.48 µs | 85.61 µs |
| ziggc, assists + worker | 13,792 | 0.15 µs | 1.69 µs | 42.55 µs | 482.45 µs |

Go's `runtime.MemStats.PauseNs` reports accumulated stop-the-world time per completed GC cycle. The Go trial above recorded 5 cycles, with 67.99 µs median and 77.72 µs maximum total pause per cycle. Go and ziggc samples cover different intervals. Inspect individual trial results when tail behavior matters.

## Heap overhead and reclamation

The ring holds up to 65,536 bytes of reachable node payload after each replacement. Two newly allocated nodes transiently add 128 bytes. In the assist-only trial the largest sampled occupied payload was 270,336 bytes, the slab mappings reached 270,336 bytes and span/cell metadata reached 413,952 bytes. Occupied payload includes garbage waiting to be swept. Metadata includes root links, generations and scan state. The page index and the underlying allocator add further overhead. Manual Zig has the same useful payload and libc's own allocation metadata. Process high-water RSS in the table includes code, runtime, allocator and benchmark sample storage. The benchmark samples GC heap counters every 256 transactions and reads `VmHWM` after timing.

A separate Linux ReleaseSafe workload touched **2 GiB** in 16 KiB allocations, releasing each root immediately. With `GOGC=off` and `GOMEMLIMIT=4MiB`, automatic allocation assists completed **520 cycles**. Peak sampled occupied and mapped payload was **4,128,768 bytes**. Sampled process RSS peaked at **4,603,904 bytes** during the first quarter and **4,620,288 bytes** during the remaining three quarters. A final explicit collection returned mapped payload to **zero**. RSS and reserved payload measure different things. [Churn test and bounds](tools/churn.zig)

## Reproduce

```sh
zig build bench -Doptimize=ReleaseFast -- gc 100000
zig build bench -Doptimize=ReleaseFast -- gc-bg 100000
zig build bench -Doptimize=ReleaseFast -- manual 100000
go build -o /tmp/ziggc-go-bench tools/bench.go
GOMAXPROCS=4 GOGC=100 /tmp/ziggc-go-bench 100000
zig build stress -Doptimize=ReleaseSafe
```

In this single-mutator workload the worker added lock contention and reduced throughput. Manual destruction knows exactly when a pair expires. Both tracing runtimes must discover reachability, and ziggc also pays for explicit handles and instrumented critical sections. These measurements characterize this allocation/lifetime pattern. The four-mutator test exercises correctness under contention. [Zig harness](tools/bench.zig) · [Go harness](tools/bench.go) · [Concurrency tests](src/tests.zig)
