// Same 512-pair rolling window and allocation latency interval as bench.zig.
package main

import (
	"fmt"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"
	"unsafe"
)

type node struct {
	id      int
	child   *node
	padding [48]byte
}

func distribution(name string, v []uint64) {
	if len(v) == 0 {
		return
	}
	sort.Slice(v, func(i, j int) bool { return v[i] < v[j] })
	pick := func(p int) uint64 { return v[(p*len(v)-1)/100] }
	fmt.Printf("%s_ns count=%d p50=%d p95=%d p99=%d max=%d\n", name, len(v), pick(50), pick(95), pick(99), v[len(v)-1])
}

func main() {
	n := 100000
	if len(os.Args) > 1 {
		var err error
		n, err = strconv.Atoi(os.Args[1])
		if err != nil || n < 1 || n > 1000000 {
			panic("invalid count")
		}
	}
	v := make([]uint64, n)
	var ring [512]*node
	var check int
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	start := time.Now()
	for i := 0; i < n; i++ {
		t := time.Now()
		child := &node{id: i}
		v[i] = uint64(time.Since(t))
		parent := &node{id: i, child: child}
		if old := ring[i%len(ring)]; old != nil {
			check += old.child.id
		}
		ring[i%len(ring)] = parent
	}
	for i, p := range ring {
		if p != nil {
			check += p.child.id
		}
		ring[i] = nil
	}
	runtime.GC()
	elapsed := uint64(time.Since(start))
	runtime.ReadMemStats(&after)
	if check != n*(n-1)/2 {
		panic("checksum")
	}
	data, err := os.ReadFile("/proc/self/status")
	if err != nil {
		panic(err)
	}
	var rss string
	for _, s := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(s, "VmHWM:") {
			rss = strings.Fields(s)[1]
		}
	}
	fmt.Printf("mode=go transactions=%d node_bytes=%d elapsed_ns=%d objects_per_s=%d checksum=%d process_hwm_kib=%s go_version=%s\n", n, unsafe.Sizeof(node{}), elapsed, uint64(n)*2e9/elapsed, check, rss, runtime.Version())
	distribution("child_alloc", v)
	var pauses []uint64
	for i := before.NumGC; i < after.NumGC; i++ {
		if after.NumGC-i <= 256 {
			pauses = append(pauses, after.PauseNs[i%256])
		}
	}
	distribution("go_total_pause_per_cycle", pauses)
}
