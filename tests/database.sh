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

# Integration test 183: -S alias works same as --save
run_case 'test_save_short_alias' <<'SQL_PIPE_CASE_TEST_SAVE_SHORT_ALIAS'
tmp=$(mktemp)
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe -S "$tmp" 'SELECT 1'
[ "$(head -c 15 "$tmp")" = "SQLite format 3" ]
rm -f "$tmp"
SQL_PIPE_CASE_TEST_SAVE_SHORT_ALIAS

run_case 'test_json_path_save_failures' <<'SQL_PIPE_CASE_JSON_PATH_SAVE'
command -v python3 >/dev/null || { echo "python3 not available; skip"; exit 0; }
python3 - <<'PY'
import sqlite3
import subprocess
import tempfile
from pathlib import Path

with tempfile.TemporaryDirectory() as tmp:
    db = Path(tmp, "data.db")
    report = Path(tmp, "report.csv")
    report.write_text("previous\n")
    source = Path(tmp, "rows.json")
    source.write_text('{"items":[{"x":1}]}')
    cmd = ["./zig-out/bin/sql-pipe", "--no-stdin", "--save", db, "--output", report, "--json-path", "items"]

    reader = sqlite3.connect(db)
    reader.execute("PRAGMA journal_mode=DELETE")
    reader.execute("CREATE TABLE old AS SELECT 42 AS x")
    reader.execute("BEGIN")
    reader.execute("SELECT * FROM old").fetchall()
    result = subprocess.run([*cmd, source, "SELECT x FROM rows"], capture_output=True)
    reader.close()
    assert result.returncode == 3 and b"database is locked" in result.stderr, result
    assert report.read_text() == "previous\n"

    large = Path(tmp, "large.csv")
    large.write_text("name\n" + ("x" * 1000 + "\n") * 5000)
    source.write_text('{"other":[]}')
    result = subprocess.run([*cmd, large, source, "SELECT 1"], capture_output=True)
    assert result.returncode == 2 and b"not found" in result.stderr, result
    assert not db.with_suffix(".db-journal").exists()
    with sqlite3.connect(db.as_uri() + "?mode=ro", uri=True) as saved:
        assert saved.execute("SELECT * FROM old").fetchall() == [(42,)]
        assert saved.execute("SELECT name FROM sqlite_master").fetchall() == [("old",)]
PY
SQL_PIPE_CASE_JSON_PATH_SAVE

run_case 'test_markdown_writes' <<'SQL_PIPE_CASE_TEST_MARKDOWN_WRITES'
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
sql() { ./zig-out/bin/sql-pipe --no-stdin --save "$d/q.db" "$@"; }
sql --output "$d/x.md" 'CREATE TABLE q(x INTEGER)'
test ! -s "$d/x.md"
test "$(sql "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='q'")" = 1
sql --output "$d/x.md" 'INSERT INTO q VALUES (7) RETURNING x'
diff "$d/x.md" <(printf '| x |\n| - |\n| 7 |\n')
test "$(sql 'SELECT count(*) FROM q')" = 1
SQL_PIPE_CASE_TEST_MARKDOWN_WRITES

# Integration test 121: --disk produces correct output for CSV input
run_case 'test_disk_csv' <<'SQL_PIPE_CASE_TEST_DISK_CSV'
result=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35' \
    | ./zig-out/bin/sql-pipe --disk 'SELECT name FROM t WHERE age > 27 ORDER BY name')
[ "$result" = "$(printf 'Alice\nCarol')" ]
SQL_PIPE_CASE_TEST_DISK_CSV

# Integration test 122: --disk produces same results as in-memory for aggregates
run_case 'test_disk_aggregate' <<'SQL_PIPE_CASE_TEST_DISK_AGGREGATE'
result=$(printf 'item,price\nA,9.99\nB,3.00\nC,12.50\n' \
    | ./zig-out/bin/sql-pipe --disk 'SELECT max(price), min(price) FROM t')
[ "$result" = "12.5,3.0" ]
SQL_PIPE_CASE_TEST_DISK_AGGREGATE

