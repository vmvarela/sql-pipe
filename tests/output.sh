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

run_table_writes() {
    local bin="$(pwd)/zig-out/bin/sql-pipe"
    local db mode output
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    db=$tmp/table.sqlite
    sql() {
        "$bin" --no-stdin --save "$db" "$@"
    }

    tty_sql() {
        if [[ $(uname -s) == Darwin ]]; then
            script -q /dev/null "$@" 2>&1
        else
            local command
            printf -v command '%q ' "$@"
            script -q -e -c "$command" /dev/null 2>&1
        fi
    }

    run_mode() {
        if [[ $mode == table ]]; then
            "$@" 2>&1
        else
            tty_sql "$@"
        fi
    }

    sql --table "CREATE TABLE q(x INTEGER CHECK(x > 0))"
    sql --table "INSERT INTO q VALUES (9)"
    output=$(sql --table "INSERT INTO q VALUES (7), (23) RETURNING x")
    [[ $(grep -cF '│  7 │' <<<"$output") -eq 1 ]]
    [[ $(grep -cF '│ 23 │' <<<"$output") -eq 1 ]]
    [[ $(sql "SELECT COUNT(*) FROM q WHERE x IN (7, 9, 23)") == "3" ]]

    output=$(sql --table "DELETE FROM q WHERE x = 7 RETURNING x")
    [[ $(grep -cF '│ 7 │' <<<"$output") -eq 1 ]]
    [[ $(sql "SELECT COUNT(*) FROM q WHERE x IN (9, 23)") == "2" ]]

    tty_sql "$bin" --no-stdin --save "$db" "CREATE TABLE tty_case(x)" >/dev/null
    output=$(tty_sql "$bin" --no-stdin --save "$db" "INSERT INTO q VALUES (11) RETURNING x")
    [[ $(grep -cF '│ 11 │' <<<"$output") -eq 1 ]]
    [[ $(sql "SELECT COUNT(*) FROM q") == "3" ]]
    [[ $(sql "SELECT COUNT(*) FROM sqlite_master WHERE name='tty_case'") == "1" ]]

    output=$(sql --table "SELECT 1 AS x")
    [[ "$output" == $'┌───┐\n│ x │\n├───┤\n│ 1 │\n└───┘' ]]

    if sql --table "INSERT INTO q VALUES (-1)" >"$tmp/out" 2>"$tmp/err"; then
        echo "expected CHECK constraint failure" >&2
        exit 1
    fi
    grep -qF "CHECK constraint failed" "$tmp/err"

    for mode in table tty; do
        if [[ $mode == table ]]; then
            command=("$bin" --no-stdin --save "$db" --table "DETACH DATABASE missing")
        else
            command=("$bin" --no-stdin --save "$db" "DETACH DATABASE missing")
        fi
        if run_mode "${command[@]}" >"$tmp/out"; then
            echo "expected DETACH failure in $mode mode" >&2
            exit 1
        fi
        grep -qF "no such database: missing" "$tmp/out"

        if [[ $mode == table ]]; then
            command=("$bin" --no-stdin --save "$db" --table "INSERT INTO q VALUES (-1) RETURNING x")
        else
            command=("$bin" --no-stdin --save "$db" "INSERT INTO q VALUES (-1) RETURNING x")
        fi
        if run_mode "${command[@]}" >"$tmp/out"; then
            echo "expected RETURNING constraint failure in $mode mode" >&2
            exit 1
        fi
        grep -qF "CHECK constraint failed" "$tmp/out"
    done

    [[ $(sql "SELECT COUNT(*) FROM q") == "3" ]]
}
if [[ ${1:-} == --table-writes ]]; then
    run_table_writes
    exit
fi

checksum_case() {
    local name=$1 kind=$2 input=$3 expected=$4
    shift 4
    local work err stdout output db checksum expected_hash actual_hash actual_file arg
    local output_file=false
    local -a args=()
    work=$(mktemp -d)
    err=$work/stderr
    stdout=$work/stdout
    output=$work/output
    db=$work/database
    for arg in "$@"; do
        case $arg in
            @OUTPUT@) args+=("$output"); output_file=true ;;
            @DATABASE@) args+=("$db") ;;
            *) args+=("$arg") ;;
        esac
    done
    case $kind in
        help)
            ./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -- '--checksum'
            rm -rf "$work"
            return
            ;;
        completions)
            ./zig-out/bin/sql-pipe --completions bash | grep -q -- '--checksum'
            rm -rf "$work"
            return
            ;;
    esac
    printf '%s' "$input" | ./zig-out/bin/sql-pipe "${args[@]}" >"$stdout" 2>"$err"
    case $kind in
        absent)
            ! grep -q 'checksum:' "$err"
            ;;
        present)
            grep -q 'checksum:' "$err"
            case $name in
                verbose) grep -q 'Loaded 3 rows' "$err" ;;
                explain) grep -q 'QUERY PLAN:' "$err" ;;
                save) [[ $(head -c 15 "$db") == "SQLite format 3" ]] ;;
                repl_multi) [[ $(grep -c 'checksum:' "$err") == 3 ]] ;;
            esac
            ;;
        match)
            checksum=$(grep 'checksum:' "$err" | sed 's/.*checksum: //')
            actual_file=$stdout
            if [[ $output_file == true ]]; then actual_file=$output; fi
            actual_hash=$(sha256sum "$actual_file" | awk '{print $1}')
            [[ $checksum == "$actual_hash" ]]
            if [[ $expected != __NO_EXPECTED_OUTPUT__ ]]; then
                expected_hash=$(printf '%s' "$expected" | sha256sum | awk '{print $1}')
                [[ $checksum == "$expected_hash" ]]
            fi
            ;;
        *) echo "unknown checksum test kind: $kind" >&2; return 1 ;;
    esac
    rm -rf "$work"
}


# Integration test 8: --delimiter "|" reads pipe-separated input; output is always CSV
run_case 'test_delimiter_pipe' <<'SQL_PIPE_CASE_TEST_DELIMITER_PIPE'
printf 'name|age\nAlice|30\nBob|25\n' | ./zig-out/bin/sql-pipe --delimiter '|' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
SQL_PIPE_CASE_TEST_DELIMITER_PIPE

# Integration test 9: --delimiter "\t" reads tab-separated input
run_case 'test_delimiter_tab' <<'SQL_PIPE_CASE_TEST_DELIMITER_TAB'
printf 'name\tage\nAlice\t30\nBob\t25\n' | ./zig-out/bin/sql-pipe --delimiter '\t' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
SQL_PIPE_CASE_TEST_DELIMITER_TAB

# Integration test 10: --tsv is an alias for --delimiter "\t"
run_case 'test_tsv' <<'SQL_PIPE_CASE_TEST_TSV'
printf 'name\tage\nAlice\t30\nBob\t25\n' | ./zig-out/bin/sql-pipe --tsv 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
SQL_PIPE_CASE_TEST_TSV

# Integration test 11: --header includes column names as the first output row
run_case 'test_header' <<'SQL_PIPE_CASE_TEST_HEADER'
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --header 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'name,age\nBob,25\nAlice,30\n')
SQL_PIPE_CASE_TEST_HEADER

# Integration test 12: --header combined with --delimiter (pipe-separated input, CSV output with header)
run_case 'test_header_delimiter' <<'SQL_PIPE_CASE_TEST_HEADER_DELIMITER'
printf 'name|age\nAlice|30\nBob|25\n' | ./zig-out/bin/sql-pipe --header --delimiter '|' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'name,age\nBob,25\nAlice,30\n')
SQL_PIPE_CASE_TEST_HEADER_DELIMITER

# Integration test 14: --json emits a JSON array of objects
run_case 'test_json' <<'SQL_PIPE_CASE_TEST_JSON'
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --json 'SELECT name, age FROM t ORDER BY age' | diff - <(printf '[{"name":"Bob","age":25},{"name":"Alice","age":30}]\n')
SQL_PIPE_CASE_TEST_JSON

# Integration test 15: --json NULL values are rendered as JSON null
run_case 'test_json_null' <<'SQL_PIPE_CASE_TEST_JSON_NULL'
exp='[{"name":"Alice","score":null},{"name":"Bob","score":9.5}]'
printf 'name,score\nAlice,\nBob,9.5\n' | ./zig-out/bin/sql-pipe --json 'SELECT name, score FROM t ORDER BY name' | diff - <(printf '%s\n' "$exp")
SQL_PIPE_CASE_TEST_JSON_NULL

# Integration test 16: --json empty result set produces []
run_case 'test_json_empty' <<'SQL_PIPE_CASE_TEST_JSON_EMPTY'
printf 'name,age\n' | ./zig-out/bin/sql-pipe --json 'SELECT * FROM t' | diff - <(printf '[]\n')
SQL_PIPE_CASE_TEST_JSON_EMPTY

# Integration test 17: --json is mutually exclusive with --header (exits 1)
run_case 'test_json_incompatible' <<'SQL_PIPE_CASE_TEST_JSON_INCOMPATIBLE'
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --json --header 'SELECT * FROM t'; test $? -eq 1
SQL_PIPE_CASE_TEST_JSON_INCOMPATIBLE

# Integration test 17b: --json is compatible with --delimiter (delimiter affects input only)
run_case 'test_json_with_delimiter' <<'SQL_PIPE_CASE_TEST_JSON_WITH_DELIMITER'
printf 'name;age\nAlice;30\nBob;25\n' | ./zig-out/bin/sql-pipe --json -d ';' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf '[{"name":"Bob","age":25},{"name":"Alice","age":30}]\n')
SQL_PIPE_CASE_TEST_JSON_WITH_DELIMITER

