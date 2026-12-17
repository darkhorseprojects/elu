#!/bin/sh
set -eu
elu=${1:-zig-out/bin/elu}
mkdir -p .zig-cache
d=$(mktemp -d .zig-cache/packages.XXXXXX)
trap 'rm -rf "$d"' EXIT
printf ':name "example"\n:entry "app.elu"\n' > "$d/pkg.elu"
printf '[import numbers]\n:main [fn [] [answer]]\n' > "$d/app.elu"
printf ':main [fn [] 9]\n:answer [fn [] 42]\n' > "$d/numbers.elu"
test "$("$elu" pkg "$d/pkg.elu")" = 42
printf '[let answer [fn [] 42]]\n' > "$d/numbers.elu"
if "$elu" check "$d/app.elu" 2>/dev/null; then exit 1; fi
printf ':main   [fn  [] [let s "a;b"] 42 ]\n' > "$d/input.elu"
"$elu" fmt "$d/input.elu" > "$d/output.elu"
test "$(cat "$d/output.elu")" = ':main [fn [] [let s "a;b"] 42]'
"$elu" fmt "$d/output.elu" | cmp - "$d/output.elu"
printf ':entry "../app.elu"\n' > "$d/pkg.elu"
printf '[import std.test]\n:bad [test.Test "not for run" [fn [] [unknown]]] :main [fn [] 42]\n' > "$d/only.elu"
test "$("$elu" run "$d/only.elu")" = 42
if "$elu" test "$d/only.elu" 2>/dev/null; then exit 1; fi
printf '[import std.test]\n:a [test.Test "failing" [fn [] [assert false] 0]]\n:b [test.Test "fresh" [fn [] 0]]\n' > "$d/check.elu"
"$elu" check "$d/check.elu"
if "$elu" run "$d/check.elu" 2>/dev/null; then exit 1; fi
if "$elu" test "$d/check.elu" 2>"$d/log"; then exit 1; fi
grep -q 'FAIL .*failing' "$d/log"
grep -q 'PASS .*fresh' "$d/log"
printf ':main [fn [] 1] :main [fn [] 2]\n' > "$d/check.elu"
if "$elu" check "$d/check.elu" 2>/dev/null; then exit 1; fi
if "$elu" pkg "$d/pkg.elu" 2>/dev/null; then exit 1; fi
