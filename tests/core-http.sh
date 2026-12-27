#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

server=$1
consumer=$2
dir=$(mktemp -d)
"$server" "$dir/port" & pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -rf "$dir"' EXIT
for _ in $(seq 1 100); do [ -s "$dir/port" ] && break; sleep 0.05; done
[ -s "$dir/port" ]
base="http://127.0.0.1:$(cat "$dir/port")"
query='SELECT name FROM t WHERE CAST(age AS INT) > 5'
expected=$(./zig-out/bin/sql-pipe --no-stdin --url "t=$base/json" "$query")
[ "$expected" = Ada ]
[ "$("$consumer" "$base/json")" = "$expected" ]

for path in bad-json missing; do
    if "$consumer" "$base/$path" >"$dir/out" 2>"$dir/err"; then exit 1; fi
    [ ! -s "$dir/out" ]
    if [ "$path" = bad-json ]; then
        grep -q 'InvalidJson' "$dir/err"
    else
        grep -q 'UrlFetchFailed' "$dir/err"
    fi
done
echo "Reusable core HTTP checks passed"