# Integration test 28: CSV parse error includes 1-based row number in message
run_case 'test_csv_row_number' <<'SQL_PIPE_CASE_TEST_CSV_ROW_NUMBER'
msg=$(printf 'name,age\n"unterminated' | ./zig-out/bin/sql-pipe 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'row 2: unterminated quoted field' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_CSV_ROW_NUMBER

# Integration test 36: --columns works with --tsv
run_case 'test_columns_tsv' <<'SQL_PIPE_CASE_TEST_COLUMNS_TSV'
printf 'col1\tcol2\tcol3\n' | ./zig-out/bin/sql-pipe --columns --tsv | diff - <(printf 'col1\ncol2\ncol3\n')
SQL_PIPE_CASE_TEST_COLUMNS_TSV

# Integration test 38: --columns --verbose with malformed CSV exits 2
run_case 'test_columns_verbose_bad_csv' <<'SQL_PIPE_CASE_TEST_COLUMNS_VERBOSE_BAD_CSV'
msg=$(printf 'a,b\n"unterminated' | ./zig-out/bin/sql-pipe --columns --verbose 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'row 2: unterminated quoted field' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_COLUMNS_VERBOSE_BAD_CSV

# Integration test 42: --output writes results to a file
run_case 'test_output_file' <<'SQL_PIPE_CASE_TEST_OUTPUT_FILE'
tmp=$(mktemp); printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --output "$tmp" 'SELECT name FROM t ORDER BY age'; diff "$tmp" <(printf 'Bob\nAlice\n'); rm -f "$tmp"
SQL_PIPE_CASE_TEST_OUTPUT_FILE

# Integration test 43: --output works with --json
run_case 'test_output_json' <<'SQL_PIPE_CASE_TEST_OUTPUT_JSON'
tmp=$(mktemp); printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --json --output "$tmp" 'SELECT * FROM t'; grep -q '"name":"Alice"' "$tmp"; rm -f "$tmp"
SQL_PIPE_CASE_TEST_OUTPUT_JSON

# Integration test 44: --output with missing parent directory exits 1 with error message
run_case 'test_output_bad_path' <<'SQL_PIPE_CASE_TEST_OUTPUT_BAD_PATH'
msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --output '/nonexistent/dir/file.csv' 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q "^error:" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_OUTPUT_BAD_PATH

# Integration test 45: --output works with --header
run_case 'test_output_header' <<'SQL_PIPE_CASE_TEST_OUTPUT_HEADER'
tmp=$(mktemp); printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --header --output "$tmp" 'SELECT name FROM t'; diff "$tmp" <(printf 'name\nAlice\n'); rm -f "$tmp"
SQL_PIPE_CASE_TEST_OUTPUT_HEADER

# Integration test 46: --output cannot be combined with --columns (exits 1 with error)
run_case 'test_output_with_columns' <<'SQL_PIPE_CASE_TEST_OUTPUT_WITH_COLUMNS'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --columns --output /tmp/out.csv 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_OUTPUT_WITH_COLUMNS

# Integration test 47: --output on SQL error flushes partial output before exit
run_case 'test_output_sql_error_flush' <<'SQL_PIPE_CASE_TEST_OUTPUT_SQL_ERROR_FLUSH'
tmp=$(mktemp)
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --header --output "$tmp" 'SELECT * FROM nonexistent_table' 2>/dev/null; test $? -eq 3
rm -f "$tmp"
SQL_PIPE_CASE_TEST_OUTPUT_SQL_ERROR_FLUSH

# Integration test: --output infers the output format from the file extension
run_case 'test_output_ext_infer' <<'SQL_PIPE_CASE_TEST_OUTPUT_EXT_INFER'
d=$(mktemp -d) && trap 'rm -rf "$d"' EXIT
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --output "$d/r.json" 'SELECT * FROM t' && diff "$d/r.json" <(printf '[{"name":"Alice","age":30}]\n') &&
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O tsv --output "$d/t.json" 'SELECT * FROM t' && diff "$d/t.json" <(printf 'Alice\t30\n') &&
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --output "$d/o.json" --output-format=tsv 'SELECT * FROM t' && diff "$d/o.json" <(printf 'Alice\t30\n') &&
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --output "$d/r.txt" 'SELECT * FROM t' && diff "$d/r.txt" <(printf 'Alice,30\n')
SQL_PIPE_CASE_TEST_OUTPUT_EXT_INFER

# Integration test 49: CSV input → JSON output (--json alias)
run_case 'test_csv_to_json' <<'SQL_PIPE_CASE_TEST_CSV_TO_JSON'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe --json 'SELECT name,age FROM t ORDER BY age')
expected=$(printf '[{"name":"Bob","age":25},{"name":"Alice","age":30}]\n')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_CSV_TO_JSON

# Integration test: compact root JSON objects load as one row and retain nested values
run_case 'test_json_root_object_input' <<'SQL_PIPE_CASE_TEST_JSON_ROOT_OBJECT_INPUT'
set -euo pipefail
json='{"page":7,"items":[{"name":"Ada","profile":{"team":"ops"}},{"name":"Lin","profile":{"team":"qa"}}]}'
result=$(printf '%s' "$json" \
    | ./zig-out/bin/sql-pipe -I json --max-rows 1 \
    "SELECT t.page, json_extract(j.value, '\$.name'), json_extract(j.value, '\$.profile.team') FROM t, json_each(t.items) AS j ORDER BY j.key")
expected=$(printf '7,Ada,ops\n7,Lin,qa')
[ "$result" = "$expected" ]
columns=$(printf '%s' "$json" | ./zig-out/bin/sql-pipe -I json --inspect columns)
[ "$columns" = "$(printf 'page\nitems')" ]
validation=$(printf '%s' "$json" | ./zig-out/bin/sql-pipe -I json --inspect validate)
[ "$validation" = 'OK: 1 rows, 2 columns (page TEXT, items TEXT)' ]
SQL_PIPE_CASE_TEST_JSON_ROOT_OBJECT_INPUT

# Integration test 50: CSV input → JSON output (--output-format json)
run_case 'test_output_format_json' <<'SQL_PIPE_CASE_TEST_OUTPUT_FORMAT_JSON'
result=$(printf 'name,age\nAlice,30\n' \
    | ./zig-out/bin/sql-pipe --output-format json 'SELECT * FROM t')
expected=$(printf '[{"name":"Alice","age":30}]\n')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_OUTPUT_FORMAT_JSON

# Integration test 51: CSV input → NDJSON output
run_case 'test_csv_to_ndjson' <<'SQL_PIPE_CASE_TEST_CSV_TO_NDJSON'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe --output-format ndjson 'SELECT name,age FROM t ORDER BY age')
expected=$(printf '{"name":"Bob","age":25}\n{"name":"Alice","age":30}\n')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_CSV_TO_NDJSON

