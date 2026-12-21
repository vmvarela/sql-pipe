#!/usr/bin/env bash
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(cd -- "$script_dir/../.." && pwd)
tool="$script_dir/poll.sh"
fixture="$script_dir/fixtures/earthquakes.json"

if [[ -n ${SQL_PIPE:-} ]]; then
  sql_pipe=$SQL_PIPE
elif command -v sql-pipe >/dev/null 2>&1; then
  sql_pipe=$(command -v sql-pipe)
elif [[ -x "$repo_root/zig-out/bin/sql-pipe" ]]; then
  sql_pipe="$repo_root/zig-out/bin/sql-pipe"
else
  printf 'FAIL: sql-pipe binary not found (set SQL_PIPE or build zig-out/bin/sql-pipe)\n' >&2
  exit 1
fi
export SQL_PIPE="$sql_pipe"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

failures=0
pass() { printf 'PASS: %s\n' "$1"; }
fail() {
  printf 'FAIL: %s\n' "$1"
  failures=$((failures + 1))
}

out="$tmp/index.html"
err=$(bash "$tool" --once --fixture "$fixture" --output "$out" 2>&1 >/dev/null)
rc=$?
if (( rc == 0 )) && [[ -f $out ]] \
  && grep -q 'Testville' "$out" \
  && grep -q 'Faketown' "$out" \
  && ! grep -q 'Sampleburg' "$out" \
  && grep -q '<table class="quakes">' "$out"; then
  pass "--once --fixture writes filtered HTML table"
else
  fail "--once --fixture writes filtered HTML table (status=$rc, err=$err)"
fi

out_all="$tmp/all.html"
err=$(bash "$tool" --once --fixture "$fixture" --min-mag 1 --output "$out_all" 2>&1 >/dev/null)
rc=$?
if (( rc == 0 )) \
  && grep -q 'Testville' "$out_all" \
  && grep -q 'Faketown' "$out_all" \
  && grep -q 'Sampleburg' "$out_all"; then
  pass "--min-mag 1 includes all fixture rows"
else
  fail "--min-mag 1 includes all fixture rows (status=$rc, err=$err)"
fi

out_bad="$tmp/bad.html"
err=$(bash "$tool" --once --fixture "$fixture" --min-mag abc --output "$out_bad" 2>&1 >/dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *"--min-mag must be numeric"* ]] && [[ ! -e $out_bad ]]; then
  pass "invalid --min-mag is rejected"
else
  fail "invalid --min-mag is rejected (status=$rc, err=$err)"
fi

help=$(bash "$tool" --help 2>&1)
rc=$?
if (( rc == 0 )) && [[ $help == *'--interval'* ]]; then
  pass "--help prints usage and exits 0"
else
  fail "--help prints usage and exits 0 (status=$rc)"
fi

err=$(SQL_PIPE="$tmp/missing-sql-pipe" bash "$tool" --once --fixture "$fixture" --output "$tmp/missing.html" 2>&1 >/dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *"$tmp/missing-sql-pipe"* ]] && [[ ! -e "$tmp/missing.html" ]]; then
  pass "missing sql-pipe binary names it"
else
  fail "missing sql-pipe binary names it (status=$rc, err=$err)"
fi

if (( failures > 0 )); then
  printf '%d check(s) failed.\n' "$failures" >&2
  exit 1
fi
printf 'All checks passed.\n'