# Integration test 123: --disk with ORDER BY (exercises PRAGMA temp_store = FILE)
run_case 'test_disk_order_by' <<'SQL_PIPE_CASE_TEST_DISK_ORDER_BY'
result=$(printf 'name,score\nZara,90\nAna,85\nMike,92\n' \
    | ./zig-out/bin/sql-pipe --disk 'SELECT name FROM t ORDER BY score DESC')
[ "$result" = "$(printf 'Mike\nZara\nAna')" ]
SQL_PIPE_CASE_TEST_DISK_ORDER_BY

# Integration test 124: --disk with TSV input
run_case 'test_disk_tsv' <<'SQL_PIPE_CASE_TEST_DISK_TSV'
result=$(printf 'name\tval\nFoo\t10\nBar\t20\n' \
    | ./zig-out/bin/sql-pipe --disk --tsv 'SELECT name FROM t WHERE val > 15')
[ "$result" = "Bar" ]
SQL_PIPE_CASE_TEST_DISK_TSV

# Integration test 125: --disk with NDJSON input
# age column is TEXT (NDJSON uses createAllTextTable); comparison works via
# SQLite implicit TEXT→NUMERIC conversion when compared against a numeric literal.
run_case 'test_disk_ndjson' <<'SQL_PIPE_CASE_TEST_DISK_NDJSON'
result=$(printf '{"name":"Alice","age":30}\n{"name":"Bob","age":25}\n' \
    | ./zig-out/bin/sql-pipe --disk -I ndjson 'SELECT name FROM t WHERE age > 27')
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_DISK_NDJSON

# Integration test 126: --disk with JSON input
# age column is TEXT (JSON uses createAllTextTable); comparison works via
# SQLite implicit TEXT→NUMERIC conversion when compared against a numeric literal.
run_case 'test_disk_json' <<'SQL_PIPE_CASE_TEST_DISK_JSON'
result=$(printf '[{"name":"Alice","age":30},{"name":"Bob","age":25}]' \
    | ./zig-out/bin/sql-pipe --disk -I json 'SELECT name FROM t WHERE age > 27')
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_DISK_JSON

# Integration test 127: --disk with XML input
# age column is TEXT (XML uses createAllTextTable); comparison works via
# SQLite implicit TEXT→NUMERIC conversion when compared against a numeric literal.
run_case 'test_disk_xml' <<'SQL_PIPE_CASE_TEST_DISK_XML'
result=$(printf '<data><row><name>Alice</name><age>30</age></row><row><name>Bob</name><age>25</age></row></data>' \
    | ./zig-out/bin/sql-pipe --disk -I xml 'SELECT name FROM t WHERE age > 27')
[ "$result" = "Alice" ]
SQL_PIPE_CASE_TEST_DISK_XML

# Integration test 128: --disk with GROUP BY
run_case 'test_disk_group_by' <<'SQL_PIPE_CASE_TEST_DISK_GROUP_BY'
result=$(printf 'region,revenue\nEast,100\nWest,200\nEast,150\nWest,50\n' \
    | ./zig-out/bin/sql-pipe --disk 'SELECT region, SUM(revenue) FROM t GROUP BY region ORDER BY region')
[ "$result" = "$(printf 'East,250\nWest,250')" ]
SQL_PIPE_CASE_TEST_DISK_GROUP_BY

# Integration test 129: --disk with --no-type-inference (all TEXT columns)
# Uses SQLite implicit TEXT→NUMERIC conversion for the numeric comparison.
run_case 'test_disk_no_type_inference' <<'SQL_PIPE_CASE_TEST_DISK_NO_TYPE_INFERENCE'
result=$(printf 'name,age\nAlice,30\nBob,25\nCarol,35' \
    | ./zig-out/bin/sql-pipe --disk --no-type-inference \
    'SELECT name FROM t WHERE age > 27 ORDER BY name')
[ "$result" = "$(printf 'Alice\nCarol')" ]
SQL_PIPE_CASE_TEST_DISK_NO_TYPE_INFERENCE

# Integration test 130: --disk with --header outputs column names in first row
run_case 'test_disk_header' <<'SQL_PIPE_CASE_TEST_DISK_HEADER'
result=$(printf 'name,age\nAlice,30\nBob,25\n' \
    | ./zig-out/bin/sql-pipe --disk --header 'SELECT name, age FROM t ORDER BY age')