# Integration test 53: NDJSON input → NDJSON output (-I / -O short flags)
run_case 'test_ndjson_roundtrip' <<'SQL_PIPE_CASE_TEST_NDJSON_ROUNDTRIP'
result=$(printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' \
    | ./zig-out/bin/sql-pipe -I ndjson -O ndjson 'SELECT name FROM t WHERE age > 26')
expected=$(printf '{"name":"Alice"}\n')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NDJSON_ROUNDTRIP

# Integration test 54: JSON input with null value
run_case 'test_json_null_value' <<'SQL_PIPE_CASE_TEST_JSON_NULL_VALUE'
result=$(printf '[{"name":"Alice","age":null}]' \
    | ./zig-out/bin/sql-pipe -I json -O json 'SELECT name, age FROM t')
expected=$(printf '[{"name":"Alice","age":null}]\n')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_JSON_NULL_VALUE

# Integration test 55: JSON input with boolean value (stored as 1/0)
run_case 'test_json_bool_value' <<'SQL_PIPE_CASE_TEST_JSON_BOOL_VALUE'
result=$(printf '[{"active":true},{"active":false}]' \
    | ./zig-out/bin/sql-pipe -I json 'SELECT active FROM t ORDER BY active')
expected=$(printf '0\n1')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_JSON_BOOL_VALUE

# Integration test 56: empty JSON array → no such table error (table not created)
run_case 'test_json_empty_array' <<'SQL_PIPE_CASE_TEST_JSON_EMPTY_ARRAY'
msg=$(printf '[]' | ./zig-out/bin/sql-pipe -I json 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'no such table' && echo "$msg" | grep -q 'EXIT:3'
SQL_PIPE_CASE_TEST_JSON_EMPTY_ARRAY

# Integration test 58: unknown output format → error exit 1
run_case 'test_bad_output_format' <<'SQL_PIPE_CASE_TEST_BAD_OUTPUT_FORMAT'
msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --output-format parquet 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'unknown output format' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_BAD_OUTPUT_FORMAT

# Integration test 59: --header with --output-format json → IncompatibleFlags error exit 1
run_case 'test_header_with_json_format' <<'SQL_PIPE_CASE_TEST_HEADER_WITH_JSON_FORMAT'
msg=$(printf 'a\n1\n' | ./zig-out/bin/sql-pipe --header --output-format json 'SELECT * FROM t' 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q 'error:' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_HEADER_WITH_JSON_FORMAT

# Integration test 64: --output-format tsv produces tab-separated output
run_case 'test_tsv_output_format' <<'SQL_PIPE_CASE_TEST_TSV_OUTPUT_FORMAT'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe --output-format tsv 'SELECT name,age FROM t ORDER BY age')
expected=$(printf 'Bob\t25\nAlice\t30')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_TSV_OUTPUT_FORMAT

# Integration test 65: -O tsv short flag is equivalent to --output-format tsv
run_case 'test_tsv_output_short' <<'SQL_PIPE_CASE_TEST_TSV_OUTPUT_SHORT'
result=$(printf 'name,age\nAlice,30\n' \
    | ./zig-out/bin/sql-pipe -O tsv 'SELECT name,age FROM t')
expected=$(printf 'Alice\t30')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_TSV_OUTPUT_SHORT

# Integration test 66: TSV roundtrip (-I tsv -O tsv)
run_case 'test_tsv_roundtrip' <<'SQL_PIPE_CASE_TEST_TSV_ROUNDTRIP'
result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' \
    | ./zig-out/bin/sql-pipe -I tsv -O tsv 'SELECT name,age FROM t ORDER BY name')
expected=$(printf 'Alice\t30\nBob\t25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_TSV_ROUNDTRIP

# Integration test 67: CSV input, TSV output (cross-format)
run_case 'test_csv_to_tsv' <<'SQL_PIPE_CASE_TEST_CSV_TO_TSV'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe -O tsv 'SELECT name,age FROM t ORDER BY name')
expected=$(printf 'Alice\t30\nBob\t25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_CSV_TO_TSV

# Integration test 68: --header works with --output-format tsv
run_case 'test_header_tsv_output' <<'SQL_PIPE_CASE_TEST_HEADER_TSV_OUTPUT'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe --header -O tsv 'SELECT name,age FROM t ORDER BY age')
expected=$(printf 'name\tage\nBob\t25\nAlice\t30')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_HEADER_TSV_OUTPUT

# Integration test 70: TSV input with a quoted field containing a tab
# The tab inside a quoted field is unescaped during TSV parsing;
# the resulting value (hello<tab>world) is written verbatim in CSV output
# because comma is the output delimiter, not tab.
run_case 'test_tsv_quoted_tab' <<'SQL_PIPE_CASE_TEST_TSV_QUOTED_TAB'
result=$(printf 'name\tnotes\nAlice\t"hello\tworld"\n' \
    | ./zig-out/bin/sql-pipe -I tsv 'SELECT name, notes FROM t')
expected=$(printf 'Alice,hello\tworld')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_TSV_QUOTED_TAB

# Integration test 77: --validate with custom delimiter
run_case 'test_validate_delimiter' <<'SQL_PIPE_CASE_TEST_VALIDATE_DELIMITER'
result=$(printf 'id|name|amount\n1|Alice|3.14\n' | ./zig-out/bin/sql-pipe --validate --delimiter '|')
expected='OK: 1 rows, 3 columns (id INTEGER, name TEXT, amount REAL)'
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_VALIDATE_DELIMITER

# Integration test 79: --validate on valid JSON array
run_case 'test_validate_json' <<'SQL_PIPE_CASE_TEST_VALIDATE_JSON'
result=$(printf '[{"id":1,"name":"Alice"},{"id":2,"name":"Bob"}]' \
  | ./zig-out/bin/sql-pipe --validate -I json)
expected='OK: 2 rows, 2 columns (id TEXT, name TEXT)'
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_VALIDATE_JSON

# Integration test 80: --validate on valid NDJSON
run_case 'test_validate_ndjson' <<'SQL_PIPE_CASE_TEST_VALIDATE_NDJSON'
result=$(printf '{"id":1,"name":"Alice"}\n{"id":2,"name":"Bob"}\n' \
  | ./zig-out/bin/sql-pipe --validate -I ndjson)
expected='OK: 2 rows, 2 columns (id TEXT, name TEXT)'
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_VALIDATE_NDJSON

# Integration test 81: --validate on invalid JSON exits 2
run_case 'test_validate_json_error' <<'SQL_PIPE_CASE_TEST_VALIDATE_JSON_ERROR'
msg=$(printf '[{"id":1, broken}]' | ./zig-out/bin/sql-pipe --validate -I json 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_VALIDATE_JSON_ERROR

# Integration test 82: --validate --output exits 1 with error
run_case 'test_validate_output_conflict' <<'SQL_PIPE_CASE_TEST_VALIDATE_OUTPUT_CONFLICT'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --validate --output /tmp/x 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_VALIDATE_OUTPUT_CONFLICT

# Integration test 84: --validate on invalid NDJSON exits 2
run_case 'test_validate_ndjson_error' <<'SQL_PIPE_CASE_TEST_VALIDATE_NDJSON_ERROR'
msg=$(printf '{"id":1}\n{broken}\n' | ./zig-out/bin/sql-pipe --validate -I ndjson 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_VALIDATE_NDJSON_ERROR

# Integration test 91: --sample combined with --output exits 1 with error
run_case 'test_sample_with_output' <<'SQL_PIPE_CASE_TEST_SAMPLE_WITH_OUTPUT'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --sample 5 --output /tmp/sp_test_out.csv 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_SAMPLE_WITH_OUTPUT

# Integration test 92: --sample works with --tsv input (output uses tab delimiter)
run_case 'test_sample_tsv' <<'SQL_PIPE_CASE_TEST_SAMPLE_TSV'
result=$(printf 'a\tb\n1\t2\n3\t4\n' | ./zig-out/bin/sql-pipe --sample 1 --tsv 2>/dev/null)
expected=$(printf 'a\tb\n1\t2')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_SAMPLE_TSV

# Integration test 95: 2-char delimiter (||) splits fields correctly
run_case 'test_delimiter_double_pipe' <<'SQL_PIPE_CASE_TEST_DELIMITER_DOUBLE_PIPE'
printf 'name||age\nAlice||30\nBob||25\n' | ./zig-out/bin/sql-pipe --delimiter '||' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
SQL_PIPE_CASE_TEST_DELIMITER_DOUBLE_PIPE

# Integration test 96: 3-char delimiter (;;;) splits fields correctly
run_case 'test_delimiter_three_char' <<'SQL_PIPE_CASE_TEST_DELIMITER_THREE_CHAR'
printf 'name;;;age\nAlice;;;30\nBob;;;25\n' | ./zig-out/bin/sql-pipe --delimiter ';;;' 'SELECT name, age FROM t ORDER BY age' | diff - <(printf 'Bob,25\nAlice,30\n')
SQL_PIPE_CASE_TEST_DELIMITER_THREE_CHAR

# Integration test 99: XML output format emits correct structure
run_case 'test_xml_output' <<'SQL_PIPE_CASE_TEST_XML_OUTPUT'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe --output-format xml 'SELECT * FROM t ORDER BY name')
expected=$(printf '<?xml version="1.0" encoding="UTF-8"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><name>Bob</name><age>25</age></row>\n</results>')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_XML_OUTPUT

# Integration test 101: XML roundtrip (xml in → xml out)
run_case 'test_xml_roundtrip' <<'SQL_PIPE_CASE_TEST_XML_ROUNDTRIP'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe -I xml -O xml 'SELECT * FROM t')
echo "$result" | grep -q '<name>Alice</name>' && echo "$result" | grep -q '<age>30</age>'
SQL_PIPE_CASE_TEST_XML_ROUNDTRIP

# Integration test 102: --columns with XML input lists column names
run_case 'test_xml_columns' <<'SQL_PIPE_CASE_TEST_XML_COLUMNS'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe -I xml --columns)
expected=$(printf 'name\nage')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_XML_COLUMNS

# Integration test 103: --validate with XML input prints summary
run_case 'test_xml_validate' <<'SQL_PIPE_CASE_TEST_XML_VALIDATE'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><name>Bob</name><age>25</age></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe -I xml --validate)
echo "$result" | grep -q 'OK: 2 rows'
SQL_PIPE_CASE_TEST_XML_VALIDATE

# Integration test 104: --xml-root and --xml-row customize element names for output
run_case 'test_xml_custom_elements' <<'SQL_PIPE_CASE_TEST_XML_CUSTOM_ELEMENTS'
result=$(printf 'name,age\nAlice,30\n' \
    | ./zig-out/bin/sql-pipe -O xml --xml-root data --xml-row record 'SELECT * FROM t')
echo "$result" | grep -q '<data>' && echo "$result" | grep -q '<record>' && echo "$result" | grep -q '</data>'
SQL_PIPE_CASE_TEST_XML_CUSTOM_ELEMENTS

# Integration test 106: NULL en output XML → elemento vacío, no "NULL"
run_case 'test_xml_null_output' <<'SQL_PIPE_CASE_TEST_XML_NULL_OUTPUT'
result=$(printf 'name\nAlice\n' \
    | ./zig-out/bin/sql-pipe -O xml 'SELECT name, NULL as age FROM t')
echo "$result" | grep -q '<age></age>'
SQL_PIPE_CASE_TEST_XML_NULL_OUTPUT

# Integration test 108: Root sin rows → error con "no row elements"
run_case 'test_xml_no_rows' <<'SQL_PIPE_CASE_TEST_XML_NO_ROWS'
msg=$(printf '<results></results>' | ./zig-out/bin/sql-pipe -I xml 'SELECT 1' 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q 'no row elements' && echo "$msg" | grep -qv 'EXIT:0'
SQL_PIPE_CASE_TEST_XML_NO_ROWS

# Integration test 109: --sample rechazado con XML → exit no-cero con mensaje claro
run_case 'test_xml_sample_rejected' <<'SQL_PIPE_CASE_TEST_XML_SAMPLE_REJECTED'
msg=$(printf '<r><row><a>1</a></row></r>' | ./zig-out/bin/sql-pipe -I xml --sample 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q 'sample' && echo "$msg" | grep -qv 'EXIT:0'
SQL_PIPE_CASE_TEST_XML_SAMPLE_REJECTED

# Integration test 110: Self-closing column → NULL en SQLite (SELECT devuelve vacío)
run_case 'test_xml_self_closing_null' <<'SQL_PIPE_CASE_TEST_XML_SELF_CLOSING_NULL'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name/><age>30</age></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe -I xml 'SELECT COALESCE(name, "NULL_VALUE") FROM t')
[ "$result" = "NULL_VALUE" ]
SQL_PIPE_CASE_TEST_XML_SELF_CLOSING_NULL

# Integration test 111: Columnas en orden distinto entre rows → bind-by-name correcto
run_case 'test_xml_column_order' <<'SQL_PIPE_CASE_TEST_XML_COLUMN_ORDER'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row><name>Alice</name><age>30</age></row>\n<row><age>25</age><name>Bob</name></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe -I xml 'SELECT name || ":" || age FROM t ORDER BY name')
[ "$result" = "$(printf 'Alice:30\nBob:25')" ]
SQL_PIPE_CASE_TEST_XML_COLUMN_ORDER

# Integration test 112: Atributos en elementos → ignorados, contenido preservado
run_case 'test_xml_attrs_ignored' <<'SQL_PIPE_CASE_TEST_XML_ATTRS_IGNORED'
result=$(printf '<?xml version="1.0"?>\n<results>\n<row id="1"><name class="primary">Alice</name></row>\n</results>\n' \
    | ./zig-out/bin/sql-pipe -I xml 'SELECT name FROM t')
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_XML_ATTRS_IGNORED

