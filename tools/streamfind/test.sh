#!/usr/bin/env bash
set -uo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(cd -- "$script_dir/../.." && pwd)
tool="$script_dir/streamfind.sh"
fixtures="$script_dir/fixtures"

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
  out=$(bash "$tool" "$@" </dev/null 2>/dev/null)
  rc=$?
}

# Runs the tool with a TTY stdout so human output mode is selected.
run_tty() {
  if command -v python3 >/dev/null 2>&1; then
    out=$(python3 - "$tool" "$@" <<'PY'
import os, pty, subprocess, sys
master, slave = pty.openpty()
p = subprocess.Popen(["bash"] + sys.argv[1:], stdin=subprocess.DEVNULL,
                     stdout=slave, stderr=subprocess.DEVNULL, close_fds=True)
os.close(slave)
chunks = []
while True:
    try:
        data = os.read(master, 4096)
    except OSError:
        break
    if not data:
        break
    chunks.append(data)
os.close(master)
rc = p.wait()
sys.stdout.buffer.write(b"".join(chunks).replace(b"\r\n", b"\n"))
sys.exit(rc)
PY
)
    rc=$?
  else
    out=$(script -q /dev/null bash "$tool" "$@" </dev/null 2>/dev/null)
    rc=$?
    out=${out//$'\r'/}
  fi
}

out=$(env -u TMDB_API_KEY bash "$tool" --help </dev/null 2>/dev/null)
rc=$?
if (( rc == 0 )) && [[ $out == *'--all'* ]] && [[ $out == *'--fixture-dir'* ]] && [[ $out == *'--json'* ]]; then
  pass "--help prints usage and exits 0"
else
  fail "--help prints usage and exits 0 (status=$rc)"
fi

run_tty --fixture "Dune: Part Two"
expected=$'Dune: Part Two (2024) — ES · movie\nStream: Netflix\nRent: Prime Video, Apple TV\nBuy: Apple TV\nDetails: https://www.themoviedb.org/movie/693134/watch?region=ES'
if (( rc == 0 )) && [[ $out == "$expected" ]]; then
  pass "fixture human output groups offers in priority order"
else
  fail "fixture human output groups offers in priority order (status=$rc, out='$out')"
fi

run --fixture "Dune: Part Two"
expected=$'693134,movie,Dune: Part Two,2024,ES,flatrate,8,Netflix\n693134,movie,Dune: Part Two,2024,ES,rent,10,Prime Video\n693134,movie,Dune: Part Two,2024,ES,rent,2,Apple TV\n693134,movie,Dune: Part Two,2024,ES,buy,2,Apple TV'
if (( rc == 0 )) && [[ $out == "$expected" ]]; then
  pass "fixture non-TTY default is headerless CSV"
else
  fail "fixture non-TTY default is headerless CSV (status=$rc)"
fi

out=$(bash "$tool" --fixture "Dune: Part Two" --json </dev/null 2>/dev/null)
rc=$?
if command -v python3 >/dev/null 2>&1; then
  if (( rc == 0 )) && printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d)==4; assert d[0]["tmdb_id"]==693134; assert d[0]["year"]==2024; assert d[0]["offer_type"]=="flatrate"; assert d[0]["provider_id"]==8; assert d[0]["provider_name"]=="Netflix"'; then
    pass "--json parses and shapes rows"
  else
    fail "--json parses and shapes rows (status=$rc)"
  fi
else
  if (( rc == 0 )) && [[ $out == \[* && $out == *'"offer_type":"flatrate"'* && $out == *'"provider_name":"Netflix"'* ]]; then
    pass "--json parses and shapes rows"
  else
    fail "--json parses and shapes rows (status=$rc)"
  fi
fi

run_tty --fixture-dir "$fixtures/empty-search" Dune
if (( rc == 0 )) && [[ $out == 'No matches for "Dune".' ]]; then
  pass "empty search human message"
else
  fail "empty search human message (status=$rc, out='$out')"
fi

run --fixture-dir "$fixtures/empty-search" --json Dune
if (( rc == 0 )) && [[ $out == '[]' ]]; then
  pass "empty search --json emits []"
else
  fail "empty search --json emits [] (status=$rc)"
fi

run_tty --fixture-dir "$fixtures/no-offers" "Dune: Part Two"
expected=$'Dune: Part Two (2024) — ES · movie\nNo offers in ES.\nDetails: https://www.themoviedb.org/movie/693134/watch?region=ES'
if (( rc == 0 )) && [[ $out == "$expected" ]]; then
  pass "no-offers human message"
else
  fail "no-offers human message (status=$rc, out='$out')"
fi

run_tty --fixture --all Dune
expected=$'Dune: Part Two (2024) — ES · movie\nStream: Netflix\nRent: Prime Video, Apple TV\nBuy: Apple TV\nDetails: https://www.themoviedb.org/movie/693134/watch?region=ES\n\nDune (1984) — ES · movie\nNo offers in ES.\nDetails: https://www.themoviedb.org/movie/514/watch?region=ES'
if (( rc == 0 )) && [[ $out == "$expected" ]]; then
  pass "--all prints blocks rank order with no-offers line"
else
  fail "--all prints blocks rank order with no-offers line (status=$rc, out='$out')"
fi

# --fixture-dir reads DIR/details.json (root object); providers fall back to
# the default fixtures/providers.json because 999999 has no per-id override.
run_tty --fixture-dir "$fixtures" --id 999999
if (( rc == 0 )) && [[ $out == *'Fixture Movie (2024)'* ]] && [[ $out == *'Stream: Netflix'* ]]; then
  pass "--id fixture human output"
else
  fail "--id fixture human output (status=$rc, out='$out')"
fi

err=$(bash "$tool" --fixture --id 999999 Dune 2>&1 >/dev/null </dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'--id cannot be combined with a search query'* ]]; then
  pass "--id with query rejected"