[ "$result" = "$(printf 'name,age\nBob,25\nAlice,30')" ]
SQL_PIPE_CASE_TEST_DISK_HEADER

# Integration test 131: --disk with --output writes results to file
run_case 'test_disk_output' <<'SQL_PIPE_CASE_TEST_DISK_OUTPUT'
tmp=$(mktemp)
printf 'name,val\nA,10\nB,20\n' \
    | ./zig-out/bin/sql-pipe --disk --output "$tmp" 'SELECT name FROM t WHERE val > 15'
result=$(cat "$tmp")
rm -f "$tmp"
[ "$result" = "B" ]
SQL_PIPE_CASE_TEST_DISK_OUTPUT

# Integration test 182: --save creates a valid SQLite file (check magic header)
run_case 'test_save_creates_file' <<'SQL_PIPE_CASE_TEST_SAVE_CREATES_FILE'
tmp=$(mktemp)
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --save "$tmp" 'SELECT 1'
[ "$(head -c 15 "$tmp")" = "SQLite format 3" ]
rm -f "$tmp"
SQL_PIPE_CASE_TEST_SAVE_CREATES_FILE

# Integration test 185: persisted DB is queryable by external sqlite3 (skip if not available)
run_case 'test_save_queryable' <<'SQL_PIPE_CASE_TEST_SAVE_QUERYABLE'
command -v sqlite3 >/dev/null 2>&1 || { echo "sqlite3 not available; skip"; exit 0; }
tmp=$(mktemp)
printf 'name,age\nAlice,30\nBob,25\n' | ./zig-out/bin/sql-pipe --save "$tmp" 'SELECT 1'
result=$(sqlite3 "$tmp" 'SELECT name FROM t ORDER BY name')
[ "$result" = "$(printf 'Alice\nBob')" ]
rm -f "$tmp"
SQL_PIPE_CASE_TEST_SAVE_QUERYABLE

# Integration test 186: --save + --disk errors with exit 1
run_case 'test_save_disk_error' <<'SQL_PIPE_CASE_TEST_SAVE_DISK_ERROR'
! printf 'name\nX\n' | ./zig-out/bin/sql-pipe --save "$(mktemp -u)" --disk 'SELECT 1' >/dev/null 2>/dev/null
SQL_PIPE_CASE_TEST_SAVE_DISK_ERROR

# Integration test 187: --save + --columns errors with exit 1 (SaveIncompatibleMode)
run_case 'test_save_columns_error' <<'SQL_PIPE_CASE_TEST_SAVE_COLUMNS_ERROR'
! printf 'a\n1\n' | ./zig-out/bin/sql-pipe --save "$(mktemp -u)" --columns >/dev/null 2>/dev/null
SQL_PIPE_CASE_TEST_SAVE_COLUMNS_ERROR

# Integration test 188: --save with empty path errors (InvalidSavePath)
run_case 'test_save_empty_path' <<'SQL_PIPE_CASE_TEST_SAVE_EMPTY_PATH'
! ./zig-out/bin/sql-pipe --save "" 'SELECT 1' >/dev/null 2>/dev/null
SQL_PIPE_CASE_TEST_SAVE_EMPTY_PATH

# Integration test 189: --save=path form works
run_case 'test_save_equals_form' <<'SQL_PIPE_CASE_TEST_SAVE_EQUALS_FORM'
tmp=$(mktemp)
printf 'name,age\nAlice,30\n' | ./zig-out/bin/sql-pipe --save="$tmp" 'SELECT 1'
[ "$(head -c 15 "$tmp")" = "SQLite format 3" ]
rm -f "$tmp"
SQL_PIPE_CASE_TEST_SAVE_EQUALS_FORM

# Integration test 190: --save + --validate errors (SaveIncompatibleMode on another mode)
run_case 'test_save_validate_error' <<'SQL_PIPE_CASE_TEST_SAVE_VALIDATE_ERROR'
! printf 'a\n1\n' | ./zig-out/bin/sql-pipe --save "$(mktemp -u)" --validate >/dev/null 2>/dev/null
SQL_PIPE_CASE_TEST_SAVE_VALIDATE_ERROR
