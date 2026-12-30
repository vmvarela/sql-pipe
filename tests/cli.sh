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

# Integration test 3: max/min on REAL columns return numeric results
run_case 'test_real' <<'SQL_PIPE_CASE_TEST_REAL'
printf 'item,price\nA,9.99\nB,3.00\nC,12.50\n' | ./zig-out/bin/sql-pipe 'SELECT max(price), min(price) FROM t' | diff - <(printf '12.5,3.0\n')
SQL_PIPE_CASE_TEST_REAL

# Integration test 4: --help flag prints usage to stderr and exits 0
run_case 'test_help' <<'SQL_PIPE_CASE_TEST_HELP'
./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q 'Usage: sql-pipe'
SQL_PIPE_CASE_TEST_HELP

# The embedded skill must be the same installable Markdown file.
run_case 'test_skill' <<'SQL_PIPE_CASE_TEST_SKILL'
set -euo pipefail
./zig-out/bin/sql-pipe --skill | diff - skills/sql-pipe/SKILL.md
test -z "$(./zig-out/bin/sql-pipe --skill 2>&1 >/dev/null)"
help=$(./zig-out/bin/sql-pipe --help 2>&1)
grep -q -- '--skill' <<<"$help"
printf 'unused\n' | ./zig-out/bin/sql-pipe --skill | diff - skills/sql-pipe/SKILL.md
SQL_PIPE_CASE_TEST_SKILL

run_case 'test_skill_examples' <<'SQL_PIPE_CASE_TEST_SKILL_EXAMPLES'
set -euo pipefail
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --inspect columns | diff - <(printf 'name\nage\n')
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe 'SELECT name FROM t WHERE age > 27' | diff - <(printf 'Alice\n')
printf '[{"name":"Alice","score":95},{"name":"Bob","score":72}]\n' | ./zig-out/bin/sql-pipe -I json 'SELECT COUNT(*) FROM t WHERE score > 80' | diff - <(printf '1\n')
./zig-out/bin/sql-pipe --no-stdin tests/fixtures/orders.csv tests/fixtures/customers.csv 'SELECT c.name, SUM(o.amount) FROM orders o JOIN customers c ON o.customer_id = c.id GROUP BY c.name ORDER BY c.name' | diff - <(printf 'Alice,395.0\nBob,380.5\nCarol,195.25\n')
SQL_PIPE_CASE_TEST_SKILL_EXAMPLES

# Integration test 5: --version flag prints version to stderr and exits 0
run_case 'test_version' <<'SQL_PIPE_CASE_TEST_VERSION'
./zig-out/bin/sql-pipe --version 2>&1 >/dev/null | grep -q 'sql-pipe'
SQL_PIPE_CASE_TEST_VERSION

# Integration test 6: missing query exits with code 1
run_case 'test_missing_query' <<'SQL_PIPE_CASE_TEST_MISSING_QUERY'
./zig-out/bin/sql-pipe 2>/dev/null; test $? -eq 1
SQL_PIPE_CASE_TEST_MISSING_QUERY

# Integration test 7: SQL error exits with code 3 and prefixes with "error:"
run_case 'test_sql_error' <<'SQL_PIPE_CASE_TEST_SQL_ERROR'
msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe 'SELECT * FROM nonexistent' 2>&1 >/dev/null; echo "EXIT:$?"); echo "$msg" | grep -q '^error:' && echo "$msg" | grep -q 'EXIT:3'
SQL_PIPE_CASE_TEST_SQL_ERROR

# Integration test 13: default behavior (no flags) produces CSV without header
run_case 'test_default_no_header' <<'SQL_PIPE_CASE_TEST_DEFAULT_NO_HEADER'
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe 'SELECT name, age FROM t ORDER BY name' | diff - <(printf 'Alice,30\nBob,25\n')
SQL_PIPE_CASE_TEST_DEFAULT_NO_HEADER

# Integration test 18: duplicate column names emit warning to stderr
run_case 'test_dup_col_warning' <<'SQL_PIPE_CASE_TEST_DUP_COL_WARNING'
printf 'id,value,value\n1,a,b\n' | ./zig-out/bin/sql-pipe 'SELECT value_2 FROM t' 2>&1 >/dev/null | grep -q 'warning: duplicate column "value" renamed to "value_2"'
SQL_PIPE_CASE_TEST_DUP_COL_WARNING

# Integration test 19: duplicate column warning does not corrupt stdout
run_case 'test_dup_col_stdout' <<'SQL_PIPE_CASE_TEST_DUP_COL_STDOUT'
printf 'id,value,value\n1,a,b\n' | ./zig-out/bin/sql-pipe 'SELECT value_2 FROM t' 2>/dev/null | diff - <(printf 'b\n')
SQL_PIPE_CASE_TEST_DUP_COL_STDOUT

# Integration test 19b: generated rename colliding with an explicit name stays unique (Issue #233)
run_case 'test_dup_col_collision' <<'SQL_PIPE_CASE_TEST_DUP_COL_COLLISION'
printf 'a,a,a_2\n1,2,3\n' | ./zig-out/bin/sql-pipe --columns 2>/dev/null | diff - <(printf 'a\na_2\na_2_2\n')
SQL_PIPE_CASE_TEST_DUP_COL_COLLISION

# Integration test 20: --max-rows under limit succeeds
run_case 'test_max_rows_under' <<'SQL_PIPE_CASE_TEST_MAX_ROWS_UNDER'
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --max-rows 5 'SELECT name FROM t ORDER BY name' | diff - <(printf 'Alice\nBob\n')
SQL_PIPE_CASE_TEST_MAX_ROWS_UNDER

# Integration test 22: --max-rows 0 exits 1 with error message
run_case 'test_max_rows_zero' <<'SQL_PIPE_CASE_TEST_MAX_ROWS_ZERO'
msg=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --max-rows 0 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --max-rows must be a positive integer' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_MAX_ROWS_ZERO

