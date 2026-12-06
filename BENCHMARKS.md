# Linux benchmark results

A four-vCPU Cloudflare Sandbox ran three fresh processes per cell. The table shows median throughput in **millions of initialized objects per second**. Zig 0.15.2 used ReleaseFast and libc. Go used GOMAXPROCS=4 and GOGC=100. [Raw observations](benchmarks/linux-amd64.txt) include the CPU, Go version, checksums and all trials.

Each mutator builds 100,000 pairs of 64-byte nodes and retains a rolling window of 512 parents. A parent owns its child. The drivers verify the sum of all child IDs. The scaling interval includes startup, joins and final collection. Total work and live data grow with the thread count. Both GC modes include allocation assists. The worker mode adds a background thread.

| Mutators | Assists 1bcba64 | Assists 64376ed | Worker 1bcba64 | Worker 64376ed | Manual Zig before | Manual Zig after | Go |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 4.83 | 23.22 | 2.68 | 23.07 | 49.85 | 42.91 | 15.01 |
| 2 | 1.83 | 16.46 | 1.60 | 12.54 | 50.04 | 117.88 | 25.95 |
| 4 | 1.15 | 17.03 | 1.21 | 16.30 | 90.64 | 182.19 | 24.78 |

The comparison uses each revision's defaults and scale driver. The new driver accumulates checksums locally and separates worker contexts to avoid false sharing. This also affects the manual control. The new heap budgets 512 KiB per registered mutator, up from a shared 256 KiB floor. It batches leases, reuses small mappings and takes a bitmap snapshot at cycle start. These changes trade memory and longer individual assists for less frequent synchronization. The results combine those effects. Short, shared-host runs can vary substantially.

## Instrumented single mutator

The instrumented driver also times each child allocation and samples heap statistics every 256 pairs. Each row uses the median-throughput trial for that configuration, including its latency samples and process high-water RSS. Latencies are nearest-rank nanoseconds.

| Mode | M objects/s | Child p50 | p95 | p99 | Max | RSS KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| gc 1bcba64 | 3.84 | 40 | 231 | 5,090 | 269,720 | 2900 |
| gc 64376ed | 12.47 | 40 | 60 | 160 | 129,351 | 3528 |
| gc-bg 1bcba64 | 2.19 | 170 | 360 | 6,780 | 443,020 | 3188 |
| gc-bg 64376ed | 11.96 | 40 | 60 | 180 | 74,910 | 3544 |
| Manual Zig | 25.10 | 30 | 31 | 40 | 36,840 | 2328 |
| Go | 8.96 | 50 | 80 | 210 | 252,050 | 7644 |

### Collector exclusion in nanoseconds

ziggc times work inside one collector slice with the heap mutex held. This excludes queueing, callbacks and ordinary initialization. Other threads can continue native computation. Go reports accumulated stop-the-world time per completed cycle, a different interval.

| Mode | Samples | p50 | p95 | p99 | Max |
| --- | ---: | ---: | ---: | ---: | ---: |
| gc 1bcba64 | 14340 | 120 | 230 | 39,410 | 269,420 |
| gc 64376ed | 125 | 5,270 | 58,910 | 84,100 | 128,981 |
| gc-bg 1bcba64 | 13681 | 200 | 2,180 | 54,360 | 137,840 |
| gc-bg 64376ed | 202 | 5,040 | 44,300 | 95,011 | 130,860 |
| Go | 5 | 74,610 | 176,511 | 176,511 | 176,511 |

## Reclamation

The Linux churn driver touches 2 GiB in 16 KiB allocations with GOGC=off and GOMEMLIMIT=4MiB. It checks that later sampled RSS stays within 16 MiB of the warm peak, that occupied and mapped payload stay within three times the soft limit, and that final collection releases every mapping. Values below are bytes except for cycle counts.

| Revision | Warm RSS | Later RSS | Peak occupied | Peak mapped | Automatic cycles | Final mapped |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1bcba64 | 4,599,808 | 4,616,192 | 4,128,768 | 4,128,768 | 520 | 0 |
| 64376ed | 5,152,768 | 5,185,536 | 4,685,824 | 4,685,824 | 521 | 0 |

## Reproduce

Run each Zig revision separately. Repeat each mode three times.

```sh
export GOMAXPROCS=4 GOGC=100
go build -o /tmp/go-bench tools/bench.go
go build -o /tmp/go-scale tools/scaling/main.go
/tmp/go-bench 100000
for mode in gc gc-bg manual; do
    zig build bench -Doptimize=ReleaseFast -- "$mode" 100000
    for n in 1 2 4; do zig build scale -Doptimize=ReleaseFast -- "$mode" "$n" 100000; done
done
for n in 1 2 4; do /tmp/go-scale "$n" 100000; done
zig build stress -Doptimize=ReleaseFast
```
