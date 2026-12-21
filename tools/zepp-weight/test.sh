#!/usr/bin/env bash
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(cd -- "$script_dir/../.." && pwd)
tool="$script_dir/zepp-weight.sh"
fixture="$script_dir/fixture.json"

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

failures=0
pass() { printf 'PASS: %s\n' "$1"; }
fail() {
  printf 'FAIL: %s\n' "$1"
  failures=$((failures + 1))
}

run() {
  out=$(bash "$tool" "$@" 2>/dev/null)
  rc=$?
}

run --fixture "$fixture"
expected=$'2024-01-03 00:00:00,69.8,21.9,14.8,41.8,58.6,2.9,5,1680,29\n2024-01-02 00:00:00,70.1,22,15,41.5,58.3,2.85,5.5,1665,30\n2024-01-01 00:00:00,70.5,22.1,15.2,41.3,58.1,2.8,6,1650,30'
first_line=${out%%$'\n'*}
if (( rc == 0 )) && [[ $first_line == 2024-01-03* ]] && [[ $(printf '%s\n' "$out" | wc -l) -eq 3 ]]; then
  pass "newest-first order"
else
  fail "newest-first order (status=$rc, first='$first_line')"
fi
if (( rc == 0 )) && [[ $out == "$expected" ]]; then
  pass "summary field mapping via json_extract"
else
  fail "summary field mapping via json_extract"
fi

run --fixture "$fixture" --from 2024-01-02 --to 2024-01-02
if (( rc == 0 )) && [[ $out == '2024-01-02 00:00:00,70.1,22,15,41.5,58.3,2.85,5.5,1665,30' ]]; then
  pass "--from/--to inclusive date filter"
else
  fail "--from/--to inclusive date filter (status=$rc)"
fi

run --fixture "$fixture" --limit 1
if (( rc == 0 )) && [[ $out == '2024-01-03 00:00:00,69.8,21.9,14.8,41.8,58.6,2.9,5,1680,29' ]]; then
  pass "--limit 1 returns newest row"
else
  fail "--limit 1 returns newest row (status=$rc)"
fi

out=$(bash "$tool" --fixture "$fixture" --json 2>/dev/null)
rc=$?
if command -v python3 >/dev/null 2>&1; then
  if (( rc == 0 )) && printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d)==3; assert d[0]["measured_at_utc"]=="2024-01-03 00:00:00"; assert d[0]["weight"]==69.8; assert d[0]["body_fat_pct"]==14.8'; then
    pass "--json parses and maps fields"
  else
    fail "--json parses and maps fields (status=$rc)"
  fi
else
  if (( rc == 0 )) && [[ $out == \[* && $out == *'"weight":69.8'* && $out == *'"body_fat_pct":14.8'* ]]; then
    pass "--json parses and maps fields"
  else
    fail "--json parses and maps fields (status=$rc)"
  fi
fi

run --fixture "$fixture" --from 2030-01-01
if (( rc == 0 )) && [[ $out == *"No body measurements found"* ]]; then
  pass "empty range prints explicit message"
else
  fail "empty range prints explicit message (status=$rc)"
fi

run --fixture "$fixture" --from 2030-01-01 --json
if (( rc == 0 )) && [[ $out == "[]" ]]; then
  pass "empty range --json emits []"
else
  fail "empty range --json emits [] (status=$rc)"
fi

err=$(env -u ZEPP_TOKEN -u ZEPP_APP_TOKEN -u ZEPP_USER_ID bash "$tool" 2>&1 >/dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *"ZEPP_TOKEN"* ]]; then
  pass "missing ZEPP_TOKEN names the variable"
else
  fail "missing ZEPP_TOKEN names the variable (status=$rc)"
fi

err=$(env -u ZEPP_USER_ID -u ZEPP_APP_TOKEN ZEPP_TOKEN='sentinel-token-value' bash "$tool" 2>&1 >/dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *"ZEPP_USER_ID"* ]] && [[ $err != *'sentinel-token-value'* ]]; then
  pass "missing ZEPP_USER_ID error does not leak token value"
else
  fail "missing ZEPP_USER_ID error does not leak token value (status=$rc)"
fi

# Live mode offline: fake sql-pipe records args; ZEPP_APP_TOKEN alias is used.
fake_bin=$(mktemp -d)
trap 'rm -rf "$fake_bin"' EXIT
{
  printf '#!/bin/sh\n'
  printf 'printf "%%s\\n" "$@" > "%s/sqlpipe-args.txt"\n' "$fake_bin"
  printf 'printf "%%s\\n" "x"\n'
} > "$fake_bin/sql-pipe"
chmod +x "$fake_bin/sql-pipe"
out=$(env -u ZEPP_TOKEN SQL_PIPE="$fake_bin/sql-pipe" ZEPP_APP_TOKEN='sentinel-token-value' ZEPP_USER_ID='123456789' bash "$tool" 2>/dev/null)
rc=$?
if (( rc == 0 )) \
  && grep -Eq "^t=https://api-mifit\\.zepp\\.com/users/123456789/members/-1/weightRecords\\?limit=200$" "$fake_bin/sqlpipe-args.txt" \
  && grep -q '^apptoken: sentinel-token-value$' "$fake_bin/sqlpipe-args.txt" \
  && grep -q '^appPlatform: web$' "$fake_bin/sqlpipe-args.txt"; then
  pass "live mode via --url + ZEPP_APP_TOKEN alias (headers, url, arg plumbing)"
else
  fail "live mode via --url + ZEPP_APP_TOKEN alias (status=$rc)"
fi

if (( failures > 0 )); then
  printf '%d check(s) failed.\n' "$failures" >&2
  exit 1
fi
printf 'All checks passed.\n'
