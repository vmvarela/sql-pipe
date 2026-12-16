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

# Integration test 191: --repl basic: pipe query, get result
run_case 'test_repl_basic' <<'SQL_PIPE_CASE_TEST_REPL_BASIC'
printf 'SELECT 1+1 as result;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin | grep -q '2'
SQL_PIPE_CASE_TEST_REPL_BASIC

# Integration test 192: --repl strips trailing semicolon
run_case 'test_repl_strip' <<'SQL_PIPE_CASE_TEST_REPL_STRIP'
printf 'SELECT 2+2;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin | grep -q '4'
SQL_PIPE_CASE_TEST_REPL_STRIP

# Integration test 193: --repl multi-statement on one line (issue #239)
run_case 'test_repl_multi' <<'SQL_PIPE_CASE_TEST_REPL_MULTI'
out=$(printf 'SELECT 1; SELECT 2;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
test "$(echo "$out" | grep -c '^1$')" = "1" && test "$(echo "$out" | grep -c '^2$')" = "1"
SQL_PIPE_CASE_TEST_REPL_MULTI

# Integration test 193b: --repl semicolon inside string literal and line comment (issue #239)
run_case 'test_repl_string_semicolon' <<'SQL_PIPE_CASE_TEST_REPL_STRING_SEMICOLON'
out=$(printf "SELECT 'a;b';\nSELECT 1 -- ;\n+ 1;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
test "$(echo "$out" | grep -c '^a;b$')" = "1" && test "$(echo "$out" | grep -c '^2$')" = "1"
SQL_PIPE_CASE_TEST_REPL_STRING_SEMICOLON

# Integration test 193c: --repl .read executes every statement, quoted semicolon (issue #239)
run_case 'test_repl_read_multi' <<'SQL_PIPE_CASE_TEST_REPL_READ_MULTI'
tmp=$(mktemp); printf "SELECT 'x;y';\nSELECT 7;\n" > "$tmp"
out=$(printf ".read $tmp\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null); rm -f "$tmp"
test "$(echo "$out" | grep -c '^x;y$')" = "1" && test "$(echo "$out" | grep -c '^7$')" = "1"
SQL_PIPE_CASE_TEST_REPL_READ_MULTI

# Integration test 193g: --repl .read stops at first error, REPL continues
# at the next prompt; statements after the failure do not run (issue #239)
run_case 'test_repl_read_error' <<'SQL_PIPE_CASE_TEST_REPL_READ_ERROR'
tmp=$(mktemp); err=$(mktemp); printf "SELECT * FROM nonexistent;\nSELECT 9;\n" > "$tmp"
out=$(printf ".read $tmp\nSELECT 2;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>"$err")
grep -q 'error:' "$err" && test "$(echo "$out" | grep -cx '2')" = "1" && test "$(echo "$out" | grep -cx '9')" = "0"; rc=$?
rm -f "$tmp" "$err"; exit $rc
SQL_PIPE_CASE_TEST_REPL_READ_ERROR

# Integration test 193d: --repl side-effect statements execute with --table (issue #239)
run_case 'test_repl_table_side_effects' <<'SQL_PIPE_CASE_TEST_REPL_TABLE_SIDE_EFFECTS'
out=$(printf 'CREATE TABLE t (a);\nINSERT INTO t VALUES (5);\nSELECT a FROM t;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin --table 2>/dev/null); echo "$out" | grep -Fq '│ 5 │'
SQL_PIPE_CASE_TEST_REPL_TABLE_SIDE_EFFECTS

# Integration test 193e: --repl INSERT...RETURNING executes exactly once with --table (issue #239)
# The RETURNING row and final count must each appear once.
run_case 'test_repl_returning_once' <<'SQL_PIPE_CASE_TEST_REPL_RETURNING_ONCE'
out=$(printf "CREATE TABLE t (a);\nINSERT INTO t VALUES (7) RETURNING a;\nSELECT COUNT(*) FROM t;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin --table 2>/dev/null)
test "$(printf '%s\n' "$out" | grep -c '^7$')" = "1" && echo "$out" | grep -Eq '│[[:space:]]*1[[:space:]]*│'
SQL_PIPE_CASE_TEST_REPL_RETURNING_ONCE

# Integration test 193h: --repl INSERT...RETURNING executes once with Markdown
run_case 'test_repl_returning_once_markdown' <<'SQL_PIPE_CASE_TEST_REPL_RETURNING_ONCE_MARKDOWN'
out=$(printf "CREATE TABLE t (a);\nINSERT INTO t VALUES (7) RETURNING a;\nSELECT COUNT(*) FROM t;\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin -O markdown 2>/dev/null)
test "$(printf '%s\n' "$out" | grep -c '^7$')" = "1" && echo "$out" | grep -Eq '\|[[:space:]]*1[[:space:]]*\|'
SQL_PIPE_CASE_TEST_REPL_RETURNING_ONCE_MARKDOWN

# Integration test 193i: .schema treats its table name as a SQL literal
run_case 'test_repl_schema_literal' <<'SQL_PIPE_CASE_TEST_REPL_SCHEMA_LITERAL'
out=$(printf "CREATE TABLE victim (x);\nCREATE TABLE \"x'; DROP TABLE victim;--\" (x);\n.schema x'; DROP TABLE victim;--\n.tables\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
echo "$out" | grep -Fxq 'victim'
SQL_PIPE_CASE_TEST_REPL_SCHEMA_LITERAL

# Integration test 193f: --repl preserves blank lines and edge spaces inside string literals (issue #239)
# A blank line inside the literal is preserved along with edge spaces.
run_case 'test_repl_multiline_literal' <<'SQL_PIPE_CASE_TEST_REPL_MULTILINE_LITERAL'
printf "SELECT hex('  lead\n\n  trail  ');\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null | grep -qx '20206C6561640A0A2020747261696C2020'
SQL_PIPE_CASE_TEST_REPL_MULTILINE_LITERAL

run_case 'REPL preserves a literal CR before a CRLF line ending' <<'SQL_PIPE_CASE_REPL_CRLF'
printf "SELECT hex('a\r\nb\r\r\nc');\r\n.exit\r\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null | grep -qx '610A620D0A63'
SQL_PIPE_CASE_REPL_CRLF

# Integration test 194: --repl SQL error continues; statements after the
# failure in the same submission do not run, next prompt does (issue #239)
run_case 'test_repl_error_continues' <<'SQL_PIPE_CASE_TEST_REPL_ERROR_CONTINUES'
err=$(mktemp)
out=$(printf 'SELECT * FROM nonexistent; SELECT 9;\nSELECT 2;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>"$err")
grep -q 'error:' "$err" && test "$(echo "$out" | grep -cx '2')" = "1" && test "$(echo "$out" | grep -cx '9')" = "0"; rc=$?
rm -f "$err"; exit $rc
SQL_PIPE_CASE_TEST_REPL_ERROR_CONTINUES

# Integration test 195: --repl exit on EOF (no .exit)
run_case 'test_repl_exit_eof' <<'SQL_PIPE_CASE_TEST_REPL_EXIT_EOF'
printf 'SELECT 1;\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
SQL_PIPE_CASE_TEST_REPL_EXIT_EOF

# Integration test 196: --repl empty line no crash
run_case 'test_repl_empty_line' <<'SQL_PIPE_CASE_TEST_REPL_EMPTY_LINE'
printf '\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
SQL_PIPE_CASE_TEST_REPL_EMPTY_LINE

# Integration test 197: --repl semicolon-only no crash
run_case 'test_repl_semicolon_only' <<'SQL_PIPE_CASE_TEST_REPL_SEMICOLON_ONLY'
printf ';\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
SQL_PIPE_CASE_TEST_REPL_SEMICOLON_ONLY

# Integration test 198: --repl .quit alias exits
run_case 'test_repl_quit' <<'SQL_PIPE_CASE_TEST_REPL_QUIT'
printf '.quit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
SQL_PIPE_CASE_TEST_REPL_QUIT

# Integration test 199: --repl .q alias exits
run_case 'test_repl_q' <<'SQL_PIPE_CASE_TEST_REPL_Q'
printf '.q\n' | ./zig-out/bin/sql-pipe --repl --no-stdin >/dev/null 2>/dev/null; test $? -eq 0
SQL_PIPE_CASE_TEST_REPL_Q

# Integration test 200: --repl with data file loads table (use --no-stdin to prevent pipe conflict)
run_case 'test_repl_with_file' <<'SQL_PIPE_CASE_TEST_REPL_WITH_FILE'
printf '.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin tests/fixtures/customers.csv 2>&1 | grep -q 'Entering interactive mode'
SQL_PIPE_CASE_TEST_REPL_WITH_FILE

# Integration test 201: --repl with --table flag accepted (piped)
run_case 'test_repl_table_flag' <<'SQL_PIPE_CASE_TEST_REPL_TABLE_FLAG'
printf 'SELECT 1;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin --table | grep -q '1'
SQL_PIPE_CASE_TEST_REPL_TABLE_FLAG

# Integration test 202: --repl with --columns returns the usage error
run_case 'test_repl_incompat_columns' <<'SQL_PIPE_CASE_TEST_REPL_INCOMPAT_COLUMNS'
msg=$(./zig-out/bin/sql-pipe --repl --columns </dev/null 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q '^error: --repl cannot be combined with other special modes$' && echo "$msg" | grep -q '^EXIT:1$'
SQL_PIPE_CASE_TEST_REPL_INCOMPAT_COLUMNS

# Integration test 238: --repl with --inspect returns the usage error
run_case 'test_repl_incompat_inspect' <<'SQL_PIPE_CASE_TEST_REPL_INCOMPAT_INSPECT'
msg=$(./zig-out/bin/sql-pipe --repl --inspect columns </dev/null 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q '^error: --repl cannot be combined with other special modes$' && echo "$msg" | grep -q '^EXIT:1$'
SQL_PIPE_CASE_TEST_REPL_INCOMPAT_INSPECT

# Integration test 203: --repl incompatible with -f
run_case 'test_repl_incompat_file' <<'SQL_PIPE_CASE_TEST_REPL_INCOMPAT_FILE'
! ./zig-out/bin/sql-pipe --repl -f /dev/null >/dev/null 2>/dev/null
SQL_PIPE_CASE_TEST_REPL_INCOMPAT_FILE

# Integration test 204: --repl .help shows commands
run_case 'test_repl_help' <<'SQL_PIPE_CASE_TEST_REPL_HELP'
printf '.help\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>&1 | grep -q '\.tables'
SQL_PIPE_CASE_TEST_REPL_HELP

# Integration test 205: --repl .tables shows table name
run_case 'test_repl_tables' <<'SQL_PIPE_CASE_TEST_REPL_TABLES'
printf '.tables\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin tests/fixtures/customers.csv 2>/dev/null | grep -q 'customers'
SQL_PIPE_CASE_TEST_REPL_TABLES

# Integration test 206: --repl .schema shows CREATE TABLE
run_case 'test_repl_schema' <<'SQL_PIPE_CASE_TEST_REPL_SCHEMA'
printf '.schema\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin tests/fixtures/customers.csv 2>/dev/null | grep -q 'CREATE TABLE'
SQL_PIPE_CASE_TEST_REPL_SCHEMA

# Integration test 207: --repl .read file executes queries
run_case 'test_repl_read' <<'SQL_PIPE_CASE_TEST_REPL_READ'
tmp=$(mktemp); printf 'SELECT 42;\n' > "$tmp"; printf ".read $tmp\n.exit\n" | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null | grep -q '42'; rm -f "$tmp"
SQL_PIPE_CASE_TEST_REPL_READ

# Integration test 208: --repl unknown dot command shows error
run_case 'test_repl_dot_unknown' <<'SQL_PIPE_CASE_TEST_REPL_DOT_UNKNOWN'
printf '.bogus\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>&1 | grep -q 'unknown command'
SQL_PIPE_CASE_TEST_REPL_DOT_UNKNOWN

# Integration test 209: --repl multi-line query
run_case 'test_repl_multiline' <<'SQL_PIPE_CASE_TEST_REPL_MULTILINE'
printf 'SELECT 1\n+ 1;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null | grep -q '2'
SQL_PIPE_CASE_TEST_REPL_MULTILINE

# Integration test 210: --repl multi-line blank line does not force-submit;
# sqlite3_complete submits only when the buffer is complete (issue #239)
run_case 'test_repl_multiline_empty' <<'SQL_PIPE_CASE_TEST_REPL_MULTILINE_EMPTY'
out=$(printf 'SELECT 1\n\n+ 1;\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null)
test "$(echo "$out" | grep -cx '2')" = "1" && test "$(echo "$out" | grep -cx '1')" = "0"
SQL_PIPE_CASE_TEST_REPL_MULTILINE_EMPTY

# Integration test 211: --repl .exit works in multi-line mode
run_case 'test_repl_exit_multiline' <<'SQL_PIPE_CASE_TEST_REPL_EXIT_MULTILINE'
printf 'SELECT 1\n.exit\n' | ./zig-out/bin/sql-pipe --repl --no-stdin 2>/dev/null >/dev/null; test $? -eq 0
SQL_PIPE_CASE_TEST_REPL_EXIT_MULTILINE

# Integration test 197f: -p rejected with inspect modes and --repl; completions mention it
run_case 'test_param_modes' <<'SQL_PIPE_CASE_TEST_PARAM_MODES'
set -euo pipefail
bin=./zig-out/bin/sql-pipe
msg=$(printf 'a\n1\n' | "$bin" --columns -p x=1 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'cannot be combined with --inspect or --repl' || exit 1
echo "$msg" | grep -q 'EXIT:1' || exit 1
msg=$(printf 'SELECT 1;\n.exit\n' | "$bin" --repl --no-stdin -p x=1 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'cannot be combined with --inspect or --repl' || exit 1
echo "$msg" | grep -q 'EXIT:1' || exit 1
"$bin" --completions bash | grep -q -- '--param' || exit 1
"$bin" --completions zsh | grep -q -- '--param' || exit 1
"$bin" --completions fish | grep -q -- 'param' || exit 1
"$bin" --help 2>&1 >/dev/null | grep -q -- '--param' || exit 1
SQL_PIPE_CASE_TEST_PARAM_MODES