# Integration test 23: --max-rows=5 (equals form) succeeds
run_case 'test_max_rows_equals' <<'SQL_PIPE_CASE_TEST_MAX_ROWS_EQUALS'
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --max-rows=5 'SELECT name FROM t ORDER BY name' | diff - <(printf 'Alice\nBob\n')
SQL_PIPE_CASE_TEST_MAX_ROWS_EQUALS

# Integration test 24: --max-rows with non-numeric value exits 1
run_case 'test_max_rows_nan' <<'SQL_PIPE_CASE_TEST_MAX_ROWS_NAN'
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --max-rows abc 'SELECT * FROM t' 2>&1 >/dev/null; test $? -eq 1
SQL_PIPE_CASE_TEST_MAX_ROWS_NAN

# Integration test 26: SQL error on unknown column prints column list to stderr
run_case 'test_sql_error_col_list' <<'SQL_PIPE_CASE_TEST_SQL_ERROR_COL_LIST'
msg=$(printf 'id,amount,region\n1,100,east\n' | ./zig-out/bin/sql-pipe 'SELECT revenue FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'no such column: revenue' \
  && echo "$msg" | grep -q 'table "t" has columns: id, amount, region' \
  && echo "$msg" | grep -q 'EXIT:3'
SQL_PIPE_CASE_TEST_SQL_ERROR_COL_LIST

# Integration test 27: SQL error on near-miss column name prints "did you mean" hint
run_case 'test_sql_error_hint' <<'SQL_PIPE_CASE_TEST_SQL_ERROR_HINT'
msg=$(printf 'id,amount,region\n1,100,east\n' | ./zig-out/bin/sql-pipe 'SELECT amout FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'hint: did you mean "amount"' && echo "$msg" | grep -q 'EXIT:3'
SQL_PIPE_CASE_TEST_SQL_ERROR_HINT

# Integration test 29: --verbose prints "Loaded <n> rows" to stderr
run_case 'test_verbose_count' <<'SQL_PIPE_CASE_TEST_VERBOSE_COUNT'
printf 'name,age\nAlice,30\nBob,25\nCarol,35\n' | ./zig-out/bin/sql-pipe --verbose 'SELECT COUNT(*) FROM t' 2>&1 >/dev/null | grep -q 'Loaded 3 rows'
SQL_PIPE_CASE_TEST_VERBOSE_COUNT

# Integration test 30: --verbose formats thousands separator (e.g. 1,000 not 1000)
run_case 'test_verbose_thousands' <<'SQL_PIPE_CASE_TEST_VERBOSE_THOUSANDS'
{ printf 'n\n'; seq 1 1000; } | ./zig-out/bin/sql-pipe --verbose 'SELECT COUNT(*) FROM t' 2>&1 >/dev/null | grep -q 'Loaded 1,000 rows'
SQL_PIPE_CASE_TEST_VERBOSE_THOUSANDS

# Integration test 31: without --verbose, row count is NOT printed to stderr (non-TTY)
# Note: `2>&1 >/dev/null` redirects stderr to the subshell's stdout (captured in $out),
#       then redirects stdout to /dev/null. The TTY check suppresses the count in this
#       non-interactive context, so $out should be empty.
run_case 'test_no_verbose_silent' <<'SQL_PIPE_CASE_TEST_NO_VERBOSE_SILENT'
out=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe 'SELECT * FROM t' 2>&1 >/dev/null)
test -z "$out"
SQL_PIPE_CASE_TEST_NO_VERBOSE_SILENT

# Integration test 32: -v is an alias for --verbose
run_case 'test_verbose_short' <<'SQL_PIPE_CASE_TEST_VERBOSE_SHORT'
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -v 'SELECT * FROM t' 2>&1 >/dev/null | grep -q 'Loaded 1 rows'
SQL_PIPE_CASE_TEST_VERBOSE_SHORT

# Integration test 33: --columns prints column names one per line and exits 0
run_case 'test_columns_basic' <<'SQL_PIPE_CASE_TEST_COLUMNS_BASIC'
printf 'id,region,amount\n1,east,100\n' | ./zig-out/bin/sql-pipe --columns | diff - <(printf 'id\nregion\namount\n')
SQL_PIPE_CASE_TEST_COLUMNS_BASIC

# Integration test 34: --columns --verbose prints "name TYPE" lines
run_case 'test_columns_verbose' <<'SQL_PIPE_CASE_TEST_COLUMNS_VERBOSE'
printf 'id,name,amount\n1,Alice,3.14\n2,Bob,2.72\n' | ./zig-out/bin/sql-pipe --columns --verbose | diff - <(printf 'id INTEGER\nname TEXT\namount REAL\n')
SQL_PIPE_CASE_TEST_COLUMNS_VERBOSE

# Integration test 35: --columns works with --delimiter
run_case 'test_columns_delimiter' <<'SQL_PIPE_CASE_TEST_COLUMNS_DELIMITER'
printf 'a|b|c\n1|2|3\n' | ./zig-out/bin/sql-pipe --columns -d '|' | diff - <(printf 'a\nb\nc\n')
SQL_PIPE_CASE_TEST_COLUMNS_DELIMITER

# Integration test 37: --columns with a non-file positional arg exits 2 with error
run_case 'test_columns_with_query' <<'SQL_PIPE_CASE_TEST_COLUMNS_WITH_QUERY'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --columns 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_COLUMNS_WITH_QUERY

# Integration test 39: --columns --verbose with header-only (no data rows) → all TEXT
run_case 'test_columns_verbose_no_data' <<'SQL_PIPE_CASE_TEST_COLUMNS_VERBOSE_NO_DATA'
printf 'id,name\n' | ./zig-out/bin/sql-pipe --columns --verbose | diff - <(printf 'id TEXT\nname TEXT\n')
SQL_PIPE_CASE_TEST_COLUMNS_VERBOSE_NO_DATA

# Integration test 41: -v is a valid alias for --verbose with --columns
run_case 'test_columns_short_verbose' <<'SQL_PIPE_CASE_TEST_COLUMNS_SHORT_VERBOSE'
printf 'id,name\n1,Alice\n' | ./zig-out/bin/sql-pipe --columns -v | diff - <(printf 'id INTEGER\nname TEXT\n')
SQL_PIPE_CASE_TEST_COLUMNS_SHORT_VERBOSE

# Integration test 71: --silent suppresses row count output to stderr
run_case 'test_silent' <<'SQL_PIPE_CASE_TEST_SILENT'
out=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --silent 'SELECT name FROM t' 2>&1 >/dev/null)
test -z "$out"
SQL_PIPE_CASE_TEST_SILENT

