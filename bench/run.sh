#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
zig build -Doptimize=ReleaseSmall
zig build-exe bench/run.zig -OReleaseSmall -femit-bin=.zig-cache/bench
elu=zig-out/bin/elu
TIMEFORMAT='%3R s'
while read -r name expected; do
    printf '%-16s %s\n' "$name" "$expected"
    for runner in elu lua zig; do
        case $runner in
            elu) cmd=("$elu" run "bench/$name.elu");;
            lua) cmd=(lua bench/run.lua "$name");;
            zig) cmd=(.zig-cache/bench "$name");;
        esac
        printf '  %-4s ' "$runner" >&2
        time result=$("${cmd[@]}")
        if [[ $result != "$expected" ]]; then
            echo "$name: $runner returned $result" >&2
            exit 1
        fi
    done
done <<'CHECKSUMS'
byte_writes 8355840
calls 5001650000
f64_loop 2499975000
levenshtein 26
matrix 60353
sha256 4698
sort 5585180
sum_checked 4999950000
CHECKSUMS
time "$elu" run bench/yield_turn.elu | awk '$1 != NR-1 {exit 1} END {if(NR!=1001) exit 1; print "yield_turn       " $1}'