# Integration test 113: Float-as-integer → emitido como entero en XML
run_case 'test_xml_float_as_int' <<'SQL_PIPE_CASE_TEST_XML_FLOAT_AS_INT'
result=$(printf 'x\n1\n' | ./zig-out/bin/sql-pipe -O xml 'SELECT CAST(30.0 AS REAL) as val')
echo "$result" | grep -q '<val>30</val>'
SQL_PIPE_CASE_TEST_XML_FLOAT_AS_INT

# Integration test 114: --xml-root navigates nested XML for input (RSS-like structure)
run_case 'test_xml_nested_navigation' <<'SQL_PIPE_CASE_TEST_XML_NESTED_NAVIGATION'
doc='<feed><channel><title>My Feed</title><item><name>Alice</name><age>30</age></item><item><name>Bob</name><age>25</age></item></channel></feed>'
result=$(printf '%s' "$doc" \
    | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item \
    'SELECT name || ":" || age FROM t ORDER BY name')
[ "$result" = "$(printf 'Alice:30\nBob:25')" ]
SQL_PIPE_CASE_TEST_XML_NESTED_NAVIGATION

# Integration test 115: --xml-root / --xml-row with --validate counts only matching rows
run_case 'test_xml_nested_validate' <<'SQL_PIPE_CASE_TEST_XML_NESTED_VALIDATE'
doc='<feed><channel><title>T</title><item><val>1</val></item><item><val>2</val></item></channel></feed>'
result=$(printf '%s' "$doc" \
    | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item --validate)
echo "$result" | grep -q 'OK: 2 rows'
SQL_PIPE_CASE_TEST_XML_NESTED_VALIDATE

# Integration test 116: --xml-root alone (no --xml-row) navigates to container
run_case 'test_xml_root_alone' <<'SQL_PIPE_CASE_TEST_XML_ROOT_ALONE'
doc='<feed><data><row><name>Alice</name></row><row><name>Bob</name></row></data></feed>'
result=$(printf '%s' "$doc" \
    | ./zig-out/bin/sql-pipe -I xml --xml-root data 'SELECT name FROM t ORDER BY name')
[ "$result" = "$(printf 'Alice\nBob')" ]
SQL_PIPE_CASE_TEST_XML_ROOT_ALONE

# Integration test 117: --xml-row alone (no --xml-root) filters rows by tag
run_case 'test_xml_row_alone' <<'SQL_PIPE_CASE_TEST_XML_ROW_ALONE'
doc='<results><item><name>Alice</name></item><meta><x>1</x></meta><item><name>Bob</name></item></results>'
result=$(printf '%s' "$doc" \
    | ./zig-out/bin/sql-pipe -I xml --xml-row item 'SELECT name FROM t ORDER BY name')
[ "$result" = "$(printf 'Alice\nBob')" ]
SQL_PIPE_CASE_TEST_XML_ROW_ALONE