# Integration test 72: -s is an alias for --silent
run_case 'test_silent_short' <<'SQL_PIPE_CASE_TEST_SILENT_SHORT'
result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -s 'SELECT name FROM t')
expected=$(printf 'Alice\n')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_SILENT_SHORT

# Integration test 73: --silent combined with --verbose exits 1 with error
run_case 'test_silent_verbose_conflict' <<'SQL_PIPE_CASE_TEST_SILENT_VERBOSE_CONFLICT'
msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --silent --verbose 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --silent cannot be combined with --verbose' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_SILENT_VERBOSE_CONFLICT

# Integration test 74: --silent combined with -v exits 1 with error
run_case 'test_silent_v_conflict' <<'SQL_PIPE_CASE_TEST_SILENT_V_CONFLICT'
msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --silent -v 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --silent cannot be combined with --verbose' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_SILENT_V_CONFLICT

# Integration test 75: --validate on valid CSV prints OK summary and exits 0
run_case 'test_validate_ok' <<'SQL_PIPE_CASE_TEST_VALIDATE_OK'
result=$(printf 'id,name,amount\n1,Alice,3.14\n2,Bob,2.72\n' | ./zig-out/bin/sql-pipe --validate)
expected='OK: 2 rows, 3 columns (id INTEGER, name TEXT, amount REAL)'
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_VALIDATE_OK

# Integration test 76: --validate on malformed CSV exits 2
run_case 'test_validate_error' <<'SQL_PIPE_CASE_TEST_VALIDATE_ERROR'
msg=$(printf 'id,name\n"unterminated' | ./zig-out/bin/sql-pipe --validate 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'row 2: unterminated quoted field' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_VALIDATE_ERROR

# Integration test 78: --validate with a non-file positional arg exits 2
run_case 'test_validate_with_query' <<'SQL_PIPE_CASE_TEST_VALIDATE_WITH_QUERY'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --validate 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_VALIDATE_WITH_QUERY

# Integration test 85: --sample 3 outputs header + exactly 3 data rows to stdout
run_case 'test_sample_row_count' <<'SQL_PIPE_CASE_TEST_SAMPLE_ROW_COUNT'
result=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300\n4,south,400\n' \
    | ./zig-out/bin/sql-pipe --sample 3 2>/dev/null)
expected=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_SAMPLE_ROW_COUNT

# Integration test 86: schema block goes to stderr, not stdout
run_case 'test_sample_stdout_no_schema' <<'SQL_PIPE_CASE_TEST_SAMPLE_STDOUT_NO_SCHEMA'
stdout=$(printf 'id,name\n1,Alice\n2,Bob\n' | ./zig-out/bin/sql-pipe --sample 1 2>/dev/null)
echo "$stdout" | grep -qv '^#'
echo "$stdout" | grep -q 'id,name'
SQL_PIPE_CASE_TEST_SAMPLE_STDOUT_NO_SCHEMA

# Integration test 87: schema block appears on stderr with correct header
run_case 'test_sample_stderr_schema' <<'SQL_PIPE_CASE_TEST_SAMPLE_STDERR_SCHEMA'
stderr=$(printf 'id,amount,name\n1,3.14,Alice\n' | ./zig-out/bin/sql-pipe --sample 1 2>&1 >/dev/null)
echo "$stderr" | grep -q '^# Schema (3 columns):' \
    && echo "$stderr" | grep -q 'id.*INTEGER' \
    && echo "$stderr" | grep -q 'amount.*REAL' \
    && echo "$stderr" | grep -q 'name.*TEXT'
SQL_PIPE_CASE_TEST_SAMPLE_STDERR_SCHEMA

# Integration test 88: --sample=n (equals syntax) works
run_case 'test_sample_equals_syntax' <<'SQL_PIPE_CASE_TEST_SAMPLE_EQUALS_SYNTAX'
result=$(printf 'a,b\n1,2\n3,4\n5,6\n' | ./zig-out/bin/sql-pipe --sample=2 2>/dev/null)
expected=$(printf 'a,b\n1,2\n3,4')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_SAMPLE_EQUALS_SYNTAX

# Integration test 89: --sample 0 exits 1 with error message
run_case 'test_sample_zero' <<'SQL_PIPE_CASE_TEST_SAMPLE_ZERO'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 0 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error:' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_SAMPLE_ZERO

# Integration test 90: --sample with a non-file positional arg exits 2
run_case 'test_sample_with_query' <<'SQL_PIPE_CASE_TEST_SAMPLE_WITH_QUERY'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 5 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_SAMPLE_WITH_QUERY

# Integration test 94: --sample with fewer rows than n outputs only available rows
run_case 'test_sample_fewer_rows' <<'SQL_PIPE_CASE_TEST_SAMPLE_FEWER_ROWS'
result=$(printf 'x,y\n10,20\n' | ./zig-out/bin/sql-pipe --sample 50 2>/dev/null)
expected=$(printf 'x,y\n10,20')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_SAMPLE_FEWER_ROWS

# Integration test 237-1: --inspect sample 2 consumes the count (exact stdout, exit 0, schema on stderr, no deprecation warning)
run_case 'test_inspect_sample_count' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_COUNT'
result=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300\n4,south,400\n' \
    | ./zig-out/bin/sql-pipe --inspect sample 2 2>/dev/null) || exit 1
expected=$(printf 'id,region,amount\n1,east,100\n2,west,200')
[ "$result" = "$expected" ] || exit 1
stderr=$(printf 'id,region\n1,east\n' | ./zig-out/bin/sql-pipe --inspect sample 1 2>&1 >/dev/null)
echo "$stderr" | grep -q '^# Schema (2 columns):' || exit 1
! echo "$stderr" | grep -q 'deprecated' || exit 1
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_COUNT

# Integration test 237-2: --inspect=sample 2 consumes the count
run_case 'test_inspect_equals_sample_count' <<'SQL_PIPE_CASE_TEST_INSPECT_EQUALS_SAMPLE_COUNT'
result=$(printf 'id,region,amount\n1,east,100\n2,west,200\n3,north,300\n4,south,400\n' \
    | ./zig-out/bin/sql-pipe --inspect=sample 2 2>/dev/null) || exit 1
expected=$(printf 'id,region,amount\n1,east,100\n2,west,200')
[ "$result" = "$expected" ] || exit 1
SQL_PIPE_CASE_TEST_INSPECT_EQUALS_SAMPLE_COUNT

# Integration test 237-6: zero count is a usage error (exit exactly 1) for both syntaxes
run_case 'test_inspect_sample_zero' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_ZERO'
for form in '--inspect sample 0' '--inspect=sample 0'; do
  result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe $form 2>/dev/null)
  rc=$?
  [ "$rc" = 1 ] || exit 1
  [ -z "$result" ] || exit 1
