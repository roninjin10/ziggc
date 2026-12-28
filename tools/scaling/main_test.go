package main

import "testing"

func TestParseCounts(t *testing.T) {
	for _, args := range [][]string{
		nil, {"1"}, {"1", "2", "3"}, {"bad", "1"}, {"1", "bad"},
		{"0", "1"}, {"1", "0"}, {"-1", "3"}, {"3", "-1"},
	} {
		if _, _, err := parseCounts(args); err == nil {
			t.Errorf("accepted invalid arguments %q", args)
		}
	}
	threads, pairs, err := parseCounts([]string{"4", "100000"})
	if err != nil || threads != 4 || pairs != 100000 {
		t.Fatalf("got %d mutators and %d pairs, error %v", threads, pairs, err)
	}
}

func TestWideCounts(t *testing.T) {
	if got := checksum(100_000); got != 4_999_950_000 {
		t.Fatalf("default checksum = %d", got)
	}
	if got := checksum(5_000_000_001); got != 12_500_000_002_500_000_000 {
		t.Fatalf("wide checksum = %d", got)
	}
	// The numerator is 2e19, outside the uint64 range.
	rate, err := objectsPerSecond(10, 1_000_000_000, 400_000_000_000)
	if err != nil || rate != 50_000_000 {
		t.Fatalf("rate = %d, err = %v", rate, err)
	}
	if _, err := objectsPerSecond(10, 1_000_000_000, 1); err == nil {
		t.Fatal("accepted a rate above uint64")
	}
	if _, err := objectsPerSecond(1, 1, 0); err == nil {
		t.Fatal("accepted an empty timing interval")
	}
}