# Integration test 118: --xml-row with no matching elements exits non-zero with clear message
run_case 'test_xml_row_no_match' <<'SQL_PIPE_CASE_TEST_XML_ROW_NO_MATCH'
msg=$(printf '<results><row><name>Alice</name></row></results>' \
    | ./zig-out/bin/sql-pipe -I xml --xml-row wrong 'SELECT 1' 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q "'wrong'" && echo "$msg" | grep -q 'check --xml-row' && echo "$msg" | grep -qv 'EXIT:0'
SQL_PIPE_CASE_TEST_XML_ROW_NO_MATCH

# Integration test 119: --columns with --xml-root and --xml-row
run_case 'test_xml_columns_with_flags' <<'SQL_PIPE_CASE_TEST_XML_COLUMNS_WITH_FLAGS'
doc='<feed><channel><item><name>Alice</name><age>30</age></item></channel></feed>'
result=$(printf '%s' "$doc" \
    | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item --columns)
[ "$result" = "$(printf 'name\nage')" ]
SQL_PIPE_CASE_TEST_XML_COLUMNS_WITH_FLAGS

# Integration test 120: --xml-root matching the actual document root (fast path)
run_case 'test_xml_root_fast_path' <<'SQL_PIPE_CASE_TEST_XML_ROOT_FAST_PATH'
result=$(printf '<results><row><name>Alice</name></row></results>' \
    | ./zig-out/bin/sql-pipe -I xml --xml-root results 'SELECT name FROM t')
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_XML_ROOT_FAST_PATH

# Integration test 132: mismatched nested closing tag in XML column content → non-zero exit
run_case 'test_xml_mismatched_tags' <<'SQL_PIPE_CASE_TEST_XML_MISMATCHED_TAGS'
printf '<r><row><col><a>text</b></col></row></r>' \
    | ./zig-out/bin/sql-pipe -I xml 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
SQL_PIPE_CASE_TEST_XML_MISMATCHED_TAGS

# Integration test 133: --json-path navigates single-key nested JSON array
run_case 'test_json_path_single' <<'SQL_PIPE_CASE_TEST_JSON_PATH_SINGLE'
result=$(printf '{"data":[{"name":"Alice"},{"name":"Bob"}]}' \
    | ./zig-out/bin/sql-pipe -I json --json-path data 'SELECT name FROM t ORDER BY name')
[ "$result" = "$(printf 'Alice\nBob')" ]
SQL_PIPE_CASE_TEST_JSON_PATH_SINGLE

# Integration test 134: --json-path navigates multi-segment nested JSON path
run_case 'test_json_path_multi' <<'SQL_PIPE_CASE_TEST_JSON_PATH_MULTI'
result=$(printf '{"results":{"items":[{"id":1},{"id":2}]}}' \
    | ./zig-out/bin/sql-pipe -I json --json-path results.items 'SELECT id FROM t ORDER BY id')
[ "$result" = "$(printf '1\n2')" ]
SQL_PIPE_CASE_TEST_JSON_PATH_MULTI

# Integration test 135: --json-path with missing key exits non-zero
run_case 'test_json_path_missing_key' <<'SQL_PIPE_CASE_TEST_JSON_PATH_MISSING_KEY'
printf '{"data":[{"name":"Alice"}]}' \
    | ./zig-out/bin/sql-pipe -I json --json-path missing 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
SQL_PIPE_CASE_TEST_JSON_PATH_MISSING_KEY

# Integration test 136: --json-path targeting a non-array value exits non-zero
run_case 'test_json_path_non_array' <<'SQL_PIPE_CASE_TEST_JSON_PATH_NON_ARRAY'
printf '{"data":{"name":"Alice"}}' \
    | ./zig-out/bin/sql-pipe -I json --json-path data 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
SQL_PIPE_CASE_TEST_JSON_PATH_NON_ARRAY

# Integration test 137: --json-path with --columns lists columns from nested array
run_case 'test_json_path_columns' <<'SQL_PIPE_CASE_TEST_JSON_PATH_COLUMNS'
result=$(printf '{"feed":{"entry":[{"title":"T1","link":"L1"}]}}' \
    | ./zig-out/bin/sql-pipe -I json --json-path feed.entry --columns)
[ "$result" = "$(printf 'title\nlink')" ]
SQL_PIPE_CASE_TEST_JSON_PATH_COLUMNS

# Integration test 138: --json-path with --validate parses nested JSON array and prints summary
run_case 'test_json_path_validate' <<'SQL_PIPE_CASE_TEST_JSON_PATH_VALIDATE'
result=$(printf '{"data":[{"id":1,"name":"Alice"},{"id":2,"name":"Bob"}]}' \
    | ./zig-out/bin/sql-pipe -I json --json-path data --validate)
echo "$result" | grep -q "OK: 2 rows"
SQL_PIPE_CASE_TEST_JSON_PATH_VALIDATE

# Integration test 139: --json-path with non-json input format exits non-zero
run_case 'test_json_path_format_mismatch' <<'SQL_PIPE_CASE_TEST_JSON_PATH_FORMAT_MISMATCH'
printf 'name\nAlice\n' \
    | ./zig-out/bin/sql-pipe -I csv --json-path data 'SELECT * FROM t' 2>/dev/null; test $? -ne 0
SQL_PIPE_CASE_TEST_JSON_PATH_FORMAT_MISMATCH

run_case 'global JSON path works in either file order' <<'SQL_PIPE_CASE_JSON_PATH_FILES'
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
printf '%s\n' '{"items":[{"id":1,"total":42}]}' > "$dir/orders.json"
csv=tests/fixtures/customers.csv
query='SELECT name, total FROM customers JOIN orders USING (id)'
bin=./zig-out/bin/sql-pipe
[ "$("$bin" --json-path items "$csv" "$dir/orders.json" "$query")" = Alice,42 ]
[ "$("$bin" --json-path items "$dir/orders.json" "$csv" "$query")" = Alice,42 ]
SQL_PIPE_CASE_JSON_PATH_FILES

# Integration test 155a: Single file argument — query by table name
run_case 'test_file_single' <<'SQL_PIPE_CASE_TEST_FILE_SINGLE'
dir=$(mktemp -d)
printf 'name,amount\nAlice,150\nBob,80\nCarol,200\n' > "$dir/orders.csv"
result=$(./zig-out/bin/sql-pipe "$dir/orders.csv" 'SELECT name FROM orders WHERE amount > 100')
rm -rf "$dir"
[ "$result" = "$(printf 'Alice\nCarol')" ]
SQL_PIPE_CASE_TEST_FILE_SINGLE

# Integration test 155b: Multi-file join
run_case 'test_file_multi_join' <<'SQL_PIPE_CASE_TEST_FILE_MULTI_JOIN'
dir=$(mktemp -d)
printf 'id,name\n1,Alice\n2,Bob\n3,Carol\n' > "$dir/users.csv"
printf 'user_id,amount\n1,150\n2,80\n3,200\n1,50\n' > "$dir/orders.csv"
result=$(./zig-out/bin/sql-pipe "$dir/users.csv" "$dir/orders.csv" \
    'SELECT u.name, SUM(o.amount) FROM users u JOIN orders o ON u.id = o.user_id GROUP BY u.name ORDER BY u.name')
rm -rf "$dir"
expected=$(printf 'Alice,200\nBob,80\nCarol,200')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_FILE_MULTI_JOIN

# Integration test 155d: File with .tsv extension auto-detected as TSV
run_case 'test_file_tsv_ext' <<'SQL_PIPE_CASE_TEST_FILE_TSV_EXT'
dir=$(mktemp -d)
printf 'name\tage\nAlice\t30\nBob\t25\n' > "$dir/data.tsv"
result=$(./zig-out/bin/sql-pipe "$dir/data.tsv" 'SELECT name FROM data WHERE age > 27')
rm -rf "$dir"
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_FILE_TSV_EXT

# Integration test 155e: -- separator works
run_case 'test_file_dashdash' <<'SQL_PIPE_CASE_TEST_FILE_DASHDASH'
dir=$(mktemp -d)
printf 'x,y\n1,2\n' > "$dir/data.csv"
result=$(./zig-out/bin/sql-pipe -- "$dir/data.csv" 'SELECT y FROM data')
rm -rf "$dir"
[ "$result" = "2" ]
SQL_PIPE_CASE_TEST_FILE_DASHDASH

# Integration test 155f: Non-existent file argument exits 2
run_case 'test_file_not_found' <<'SQL_PIPE_CASE_TEST_FILE_NOT_FOUND'
msg=$(./zig-out/bin/sql-pipe /tmp/nonexistent_file_xyz.csv 'SELECT * FROM t' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: cannot open file' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_TEST_FILE_NOT_FOUND

# Integration test 157a: -f reads query from file, file arg for data
run_case 'test_f_flag_basic' <<'SQL_PIPE_CASE_TEST_F_FLAG_BASIC'
dir=$(mktemp -d)
printf 'name,age\nAlice,30\nBob,25\nCarol,35' > "$dir/data.csv"
printf 'SELECT name FROM data WHERE age > 27' > "$dir/query.sql"
result=$(./zig-out/bin/sql-pipe -f "$dir/query.sql" "$dir/data.csv")
rm -rf "$dir"
[ "$result" = "$(printf 'Alice\nCarol')" ]
SQL_PIPE_CASE_TEST_F_FLAG_BASIC

# Integration test 157c: --file long form
run_case 'test_file_flag_long' <<'SQL_PIPE_CASE_TEST_FILE_FLAG_LONG'
dir=$(mktemp -d)
printf 'name,age\nAlice,30\nBob,25\nCarol,35' > "$dir/data.csv"
printf 'SELECT name FROM data WHERE age > 27' > "$dir/query.sql"
result=$(./zig-out/bin/sql-pipe --file "$dir/query.sql" "$dir/data.csv")
rm -rf "$dir"
[ "$result" = "$(printf 'Alice\nCarol')" ]
SQL_PIPE_CASE_TEST_FILE_FLAG_LONG

# Integration test 157d: --file= equals form
run_case 'test_file_flag_equals' <<'SQL_PIPE_CASE_TEST_FILE_FLAG_EQUALS'
dir=$(mktemp -d)
printf 'name,age\nAlice,30\n' > "$dir/data.csv"
printf 'SELECT name FROM data' > "$dir/query.sql"
result=$(./zig-out/bin/sql-pipe --file="$dir/query.sql" "$dir/data.csv")
rm -rf "$dir"
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_FILE_FLAG_EQUALS

# Integration test 157e: -f= equals form
run_case 'test_f_flag_eq' <<'SQL_PIPE_CASE_TEST_F_FLAG_EQ'
dir=$(mktemp -d)
printf 'name,age\nAlice,30\n' > "$dir/data.csv"
printf 'SELECT name FROM data' > "$dir/query.sql"
result=$(./zig-out/bin/sql-pipe -f="$dir/query.sql" "$dir/data.csv")
rm -rf "$dir"
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_F_FLAG_EQ

# Integration test 157i: Error case — -f with --columns
run_case 'test_f_flag_columns' <<'SQL_PIPE_CASE_TEST_F_FLAG_COLUMNS'
dir=$(mktemp -d)
printf 'SELECT 1' > "$dir/q.sql"
printf 'name,age\nAlice,30' > "$dir/data.csv"
msg=$(./zig-out/bin/sql-pipe --columns -f "$dir/q.sql" "$dir/data.csv" 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q "cannot be combined with" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_F_FLAG_COLUMNS

# Integration test 157j: Error case — -f with --validate
run_case 'test_f_flag_validate' <<'SQL_PIPE_CASE_TEST_F_FLAG_VALIDATE'
dir=$(mktemp -d)
printf 'SELECT 1' > "$dir/q.sql"
printf 'name,age\nAlice,30' > "$dir/data.csv"
msg=$(./zig-out/bin/sql-pipe --validate -f "$dir/q.sql" "$dir/data.csv" 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q "cannot be combined with" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_F_FLAG_VALIDATE

# Integration test 157k: Error case — -f with --sample
run_case 'test_f_flag_sample' <<'SQL_PIPE_CASE_TEST_F_FLAG_SAMPLE'
dir=$(mktemp -d)
printf 'SELECT 1' > "$dir/q.sql"
printf 'name,age\nAlice,30' > "$dir/data.csv"
msg=$(./zig-out/bin/sql-pipe --sample -f "$dir/q.sql" "$dir/data.csv" 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q "cannot be combined with" && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_F_FLAG_SAMPLE

# Integration test 176d: --schema with single file argument
run_case 'test_schema_file' <<'SQL_PIPE_CASE_TEST_SCHEMA_FILE'
dir=$(mktemp -d)
printf 'name,age\nAlice,30\n' > "$dir/data.csv"
result=$(./zig-out/bin/sql-pipe "$dir/data.csv" --schema)
rm -rf "$dir"
echo "$result" | grep -q 'CREATE TABLE "data"'
SQL_PIPE_CASE_TEST_SCHEMA_FILE

# Integration test 176e: --schema with multiple file arguments
run_case 'test_schema_multi_file' <<'SQL_PIPE_CASE_TEST_SCHEMA_MULTI_FILE'
dir=$(mktemp -d)
printf 'id,name\n1,Alice\n' > "$dir/a.csv"
printf 'id,val\n1,100\n' > "$dir/b.csv"
result=$(./zig-out/bin/sql-pipe "$dir/a.csv" "$dir/b.csv" --schema)
rm -rf "$dir"
echo "$result" | grep -q 'CREATE TABLE "a"' && echo "$result" | grep -q 'CREATE TABLE "b"'
SQL_PIPE_CASE_TEST_SCHEMA_MULTI_FILE

# Integration test 176g: --schema with --tsv input
run_case 'test_schema_tsv' <<'SQL_PIPE_CASE_TEST_SCHEMA_TSV'
result=$(printf 'name\tage\nAlice\t30\n' | ./zig-out/bin/sql-pipe --schema --tsv)
echo "$result" | grep -q 'CREATE TABLE "t"' && echo "$result" | grep -q '"age" INTEGER'
SQL_PIPE_CASE_TEST_SCHEMA_TSV

# Integration test 176h: --schema with JSON input (-I json)
run_case 'test_schema_json' <<'SQL_PIPE_CASE_TEST_SCHEMA_JSON'
result=$(printf '[{"name":"Alice","age":30}]' | ./zig-out/bin/sql-pipe --schema -I json)
echo "$result" | grep -q 'CREATE TABLE "t"' && echo "$result" | grep -q '"name" TEXT' && echo "$result" | grep -q '"age" TEXT'
SQL_PIPE_CASE_TEST_SCHEMA_JSON

# Integration test 176n: --schema is mutually exclusive with --output
run_case 'test_schema_excl_output' <<'SQL_PIPE_CASE_TEST_SCHEMA_EXCL_OUTPUT'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --schema --output /tmp/x 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_SCHEMA_EXCL_OUTPUT

# Integration test 176o: --schema is mutually exclusive with -f/--file
run_case 'test_schema_excl_file' <<'SQL_PIPE_CASE_TEST_SCHEMA_EXCL_FILE'
dir=$(mktemp -d)
printf 'SELECT 1' > "$dir/q.sql"
printf 'a,b\n1,2\n' > "$dir/d.csv"
msg=$(./zig-out/bin/sql-pipe --schema -f "$dir/q.sql" "$dir/d.csv" 2>&1 >/dev/null; echo "EXIT:$?")
rm -rf "$dir"
echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_SCHEMA_EXCL_FILE

# Integration test 156a: --table produces formatted table output
run_case 'test_table_basic' <<'SQL_PIPE_CASE_TEST_TABLE_BASIC'
result=$(printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe --table 'SELECT * FROM t')
echo "$result" | grep -q '┌' && echo "$result" | grep -q '│ name' && echo "$result" | grep -q '│ Alice' && echo "$result" | grep -q '└'
SQL_PIPE_CASE_TEST_TABLE_BASIC

# Integration test 156c: --table with --json produces error
run_case 'test_table_json_error' <<'SQL_PIPE_CASE_TEST_TABLE_JSON_ERROR'
msg=$(printf 'name,age\nAlice,30' | ./zig-out/bin/sql-pipe --table --json 'SELECT * FROM t' 2>&1; echo "EXIT:$?")
echo "$msg" | grep -q '\-\-table requires CSV or TSV' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_TABLE_JSON_ERROR

# Integration test 156d: piped output (no --table) stays CSV
run_case 'test_piped_csv' <<'SQL_PIPE_CASE_TEST_PIPED_CSV'
result=$(printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe 'SELECT * FROM t')
expected=$(printf 'Alice,30\nBob,25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_PIPED_CSV

# Integration test 156e: table output right-aligns numeric columns
run_case 'test_table_numeric_align' <<'SQL_PIPE_CASE_TEST_TABLE_NUMERIC_ALIGN'
result=$(printf 'name,score\nAlice,100\nBob,5' | ./zig-out/bin/sql-pipe --table 'SELECT * FROM t')
echo "$result" | grep -q '100' && echo "$result" | grep -q '5' && echo "$result" | grep -q '│'
SQL_PIPE_CASE_TEST_TABLE_NUMERIC_ALIGN

# Integration test 156f: empty result shows headers only
run_case 'test_table_empty' <<'SQL_PIPE_CASE_TEST_TABLE_EMPTY'
result=$(printf 'name,age\nAlice,30' | ./zig-out/bin/sql-pipe --table 'SELECT * FROM t WHERE age > 100')
echo "$result" | grep -q '┌' && echo "$result" | grep -q '│ name' && echo "$result" | grep -q '└' && ! echo "$result" | grep -q 'Alice'
SQL_PIPE_CASE_TEST_TABLE_EMPTY

# Integration test 156g: --output writes CSV even with --table
run_case 'test_table_output_file' <<'SQL_PIPE_CASE_TEST_TABLE_OUTPUT_FILE'
tmp=$(mktemp)
printf 'name,age\nAlice,30\nBob,25' | ./zig-out/bin/sql-pipe --table --output "$tmp" 'SELECT * FROM t'
result=$(cat "$tmp")
rm -f "$tmp"
expected=$(printf 'Alice,30\nBob,25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_TABLE_OUTPUT_FILE

# Integration test 157c: -I flag overrides file extension (JSON file forced to CSV)
run_case 'test_override_json_to_csv' <<'SQL_PIPE_CASE_TEST_OVERRIDE_JSON_TO_CSV'
tmp=/tmp/sqlpipe_test_override.json
printf 'name,age\nAlice,30\nBob,25' > "$tmp"
result=$(./zig-out/bin/sql-pipe -I csv "$tmp" 'SELECT name FROM sqlpipe_test_override ORDER BY name')
rm -f "$tmp"
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_OVERRIDE_JSON_TO_CSV

# Integration test 157d: Ambiguous .txt extension defaults to CSV
run_case 'test_ambiguous_txt_csv' <<'SQL_PIPE_CASE_TEST_AMBIGUOUS_TXT_CSV'
tmp=/tmp/sqlpipe_test_ambiguous.txt
printf 'name,age\nAlice,30\nBob,25' > "$tmp"
result=$(./zig-out/bin/sql-pipe "$tmp" 'SELECT name FROM sqlpipe_test_ambiguous ORDER BY name')
rm -f "$tmp"
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_AMBIGUOUS_TXT_CSV

# Integration test 157f: -I override with -I= syntax
run_case 'test_override_short_eq' <<'SQL_PIPE_CASE_TEST_OVERRIDE_SHORT_EQ'
tmp=/tmp/sqlpipe_test_short.json
printf 'name,age\nAlice,30\nBob,25' > "$tmp"
result=$(./zig-out/bin/sql-pipe -I=csv "$tmp" 'SELECT name FROM sqlpipe_test_short ORDER BY name')
rm -f "$tmp"
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_OVERRIDE_SHORT_EQ

# Integration test 157g: Ambiguous .txt extension with -I tsv override
run_case 'test_ambiguous_txt_tsv' <<'SQL_PIPE_CASE_TEST_AMBIGUOUS_TXT_TSV'
tmp=/tmp/sqlpipe_test_tsv.txt
printf 'name\tage\nAlice\t30\nBob\t25' > "$tmp"
result=$(./zig-out/bin/sql-pipe -I tsv "$tmp" 'SELECT name FROM sqlpipe_test_tsv ORDER BY name')
rm -f "$tmp"
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_AMBIGUOUS_TXT_TSV

# Integration test 158a: Basic markdown output
run_case 'test_markdown_basic' <<'SQL_PIPE_CASE_TEST_MARKDOWN_BASIC'
result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq '| name' && echo "$result" | grep -Fq '| Alice' && echo "$result" | grep -q -e '---'
SQL_PIPE_CASE_TEST_MARKDOWN_BASIC

# Integration test 158b: -O md alias works
run_case 'test_markdown_alias' <<'SQL_PIPE_CASE_TEST_MARKDOWN_ALIAS'
result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O md 'SELECT * FROM t')
echo "$result" | grep -Fq '| name' && echo "$result" | grep -Fq '| Alice'
SQL_PIPE_CASE_TEST_MARKDOWN_ALIAS

# Integration test 158c: Numeric right-alignment (age column)
run_case 'test_markdown_numeric' <<'SQL_PIPE_CASE_TEST_MARKDOWN_NUMERIC'
result=$(printf 'name,age\nAlice,100\nBob,5\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq '100' && echo "$result" | grep -Fq '   5'
SQL_PIPE_CASE_TEST_MARKDOWN_NUMERIC

# Integration test 158d: NULL renders as empty cell (not the string "NULL")
run_case 'test_markdown_null' <<'SQL_PIPE_CASE_TEST_MARKDOWN_NULL'
result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq 'Bob' && echo "$result" | grep -qv 'NULL'
SQL_PIPE_CASE_TEST_MARKDOWN_NULL

# Integration test 158e: Aggregation query produces valid markdown table
run_case 'test_markdown_aggregate' <<'SQL_PIPE_CASE_TEST_MARKDOWN_AGGREGATE'
result=$(printf 'region,amount\nEast,100\nWest,200\nEast,150\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT region, SUM(amount) as total FROM t GROUP BY region ORDER BY region')
echo "$result" | grep -Fq '| region' && echo "$result" | grep -Fq '| East' && echo "$result" | grep -Fq 'West' && echo "$result" | grep -q -e '---'
SQL_PIPE_CASE_TEST_MARKDOWN_AGGREGATE

# Integration test 158f: Markdown with empty result set (headers + separator only)
run_case 'test_markdown_empty' <<'SQL_PIPE_CASE_TEST_MARKDOWN_EMPTY'
result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O markdown 'SELECT * FROM t WHERE age > 100')
echo "$result" | grep -Fq '|' && echo "$result" | grep -q -e '---' && ! echo "$result" | grep -q 'Alice'
SQL_PIPE_CASE_TEST_MARKDOWN_EMPTY

# Integration test 173a: Basic HTML output
run_case 'test_html_basic' <<'SQL_PIPE_CASE_TEST_HTML_BASIC'
result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe -O html 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq '<table>' && echo "$result" | grep -Fq '<tbody>' && echo "$result" | grep -Fq '<tr><td>Alice</td><td>30</td></tr>' && echo "$result" | grep -Fq '</table>'
SQL_PIPE_CASE_TEST_HTML_BASIC

# Integration test 173b: HTML output with --header produces <thead>
run_case 'test_html_header' <<'SQL_PIPE_CASE_TEST_HTML_HEADER'
result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O html --header 'SELECT * FROM t')
echo "$result" | grep -Fq '<thead><tr><th>name</th><th>age</th></tr></thead>'
SQL_PIPE_CASE_TEST_HTML_HEADER

# Integration test 173c: HTML output with --html-class
run_case 'test_html_class' <<'SQL_PIPE_CASE_TEST_HTML_CLASS'
result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O html --html-class 'my-table' 'SELECT * FROM t')
echo "$result" | grep -Fq '<table class="my-table">'
SQL_PIPE_CASE_TEST_HTML_CLASS

# Integration test 173d: NULL renders as empty cell in HTML
run_case 'test_html_null' <<'SQL_PIPE_CASE_TEST_HTML_NULL'
result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O html 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq '<td></td>'
SQL_PIPE_CASE_TEST_HTML_NULL

# Integration test 173e: HTML escaping of special characters
run_case 'test_html_escape' <<'SQL_PIPE_CASE_TEST_HTML_ESCAPE'
result=$(printf 'name,data\nAlice,"<script>x</script>"\n' | ./zig-out/bin/sql-pipe -O html 'SELECT * FROM t')
echo "$result" | grep -Fq '&lt;script&gt;'
SQL_PIPE_CASE_TEST_HTML_ESCAPE

# Integration test 173f: --null-value works with HTML
run_case 'test_html_null_value' <<'SQL_PIPE_CASE_TEST_HTML_NULL_VALUE'
result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O html --null-value 'N/A' 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq '<td>N/A</td>'
SQL_PIPE_CASE_TEST_HTML_NULL_VALUE

# Integration test 173g: --html-class missing value exits with error
run_case 'test_html_class_missing' <<'SQL_PIPE_CASE_TEST_HTML_CLASS_MISSING'
./zig-out/bin/sql-pipe -O html --html-class 2>&1 | grep -q 'html-class requires a value'
SQL_PIPE_CASE_TEST_HTML_CLASS_MISSING

# Integration test 173h: --html-class attribute escaping
run_case 'test_html_class_escape' <<'SQL_PIPE_CASE_TEST_HTML_CLASS_ESCAPE'
result=$(printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe -O html --html-class 'a"class' 'SELECT * FROM t')
echo "$result" | grep -Fq 'class="a&quot;class"'
SQL_PIPE_CASE_TEST_HTML_CLASS_ESCAPE

# Integration test 174a: Basic SQL INSERT output
run_case 'test_sql_basic' <<'SQL_PIPE_CASE_TEST_SQL_BASIC'
result=$(printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq 'INSERT INTO "t" ("name", "age") VALUES ('"'"'Alice'"'"', 30);' && \
echo "$result" | grep -Fq 'INSERT INTO "t" ("name", "age") VALUES ('"'"'Bob'"'"', 25);'
SQL_PIPE_CASE_TEST_SQL_BASIC

# Integration test 174b: --sql-table flag with custom table name
run_case 'test_sql_custom_table' <<'SQL_PIPE_CASE_TEST_SQL_CUSTOM_TABLE'
result=$(printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe -O sql --sql-table users 'SELECT * FROM t')
echo "$result" | grep -Fq 'INSERT INTO "users"'
SQL_PIPE_CASE_TEST_SQL_CUSTOM_TABLE

# Integration test 174c: String escaping (single quotes doubled)
run_case 'test_sql_escaping' <<'SQL_PIPE_CASE_TEST_SQL_ESCAPING'
result=$(printf 'name\nO'"'"'Brien\nIt'"'"'s great\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t')
echo "$result" | grep -Fq "VALUES ('O''Brien');" && \
echo "$result" | grep -Fq "VALUES ('It''s great');"
SQL_PIPE_CASE_TEST_SQL_ESCAPING

# Integration test 174d: NULL values rendered as NULL (unquoted)
run_case 'test_sql_null' <<'SQL_PIPE_CASE_TEST_SQL_NULL'
result=$(printf 'name,age\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq 'NULL' && echo "$result" | grep -vq "'NULL'"
SQL_PIPE_CASE_TEST_SQL_NULL

# Integration test 174e: Numeric values unquoted
run_case 'test_sql_numeric' <<'SQL_PIPE_CASE_TEST_SQL_NUMERIC'
result=$(printf 'n\n42\n-7\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t')
echo "$result" | grep -Fq "(42);" && echo "$result" | grep -Fq "(-7);"
SQL_PIPE_CASE_TEST_SQL_NUMERIC

# Integration test 174f: Float value (non-trunc → with decimal, trunc → integer)
run_case 'test_sql_float' <<'SQL_PIPE_CASE_TEST_SQL_FLOAT'
result=$(printf 'name,score\nAlice,3.14\nBob,30.0\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t ORDER BY name')
echo "$result" | grep -Fq "3.14)" && echo "$result" | grep -Fq " 30);" && echo "$result" | grep -vq "30.0"
SQL_PIPE_CASE_TEST_SQL_FLOAT

run_case 'SQL export preserves integral REAL values at i64 boundaries' <<'SQL_PIPE_CASE_SQL_REAL_ROUNDTRIP'
set -euo pipefail
bin=./zig-out/bin/sql-pipe
insert=$("$bin" --no-stdin -O sql 'SELECT 1152921504606846976.0 AS x, -9223372036854775808.0 AS lo, 9223372036854775808.0 AS hi')
result=$(printf '%s\n' 'CREATE TABLE t(x INTEGER, lo INTEGER, hi INTEGER);' "$insert" \
    'SELECT x, lo, typeof(hi), hi = 9223372036854775808.0 FROM t;' |
    "$bin" --repl --no-stdin --no-table 2>/dev/null)
test "$result" = '1152921504606846976,-9223372036854775808,real,1'
SQL_PIPE_CASE_SQL_REAL_ROUNDTRIP

# Integration test 174g: Empty result set
run_case 'test_sql_empty' <<'SQL_PIPE_CASE_TEST_SQL_EMPTY'
result=$(printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT * FROM t WHERE age > 100')
test -z "$result"
SQL_PIPE_CASE_TEST_SQL_EMPTY

# Integration test 174h: Column name with special characters (quoted identifier)
run_case 'test_sql_quoted_col' <<'SQL_PIPE_CASE_TEST_SQL_QUOTED_COL'
result=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT 1 AS "my col", 2 AS "order"')
echo "$result" | grep -Fq '"my col"' && echo "$result" | grep -Fq '"order"'
SQL_PIPE_CASE_TEST_SQL_QUOTED_COL

# Integration test 174i: Table name with spaces (output should quote it)
run_case 'test_sql_quoted_table' <<'SQL_PIPE_CASE_TEST_SQL_QUOTED_TABLE'
result=$(printf 'name\nAlice\n' | ./zig-out/bin/sql-pipe -O sql --sql-table 'my table' 'SELECT * FROM t')
echo "$result" | grep -Fq '"my table"'
SQL_PIPE_CASE_TEST_SQL_QUOTED_TABLE

# Integration test 174j: BLOB values rendered as X'...' hex
run_case 'test_sql_blob' <<'SQL_PIPE_CASE_TEST_SQL_BLOB'
result=$(printf 'name\nignored\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT x'"'"'0001FF'"'"' AS data FROM t')
echo "$result" | grep -Fq "VALUES (X'0001FF');"
SQL_PIPE_CASE_TEST_SQL_BLOB

# Integration test 174k: empty BLOB renders as X''
run_case 'test_sql_blob_empty' <<'SQL_PIPE_CASE_TEST_SQL_BLOB_EMPTY'
result=$(printf 'name\nignored\n' | ./zig-out/bin/sql-pipe -O sql 'SELECT x'"'"''"'"' AS data FROM t')
echo "$result" | grep -Fq "VALUES (X'');"
SQL_PIPE_CASE_TEST_SQL_BLOB_EMPTY

# Integration test: --stats cannot be combined with --output
run_case 'test_stats_with_output' <<'SQL_PIPE_CASE_TEST_STATS_WITH_OUTPUT'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --stats --output /tmp/sp_test_out.csv 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --inspect cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_STATS_WITH_OUTPUT

# Integration test: --stats on TSV input
run_case 'test_stats_tsv' <<'SQL_PIPE_CASE_TEST_STATS_TSV'
result=$(printf 'name\tage\nAlice\t30\nBob\t25\n' | ./zig-out/bin/sql-pipe -I tsv --stats 2>/dev/null)
echo "$result" | grep -q 'Alice' && echo "$result" | grep -q '25'
SQL_PIPE_CASE_TEST_STATS_TSV

# Integration test: --stats on JSON input (all TEXT columns)
run_case 'test_stats_json' <<'SQL_PIPE_CASE_TEST_STATS_JSON'
result=$(printf '[{"id":1,"val":10},{"id":2,"val":20}]' | ./zig-out/bin/sql-pipe -I json --stats 2>/dev/null)
echo "$result" | grep -q 'TEXT' && echo "$result" | grep -q '10'
SQL_PIPE_CASE_TEST_STATS_JSON

# Integration test 170a: CSV output respects --null-value 'N/A'
run_case 'test_null_value_csv' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_CSV'
result=$(printf 'name,score\nAlice,30\nBob,\nCarol,35\n' \
    | ./zig-out/bin/sql-pipe --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
expected=$(printf 'Alice,30\nBob,N/A\nCarol,35')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NULL_VALUE_CSV

# Integration test 170b: CSV output respects --null-value '' (explicit empty string)
run_case 'test_null_value_csv_empty' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_CSV_EMPTY'
result=$(printf 'name,score\nAlice,30\nBob,\n' \
    | ./zig-out/bin/sql-pipe --null-value '' 'SELECT name, score FROM t ORDER BY name')
expected=$(printf 'Alice,30\nBob,')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NULL_VALUE_CSV_EMPTY

# Integration test 170c: CSV default unchanged when no flag (still "NULL")
run_case 'test_null_value_csv_default' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_CSV_DEFAULT'
result=$(printf 'name,score\nAlice,30\nBob,\n' \
    | ./zig-out/bin/sql-pipe 'SELECT name, score FROM t ORDER BY name')
expected=$(printf 'Alice,30\nBob,NULL')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NULL_VALUE_CSV_DEFAULT

# Integration test 170d: TSV output respects --null-value '-'
run_case 'test_null_value_tsv' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_TSV'
result=$(printf 'name,score\nAlice,30\nBob,\n' \
    | ./zig-out/bin/sql-pipe -O tsv --null-value '-' 'SELECT name, score FROM t ORDER BY name')
expected=$(printf 'Alice\t30\nBob\t-')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NULL_VALUE_TSV

# Integration test 170e: JSON ignores --null-value (still outputs JSON null)
run_case 'test_null_value_json_ignored' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_JSON_IGNORED'
result=$(printf 'name,score\nAlice,30\nBob,\n' \
    | ./zig-out/bin/sql-pipe --json --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
expected=$(printf '[{"name":"Alice","score":30},{"name":"Bob","score":null}]')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NULL_VALUE_JSON_IGNORED

# Integration test 170f: NDJSON ignores --null-value (still outputs JSON null)
run_case 'test_null_value_ndjson_ignored' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_NDJSON_IGNORED'
result=$(printf 'name,score\nAlice,30\nBob,\n' \
    | ./zig-out/bin/sql-pipe -O ndjson --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
expected=$(printf '{"name":"Alice","score":30}\n{"name":"Bob","score":null}')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_TEST_NULL_VALUE_NDJSON_IGNORED

# Integration test 170g: XML output respects --null-value 'N/A'
run_case 'test_null_value_xml' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_XML'
result=$(printf 'name,score\nAlice,30\nBob,\n' \
    | ./zig-out/bin/sql-pipe -O xml --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
echo "$result" | grep -q '<score>N/A</score>'
SQL_PIPE_CASE_TEST_NULL_VALUE_XML

# Integration test 170h: XML default null renders empty element
run_case 'test_null_value_xml_default' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_XML_DEFAULT'
result=$(printf 'name,score\nAlice,30\nBob,\n' \
    | ./zig-out/bin/sql-pipe -O xml 'SELECT name, score FROM t ORDER BY name')
echo "$result" | grep -q '<score></score>'
SQL_PIPE_CASE_TEST_NULL_VALUE_XML_DEFAULT

# Integration test 170i: --null-value with --help includes flag in output
run_case 'test_null_value_help' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_HELP'
./zig-out/bin/sql-pipe --help 2>&1 >/dev/null | grep -q -e '--null-value'
SQL_PIPE_CASE_TEST_NULL_VALUE_HELP

# Integration test 170j: --null-value without value exits 1
run_case 'test_null_value_missing' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_MISSING'
./zig-out/bin/sql-pipe --null-value 2>&1 >/dev/null; test $? -eq 1
SQL_PIPE_CASE_TEST_NULL_VALUE_MISSING

# Integration test 170k: table output respects --null-value
run_case 'test_null_value_table' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_TABLE'
result=$(printf 'name,score\nAlice,30\nBob,\n' | ./zig-out/bin/sql-pipe --table --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name')
echo "$result" | grep -q 'N/A'
SQL_PIPE_CASE_TEST_NULL_VALUE_TABLE

# Integration test 170l: markdown output respects --null-value (non-numeric column)
run_case 'test_null_value_markdown' <<'SQL_PIPE_CASE_TEST_NULL_VALUE_MARKDOWN'
result=$(printf 'name,note\nAlice,good\nBob,\n' | ./zig-out/bin/sql-pipe -O markdown --null-value 'MISSING' 'SELECT name, note FROM t ORDER BY name')
echo "$result" | grep -q 'MISSING'
SQL_PIPE_CASE_TEST_NULL_VALUE_MARKDOWN

# Integration test: --explain + --output → error exit 1 (explain non-inspect path)
run_case 'test_explain_with_output' <<'SQL_PIPE_CASE_TEST_EXPLAIN_WITH_OUTPUT'
msg=$(printf 'a,b\n1,2\n' | ./zig-out/bin/sql-pipe --explain --output /tmp/sp_test_out.csv 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'error: --explain cannot be combined with --output' && echo "$msg" | grep -q 'EXIT:1'
SQL_PIPE_CASE_TEST_EXPLAIN_WITH_OUTPUT





# Integration test 197e: --explain binds parameters; --table and markdown paths re-step safely
run_case 'test_param_explain_output' <<'SQL_PIPE_CASE_TEST_PARAM_EXPLAIN_OUTPUT'
set -euo pipefail
bin=./zig-out/bin/sql-pipe
err=$(mktemp)
result=$(printf 'a\n1\n' | "$bin" --explain -p min=5 'SELECT :min' 2>"$err")
[ "$result" = "5" ] || exit 1
grep -q 'QUERY PLAN:' "$err" || exit 1
printf 'a\n1\n' | "$bin" -p 'x=hello' --table 'SELECT :x' | grep -q 'hello' || exit 1
printf 'a\n1\n' | "$bin" -p 'x=hello' -O markdown 'SELECT :x' | grep -q 'hello' || exit 1
rm -f "$err"
SQL_PIPE_CASE_TEST_PARAM_EXPLAIN_OUTPUT

checksum_case basic match $'name,age\nAlice,30\nBob,25\n' $'Bob\nAlice\n' --checksum 'SELECT name FROM t ORDER BY age'
checksum_case json match $'name,age\nAlice,30\nBob,25\n' $'[{"name":"Bob","age":25},{"name":"Alice","age":30}]\n' --checksum --json 'SELECT name, age FROM t ORDER BY age'
checksum_case tsv match $'name,age\nAlice,30\nBob,25\n' $'Bob\t25\nAlice\t30\n' --checksum -O tsv 'SELECT name, age FROM t ORDER BY age'
checksum_case table match $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum --table 'SELECT * FROM t'
checksum_case markdown match $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum -O markdown 'SELECT * FROM t ORDER BY name'
checksum_case output_file match $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum --output @OUTPUT@ 'SELECT name FROM t ORDER BY age'
checksum_case header match $'name,age\nAlice,30\nBob,25\n' $'name,age\nBob,25\nAlice,30\n' --checksum --header 'SELECT name, age FROM t ORDER BY age'
checksum_case sql match $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum -O sql 'SELECT * FROM t ORDER BY name'
checksum_case html match $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum -O html 'SELECT * FROM t ORDER BY name'
checksum_case xml match $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum -O xml 'SELECT * FROM t ORDER BY name'
checksum_case ndjson match $'name,age\nAlice,30\nBob,25\n' $'{"name":"Bob","age":25}\n{"name":"Alice","age":30}\n' --checksum -O ndjson 'SELECT name, age FROM t ORDER BY age'
checksum_case empty match $'name,age\nAlice,30\n' '' --checksum 'SELECT name FROM t WHERE age > 100'
checksum_case disk match $'name,age\nAlice,30\nBob,25\n' $'Alice\n' --checksum --disk 'SELECT name FROM t WHERE age > 27'
checksum_case null_value match $'name,score\nAlice,30\nBob,\n' __NO_EXPECTED_OUTPUT__ --checksum --null-value 'N/A' 'SELECT name, score FROM t ORDER BY name'
checksum_case verbose present $'name,age\nAlice,30\nBob,25\nCarol,35\n' __NO_EXPECTED_OUTPUT__ --checksum --verbose 'SELECT name FROM t ORDER BY name'
checksum_case explain present $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum --explain 'SELECT name FROM t ORDER BY name'
checksum_case save present $'name,age\nAlice,30\nBob,25\n' __NO_EXPECTED_OUTPUT__ --checksum --save @DATABASE@ 'SELECT name FROM t ORDER BY name'
checksum_case repl present $'SELECT 1 as one;\n.exit\n' __NO_EXPECTED_OUTPUT__ --checksum --repl --no-stdin
checksum_case silent match $'name,age\nAlice,30\nBob,25\n' $'Alice\nBob\n' --checksum --silent 'SELECT name FROM t'
checksum_case repl_multi present $'SELECT 1 as one;\nSELECT 2 as two;\nSELECT 3 as three;\n.exit\n' __NO_EXPECTED_OUTPUT__ --checksum --repl --no-stdin
checksum_case columns absent $'name,age\nAlice,30\n' __NO_EXPECTED_OUTPUT__ --checksum --columns
checksum_case validate absent $'name,age\nAlice,30\n' __NO_EXPECTED_OUTPUT__ --checksum --validate
checksum_case sample absent $'name,age\nAlice,30\n' __NO_EXPECTED_OUTPUT__ --checksum --sample 1
checksum_case stats absent $'name,age\nAlice,30\n' __NO_EXPECTED_OUTPUT__ --checksum --stats
checksum_case schema absent $'name,age\nAlice,30\n' __NO_EXPECTED_OUTPUT__ --checksum --schema
checksum_case help help '' __NO_EXPECTED_OUTPUT__
checksum_case completions completions '' __NO_EXPECTED_OUTPUT__

run_case 'test_checksum_streaming' <<'SQL_PIPE_CASE_TEST_CHECKSUM_STREAMING'
set -eu
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
bin=./zig-out/bin/sql-pipe
rows='WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<4096)'
query="$rows SELECT printf('%0256d',n) FROM seq"
"$bin" --no-stdin --disk "$query" >"$dir/plain"
"$bin" --no-stdin --disk --checksum --output "$dir/checked.csv" "$query" 2>"$dir/err"
cmp "$dir/plain" "$dir/checked.csv"
grep -Fxq "checksum: $(sha256sum "$dir/plain" | cut -d ' ' -f1)" "$dir/err"

if "$bin" --no-stdin --disk --checksum "$rows SELECT CASE n WHEN 4096 THEN abs(-9223372036854775808) ELSE printf('%0256d',n) END FROM seq" >"$dir/partial" 2>"$dir/err"; then
    exit 1
fi
test -s "$dir/partial"
grep -q 'integer overflow' "$dir/err"
! grep -q '^checksum:' "$dir/err"
SQL_PIPE_CASE_TEST_CHECKSUM_STREAMING

run_table_writes

run_case 'test_xml_strict_valid_values' <<'SQL_PIPE_CASE_XML_STRICT_VALID'
set -euo pipefail
xml=$'<r xmlns:d="urn:test"><row><d:name>Víctor &amp; &#169;</d:name><nested>A<b a=\'1\' >B &amp;</b>C</nested><cdata><![CDATA[A<b> &copy;]]></cdata><line>A\r\nB</line><null/><empty></empty></row></r>'
result=$(printf '%s' "$xml" | ./zig-out/bin/sql-pipe -I xml 'SELECT "d:name" FROM t')
[ "$result" = 'Víctor & ©' ]
result=$(printf '%s' "$xml" | ./zig-out/bin/sql-pipe -I xml 'SELECT nested FROM t')
[ "$result" = "A<b a='1' >B &amp;</b>C" ]
result=$(printf '%s' "$xml" | ./zig-out/bin/sql-pipe -I xml 'SELECT cdata FROM t')
[ "$result" = '<![CDATA[A<b> &copy;]]>' ]
result=$(printf '%s' "$xml" | ./zig-out/bin/sql-pipe -I xml 'SELECT hex(line)||":"||typeof("null")||":"||typeof(empty)||":"||length(empty) FROM t')
[ "$result" = '410D0A42:null:text:0' ]
SQL_PIPE_CASE_XML_STRICT_VALID

run_case 'test_xml_strict_malformed_documents' <<'SQL_PIPE_CASE_XML_STRICT_MALFORMED'
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
for doc in \
  '<r><row><x>&copy;</x></row></r>' \
  '<r><row><x>A & B</x></row></r>' \
  '<r><row><x>&#0;</x></row></r>' \
  '<r><row><x a="1" a="2">x</x></row></r>' \
  '<r><row><x>1</x></row></r><extra/>' \
  '<r><row><x>1</x></row>' \
  '<!DOCTYPE r [<!ENTITY x SYSTEM "file:///nonexistent">]><r><row><x>&x;</x></row></r>'; do
    code=0
    printf '%s' "$doc" | ./zig-out/bin/sql-pipe -I xml 'SELECT * FROM t' >"$dir/out" 2>"$dir/err" || code=$?
    [ "$code" -eq 2 ]
    [ ! -s "$dir/out" ]
    grep -q 'xml: line' "$dir/err"
done
SQL_PIPE_CASE_XML_STRICT_MALFORMED

run_case 'test_xml_strict_validates_skipped_and_remaining_content' <<'SQL_PIPE_CASE_XML_STRICT_REMAINING'
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
for doc in \
  '<feed><meta><a></b></meta><channel><item><x>1</x></item></channel></feed>' \
  '<feed><channel><item><x>1</x></item><skip><a></b></skip></channel></feed>' \
  '<feed><channel><item><x>1</x></item></channel><tail><a></b></tail></feed>'; do
    for mode in query validate columns; do
        args=(-I xml --xml-root channel --xml-row item)
        case "$mode" in
            query) args+=('SELECT * FROM t');;
            *) args+=(--inspect "$mode");;
        esac
        code=0
        printf '%s' "$doc" | ./zig-out/bin/sql-pipe "${args[@]}" >"$dir/out" 2>"$dir/err" || code=$?
        [ "$code" -eq 2 ]
        [ ! -s "$dir/out" ]
        grep -q 'xml: line' "$dir/err"
    done
done
bin=./zig-out/bin/sql-pipe
"$bin" --no-stdin --save "$dir/keep.db" 'CREATE TABLE keep(x)' >/dev/null
"$bin" --no-stdin --save "$dir/keep.db" 'INSERT INTO keep VALUES (7)' >/dev/null
printf 'keep\n' > "$dir/report"
code=0
printf '<r><row><x>1</x></row></r><extra/>' | "$bin" -I xml --save "$dir/keep.db" --output "$dir/report" 'SELECT * FROM t' 2>"$dir/err" || code=$?
[ "$code" -eq 2 ]
cmp -s "$dir/report" <(printf 'keep\n')
[ "$("$bin" --no-stdin --save "$dir/keep.db" 'SELECT x FROM keep')" = 7 ]
[ "$("$bin" --no-stdin --save "$dir/keep.db" 'SELECT count(*) FROM sqlite_master WHERE name="t"')" = 0 ]
SQL_PIPE_CASE_XML_STRICT_REMAINING
