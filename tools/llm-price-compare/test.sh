#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
if [[ -z ${SQL_PIPE:-} ]] && ! command -v sql-pipe >/dev/null && [[ -x ../../zig-out/bin/sql-pipe ]]; then
  export SQL_PIPE=../../zig-out/bin/sql-pipe
fi

run() {
  ./llm-price-compare --fixture fixture.json --input 50M --output 10M "$@"
}

# Read back the JSON through sql-pipe to check numeric values and row order.
expect() {
  local expected=$1 actual
  shift
  actual=$(run --json "$@" | "${SQL_PIPE:-sql-pipe}" -I json \
    "SELECT model, printf('%g', monthly_usd) FROM t")
  if [[ $actual != "$expected" ]]; then
    printf 'FAIL: %s\nexpected %s\ngot %s\n' "$*" "$expected" "$actual" >&2
    exit 1
  fi
  printf 'PASS: %s\n' "${*:-prices, ordering and exclusions}"
}

expect $'atlas-labs/free,0\natlas/mini,4.5\natlas/vision,9\nnova/chat,9'
expect $'atlas/mini,4.5\natlas/vision,9' --provider ATLAS
expect $'atlas/vision,9\nnova/chat,9' --provider atlas,nova --context 128K
expect 'nova/chat,9' --context 1M
expect 'atlas/vision,9' --tools --vision
expect 'atlas-labs/free,0' --budget 0
expect 'atlas/mini,4.5' --provider atlas --budget 4.50
expect 'atlas/mini,4.5' --provider atlas --limit 1
expect 'atlas/mini,0.2' --input 0 --output 1000k --provider atlas --limit 1

[[ $(run --json --provider atlas --budget 4.4999999) == '[]' ]]
[[ $(run --fixture - --vision < fixture.json) == *'input_usd_per_m'* ]]
[[ $(./llm-price-compare --help) == *'--provider'* ]]
printf 'PASS: empty results, stdin, Markdown and help\n'

reject() {
  if run "$@" >/dev/null 2>&1; then
    printf 'FAIL: accepted %s\n' "$*" >&2
    exit 1
  fi
}
reject --budget -1
reject --input 1.5M
reject --output 1e5
reject --context -500
reject --provider atlas,,nova
reject --limit 0
reject --fixture missing-catalog.json
reject --provider
reject --unknown
printf 'PASS: invalid arguments\n'