done
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --inspect sample 0 2>&1 >/dev/null)
echo "$msg" | grep -q 'positive integer' || exit 1
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_ZERO

# Integration test 237-9: --sample aliases keep working (count, warning); canonical form does not warn
run_case 'test_inspect_sample_aliases_compat' <<'SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_ALIASES_COMPAT'
result=$(printf 'a,b\n1,2\n3,4\n5,6\n' | ./zig-out/bin/sql-pipe --sample 2 2>/dev/null) || exit 1
expected=$(printf 'a,b\n1,2\n3,4')
[ "$result" = "$expected" ] || exit 1
result=$(printf 'a,b\n1,2\n3,4\n5,6\n' | ./zig-out/bin/sql-pipe --sample=2 2>/dev/null) || exit 1
[ "$result" = "$expected" ] || exit 1
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 1 2>&1 >/dev/null)
echo "$msg" | grep -q 'warning: --sample is deprecated' || exit 1
SQL_PIPE_CASE_TEST_INSPECT_SAMPLE_ALIASES_COMPAT

# Integration test 97: empty delimiter string exits 1 with error
run_case 'test_delimiter_empty_error' <<'SQL_PIPE_CASE_TEST_DELIMITER_EMPTY_ERROR'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe -d '' 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_DELIMITER_EMPTY_ERROR

# Integration test 98: delimiter longer than 8 chars exits 1 with error
run_case 'test_delimiter_too_long_error' <<'SQL_PIPE_CASE_TEST_DELIMITER_TOO_LONG_ERROR'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe -d '123456789' 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_DELIMITER_TOO_LONG_ERROR

# Integration test 140: ISO date column is stored and queryable as YYYY-MM-DD text
run_case 'test_date_iso' <<'SQL_PIPE_CASE_TEST_DATE_ISO'
result=$(printf 'id,dob\n1,2024-01-15\n2,1999-12-31\n' \
    | ./zig-out/bin/sql-pipe "SELECT dob FROM t WHERE id=1")
[ "$result" = "2024-01-15" ]
SQL_PIPE_CASE_TEST_DATE_ISO

# Integration test 141: ISO date column supports SQLite date() function
run_case 'test_date_iso_func' <<'SQL_PIPE_CASE_TEST_DATE_ISO_FUNC'
result=$(printf 'id,dob\n1,2024-01-15\n' \
    | ./zig-out/bin/sql-pipe "SELECT date(dob) FROM t")
[ "$result" = "2024-01-15" ]
SQL_PIPE_CASE_TEST_DATE_ISO_FUNC

# Integration test 142: EU-dash date (DD-MM-YYYY) normalized to ISO on insert
run_case 'test_date_eu_dash' <<'SQL_PIPE_CASE_TEST_DATE_EU_DASH'
result=$(printf 'id,dob\n1,15-01-2024\n2,31-12-1999\n' \
    | ./zig-out/bin/sql-pipe "SELECT dob FROM t ORDER BY dob")
expected=$(printf '1999-12-31\n2024-01-15')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_DATE_EU_DASH

# Integration test 143: EU-slash date (DD/MM/YYYY) detected when d1 > 12
run_case 'test_date_eu_slash' <<'SQL_PIPE_CASE_TEST_DATE_EU_SLASH'
result=$(printf 'id,dob\n1,15/01/2024\n2,31/12/1999\n' \
    | ./zig-out/bin/sql-pipe "SELECT dob FROM t ORDER BY dob")
expected=$(printf '1999-12-31\n2024-01-15')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_DATE_EU_SLASH

# Integration test 144: US-slash date (MM/DD/YYYY) detected when d2 > 12
run_case 'test_date_us_slash' <<'SQL_PIPE_CASE_TEST_DATE_US_SLASH'
result=$(printf 'id,dob\n1,01/15/2024\n2,12/31/1999\n' \
    | ./zig-out/bin/sql-pipe "SELECT dob FROM t ORDER BY dob")
expected=$(printf '1999-12-31\n2024-01-15')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_DATE_US_SLASH