else
  fail "--id with query rejected (status=$rc, err='$err')"
fi

err=$(bash "$tool" --fixture --id abc 2>&1 >/dev/null </dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'--id'* ]]; then
  pass "non-numeric --id rejected"
else
  fail "non-numeric --id rejected (status=$rc, err='$err')"
fi

out=$(bash "$tool" --fixture --id 999999 --json </dev/null 2>/dev/null)
rc=$?
if command -v python3 >/dev/null 2>&1; then
  if (( rc == 0 )) && printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d)==4; assert all(r["tmdb_id"]==999999 for r in d); assert d[0]["title"]=="Fixture Movie"; assert d[0]["year"]==2024'; then
    pass "--id --json emits rows with requested tmdb_id"
  else
    fail "--id --json emits rows with requested tmdb_id (status=$rc, out='$out')"
  fi
else
  if (( rc == 0 )) && [[ $out == *'"tmdb_id":999999'* && $out == *'"title":"Fixture Movie"'* ]]; then
    pass "--id --json emits rows with requested tmdb_id"
  else
    fail "--id --json emits rows with requested tmdb_id (status=$rc, out='$out')"
  fi
fi

err=$(bash "$tool" --fixture --country E1 Dune 2>&1 >/dev/null </dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'--country'* ]]; then
  pass "invalid --country rejected"
else
  fail "invalid --country rejected (status=$rc)"
fi

err=$(bash "$tool" --fixture --media book Dune 2>&1 >/dev/null </dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'--media'* ]]; then
  pass "invalid --media rejected"
else
  fail "invalid --media rejected (status=$rc)"
fi

err=$(bash "$tool" --fixture --limit 0 Dune 2>&1 >/dev/null </dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'--limit'* ]]; then
  pass "invalid --limit rejected"
else
  fail "invalid --limit rejected (status=$rc)"
fi

err=$(bash "$tool" --fixture 2>&1 >/dev/null </dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'missing title query'* ]]; then
  pass "missing query error"
else
  fail "missing query error (status=$rc)"
fi

err=$(env -u TMDB_API_KEY bash "$tool" Dune 2>&1 >/dev/null </dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'TMDB_API_KEY is not set'* ]] && [[ $err == *'themoviedb.org/settings/api'* ]]; then
  pass "missing TMDB_API_KEY names variable and free-key URL"
else
  fail "missing TMDB_API_KEY names variable and free-key URL (status=$rc)"
fi

fake_bin=$(mktemp -d)
trap 'rm -rf "$fake_bin"' EXIT
{
  printf '#!/bin/sh\n'
  printf 'printf "%%s\\n" "$@" >> "%s/args.txt"\n' "$fake_bin"
  printf 'case "$*" in\n'
  printf '  *"/search/movie"*) printf "693134\\tDune: Part Two\\t2024\\n" ;;\n'
  printf '  *) printf "8\\tNetflix\\n" ;;\n'
  printf 'esac\n'
} > "$fake_bin/sql-pipe"
chmod +x "$fake_bin/sql-pipe"
out=$(env -u TMDB_API_KEY SQL_PIPE="$fake_bin/sql-pipe" TMDB_API_KEY='sentinel-key-value' bash "$tool" "Dune: Part Two" </dev/null 2>/dev/null)
rc=$?
if (( rc == 0 )) \
  && grep -Eq '^s=https://api\.themoviedb\.org/3/search/movie\?query=Dune%3A%20Part%20Two$' "$fake_bin/args.txt" \
  && grep -q '^Authorization: Bearer sentinel-key-value$' "$fake_bin/args.txt" \
  && grep -Eq '^providers=https://api\.themoviedb\.org/3/movie/693134/watch/providers\?watch_region=ES$' "$fake_bin/args.txt" \
  && grep -q '^results\.ES\.flatrate$' "$fake_bin/args.txt"; then
  pass "live mode URL query encoding, auth header and json-path plumbing"
else
  fail "live mode URL query encoding, auth header and json-path plumbing (status=$rc)"
fi

fake_auth=$(mktemp -d)
trap 'rm -rf "$fake_bin" "$fake_auth"' EXIT
{
  printf '#!/bin/sh\n'
  printf 'printf "error: failed to fetch URL: test (HTTP 401)\\n" >&2\n'
  printf 'exit 1\n'
} > "$fake_auth/sql-pipe"
chmod +x "$fake_auth/sql-pipe"
err=$(env -u TMDB_API_KEY SQL_PIPE="$fake_auth/sql-pipe" TMDB_API_KEY='sentinel-key-value' bash "$tool" Dune </dev/null 2>&1 >/dev/null)
rc=$?
if (( rc != 0 )) && [[ $err == *'rejected'* ]] && [[ $err == *'themoviedb.org/settings/api'* ]] && [[ $err != *'sentinel-key-value'* ]]; then
  pass "HTTP 401 hint without leaking key"
else
  fail "HTTP 401 hint without leaking key (status=$rc)"
fi

if (( failures > 0 )); then
  printf '%d check(s) failed.\n' "$failures" >&2
  exit 1
fi
printf 'All checks passed.\n'
