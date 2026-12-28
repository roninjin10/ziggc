package main

import (
	"fmt"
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
			sum := 0
			for i := 0; i < n; i++ {
				child := &node{i: i}
				p := &node{i: i, child: child}
				if old := ring[i%512]; old != nil {
					sum += old.child.i
				}
				ring[i%512] = p
			}
			for _, p := range ring {
				if p != nil {
					sum += p.child.i
				}
			}
			if sum != n*(n-1)/2 {
				panic("checksum")
			}
		}()
	}
	wg.Wait()
	runtime.GC()
	ns := time.Since(start).Nanoseconds()
	fmt.Printf("mode=go mutators=%d pairs_per_thread=%d elapsed_ns=%d objects_per_s=%d\n", threads, n, ns, int64(n*threads)*2e9/ns)
}