# Integration test 145: ambiguous slash date (both ≤ 12) → TEXT, no normalization
run_case 'test_date_slash_ambiguous' <<'SQL_PIPE_CASE_TEST_DATE_SLASH_AMBIGUOUS'
result=$(printf 'id,dob\n1,05/06/2024\n' \
    | ./zig-out/bin/sql-pipe "SELECT dob FROM t")
[ "$result" = "05/06/2024" ]
SQL_PIPE_CASE_TEST_DATE_SLASH_AMBIGUOUS

# Integration test 150: --columns --verbose shows DATE for date column
run_case 'test_columns_date_type' <<'SQL_PIPE_CASE_TEST_COLUMNS_DATE_TYPE'
result=$(printf 'id,dob\n1,2024-01-15\n' \
    | ./zig-out/bin/sql-pipe --columns --verbose)
echo "$result" | grep -q "dob DATE"
SQL_PIPE_CASE_TEST_COLUMNS_DATE_TYPE

# Integration test 152: --validate shows DATE in schema summary
run_case 'test_validate_date_type' <<'SQL_PIPE_CASE_TEST_VALIDATE_DATE_TYPE'
result=$(printf 'id,dob\n1,2024-01-15\n2,1999-12-31\n' \
    | ./zig-out/bin/sql-pipe --validate)
echo "$result" | grep -q "dob DATE"
SQL_PIPE_CASE_TEST_VALIDATE_DATE_TYPE

# Integration test 153: date column supports ORDER BY (ISO sort = chronological)
run_case 'test_date_order_by' <<'SQL_PIPE_CASE_TEST_DATE_ORDER_BY'
result=$(printf 'name,dob\nBob,15-01-1990\nAlice,20-03-1985\nCarol,01-07-1992\n' \
    | ./zig-out/bin/sql-pipe "SELECT name FROM t ORDER BY dob")
expected=$(printf 'Alice\nBob\nCarol')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_DATE_ORDER_BY

# Integration test 155g: File with no extension uses default CSV format
run_case 'test_file_no_ext' <<'SQL_PIPE_CASE_TEST_FILE_NO_EXT'
dir=$(mktemp -d)
printf 'name,age\nAlice,30\n' > "$dir/mydata"
result=$(./zig-out/bin/sql-pipe "$dir/mydata" 'SELECT name FROM mydata')
rm -rf "$dir"
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_FILE_NO_EXT

