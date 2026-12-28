#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

run_case() {
    local name=$1 script status=0
    shift
    script=$(cat)
    if (($#)); then
        bash -c "$script" "$@" </dev/null || status=$?
    else
        bash -c "$script" </dev/null || status=$?
    fi
    if ((status)); then
        printf "FAIL: %s (exit %d)\n" "$name" "$status" >&2
        exit "$status"
    fi
}

http_server=${1:?HTTP server artifact path required}

# Integration test 240a: inspect stats uses the global format for stdin with a JSON file
run_case 'test_inspect_stats_mixed_formats' <<'SQL_PIPE_CASE_TEST_INSPECT_STATS_MIXED_FORMATS'
result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect stats tests/fixtures/products.json 2>/dev/null) || exit 1
echo "$result" | grep -q 'category' && echo "$result" | grep -q '│ a' && echo "$result" | grep -q '│ b'
SQL_PIPE_CASE_TEST_INSPECT_STATS_MIXED_FORMATS

# Integration test 240c: streaming inspect modes still use the file's inferred format
run_case 'test_inspect_columns_file_format' <<'SQL_PIPE_CASE_TEST_INSPECT_COLUMNS_FILE_FORMAT'
result=$(./zig-out/bin/sql-pipe --inspect columns tests/fixtures/products.json 2>/dev/null) || exit 1
echo "$result" | diff - <(printf 'name\nprice\ncategory\nstock\n')
SQL_PIPE_CASE_TEST_INSPECT_COLUMNS_FILE_FORMAT

# Integration test: non-gzip data on stdin is not misdetected as corrupt gzip
run_case 'test_gzip_non_gzip_stdin' <<'SQL_PIPE_CASE_TEST_GZIP_NON_GZIP_STDIN'
msg=$(printf 'hello\n' | ./zig-out/bin/sql-pipe --output-format json 'SELECT 1' 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q 'EXIT:0'
SQL_PIPE_CASE_TEST_GZIP_NON_GZIP_STDIN

# Integration test 1: type inference — numeric comparisons work without CAST
run_case 'test_infer' <<'SQL_PIPE_CASE_TEST_INFER'
printf 'name,age\nAlice,30\nBob,25\nCarol,35' | ./zig-out/bin/sql-pipe 'SELECT name FROM t WHERE age > 27' | diff - <(printf 'Alice\nCarol\n')
SQL_PIPE_CASE_TEST_INFER

# Integration test 2: --no-type-inference preserves legacy TEXT behavior
# With TEXT comparison: "9" > "2" is true, but "10" > "2" is false (string: "1" < "2")
# So only Alice is returned, proving string comparison is used
run_case 'test_no_infer' <<'SQL_PIPE_CASE_TEST_NO_INFER'
printf 'name,val\nAlice,9\nBob,10\n' | ./zig-out/bin/sql-pipe --no-type-inference 'SELECT name FROM t WHERE val > 2 ORDER BY name' | diff - <(printf 'Alice\n')
SQL_PIPE_CASE_TEST_NO_INFER

run_case 'test_http_input' "$http_server" <<'SQL_PIPE_CASE_TEST_HTTP_INPUT'
set -euo pipefail
server="$0"
dir=$(mktemp -d)
port_file="$dir/port"
err_file="$dir/err"
"$server" "$port_file" & server_pid=$!
cleanup() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; rm -rf "$dir"; }
trap cleanup EXIT
for _ in $(seq 1 100); do [ -s "$port_file" ] && break; sleep 0.05; done
[ -s "$port_file" ]
base="http://127.0.0.1:$(cat "$port_file")"
bin=./zig-out/bin/sql-pipe
[ "$("$bin" --url "$base/csv" 'SELECT name FROM url0')" = Ada ]
[ "$("$bin" --url "$base/json" -I json 'SELECT name FROM url0')" = Ada ]
printf 'age,label\n7,Local\n' > "$dir/labels.csv"
printf '%s\n' '{"items":[{"id":1,"label":"Local"}]}' > "$dir/local.json"
cat > "$dir/sources.yaml" <<CATALOG
local.labels:
  location: labels.csv
api.users:
  location: $base/json
  format: json
api.nested_users:
  location: $base/nested
  json_path: data.users
api.orders:
  location: $base/nested
  json_path: orders
local.items:
  location: local.json
  json_path: items
API.USERS:
  location: $base/json
api.bad:
  location: $base/missing
api.private:
  location: $base/headers
  headers_file: private.headers
api.pages:
  location: $base/pages/1
  format: json
  pagination: link
api.pages_fail:
  location: $base/pages-fail/1
  format: json
  pagination: link
api.pages_partial:
  location: $base/pages-partial/1
  format: json
  pagination: link
api.pages_loop:
  location: $base/pages-loop
  format: json
  pagination: link
api.pages_malformed:
  location: $base/pages-malformed
  format: json
  pagination: link
api.pages_cross:
  location: $base/pages-cross
  format: json
  pagination: link
api.pages_empty:
  location: $base/pages-empty/1
  format: json
  pagination: link
api.pages_chain:
  location: $base/pages-chain/0
  format: json
  pagination: link
api.pages_emptybody:
  location: $base/pages-emptybody/1
  format: json
  pagination: link
api.pages_redirect:
  location: $base/pages-redirect/1
  format: json
  pagination: link
api.pages_auth:
  location: $base/pages-auth/1
  format: json
  headers_file: private.headers
  pagination: link
api.pages_ext:
  location: $base/pages-ext/1
  format: json
  pagination: link
api.pages_uppercase:
  location: $base/pages-uppercase/1
  format: json
  pagination: link
ci.runs:
  location: $base/ci/1
  format: json
  json_path: workflow_runs
  pagination: link
CATALOG
printf 'X-Test: one\nX-Other: two\n' > "$dir/private.headers"
[ "$("$bin" --sources "$dir/sources.yaml" @api.private 'SELECT name FROM api_private')" = Ada ]
[ "$("$bin" --sources "$dir/sources.yaml" @local.labels @api.users \
    'SELECT label, name FROM local_labels JOIN api_users USING (age)')" = Local,Ada ]
[ "$("$bin" --sources "$dir/sources.yaml" @api.users "$dir/labels.csv" \
    'SELECT label, name FROM labels JOIN api_users USING (age)')" = Local,Ada ]
"$bin" --sources "$dir/sources.yaml" --inspect schema @api.users | grep -q 'api_users'
[ "$("$bin" --sources "$dir/sources.yaml" @api.nested_users @api.orders @local.items \
    'SELECT name, total, label FROM api_nested_users JOIN api_orders USING (id) JOIN local_items USING (id)')" = Ada,42,Local ]
[ "$("$bin" --sources "$dir/sources.yaml" --inspect columns @local.items)" = $'id\nlabel' ]
# Link pagination (#300): two pages appended to one table, relative next resolved.
[ "$("$bin" --sources "$dir/sources.yaml" @api.pages 'SELECT count(*) FROM api_pages')" = 3 ]
[ "$("$bin" --sources "$dir/sources.yaml" @api.pages 'SELECT max(id) FROM api_pages')" = 3 ]
[ "$("$bin" --sources "$dir/sources.yaml" @api.pages_empty 'SELECT name FROM api_pages_empty')" = Zoe ]
[ "$("$bin" --url "$base/pages/1" -I json 'SELECT count(*) FROM url0')" = 2 ]
# headers_file credentials are sent on every page; absolute-URI extension
# relations are valid but never followed; scheme matching ignores case.
[ "$("$bin" --sources "$dir/sources.yaml" @api.pages_auth 'SELECT count(*) FROM api_pages_auth')" = 2 ]
[ "$("$bin" --sources "$dir/sources.yaml" @api.pages_ext 'SELECT count(*) FROM api_pages_ext')" = 2 ]
[ "$("$bin" --sources "$dir/sources.yaml" @api.pages_uppercase 'SELECT max(id) FROM api_pages_uppercase')" = 3 ]
# Dedupe by run id first (latest observation wins) so a run repeated
# across pages is counted and rated exactly once.
ci_sql="SELECT date(created_at, 'weekday 0', '-6 days') AS week, COUNT(*), SUM(conclusion = 'failure'), ROUND(100.0 * SUM(conclusion = 'failure') / COUNT(*), 1) FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY id ORDER BY updated_at DESC, rowid DESC) AS rn FROM ci_runs) WHERE rn = 1 AND conclusion IN ('success', 'failure') GROUP BY week ORDER BY week"
[ "$("$bin" --sources "$dir/sources.yaml" @ci.runs "$ci_sql")" = $'2026-12-14,17,1,5.9\n2026-12-21,90,7,7.8' ]
ci_sql_url0="SELECT date(created_at, 'weekday 0', '-6 days') AS week, COUNT(*), SUM(conclusion = 'failure'), ROUND(100.0 * SUM(conclusion = 'failure') / COUNT(*), 1) FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY id ORDER BY updated_at DESC, rowid DESC) AS rn FROM url0) WHERE rn = 1 AND conclusion IN ('success', 'failure') GROUP BY week ORDER BY week"
[ "$("$bin" --url "$base/ci/1" --json-path workflow_runs "$ci_sql_url0")" = $'2026-12-14,10,0,0.0\n2026-12-21,90,7,7.8' ]
for spec in '@api.pages_fail HTTP 500' '@api.pages_partial HTTP 206' '@api.pages_loop pagination loop' \
        '@api.pages_malformed malformed Link header' '@api.pages_cross crosses origin' \
        '@api.pages_redirect HTTP 302' \
        '@api.pages_chain exceeds maximum of 100 pages'; do
    ref=${spec%% *}; message=${spec#* }
    status=0
    "$bin" --sources "$dir/sources.yaml" "$ref" 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
    [ "$status" -eq 1 ]
    [ ! -s "$dir/result" ]
    grep -q -- "$message" "$err_file"
done
# A zero-length page is a parse failure (exit 2), like invalid JSON.
status=0
"$bin" --sources "$dir/sources.yaml" @api.pages_emptybody 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
[ "$status" -eq 2 ]
[ ! -s "$dir/result" ]
grep -q 'empty JSON page' "$err_file"
status=0
"$bin" --sources "$dir/sources.yaml" --max-rows 2 @api.pages 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
[ "$status" -eq 1 ]
grep -q -- '--max-rows limit' "$err_file"
status=0
"$bin" --sources "$dir/sources.yaml" --max-body-size 50 @api.pages 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
[ "$status" -eq 1 ]
[ ! -s "$dir/result" ]
printf 'x:\n  location: %s/pages/1\n  format: json\n  pagination: cursor\n' "$base" > "$dir/bad-cursor.yaml"
printf 'x:\n  location: %s/pages/1\n  pagination: link\n' "$base" > "$dir/bad-noformat.yaml"
printf 'x:\n  location: labels.csv\n  format: json\n  pagination: link\n' > "$dir/bad-local.yaml"
for bad in bad-cursor bad-noformat bad-local; do
    status=0
    "$bin" --sources "$dir/$bad.yaml" @x 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
    [ "$status" -eq 1 ]
    grep -q 'invalid --sources catalog' "$err_file"
done
rm "$dir/private.headers"
for ref in @absent @api.bad @api.private; do
    status=0
    "$bin" --sources "$dir/sources.yaml" "$ref" 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
    [ "$status" -eq 1 ]
    [ ! -s "$dir/result" ]
done
status=0
"$bin" --sources "$dir/sources.yaml" @api.users @api.users 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
[ "$status" -eq 1 ]
[ ! -s "$dir/result" ]
status=0
"$bin" --sources "$dir/sources.yaml" @api.users @API.USERS 'SELECT 1' > "$dir/result" 2> "$err_file" || status=$?
[ "$status" -eq 1 ]
grep -q 'duplicate table name' "$err_file"
[ "$("$bin" --url "$base/nested" \
    "SELECT json_extract(data, '\$.users[0].name'), json_extract(orders, '\$[0].total') FROM url0")" = Ada,42 ]
[ "$("$bin" --url "$base/nested" -I json --json-path data.users 'SELECT name FROM url0')" = Ada ]
join_json='SELECT name, total FROM users JOIN orders USING (id)'
[ "$("$bin" --url "users=$base/nested" --json-path=data.users \
    --url "orders=$base/nested" --json-path orders "$join_json")" = Ada,42 ]
[ "$("$bin" --json-path data.users --url "orders=$base/nested" --json-path orders \
    --url "users=$base/nested" -I json "$join_json")" = Ada,42 ]
printf '%s\n' '{"items":[{"name":"Lin"}]}' | "$bin" -I json --json-path items \
    --url "$base/nested" --json-path orders 'SELECT name, total FROM stdin, url0' | grep -qx Lin,42
if "$bin" --url "$base/missing" --json-path data.users -I csv 'SELECT 1' 2>"$err_file"; then exit 1; fi
grep -q -- '--json-path requires -I json' "$err_file"
if "$bin" --url "$base/csv" --json-path items 'SELECT 1' 2>"$err_file"; then exit 1; fi
grep -q -- '--json-path requires JSON input' "$err_file"
saved=("$bin" --no-stdin --save "$dir/data.db")
"${saved[@]}" 'CREATE TABLE existing AS SELECT 42 AS total'
report="$dir/report.csv"
echo previous > "$report"
reject_path() {
    local status=0
    "${saved[@]}" --output "$report" "$@" 'SELECT name FROM url0' 2>"$err_file" || status=$?
    [ "$status" -eq 1 ]
    grep -q -- '--json-path requires' "$err_file"
    [ "$(cat "$report")" = previous ]
    [ ! -e "$dir/data.db-journal" ]
    [ "$("${saved[@]}" "SELECT name FROM sqlite_master WHERE type = 'table'")" = existing ]
}
status=0
"${saved[@]}" --output "$report" --sources "$dir/sources.yaml" @api.users @api.bad 'SELECT 1' 2>"$err_file" || status=$?
[ "$status" -eq 1 ]
grep -q 'HTTP 404' "$err_file"
[ "$(cat "$report")" = previous ]
[ ! -e "$dir/data.db-journal" ]
[ "$("${saved[@]}" "SELECT name FROM sqlite_master WHERE type = 'table'")" = existing ]
status=0
"${saved[@]}" --output "$report" --sources "$dir/sources.yaml" @api.pages_fail 'SELECT 1' 2>"$err_file" || status=$?
[ "$status" -eq 1 ]
grep -q 'HTTP 500' "$err_file"
[ "$(cat "$report")" = previous ]
[ ! -e "$dir/data.db-journal" ]
[ "$("${saved[@]}" "SELECT name FROM sqlite_master WHERE type = 'table'")" = existing ]
status=0
"${saved[@]}" --output "$report" --sources "$dir/sources.yaml" @api.pages_emptybody 'SELECT 1' 2>"$err_file" || status=$?
[ "$status" -eq 2 ]
grep -q 'empty JSON page' "$err_file"
[ "$(cat "$report")" = previous ]
[ ! -e "$dir/data.db-journal" ]
[ "$("${saved[@]}" "SELECT name FROM sqlite_master WHERE type = 'table'")" = existing ]
status=0
"${saved[@]}" --output "$report" --url "good=$base/json" --url "bad=$base/missing" 'SELECT 1' 2>"$err_file" || status=$?
[ "$status" -eq 1 ]
[ "$(cat "$report")" = previous ]
[ "$("${saved[@]}" "SELECT name FROM sqlite_master WHERE type = 'table'")" = existing ]
status=0
"$bin" --no-stdin --output "$report" --sources "$dir/sources.yaml" @api.bad 'SELECT 1' 2>"$err_file" || status=$?
[ "$status" -eq 1 ]
[ "$(cat "$report")" = previous ]
reject_path --json-path items --url "$base/csv"
reject_path --json-path items --url "$base/csv" --url "$base/csv"
reject_path --url "$base/csv" --url "$base/csv" --json-path items
"${saved[@]}" --output "$report" --json-path orders --url "$base/csv" --url "$base/nested" 'SELECT name, total FROM url0, existing'
[ "$(cat "$report")" = Ada,42 ]
[ "$("${saved[@]}" 'SELECT total FROM url1')" = 42 ]
[ "$("$bin" --json-path orders --url "users=$base/csv" --url "orders=$base/nested" "$join_json")" = Ada,42 ]
[ "$("$bin" --json-path orders --url "orders=$base/nested" --url "users=$base/csv" "$join_json")" = Ada,42 ]
[ "$("$bin" --url "$base/fallback.csv" 'SELECT name FROM url0')" = Ada ]
[ "$("$bin" --url "$base/override" -I json 'SELECT name FROM url0')" = Ada ]
[ "$("$bin" --url "$base/headers" --http-header 'X-Test: one' --http-header 'X-Other: two' 'SELECT name FROM url0')" = Ada ]
header_file="$dir/headers"
printf '\r\nX-Other: two' > "$header_file"
[ "$("$bin" --url "$base/headers" --http-header 'X-Test: one' --http-header "@$header_file" \
    --url "$base/no-headers" 'SELECT url0.name, url1.name FROM url0, url1')" = Ada,NoHeader ]
printf '\r\nX-Test: one' >> "$header_file"
[ "$("$bin" --url "$base/headers" --http-header="@$header_file" 'SELECT name FROM url0')" = Ada ]
printf 'X-Test: first-file\nX-Other: first-file-extra\n' > "$dir/headers-a"
printf 'X-Test: second-file\n' > "$dir/headers-b"
[ "$("$bin" --url "$base/header-sequence" \
    --http-header 'X-Test: inline-first' --http-header "@$dir/headers-a" \
    --http-header 'X-Test: inline-second' --http-header "@$dir/headers-b" \
    'SELECT name FROM url0')" = Ada ]
if [ -d /dev/fd ]; then
    [ "$("$bin" --url "$base/headers" --http-header @/dev/fd/3 'SELECT name FROM url0' \
        </dev/null 3< <(printf 'X-Test: one\nX-Other: two\n'))" = Ada ]
fi
printf 'Previous-Report\n' > "$report"
"$bin" --output "$report" --url "$base/headers" --http-header "@$header_file" 'SELECT name FROM url0'
cmp -s "$report" <(printf 'Ada\n')
printf 'id,name\n1,Local\n' | "$bin" --url "$base/headers" --http-header "@$header_file" \
    'SELECT stdin.name FROM stdin, url0' | grep -qx Local
secret='Header-File-Secret-Sentinel'
assert_header_file_error() {
    local path=$1 expected status=0 output
    shift
    output=$("$bin" --url "$base/csv" --http-header "@$path" 'SELECT 1' 2>&1) || status=$?
    [ "$status" -eq 1 ] || exit 1
    for expected in "$@"; do printf '%s' "$output" | grep -Fq "$expected" || exit 1; done
    if printf '%s' "$output" | grep -Fq "$secret"; then exit 1; fi
}
assert_header_file_error '' '@PATH'
assert_header_file_error '-' '@PATH' '@- is not supported'
status=0
output=$("$bin" --http-header 'X-Test: inline' 'SELECT 1' 2>&1) || status=$?
[ "$status" -eq 1 ]
printf '%s' "$output" | grep -Fq 'preceding --url'
printf '\r\n\n' > "$dir/blank-headers"
assert_header_file_error "$dir/blank-headers" 'invalid --http-header value'
printf 'X-Test: %s\nMalformed-Header\n' "$secret" > "$dir/malformed-headers"
assert_header_file_error "$dir/malformed-headers" 'invalid --http-header value'
assert_header_file_error "$dir/missing-headers" 'HTTP header file'
assert_report_preserved_on_header_error() {
    local path=$1 status=0 output
    printf 'Report-Sentinel\n' > "$report"
    output=$("$bin" --output "$report" --url "$base/csv" --http-header "@$path" \
        'SELECT name FROM url0' 2>&1) || status=$?
    [ "$status" -eq 1 ]
    cmp -s "$report" <(printf 'Report-Sentinel\n')
    if printf '%s' "$output" | grep -Fq "$secret"; then exit 1; fi
}
assert_report_preserved_on_header_error "$dir/missing-headers"
assert_report_preserved_on_header_error "$dir/malformed-headers"
printf 'X-Test: %s' "$secret" > "$dir/oversized-headers"
head -c 65537 /dev/zero | tr '\000' 'a' >> "$dir/oversized-headers"
assert_header_file_error "$dir/oversized-headers" 'HTTP header file'
[ "$("$bin" --url "$base/redirect" 'SELECT name FROM url0')" = Ada ]
! "$bin" --url "$base/redirect-with-header" --http-header 'X-Test: one' 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'failed to fetch URL' "$err_file"
[ "$("$bin" --url "$base/hits" 'SELECT hits FROM url0')" = 0 ]
printf 'X-Test: one\nX-Other: two\n' > "$dir/redirect-headers"
if "$bin" --url "$base/redirect-with-header" --http-header "@$dir/redirect-headers" \
    'SELECT 1' >/dev/null 2>"$err_file"; then exit 1; fi
grep -q 'failed to fetch URL' "$err_file"
[ "$("$bin" --url "$base/hits" 'SELECT hits FROM url0')" = 0 ]
[ "$("$bin" --url "$base/redirect-chain/5" 'SELECT name FROM url0')" = Ada ]
! "$bin" --url "$base/redirect-chain/6" 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'failed to fetch URL' "$err_file"
! "$bin" --url "$base/missing" 'SELECT 1' >/dev/null 2>"$err_file"
grep -q "failed to fetch URL: $base/missing (HTTP 404)" "$err_file"
[ "$("$bin" --url "$base/empty" 'SELECT count(*) FROM url0')" = 0 ]
! "$bin" --url "$base/large" --max-body-size 8 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'failed to fetch URL' "$err_file"
# Manual Accept-Encoding must not break transparent decompression.
[ "$(env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY "$bin" --url "$base/gzip" --http-header 'Accept-Encoding: gzip' 'SELECT name FROM url0')" = Ada ]
# A malformed proxy for the other scheme must not break this fetch.
[ "$(env -u http_proxy -u HTTP_PROXY -u all_proxy -u ALL_PROXY https_proxy='://bad' HTTPS_PROXY='://bad' "$bin" --url "$base/csv" 'SELECT name FROM url0')" = Ada ]
# NO_PROXY bypasses an unreachable proxy; without it the fetch fails.
port="${base##*:}"
[ "$(env -u https_proxy -u HTTPS_PROXY -u all_proxy -u ALL_PROXY http_proxy="http://127.0.0.1:1" no_proxy="127.0.0.1" "$bin" --url "$base/csv" 'SELECT name FROM url0')" = Ada ]
! env -u https_proxy -u HTTPS_PROXY -u all_proxy -u ALL_PROXY -u no_proxy -u NO_PROXY http_proxy="http://127.0.0.1:1" "$bin" --url "$base/csv" 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'failed to fetch URL' "$err_file"
# Forward proxy with basic auth; without credentials the proxy answers 407.
[ "$(env -u https_proxy -u HTTPS_PROXY -u all_proxy -u ALL_PROXY -u no_proxy -u NO_PROXY http_proxy="http://user:pass@127.0.0.1:$port" "$bin" --url "http://example.invalid/csv" 'SELECT name FROM url0')" = Ada ]
! env -u https_proxy -u HTTPS_PROXY -u all_proxy -u ALL_PROXY -u no_proxy -u NO_PROXY http_proxy="http://127.0.0.1:$port" "$bin" --url "http://example.invalid/csv" 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'proxy error' "$err_file"
# SOCKS proxies are out of scope and rejected, not silently used.
! env -u http_proxy -u HTTP_PROXY -u https_proxy -u HTTPS_PROXY -u no_proxy -u NO_PROXY all_proxy="socks5h://127.0.0.1:$port" "$bin" --url "$base/csv" 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'proxy error' "$err_file"
# TLS against a plain-HTTP server fails instead of downgrading.
! env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY "$bin" --url "https://127.0.0.1:$port/csv" 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'failed to fetch URL' "$err_file"
# Framing headers are managed by the client and rejected clearly.
! "$bin" --url "$base/csv" --http-header 'Content-Length: 0' 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'invalid --http-header value' "$err_file"
# A server that never sends headers hits the response-header timeout.
! env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY "$bin" --url "$base/hang" 'SELECT 1' >/dev/null 2>"$err_file"
grep -q 'timed out' "$err_file"
join_query='SELECT url0.name, customers.name FROM url0 JOIN customers ON url0.id = customers.id'
printf 'id,name\n99,Wrong\n' | "$bin" --url "$base/csv" tests/fixtures/customers.csv "$join_query" | diff - <(printf 'Ada,Alice\n')
SQL_PIPE_CASE_TEST_HTTP_INPUT

# Integration test 3b: per-URL --input-format and --http-header
run_case 'test_per_url_flags' "$http_server" <<'SQL_PIPE_CASE_TEST_PER_URL_FLAGS'
set -euo pipefail
server="$0"
port_file=$(mktemp)
rm -f "$port_file"
"$server" "$port_file" & server_pid=$!
cleanup() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; rm -f "$port_file"; }
trap cleanup EXIT
for _ in $(seq 1 100); do [ -s "$port_file" ] && break; sleep 0.05; done
[ -s "$port_file" ]
base="http://127.0.0.1:$(cat "$port_file")"
bin=./zig-out/bin/sql-pipe
# Per-URL format: URL1 gets json (auto-detect), URL2 gets csv
[ "$("$bin" --url "$base/json" --input-format json --url "$base/csv" 'SELECT url0.name FROM url0')" = Ada ]
# Per-URL headers: headers apply to preceding URL only
[ "$("$bin" --url "$base/csv" --http-header "X-Test: one" 'SELECT name FROM url0')" = Ada ]
echo "per-url-flags: OK"
SQL_PIPE_CASE_TEST_PER_URL_FLAGS

# Integration test 21: --max-rows limit hit exits 1 with error message
run_case 'test_max_rows_hit' <<'SQL_PIPE_CASE_TEST_MAX_ROWS_HIT'
msg=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35\n' | ./zig-out/bin/sql-pipe --max-rows 1 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: input exceeds --max-rows limit (1 rows)' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_MAX_ROWS_HIT

# Integration test 25: --no-type-inference --max-rows 1 hits limit and exits 1
run_case 'test_max_rows_streaming' <<'SQL_PIPE_CASE_TEST_MAX_ROWS_STREAMING'
msg=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --no-type-inference --max-rows 1 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?") && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_MAX_ROWS_STREAMING

# Integration test 40: --columns with empty stdin exits 2
run_case 'test_columns_empty_stdin' <<'SQL_PIPE_CASE_TEST_COLUMNS_EMPTY_STDIN'
printf '' | ./zig-out/bin/sql-pipe --columns 2>/dev/null; test $? -eq 2
SQL_PIPE_CASE_TEST_COLUMNS_EMPTY_STDIN

# Integration test 48: JSON array input → CSV output
run_case 'test_json_input_csv_out' <<'SQL_PIPE_CASE_TEST_JSON_INPUT_CSV_OUT'
result=$(printf '[{"name":"Alice","age":30},{"name":"Bob","age":25}]' \
    | ./zig-out/bin/sql-pipe --input-format json 'SELECT name,age FROM t ORDER BY age')
expected=$(printf 'Bob,25\nAlice,30')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_JSON_INPUT_CSV_OUT

# Integration test: empty JSON objects and scalar roots are rejected
run_case 'test_json_empty_object_and_scalars_rejected' <<'SQL_PIPE_CASE_TEST_JSON_EMPTY_OBJECT_AND_SCALARS_REJECTED'
for json in '{}' '7' '"text"' 'true' 'null'; do
    status=0
    printf '%s' "$json" | ./zig-out/bin/sql-pipe -I json 'SELECT * FROM t' >/dev/null 2>&1 || status=$?
    [ "$status" -eq 2 ] || exit 1
done
status=0
printf '{}' | ./zig-out/bin/sql-pipe -I json --inspect columns >/dev/null 2>&1 || status=$?
[ "$status" -eq 2 ]
SQL_PIPE_CASE_TEST_JSON_EMPTY_OBJECT_AND_SCALARS_REJECTED

# Integration test 52: NDJSON input → CSV output
run_case 'test_ndjson_input_csv_out' <<'SQL_PIPE_CASE_TEST_NDJSON_INPUT_CSV_OUT'
result=$(printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' \
    | ./zig-out/bin/sql-pipe --input-format ndjson 'SELECT name,age FROM t ORDER BY age')
expected=$(printf 'Bob,25\nAlice,30')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NDJSON_INPUT_CSV_OUT

# Integration test 57: unknown input format → error exit 1
run_case 'test_bad_input_format' <<'SQL_PIPE_CASE_TEST_BAD_INPUT_FORMAT'
msg=$(printf '' | ./zig-out/bin/sql-pipe --input-format protobuf 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'unknown input format' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_BAD_INPUT_FORMAT

# Integration test 60: --columns with JSON input
run_case 'test_columns_json_input' <<'SQL_PIPE_CASE_TEST_COLUMNS_JSON_INPUT'
result=$(printf '[{"name":"Alice","age":30}]' \
    | ./zig-out/bin/sql-pipe --input-format json --columns)
expected=$(printf 'name\nage')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_COLUMNS_JSON_INPUT

# Integration test 61: --columns with NDJSON input
run_case 'test_columns_ndjson_input' <<'SQL_PIPE_CASE_TEST_COLUMNS_NDJSON_INPUT'
result=$(printf '{"name":"Alice","age":30}\n' \
    | ./zig-out/bin/sql-pipe -I ndjson --columns)
expected=$(printf 'name\nage')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_COLUMNS_NDJSON_INPUT

# Integration test 62: --input-format tsv reads tab-separated input correctly
run_case 'test_tsv_input_format' <<'SQL_PIPE_CASE_TEST_TSV_INPUT_FORMAT'
result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' \
    | ./zig-out/bin/sql-pipe --input-format tsv 'SELECT name,age FROM t ORDER BY age')
expected=$(printf 'Bob,25\nAlice,30')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_TSV_INPUT_FORMAT

# Integration test 63: -I tsv short flag is equivalent to --input-format tsv
run_case 'test_tsv_input_short' <<'SQL_PIPE_CASE_TEST_TSV_INPUT_SHORT'
result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' \
    | ./zig-out/bin/sql-pipe -I tsv 'SELECT name FROM t ORDER BY name')
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_TSV_INPUT_SHORT

# Integration test 69: --columns with --input-format tsv
run_case 'test_columns_tsv_input_format' <<'SQL_PIPE_CASE_TEST_COLUMNS_TSV_INPUT_FORMAT'
result=$(printf 'col1\tcol2\tcol3\n' \
    | ./zig-out/bin/sql-pipe --columns --input-format tsv)
expected=$(printf 'col1\ncol2\ncol3')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_COLUMNS_TSV_INPUT_FORMAT

# Integration test 93: --sample --no-type-inference shows all columns as TEXT
run_case 'test_sample_no_type_inference' <<'SQL_PIPE_CASE_TEST_SAMPLE_NO_TYPE_INFERENCE'
stderr=$(printf 'id,amount\n1,3.14\n' | ./zig-out/bin/sql-pipe --sample 1 --no-type-inference 2>&1 >/dev/null)
echo "$stderr" | grep -q 'id.*TEXT' && echo "$stderr" | grep -q 'amount.*TEXT'
SQL_PIPE_CASE_TEST_SAMPLE_NO_TYPE_INFERENCE

# Integration test 237-3: default count is 10 with a 12-row input, for both syntaxes
run_case 'test_inspect_sample_default_ten' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_DEFAULT_TEN'
input=$(printf 'n\n'; i=1; while [ $i -le 12 ]; do echo "row$i"; i=$((i+1)); done)
expected=$(printf 'n\n'; i=1; while [ $i -le 10 ]; do echo "row$i"; i=$((i+1)); done)
for form in '--inspect sample' '--inspect=sample'; do
  result=$(printf '%s\n' "$input" | ./zig-out/bin/sql-pipe $form 2>/dev/null) || exit 1
  [ "$result" = "$expected" ] || exit 1
done
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_DEFAULT_TEN

# Integration test 237-4: the count is not turned into a file (#237)
run_case 'test_inspect_sample_count_not_file' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_COUNT_NOT_FILE'
expected=$(head -3 tests/fixtures/orders.csv)
for form in '--inspect sample 2' '--inspect=sample 2'; do
  result=$(./zig-out/bin/sql-pipe $form --no-stdin tests/fixtures/orders.csv 2>/dev/null) || exit 1
  [ "$result" = "$expected" ] || exit 1
done
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_COUNT_NOT_FILE

# Integration test 237-5: flags and files immediately after the mode are not consumed as the count
run_case 'test_inspect_sample_flag_and_file_after_mode' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_FLAG_AND_FILE_AFTER_MODE'
result=$(printf 'a\tb\n1\t2\n3\t4\n' | ./zig-out/bin/sql-pipe --inspect sample --tsv 2>/dev/null) || exit 1
expected=$(printf 'a\tb\n1\t2\n3\t4')
[ "$result" = "$expected" ] || exit 1
expected_file=$(head -11 tests/fixtures/orders.csv)
result=$(./zig-out/bin/sql-pipe --inspect sample --no-stdin tests/fixtures/orders.csv 2>/dev/null) || exit 1
[ "$result" = "$expected_file" ] || exit 1
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_FLAG_AND_FILE_AFTER_MODE

# Integration test 237-7: --inspect sample 2 --no-stdin with no source reports the missing source (exit 1), does not open '2'
run_case 'test_inspect_sample_count_no_source' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_COUNT_NO_SOURCE'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect sample 2 --no-stdin 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q -- '--inspect requires an input source when --no-stdin is set' || exit 1
echo "$msg" | grep -Fxq 'EXIT:1' || exit 1
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_COUNT_NO_SOURCE

# Integration test 237-8: a file literally named '2' works via -- 2, ./2, and after --no-stdin
run_case 'test_inspect_sample_file_named_two' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_FILE_NAMED_TWO'
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
printf 'x\n10\n20\n' > "$tmp/2"
bin="$PWD/zig-out/bin/sql-pipe"
expected=$(printf 'x\n10\n20')
result=$(cd "$tmp" && "$bin" --inspect sample --no-stdin -- 2 2>/dev/null) || exit 1
[ "$result" = "$expected" ] || exit 1
result=$(cd "$tmp" && "$bin" --inspect sample --no-stdin ./2 2>/dev/null) || exit 1
[ "$result" = "$expected" ] || exit 1
result=$(cd "$tmp" && "$bin" --inspect sample --no-stdin 2 2>/dev/null) || exit 1
[ "$result" = "$expected" ] || exit 1
result=$(cd "$tmp" && printf 'x\n10\n' | "$bin" --inspect columns --no-stdin 2 2>/dev/null) || exit 1
[ "$result" = "x" ] || exit 1
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_FILE_NAMED_TWO

# Integration test 100: XML input can be queried
run_case 'test_xml_input' <<'SQL_PIPE_CASE_TEST_XML_INPUT'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><name>Bob</name><age>25</age></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe --input-format xml 'SELECT name FROM t ORDER BY name')
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_XML_INPUT

# Integration test 105: XML entities en input — roundtrip correcto
run_case 'test_xml_entities_input' <<'SQL_PIPE_CASE_TEST_XML_ENTITIES_INPUT'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice &amp; Bob</name></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe -I xml 'SELECT name FROM t')
[ "$result" = "Alice & Bob" ]
SQL_PIPE_CASE_TEST_XML_ENTITIES_INPUT

# Integration test 107: Empty XML document → no such table error (table not created)
run_case 'test_xml_empty_input' <<'SQL_PIPE_CASE_TEST_XML_EMPTY_INPUT'
msg=$(printf '' | ./zig-out/bin/sql-pipe -I xml 'SELECT 1 FROM t' 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q 'no such table' && echo "$msg" | grep -q 'EXIT:3'
SQL_PIPE_CASE_TEST_XML_EMPTY_INPUT

# Integration test 146: ISO datetime (space separator) stored as ISO and queryable
run_case 'test_datetime_iso_space' <<'SQL_PIPE_CASE_TEST_DATETIME_ISO_SPACE'
result=$(printf 'id,ts\n1,2024-01-15 10:30:00\n' \
    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
[ "$result" = "2024-01-15 10:30:00" ]
SQL_PIPE_CASE_TEST_DATETIME_ISO_SPACE

# Integration test 147: ISO datetime T-separator normalized to space on insert
run_case 'test_datetime_iso_t' <<'SQL_PIPE_CASE_TEST_DATETIME_ISO_T'
result=$(printf 'id,ts\n1,2024-01-15T10:30:00\n' \
    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
[ "$result" = "2024-01-15 10:30:00" ]
SQL_PIPE_CASE_TEST_DATETIME_ISO_T

# Integration test 148: EU-slash datetime (DD/MM/YYYY HH:MM) normalized to ISO
run_case 'test_datetime_eu_slash' <<'SQL_PIPE_CASE_TEST_DATETIME_EU_SLASH'
result=$(printf 'id,ts\n1,15/01/2024 10:30\n' \
    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
[ "$result" = "2024-01-15 10:30:00" ]
SQL_PIPE_CASE_TEST_DATETIME_EU_SLASH

# Integration test 149: US-slash datetime (MM/DD/YYYY HH:MM) normalized to ISO
run_case 'test_datetime_us_slash' <<'SQL_PIPE_CASE_TEST_DATETIME_US_SLASH'
result=$(printf 'id,ts\n1,01/15/2024 10:30\n' \
    | ./zig-out/bin/sql-pipe "SELECT ts FROM t")
[ "$result" = "2024-01-15 10:30:00" ]
SQL_PIPE_CASE_TEST_DATETIME_US_SLASH

# Integration test 151: --columns --verbose shows DATETIME for datetime column
run_case 'test_columns_datetime_type' <<'SQL_PIPE_CASE_TEST_COLUMNS_DATETIME_TYPE'
result=$(printf 'id,ts\n1,2024-01-15 10:30:00\n' \
    | ./zig-out/bin/sql-pipe --columns --verbose)
echo "$result" | grep -q "ts DATETIME"
SQL_PIPE_CASE_TEST_COLUMNS_DATETIME_TYPE

# Integration test 154: --no-type-inference keeps date as TEXT (no normalization)
run_case 'test_date_no_type_inference' <<'SQL_PIPE_CASE_TEST_DATE_NO_TYPE_INFERENCE'
result=$(printf 'id,dob\n1,15/01/2024\n' \
    | ./zig-out/bin/sql-pipe --no-type-inference "SELECT dob FROM t")
[ "$result" = "15/01/2024" ]
SQL_PIPE_CASE_TEST_DATE_NO_TYPE_INFERENCE

# Integration test 155c: Stdin + file mix
run_case 'test_file_stdin_mix' <<'SQL_PIPE_CASE_TEST_FILE_STDIN_MIX'
dir=$(mktemp -d)
printf 'uid,name\n1,Alice\n2,Bob\n' > "$dir/users.csv"
result=$(printf 'user_id,amount\n1,150\n2,80\n' \
    | ./zig-out/bin/sql-pipe "$dir/users.csv" 'SELECT stdin.amount, u.name FROM stdin JOIN users u ON stdin.user_id = u.uid ORDER BY u.name')
rm -rf "$dir"
[ "$result" = "$(printf '150,Alice\n80,Bob')" ]
SQL_PIPE_CASE_TEST_FILE_STDIN_MIX

# Integration test 155h: Stdin still works as `t` (existing behavior preserved)
run_case 'test_file_stdin_only' <<'SQL_PIPE_CASE_TEST_FILE_STDIN_ONLY'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe 'SELECT name FROM t WHERE age > 27')
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_FILE_STDIN_ONLY

# Integration test 155i: No file args + no stdin + no query → error
run_case 'test_file_no_input' <<'SQL_PIPE_CASE_TEST_FILE_NO_INPUT'
msg=$(./zig-out/bin/sql-pipe 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'Usage:' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_FILE_NO_INPUT

# Integration test 155j: File named stdin.csv conflicts with stdin table stdin
run_case 'test_file_t_conflict' <<'SQL_PIPE_CASE_TEST_FILE_T_CONFLICT'
dir=$(mktemp -d)
printf 'a,b\n1,2\n' > "$dir/stdin.csv"
msg=$(printf 'x,y\n3,4\n' | ./zig-out/bin/sql-pipe "$dir/stdin.csv" 'SELECT * FROM stdin' 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q 'duplicate table name' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_FILE_T_CONFLICT

# Integration test 157b: -f with stdin input
run_case 'test_f_flag_stdin' <<'SQL_PIPE_CASE_TEST_F_FLAG_STDIN'
dir=$(mktemp -d)
printf 'SELECT name FROM t WHERE age > 27' > "$dir/query.sql"
result=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35' \
    | ./zig-out/bin/sql-pipe -f "$dir/query.sql")
rm -rf "$dir"
[ "$result" = "$(printf 'Alice\nCarol')" ]
SQL_PIPE_CASE_TEST_F_FLAG_STDIN

# Integration test 176a: --schema on CSV stdin prints CREATE TABLE DDL
run_case 'test_schema_stdin' <<'SQL_PIPE_CASE_TEST_SCHEMA_STDIN'
result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --schema)
echo "$result" | grep -q 'CREATE TABLE "t"'
SQL_PIPE_CASE_TEST_SCHEMA_STDIN

# Integration test 176f: --schema with --no-type-inference shows all TEXT
run_case 'test_schema_no_type_inference' <<'SQL_PIPE_CASE_TEST_SCHEMA_NO_TYPE_INFERENCE'
result=$(printf 'id,amount\n1,3.14\n' | ./zig-out/bin/sql-pipe --schema --no-type-inference)
echo "$result" | grep -q '"id" TEXT' && echo "$result" | grep -q '"amount" TEXT'
SQL_PIPE_CASE_TEST_SCHEMA_NO_TYPE_INFERENCE

# Integration test 176f2: --schema on empty input exits non-zero
run_case 'test_schema_empty' <<'SQL_PIPE_CASE_TEST_SCHEMA_EMPTY'
msg=$(printf '' | ./zig-out/bin/sql-pipe --schema 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'empty input' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_SCHEMA_EMPTY

# Integration test 157a: Auto-detect .json extension without -I flag
run_case 'test_autodetect_json' <<'SQL_PIPE_CASE_TEST_AUTODETECT_JSON'
result=$(./zig-out/bin/sql-pipe tests/fixtures/products.json 'SELECT name FROM products WHERE CAST(stock AS INTEGER) > 0 ORDER BY name')
expected=$(printf 'Doohickey\nGadget\nWidget')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_AUTODETECT_JSON

# Integration test: auto-detect .json files containing a pretty-printed root object
run_case 'test_autodetect_json_root_object' <<'SQL_PIPE_CASE_TEST_AUTODETECT_JSON_ROOT_OBJECT'
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat > "$dir/root.json" <<'JSON'
{
  "name": "Mira",
  "profile": {"team": "ops"}
}
JSON
result=$(./zig-out/bin/sql-pipe "$dir/root.json" \
    "SELECT name, json_extract(profile, '\$.team') FROM root")
[ "$result" = "Mira,ops" ]
SQL_PIPE_CASE_TEST_AUTODETECT_JSON_ROOT_OBJECT

# Integration test 157b: Auto-detect .ndjson extension without -I flag
run_case 'test_autodetect_ndjson' <<'SQL_PIPE_CASE_TEST_AUTODETECT_NDJSON'
result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson 'SELECT event, COUNT(*) FROM events GROUP BY event ORDER BY event')
expected=$(printf 'login,2\nlogout,1\npurchase,2')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_AUTODETECT_NDJSON

# Integration test 157e: -I override with --input-format= syntax
run_case 'test_override_long_flag' <<'SQL_PIPE_CASE_TEST_OVERRIDE_LONG_FLAG'
tmp=/tmp/sqlpipe_test_long.json
printf 'name,age\nAlice,30\nBob,25' > "$tmp"
result=$(./zig-out/bin/sql-pipe --input-format=csv "$tmp" 'SELECT name FROM sqlpipe_test_long ORDER BY name')
rm -f "$tmp"
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_OVERRIDE_LONG_FLAG

# Integration test 157h: Auto-detect .xml extension without -I flag
run_case 'test_autodetect_xml' <<'SQL_PIPE_CASE_TEST_AUTODETECT_XML'
result=$(./zig-out/bin/sql-pipe tests/fixtures/feed.xml --xml-root channel --xml-row item 'SELECT COUNT(*) FROM feed')
[ "$result" = "3" ]
SQL_PIPE_CASE_TEST_AUTODETECT_XML

# Integration test: --stats with no-type-inference (all TEXT)
run_case 'test_stats_no_infer' <<'SQL_PIPE_CASE_TEST_STATS_NO_INFER'
result=$(printf 'id,val\n1,10\n2,20\n' | ./zig-out/bin/sql-pipe --stats --no-type-inference 2>/dev/null)
echo "$result" | grep -q 'TEXT' && echo "$result" | grep -qv 'INTEGER'
SQL_PIPE_CASE_TEST_STATS_NO_INFER

# Integration test: --explain with empty stdin (< /dev/null) — no crash
run_case 'test_explain_empty_stdin' <<'SQL_PIPE_CASE_TEST_EXPLAIN_EMPTY_STDIN'
./zig-out/bin/sql-pipe --explain 'SELECT 1' < /dev/null >/dev/null 2>&1
[ $? -eq 0 ]
SQL_PIPE_CASE_TEST_EXPLAIN_EMPTY_STDIN

# Integration test 177: empty input emits warning to stderr
run_case 'test_empty_input_warning' <<'SQL_PIPE_CASE_TEST_EMPTY_INPUT_WARNING'
msg=$(./zig-out/bin/sql-pipe 'SELECT * FROM t' < /dev/null 2>&1 >/dev/null; echo "EXIT:$?") && echo "$msg" | grep -q 'warning: no rows loaded'
SQL_PIPE_CASE_TEST_EMPTY_INPUT_WARNING

# Integration test 178: --no-stdin skips stdin, standalone query works
run_case 'test_no_stdin' <<'SQL_PIPE_CASE_TEST_NO_STDIN'
printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe --no-stdin 'SELECT 1' | diff - <(printf '1\n')
SQL_PIPE_CASE_TEST_NO_STDIN

# Integration test 178b: --no-stdin rejects inspect modes with no other input source
run_case 'test_no_stdin_inspect_requires_source' <<'SQL_PIPE_CASE_TEST_NO_STDIN_INSPECT_REQUIRES_SOURCE'
for mode in columns validate sample stats schema; do
  msg=$(printf 'a,b\\n1,2\\n' | ./zig-out/bin/sql-pipe --inspect "$mode" --no-stdin 2>&1 >/dev/null; echo "EXIT:$?")
  echo "$msg" | grep -q -- '--inspect requires an input source when --no-stdin is set' || exit 1
  echo "$msg" | grep -q 'EXIT:1' || exit 1
done
SQL_PIPE_CASE_TEST_NO_STDIN_INSPECT_REQUIRES_SOURCE

# Integration test 178c: --inspect stats --no-stdin ignores piped stdin when a file is present
run_case 'test_no_stdin_inspect_stats_file' <<'SQL_PIPE_CASE_TEST_NO_STDIN_INSPECT_STATS_FILE'
result=$(printf 'piped_col\\n999\\n' | ./zig-out/bin/sql-pipe --inspect stats --no-stdin tests/fixtures/customers.csv 2>/dev/null)
echo "$result" | grep -q 'id' && ! echo "$result" | grep -q 'piped_col'
SQL_PIPE_CASE_TEST_NO_STDIN_INSPECT_STATS_FILE

# Integration test 178d: --inspect schema --no-stdin ignores piped stdin when a file is present
run_case 'test_no_stdin_inspect_schema_file' <<'SQL_PIPE_CASE_TEST_NO_STDIN_INSPECT_SCHEMA_FILE'
result=$(printf 'piped_col\\n999\\n' | ./zig-out/bin/sql-pipe --inspect schema --no-stdin tests/fixtures/customers.csv 2>/dev/null)
echo "$result" | grep -q 'CREATE TABLE "customers"' && ! echo "$result" | grep -q 'CREATE TABLE "stdin"' && ! echo "$result" | grep -q 'piped_col'
SQL_PIPE_CASE_TEST_NO_STDIN_INSPECT_SCHEMA_FILE

# Integration test 181: standalone query on TTY does NOT emit empty-input warning
run_case 'test_no_false_warning' <<'SQL_PIPE_CASE_TEST_NO_FALSE_WARNING'
msg=$(./zig-out/bin/sql-pipe --no-stdin 'SELECT 1' 2>&1 >/dev/null) && echo "$msg" | grep -q 'warning: no rows loaded' && exit 1 || exit 0
SQL_PIPE_CASE_TEST_NO_FALSE_WARNING

# Integration test 240b: inspect schema loads a mixed-format stdin and file
run_case 'test_inspect_schema_mixed_formats' <<'SQL_PIPE_CASE_TEST_INSPECT_SCHEMA_MIXED_FORMATS'
result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect schema tests/fixtures/products.json 2>/dev/null) || exit 1
echo "$result" | grep -Fq 'CREATE TABLE "products"' && echo "$result" | grep -Fq 'CREATE TABLE "stdin" ("a" INTEGER, "b" INTEGER);'
SQL_PIPE_CASE_TEST_INSPECT_SCHEMA_MIXED_FORMATS

# ─── Parquet input integration tests (issue #206) ────────────────────────
# Integration test 206a: Basic Parquet read
run_case 'test_parquet_basic' <<'SQL_PIPE_CASE_TEST_PARQUET_BASIC'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT name FROM sample ORDER BY name')
expected=$(printf 'Alice\nBob\nCarol')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_PARQUET_BASIC

# Integration test 206b: Parquet type mapping — INTEGER, REAL, BOOLEAN columns
run_case 'test_parquet_types' <<'SQL_PIPE_CASE_TEST_PARQUET_TYPES'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT name, age, score, active FROM sample ORDER BY age')
expected=$(printf 'Bob,25,88.0,0\nAlice,30,95.5,1\nCarol,35,92.3,1')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_PARQUET_TYPES

# Integration test 206c: Parquet filter WHERE active = true
run_case 'test_parquet_filter' <<'SQL_PIPE_CASE_TEST_PARQUET_FILTER'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT name FROM sample WHERE active = true ORDER BY name')
expected=$(printf 'Alice\nCarol')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_PARQUET_FILTER

# Integration test 206d: Parquet aggregates
run_case 'test_parquet_aggregate' <<'SQL_PIPE_CASE_TEST_PARQUET_AGGREGATE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet 'SELECT COUNT(*) FROM sample')
[ "$result" = "3" ]
SQL_PIPE_CASE_TEST_PARQUET_AGGREGATE

# Integration test 206e: Parquet --schema prints correct DDL
run_case 'test_parquet_schema' <<'SQL_PIPE_CASE_TEST_PARQUET_SCHEMA'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet --schema)
echo "$result" | grep -q 'CREATE TABLE "sample"' && echo "$result" | grep -q '"name" TEXT' && echo "$result" | grep -q '"age" INTEGER' && echo "$result" | grep -q '"score" REAL'
SQL_PIPE_CASE_TEST_PARQUET_SCHEMA

# Integration test 206f: Parquet --columns lists columns
run_case 'test_parquet_columns' <<'SQL_PIPE_CASE_TEST_PARQUET_COLUMNS'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.parquet --columns)
expected=$(printf 'name\nage\nscore\nactive')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_PARQUET_COLUMNS

# Integration test 206g: Parquet INT96 legacy timestamps → TEXT column with ISO values
run_case 'test_parquet_int96' <<'SQL_PIPE_CASE_TEST_PARQUET_INT96'
result=$(./zig-out/bin/sql-pipe tests/fixtures/int96.parquet 'SELECT ts FROM int96 ORDER BY ts')
expected=$(printf '2023-06-01 00:00:00\n2024-01-15 10:30:00')
[ "$result" = "$expected" ]
schema=$(./zig-out/bin/sql-pipe tests/fixtures/int96.parquet --schema)
echo "$schema" | grep -q '"ts" TEXT'
SQL_PIPE_CASE_TEST_PARQUET_INT96

# Parquet Data Page V2: boolean values span two bytes (8 true values).
run_case 'test_parquet_v2_boolean' <<'SQL_PIPE_CASE_TEST_PARQUET_V2_BOOLEAN'
result=$(./zig-out/bin/sql-pipe --no-stdin tests/fixtures/bool_v2.parquet "SELECT COUNT(*), SUM(active), group_concat(active,'') FROM (SELECT active FROM bool_v2 ORDER BY rowid)")
[ "$result" = "16,8,1010101010101010" ]
SQL_PIPE_CASE_TEST_PARQUET_V2_BOOLEAN

# Fuzzing tests: malformed Parquet files must not crash
run_case 'test_parquet_fuzz_truncated' <<'SQL_PIPE_CASE_TEST_PARQUET_FUZZ_TRUNCATED'
# Truncated file (first 50 bytes only — missing footer)
dd if=tests/fixtures/sample.parquet bs=1 count=50 of=/tmp/fuzz_trunc.parquet 2>/dev/null
msg=$(./zig-out/bin/sql-pipe /tmp/fuzz_trunc.parquet 'SELECT 1' 2>&1; echo "EXIT:$?")
rm -f /tmp/fuzz_trunc.parquet
echo "$msg" | grep -q 'EXIT:[1-9]'
SQL_PIPE_CASE_TEST_PARQUET_FUZZ_TRUNCATED

run_case 'test_parquet_fuzz_bad_magic' <<'SQL_PIPE_CASE_TEST_PARQUET_FUZZ_BAD_MAGIC'
# Corrupted PAR1 magic
cp tests/fixtures/sample.parquet /tmp/fuzz_bad.parquet
printf 'XXXX' | dd of=/tmp/fuzz_bad.parquet bs=1 count=4 conv=notrunc 2>/dev/null
msg=$(./zig-out/bin/sql-pipe /tmp/fuzz_bad.parquet 'SELECT 1' 2>&1; echo "EXIT:$?")
rm -f /tmp/fuzz_bad.parquet
echo "$msg" | grep -q 'PAR1' && echo "$msg" | grep -q 'EXIT:[1-9]'
SQL_PIPE_CASE_TEST_PARQUET_FUZZ_BAD_MAGIC

run_case 'test_parquet_fuzz_empty' <<'SQL_PIPE_CASE_TEST_PARQUET_FUZZ_EMPTY'
# Empty file
printf '' > /tmp/fuzz_empty.parquet
msg=$(./zig-out/bin/sql-pipe /tmp/fuzz_empty.parquet 'SELECT 1' 2>&1; echo "EXIT:$?")
rm -f /tmp/fuzz_empty.parquet
echo "$msg" | grep -q 'EXIT:[1-9]'
SQL_PIPE_CASE_TEST_PARQUET_FUZZ_EMPTY

# Integration test: gzip file input (tests/fixtures/sample.csv.gz)
run_case 'test_gzip_file' <<'SQL_PIPE_CASE_TEST_GZIP_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.csv.gz 'SELECT name FROM sample WHERE age > 27 ORDER BY name')
expected=$(printf 'Alice\nCarol')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_GZIP_FILE

# Integration test: gzip file table name derived from inner name (sample.csv.gz → "sample")
run_case 'test_gzip_table_name' <<'SQL_PIPE_CASE_TEST_GZIP_TABLE_NAME'
result=$(./zig-out/bin/sql-pipe tests/fixtures/sample.csv.gz 'SELECT name FROM sample ORDER BY name')
expected=$(printf 'Alice\nBob\nCarol')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_GZIP_TABLE_NAME

# Integration test: gzip stdin magic sniffing
# sample.csv.gz is already gzipped; pipe it directly (re-gzipping would double-compress).
run_case 'test_gzip_stdin' <<'SQL_PIPE_CASE_TEST_GZIP_STDIN'
result=$(cat tests/fixtures/sample.csv.gz | ./zig-out/bin/sql-pipe 'SELECT name FROM t WHERE age < 30')
expected=$(printf 'Bob\n')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_GZIP_STDIN

# Integration test: non-gzip stdin unchanged (regular CSV via stdin still works)
run_case 'test_gzip_stdin_unchanged' <<'SQL_PIPE_CASE_TEST_GZIP_STDIN_UNCHANGED'
result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe 'SELECT name FROM t')
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_GZIP_STDIN_UNCHANGED

# Integration test: .ndjson.gz inner format detection
run_case 'test_gzip_ndjson' <<'SQL_PIPE_CASE_TEST_GZIP_NDJSON'
printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' | gzip -c > /tmp/test.ndjson.gz
result=$(./zig-out/bin/sql-pipe /tmp/test.ndjson.gz 'SELECT name FROM test WHERE age > 27')
rm -f /tmp/test.ndjson.gz
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_GZIP_NDJSON

# Integration test: corrupt/truncated gzip file exits non-zero with a
# gzip-specific message. The truncated fixture is copied to a real .gz name
# (its own name ends in `.gz_truncated`, which isGzipExtension rejects).
run_case 'test_gzip_corrupt' <<'SQL_PIPE_CASE_TEST_GZIP_CORRUPT'
set -euo pipefail
cp tests/fixtures/sample.csv.gz_truncated /tmp/sql-pipe-corrupt.csv.gz
trap 'rm -f /tmp/sql-pipe-corrupt.csv.gz' EXIT
msg=$(./zig-out/bin/sql-pipe /tmp/sql-pipe-corrupt.csv.gz 'SELECT 1' 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q 'EXIT:2' || { echo "expected exit 2, got: $msg"; exit 1; }
echo "$msg" | grep -q 'gzip decompression failed: EndOfStream' || { echo "missing gzip error msg: $msg"; exit 1; }

SQL_PIPE_CASE_TEST_GZIP_CORRUPT

# Integration test: blank lines in CSV are skipped (issue #231) — no
# phantom all-NULL rows; a valid one-column `""` row is preserved.
run_case 'test_blank_csv_lines' <<'SQL_PIPE_CASE_TEST_BLANK_CSV_LINES'
set -euo pipefail
csv=$'name,age\nAlice,30\n\n\nBob,25\n'
printf '%s' "$csv" | ./zig-out/bin/sql-pipe 'SELECT COUNT(*) FROM t' | grep -qx '2'
printf '%s' "$csv" | ./zig-out/bin/sql-pipe --verbose 'SELECT name FROM t' 2>&1 >/dev/null | grep -q 'Loaded 2 rows'
printf 'name\n\n""\n' | ./zig-out/bin/sql-pipe 'SELECT COUNT(*) FROM t' | grep -qx '1'
printf 'name\n\n""\n' | ./zig-out/bin/sql-pipe --no-type-inference 'SELECT COUNT(*) FROM t' | grep -qx '1'
tsv=$'name\tage\r\nAlice\t30\r\n\r\nBob\t25\r\n'
printf '%s' "$tsv" | ./zig-out/bin/sql-pipe -I tsv 'SELECT COUNT(*), SUM(age) FROM t' | grep -qx '2,55'
SQL_PIPE_CASE_TEST_BLANK_CSV_LINES

run_case 'duplicate XML columns preserve the SQLite error message' <<'SQL_PIPE_CASE_XML_DUPLICATE'
message=$(printf '<rows><row><x>1</x><x>2</x></row></rows>' | ./zig-out/bin/sql-pipe -I xml 'SELECT * FROM t' 2>&1)
test "$?" -eq 3 && test "$message" = 'error: duplicate column name: x'
SQL_PIPE_CASE_XML_DUPLICATE
