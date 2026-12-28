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