# Integration test 157f: Error case — file doesn't exist
run_case 'test_f_flag_not_found' <<'SQL_PIPE_CASE_TEST_F_FLAG_NOT_FOUND'
msg=$(./zig-out/bin/sql-pipe -f /tmp/nonexistent_query_file.sql 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q "cannot read query file" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_F_FLAG_NOT_FOUND

# Integration test 157g: Error case — empty query file
run_case 'test_f_flag_empty' <<'SQL_PIPE_CASE_TEST_F_FLAG_EMPTY'
dir=$(mktemp -d)
printf '' > "$dir/empty.sql"
msg=$(./zig-out/bin/sql-pipe -f "$dir/empty.sql" 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q "query file.*is empty" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_F_FLAG_EMPTY

# Integration test 157h: Error case — whitespace-only query file
run_case 'test_f_flag_whitespace' <<'SQL_PIPE_CASE_TEST_F_FLAG_WHITESPACE'
dir=$(mktemp -d)
printf '  \n\t  \n' > "$dir/ws.sql"
msg=$(./zig-out/bin/sql-pipe -f "$dir/ws.sql" 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q "query file.*is empty" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_F_FLAG_WHITESPACE

# Integration test 157l: Error case — multiple -f flags
run_case 'test_f_flag_multiple' <<'SQL_PIPE_CASE_TEST_F_FLAG_MULTIPLE'
dir=$(mktemp -d)
printf 'SELECT 1' > "$dir/q1.sql"
printf 'SELECT 2' > "$dir/q2.sql"
msg=$(./zig-out/bin/sql-pipe -f "$dir/q1.sql" -f "$dir/q2.sql" 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q "only one -f/--file" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_F_FLAG_MULTIPLE

# Integration test 176b: --schema shows inferred column types
run_case 'test_schema_types' <<'SQL_PIPE_CASE_TEST_SCHEMA_TYPES'
result=$(printf 'id,name,amount,ts\n1,Alice,3.14,2024-01-15\n' | ./zig-out/bin/sql-pipe --schema)
echo "$result" | grep -q '"id" INTEGER' && echo "$result" | grep -q '"name" TEXT' && echo "$result" | grep -q '"amount" REAL' && echo "$result" | grep -q '"ts" TEXT'
SQL_PIPE_CASE_TEST_SCHEMA_TYPES

# Integration test 176c: --schema outputs semicolon-terminated DDL
run_case 'test_schema_semicolon' <<'SQL_PIPE_CASE_TEST_SCHEMA_SEMICOLON'
result=$(printf 'x,y\n1,2\n' | ./zig-out/bin/sql-pipe --schema)
echo "$result" | grep -q ';$'
SQL_PIPE_CASE_TEST_SCHEMA_SEMICOLON

# Integration test: --schema ignores --max-rows (regression test for PR 213)
# Should show all 5 rows in schema even with --max-rows 2
run_case 'test_schema_ignores_max_rows' <<'SQL_PIPE_CASE_TEST_SCHEMA_IGNORES_MAX_ROWS'
result=$(printf 'id,val\n1,10\n2,20\n3,30\n4,40\n5,50\n' | ./zig-out/bin/sql-pipe --schema --max-rows 2)
echo "$result" | grep -q 'INTEGER'
SQL_PIPE_CASE_TEST_SCHEMA_IGNORES_MAX_ROWS

# Integration test 176m: --schema with a non-file positional arg exits 2 (tried as file)
run_case 'test_schema_excl_query' <<'SQL_PIPE_CASE_TEST_SCHEMA_EXCL_QUERY'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --schema 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_SCHEMA_EXCL_QUERY

# Integration test 156b: --no-table forces CSV output
run_case 'test_no_table' <<'SQL_PIPE_CASE_TEST_NO_TABLE'
result=$(printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe --no-table 'SELECT * FROM t')
expected=$(printf 'Alice,30\nBob,25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NO_TABLE

# Integration test: --stats on basic CSV with mixed types
run_case 'test_stats_basic' <<'SQL_PIPE_CASE_TEST_STATS_BASIC'
result=$(printf 'id,amount,region\n1,100,east\n2,200,west\n3,300,north\n' | ./zig-out/bin/sql-pipe --stats 2>/dev/null)
echo "$result" | grep -q 'id' && echo "$result" | grep -q 'INTEGER' && echo "$result" | grep -q 'region.*TEXT'
SQL_PIPE_CASE_TEST_STATS_BASIC

# Integration test: --stats ignores --max-rows (regression test for PR 213)
# Should show stats for all 5 rows even with --max-rows 2
run_case 'test_stats_ignores_max_rows' <<'SQL_PIPE_CASE_TEST_STATS_IGNORES_MAX_ROWS'
result=$(printf 'id,val\n1,10\n2,20\n3,30\n4,40\n5,50\n' | ./zig-out/bin/sql-pipe --stats --max-rows 2 2>/dev/null)
echo "$result" | grep -q '5' && echo "$result" | grep -q '30'
SQL_PIPE_CASE_TEST_STATS_IGNORES_MAX_ROWS

# Integration test: --profile alias works
run_case 'test_stats_alias' <<'SQL_PIPE_CASE_TEST_STATS_ALIAS'
result=$(printf 'name,score\nAlice,95.5\nBob,87.3\n' | ./zig-out/bin/sql-pipe --profile 2>/dev/null)
echo "$result" | grep -q 'Alice' && echo "$result" | grep -q '91.4'
SQL_PIPE_CASE_TEST_STATS_ALIAS

# Integration test: --stats cannot be combined with query argument (-f)
run_case 'test_stats_with_query' <<'SQL_PIPE_CASE_TEST_STATS_WITH_QUERY'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --stats -f /dev/null 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with a query argument' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_STATS_WITH_QUERY

# Integration test: --stats with REAL columns
run_case 'test_stats_real' <<'SQL_PIPE_CASE_TEST_STATS_REAL'
result=$(printf 'item,price\nA,9.99\nB,3.00\nC,12.50\n' | ./zig-out/bin/sql-pipe --stats 2>/dev/null)
echo "$result" | grep -q 'REAL' && echo "$result" | grep -q '8.49666'
SQL_PIPE_CASE_TEST_STATS_REAL

# Integration test: --stats with custom delimiter
run_case 'test_stats_delimiter' <<'SQL_PIPE_CASE_TEST_STATS_DELIMITER'
result=$(printf 'a|b\n1|2\n3|4\n' | ./zig-out/bin/sql-pipe --stats -d '|' 2>/dev/null)
echo "$result" | grep -q 'INTEGER' && echo "$result" | grep -q '2.0'
SQL_PIPE_CASE_TEST_STATS_DELIMITER

# Integration test: --explain basic — prints plan to stderr, results to stdout, exit 0
run_case 'test_explain_basic' <<'SQL_PIPE_CASE_TEST_EXPLAIN_BASIC'
data='a,b\n1,2\n3,4\n'
stderr=$(printf "$data" | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' 2>&1 >/dev/null)
echo "$stderr" | grep -q 'QUERY PLAN:' || exit 1
stdout=$(printf "$data" | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' 2>/dev/null)
[ "$stdout" = "$(printf '1,2\n3,4')" ] || exit 1
SQL_PIPE_CASE_TEST_EXPLAIN_BASIC

# Integration test: --explain stdout not contaminated with "QUERY PLAN:"
run_case 'test_explain_stdout_clean' <<'SQL_PIPE_CASE_TEST_EXPLAIN_STDOUT_CLEAN'
result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' 2>/dev/null | grep -c 'QUERY' || true)
[ "$result" = "0" ]
SQL_PIPE_CASE_TEST_EXPLAIN_STDOUT_CLEAN

# Integration test: --explain exit code 0 on success
run_case 'test_explain_exit_0' <<'SQL_PIPE_CASE_TEST_EXPLAIN_EXIT_0'
printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM t' >/dev/null 2>&1
[ $? -eq 0 ]
SQL_PIPE_CASE_TEST_EXPLAIN_EXIT_0

# Integration test: --explain + --inspect modes → error exit 1
# (old --columns/--validate/--sample/--stats/--schema flags)
run_case 'test_explain_with_columns' <<'SQL_PIPE_CASE_TEST_EXPLAIN_WITH_COLUMNS'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --columns 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_EXPLAIN_WITH_COLUMNS

run_case 'test_explain_with_validate' <<'SQL_PIPE_CASE_TEST_EXPLAIN_WITH_VALIDATE'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --validate 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_EXPLAIN_WITH_VALIDATE

run_case 'test_explain_with_sample' <<'SQL_PIPE_CASE_TEST_EXPLAIN_WITH_SAMPLE'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --sample 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_EXPLAIN_WITH_SAMPLE

run_case 'test_explain_with_stats' <<'SQL_PIPE_CASE_TEST_EXPLAIN_WITH_STATS'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --stats 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --explain' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_EXPLAIN_WITH_STATS

# Integration test: --help contains --explain
run_case 'test_explain_help' <<'SQL_PIPE_CASE_TEST_EXPLAIN_HELP'
./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -- '--explain'
SQL_PIPE_CASE_TEST_EXPLAIN_HELP

# Integration test: --explain with nonexistent table → exit 3
run_case 'test_explain_nonexistent' <<'SQL_PIPE_CASE_TEST_EXPLAIN_NONEXISTENT'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain 'SELECT * FROM nonexistent' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: no such table' && echo "$msg" | grep -q 'EXIT:3'
SQL_PIPE_CASE_TEST_EXPLAIN_NONEXISTENT

# Integration test: --explain with -f/--file query
run_case 'test_explain_query_file' <<'SQL_PIPE_CASE_TEST_EXPLAIN_QUERY_FILE'
tmp=$(mktemp)
printf 'SELECT * FROM t' > "$tmp"
result=$(printf 'x\n1\n2\n' | ./zig-out/bin/sql-pipe -f "$tmp" --explain 2>/dev/null)
rm -f "$tmp"
[ "$result" = "$(printf '1\n2')" ]
SQL_PIPE_CASE_TEST_EXPLAIN_QUERY_FILE

# Integration test 175a: --completions bash generates valid output (contains compete)
run_case 'test_completions_bash' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_BASH'
./zig-out/bin/sql-pipe --completions bash | grep -q 'complete -F _sql-pipe sql-pipe'
SQL_PIPE_CASE_TEST_COMPLETIONS_BASH

# Integration test 175b: --completions zsh generates valid output (contains #compdef)
run_case 'test_completions_zsh' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_ZSH'
./zig-out/bin/sql-pipe --completions zsh | grep -q '#compdef sql-pipe'
SQL_PIPE_CASE_TEST_COMPLETIONS_ZSH

# Integration test 175c: --completions fish generates valid output (contains complete -c)
run_case 'test_completions_fish' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_FISH'
./zig-out/bin/sql-pipe --completions fish | grep -q 'complete -c sql-pipe'
SQL_PIPE_CASE_TEST_COMPLETIONS_FISH

# Integration test 175d: --completions with unknown shell exits 1
run_case 'test_completions_invalid' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_INVALID'
msg=$(./zig-out/bin/sql-pipe --completions invalid 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'unknown shell' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_COMPLETIONS_INVALID

# Integration test 175e: --completions without value exits 1
run_case 'test_completions_missing' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_MISSING'
./zig-out/bin/sql-pipe --completions 2>&1 >/dev/null; test $? -eq 1
SQL_PIPE_CASE_TEST_COMPLETIONS_MISSING

# Integration test 175f: --completions=zsh (equals syntax) works
run_case 'test_completions_equals' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_EQUALS'
./zig-out/bin/sql-pipe --completions=zsh | grep -q '_sql-pipe'
SQL_PIPE_CASE_TEST_COMPLETIONS_EQUALS

# Integration test 175g: --help contains --completions
run_case 'test_completions_help' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_HELP'
./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -- '--completions'
SQL_PIPE_CASE_TEST_COMPLETIONS_HELP

# Integration test 175h: Bash completion script has valid syntax
run_case 'test_completions_bash_syntax' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_BASH_SYNTAX'
script=$(./zig-out/bin/sql-pipe --completions bash)
# Define _init_completion stub and check syntax with bash -n
stub='_init_completion() { :; }; complete -F _sql-pipe sql-pipe; '"$script"';'
echo "$stub" | bash -n 2>&1 || exit 1
SQL_PIPE_CASE_TEST_COMPLETIONS_BASH_SYNTAX

# Integration test 175i: Zsh completion script has valid syntax and the
# -p/--param option brace-expands into real spec words (skip if zsh not available)
run_case 'test_completions_zsh_syntax' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_ZSH_SYNTAX'
set -euo pipefail
script=$(./zig-out/bin/sql-pipe --completions zsh)
if command -v zsh >/dev/null 2>&1; then
  echo "$script" | zsh -n 2>&1 || exit 1
  # Stub _arguments so sourcing the script prints the spec words it passes
  tmp=$(mktemp -d)
  { echo '_arguments() { print -rl -- "$@"; }'; echo "$script"; } > "$tmp/comp.zsh"
  expanded=$(zsh -f -c "source '$tmp/comp.zsh'" 2>/dev/null)
  rm -rf "$tmp"
  echo "$expanded" | grep -q -- '^\*-p+\['
  echo "$expanded" | grep -q -- '^\*--param=\['
  ! echo "$expanded" | grep -q -- '{-p+,--param=}'
fi
SQL_PIPE_CASE_TEST_COMPLETIONS_ZSH_SYNTAX

# Integration test 175j: Fish completion script has valid syntax (skip if fish not available)
run_case 'test_completions_fish_syntax' <<'SQL_PIPE_CASE_TEST_COMPLETIONS_FISH_SYNTAX'
script=$(./zig-out/bin/sql-pipe --completions fish)
if command -v fish >/dev/null 2>&1; then
  echo "$script" | fish --no-execute 2>&1 || exit 1
fi
SQL_PIPE_CASE_TEST_COMPLETIONS_FISH_SYNTAX

# Integration test 176: math functions — sqrt() works (SQLITE_ENABLE_MATH_FUNCTIONS)
run_case 'test_math_sqrt' <<'SQL_PIPE_CASE_TEST_MATH_SQRT'
printf 'x\n1\n' | ./zig-out/bin/sql-pipe 'SELECT sqrt(4)' | diff - <(printf '2.0\n')
SQL_PIPE_CASE_TEST_MATH_SQRT

# Integration test 179: --validate reports mismatched column counts
run_case 'test_validate_ragged' <<'SQL_PIPE_CASE_TEST_VALIDATE_RAGGED'
msg=$(printf 'a,b,c\n1,2,3\n4,5\n6,7,8\n' | ./zig-out/bin/sql-pipe --validate 2>&1) && echo "$msg" | grep -q 'warning:.*mismatched column counts'
SQL_PIPE_CASE_TEST_VALIDATE_RAGGED

# Integration test 180: leading-zero integers inferred as TEXT, not INTEGER
run_case 'test_leading_zero_text' <<'SQL_PIPE_CASE_TEST_LEADING_ZERO_TEXT'
printf 'code,val\n007,1\n008,2\n' | ./zig-out/bin/sql-pipe 'SELECT typeof(code), code FROM t' | diff - <(printf 'text,007\ntext,008\n')
SQL_PIPE_CASE_TEST_LEADING_ZERO_TEXT

# Integration test 184: default :memory: creates no file
run_case 'test_save_no_file' <<'SQL_PIPE_CASE_TEST_SAVE_NO_FILE'
tmp="/tmp/sql-pipe-test-184-$$.db"
rm -f "$tmp"
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe 'SELECT 1' >/dev/null
! [ -f "$tmp" ]
SQL_PIPE_CASE_TEST_SAVE_NO_FILE

# Integration test 197a: split form, equals forms, multiple params, last wins
run_case 'test_param_positive' <<'SQL_PIPE_CASE_TEST_PARAM_POSITIVE'
set -euo pipefail
bin=./zig-out/bin/sql-pipe
in=$'name,age\nAlice,30\nBob,25\n'
printf '%s' "$in" | "$bin" -p min=25 'SELECT name FROM t WHERE age >= :min ORDER BY name' | diff - <(printf 'Alice\nBob\n')
printf '%s' "$in" | "$bin" --param min=25 'SELECT name FROM t WHERE age >= :min ORDER BY name' | diff - <(printf 'Alice\nBob\n')
printf '%s' "$in" | "$bin" -p=min=25 'SELECT name FROM t WHERE age >= :min ORDER BY name' | diff - <(printf 'Alice\nBob\n')
printf '%s' "$in" | "$bin" --param=lo=25 --param=hi=31 'SELECT name FROM t WHERE age > :lo AND age < :hi' | diff - <(printf 'Alice\n')
# duplicate name: last value wins (first value would also match Bob)
printf '%s' "$in" | "$bin" -p min=25 -p min=30 'SELECT name FROM t WHERE age >= :min' | diff - <(printf 'Alice\n')
printf 'a\n1\n' | "$bin" -p x=5 -p y=2 'SELECT :x + :y FROM t' | diff - <(printf '7\n')
printf 'a\n1\n' | "$bin" -p 'x=5' 'SELECT typeof(:x) FROM t' | diff - <(printf 'text\n')
SQL_PIPE_CASE_TEST_PARAM_POSITIVE

# Integration test 197b: value splitting, empty value, unbound placeholder stays NULL
run_case 'test_param_values' <<'SQL_PIPE_CASE_TEST_PARAM_VALUES'
set -euo pipefail
bin=./zig-out/bin/sql-pipe
printf 'a\n1\n' | "$bin" -p 'eq=a=b' 'SELECT :eq FROM t' | diff - <(printf 'a=b\n')
printf 'a\n1\n' | "$bin" -p 'e=' 'SELECT :e FROM t' | diff - <(printf '\n')
printf 'a\n1\n' | "$bin" 'SELECT :unset IS NULL FROM t' | diff - <(printf '1\n')
# Expression comparisons may not coerce TEXT parameters numerically; CAST when needed
printf 'age\n30\n25\n' | "$bin" -p min=55 'SELECT SUM(age) >= :min FROM t' | diff - <(printf '0\n')
printf 'age\n30\n25\n' | "$bin" -p min=55 'SELECT SUM(age) >= CAST(:min AS INTEGER) FROM t' | diff - <(printf '1\n')
# value with spaces and single/double quotes is preserved exactly (equals the escaped SQL literal)
v="O'Brien \"X\" y"
lit="O''Brien \"X\" y"
printf 'a\n1\n' | "$bin" -p "x=$v" "SELECT :x = '$lit' FROM t" | diff - <(printf '1\n')
SQL_PIPE_CASE_TEST_PARAM_VALUES

# Integration test 197c: usage errors — missing '=', empty NAME, missing value (exit 1)
run_case 'test_param_usage' <<'SQL_PIPE_CASE_TEST_PARAM_USAGE'
set -euo pipefail
bin=./zig-out/bin/sql-pipe
msg=$("$bin" -p novalue 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
echo "$msg" | grep -q 'EXIT:1' || exit 1
msg=$("$bin" --param=x 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
echo "$msg" | grep -q 'EXIT:1' || exit 1
msg=$("$bin" -p '=x' 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
echo "$msg" | grep -q 'EXIT:1' || exit 1
msg=$("$bin" -p 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'requires NAME=VALUE' || exit 1
echo "$msg" | grep -q 'EXIT:1' || exit 1
SQL_PIPE_CASE_TEST_PARAM_USAGE

# Integration test 197d: unknown supplied parameter exits 3 with hint, value never echoed
run_case 'test_param_unknown' <<'SQL_PIPE_CASE_TEST_PARAM_UNKNOWN'
set -euo pipefail
bin=./zig-out/bin/sql-pipe
msg=$(printf 'a\n1\n' | "$bin" -p 'x=SECRETVAL' 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'no such parameter: :x' || exit 1
echo "$msg" | grep -q 'EXIT:3' || exit 1
if echo "$msg" | grep -q 'SECRETVAL'; then exit 1; fi
msg=$(printf 'a\n1\n' | "$bin" -p 'nmae=SECRETVAL' 'SELECT :name' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'hint: did you mean ":name"' || exit 1
echo "$msg" | grep -q 'EXIT:3' || exit 1
# @NAME placeholders are never suggested for -p names
msg=$(printf 'a\n1\n' | "$bin" -p 'foo=SECRETVAL' 'SELECT @foo, :fob' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'hint: did you mean ":fob"' || exit 1
echo "$msg" | grep -q 'EXIT:3' || exit 1
if echo "$msg" | grep -q '"@foo"'; then exit 1; fi
SQL_PIPE_CASE_TEST_PARAM_UNKNOWN
