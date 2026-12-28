package main

import (
	"fmt"
	"math/bits"
	"os"
	"runtime"
	"strconv"
	"sync"
	"time"
)

type node struct {
	i     int
	child *node
	pad   [48]byte
}

func parseCounts(args []string) (int, int, error) {
	if len(args) != 2 {
		return 0, 0, fmt.Errorf("usage: go-scale <mutators> <pairs-per-thread>")
	}
	threads, err := strconv.Atoi(args[0])
	if err != nil || threads < 1 {
		return 0, 0, fmt.Errorf("mutators must be a positive integer")
	}
	pairs, err := strconv.Atoi(args[1])
	if err != nil || pairs < 1 {
		return 0, 0, fmt.Errorf("pairs per thread must be a positive integer")
	}
	return threads, pairs, nil
}

// Divide the even factor first. The rolling checksum and this reference
// must agree modulo 2^64, including on platforms with 32-bit int.
func checksum(pairs uint64) uint64 {
	if pairs%2 == 0 {
		return (pairs / 2) * (pairs - 1)
	}
	return pairs * ((pairs - 1) / 2)
}

// The factor of 2e9 converts pairs/ns to objects/s. Its product overflows
// int64 above 4.61 billion pairs even for modest final rates.
func objectsPerSecond(threads, pairs int, ns int64) (uint64, error) {
	carry, total := bits.Mul64(uint64(threads), uint64(pairs))
	hi, lo := bits.Mul64(total, 2_000_000_000)
	if ns <= 0 || carry != 0 || hi >= uint64(ns) {
		return 0, fmt.Errorf("invalid elapsed time or unrepresentable object rate")
	}
	rate, _ := bits.Div64(hi, lo, uint64(ns))
	return rate, nil
}

func main() {
	threads, n, err := parseCounts(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	var wg sync.WaitGroup
	start := time.Now()
	for j := 0; j < threads; j++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var ring [512]*node
			var sum uint64
			for i := 0; i < n; i++ {
				child := &node{i: i}
				p := &node{i: i, child: child}
				if old := ring[i%512]; old != nil {
					sum += uint64(old.child.i)
				}
				ring[i%512] = p
			}
			for _, p := range ring {
				if p != nil {
					sum += uint64(p.child.i)
				}
			}
			if sum != checksum(uint64(n)) {
				panic("checksum")
			}
		}()
	}
	wg.Wait()
	runtime.GC()
	ns := time.Since(start).Nanoseconds()
	rate, err := objectsPerSecond(threads, n, ns)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Printf("mode=go mutators=%d pairs_per_thread=%d elapsed_ns=%d objects_per_s=%d\n", threads, n, ns, rate)
}
