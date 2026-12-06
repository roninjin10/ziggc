#!/usr/bin/env bash
set -euo pipefail
zgc="${1:-zig-out/bin/zgc}"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
# Exercise the identity transform with real stock Zig, including build scripts.
stdlib="$(zig env | sed -n 's/.*[.]std_dir = "\([^"]*\)".*/\1/p')"
test -d "$stdlib"
find "$stdlib" -type f -name '*.zig' -print0 | while IFS= read -r -d '' f; do
    "$zgc" "$f" "$scratch/stock.zig"
    cmp "$f" "$scratch/stock.zig"
done
for f in src/*.zig build.zig examples/*.zig examples/managed/*.zig tools/*.zig; do
    "$zgc" "$f" "$scratch/stock.zig"
    cmp "$f" "$scratch/stock.zig"
done
"$zgc" --pretty examples/managed/graphs.zgc "$scratch/pretty.zig"
zig fmt --check "$scratch/pretty.zig"
cat > "$scratch/invalid.zgc" <<'ZGC'
const text = "gc fn";
gc fn bad() void {
    const value = ;
}
ZGC
if "$zgc" "$scratch/invalid.zgc" "$scratch/out.zig" 2>"$scratch/error"; then exit 1; fi
grep -F 'invalid.zgc:3:' "$scratch/error"
cat > "$scratch/line.zgc" <<'ZGC'
const gc = @import("ziggc");
pub gc fn wrong() !void {
    const p = try gc.new(u32, 7);
    p.* = "invalid";
}
test { try wrong(); }
ZGC
"$zgc" "$scratch/line.zgc" "$scratch/line.zgc.zig"
if zig test --dep ziggc "-Mroot=$scratch/line.zgc.zig" -Mziggc=src/root.zig -fno-emit-bin 2>"$scratch/error"; then exit 1; fi
grep -F 'line.zgc.zig:4:' "$scratch/error"
