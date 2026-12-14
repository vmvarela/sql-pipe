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

# Fixture test 1: CSV file argument — basic query
run_case 'fixture_csv_basic' <<'SQL_PIPE_CASE_FIXTURE_CSV_BASIC'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv 'SELECT product, SUM(amount) FROM orders GROUP BY product ORDER BY product')
expected=$(printf 'Doohickey,200.0\nGadget,125.5\nThingamajig,300.0\nWidget,345.25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_CSV_BASIC

# Fixture test 2: CSV file argument — type inference (amount is REAL, date is DATE)
run_case 'fixture_csv_types' <<'SQL_PIPE_CASE_FIXTURE_CSV_TYPES'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv 'SELECT COUNT(*), SUM(amount) FROM orders WHERE amount > 100')
[ "$result" = "4,770.0" ]
SQL_PIPE_CASE_FIXTURE_CSV_TYPES

# Fixture test 3: CSV file argument — date column works with SQLite date functions
run_case 'fixture_csv_dates' <<'SQL_PIPE_CASE_FIXTURE_CSV_DATES'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv 'SELECT strftime("%Y", date) AS year, SUM(amount) FROM orders GROUP BY year ORDER BY year')
expected=$(printf '2024,970.75')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_CSV_DATES

# Fixture test 4: Multi-file CSV join (orders + customers)
run_case 'fixture_csv_join' <<'SQL_PIPE_CASE_FIXTURE_CSV_JOIN'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv tests/fixtures/customers.csv \
    'SELECT c.name, c.region, SUM(o.amount) as total FROM orders o JOIN customers c ON o.customer_id = c.id GROUP BY c.name ORDER BY total DESC')
expected=$(printf 'Alice,East,395.0\nBob,West,380.5\nCarol,East,195.25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_CSV_JOIN

# Fixture test 5: CSV file via stdin (piped)
run_case 'fixture_csv_stdin' <<'SQL_PIPE_CASE_FIXTURE_CSV_STDIN'
result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe 'SELECT DISTINCT product FROM t ORDER BY product')
expected=$(printf 'Doohickey\nGadget\nThingamajig\nWidget')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_CSV_STDIN

# Fixture test 6: JSON file argument — auto-detected from .json extension
run_case 'fixture_json_file' <<'SQL_PIPE_CASE_FIXTURE_JSON_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/products.json 'SELECT name, price FROM products ORDER BY CAST(price AS REAL) DESC')
expected=$(printf 'Thingamajig,60.0\nDoohickey,50.0\nGadget,40.25\nWidget,25.0')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_JSON_FILE

# Fixture test 7: JSON file — filter and aggregate
run_case 'fixture_json_filter' <<'SQL_PIPE_CASE_FIXTURE_JSON_FILTER'
result=$(./zig-out/bin/sql-pipe tests/fixtures/products.json 'SELECT category, COUNT(*) FROM products GROUP BY category ORDER BY category')
expected=$(printf 'electronics,2\nhardware,2')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_JSON_FILTER

# Fixture test 8: JSON file via stdin
run_case 'fixture_json_stdin' <<'SQL_PIPE_CASE_FIXTURE_JSON_STDIN'
result=$(cat tests/fixtures/products.json | ./zig-out/bin/sql-pipe -I json 'SELECT name FROM t WHERE CAST(stock AS INTEGER) > 0 ORDER BY name')
expected=$(printf 'Doohickey\nGadget\nWidget')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_JSON_STDIN

# Fixture test 9: NDJSON file argument — auto-detected from .ndjson extension
run_case 'fixture_ndjson_file' <<'SQL_PIPE_CASE_FIXTURE_NDJSON_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson 'SELECT event, COUNT(*) FROM events GROUP BY event ORDER BY event')
expected=$(printf 'login,2\nlogout,1\npurchase,2')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_NDJSON_FILE

# Fixture test 10: NDJSON file — user activity summary
run_case 'fixture_ndjson_user' <<'SQL_PIPE_CASE_FIXTURE_NDJSON_USER'
result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson 'SELECT user, COUNT(*) as n FROM events GROUP BY user ORDER BY n DESC, user')
expected=$(printf 'alice,3\nbob,1\ncarol,1')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_NDJSON_USER

# Fixture test 11: XML file argument — auto-detected from .xml extension, with --xml-root/--xml-row
run_case 'fixture_xml_file' <<'SQL_PIPE_CASE_FIXTURE_XML_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/feed.xml -I xml --xml-root channel --xml-row item 'SELECT author, title FROM feed ORDER BY author')
expected=$(printf 'Alice,First Post\nBob,Second Post\nCarol,Third Post')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_XML_FILE

# Fixture test 12: XML file — aggregate views
run_case 'fixture_xml_aggregate' <<'SQL_PIPE_CASE_FIXTURE_XML_AGGREGATE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/feed.xml -I xml --xml-root channel --xml-row item 'SELECT SUM(CAST(views AS INTEGER)) FROM feed')
[ "$result" = "430" ]
SQL_PIPE_CASE_FIXTURE_XML_AGGREGATE

# Fixture test 13: XML file via stdin
run_case 'fixture_xml_stdin' <<'SQL_PIPE_CASE_FIXTURE_XML_STDIN'
result=$(cat tests/fixtures/feed.xml | ./zig-out/bin/sql-pipe -I xml --xml-root channel --xml-row item 'SELECT title FROM t WHERE CAST(views AS INTEGER) > 100 ORDER BY title')
expected=$(printf 'First Post\nThird Post')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_XML_STDIN

# Fixture test 13: Mixed format — CSV file + JSON file join (via shared column)
# orders.csv has "product" column, products.json has "name" column
run_case 'fixture_mixed_join' <<'SQL_PIPE_CASE_FIXTURE_MIXED_JOIN'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv tests/fixtures/products.json \
    'SELECT o.product, p.category, SUM(o.amount) FROM orders o JOIN products p ON o.product = p.name GROUP BY o.product ORDER BY o.product' 2>/dev/null)
expected=$(printf 'Doohickey,hardware,200.0\nGadget,electronics,125.5\nThingamajig,electronics,300.0\nWidget,hardware,345.25')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_MIXED_JOIN

# Fixture test 14: CSV file + NDJSON file mix (auto-detected from extensions)
run_case 'fixture_csv_ndjson_mix' <<'SQL_PIPE_CASE_FIXTURE_CSV_NDJSON_MIX'
result=$(./zig-out/bin/sql-pipe tests/fixtures/events.ndjson tests/fixtures/customers.csv \
    'SELECT c.name, e.event FROM events e JOIN customers c ON LOWER(e.user) = LOWER(c.name) ORDER BY c.name, e.event')
expected=$(printf 'Alice,login\nAlice,logout\nAlice,purchase\nBob,purchase\nCarol,login')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_CSV_NDJSON_MIX

# Fixture test 15: --columns with fixture file (via stdin)
run_case 'fixture_columns' <<'SQL_PIPE_CASE_FIXTURE_COLUMNS'
result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe --columns)
expected=$(printf 'id\ncustomer_id\nproduct\namount\ndate')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_COLUMNS

# Fixture test 16: --validate with fixture file (via stdin)
run_case 'fixture_validate' <<'SQL_PIPE_CASE_FIXTURE_VALIDATE'
result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe --validate)
echo "$result" | grep -q 'OK: 7 rows, 5 columns'
SQL_PIPE_CASE_FIXTURE_VALIDATE

# Fixture test 17: --sample with fixture file (via stdin)
run_case 'fixture_sample' <<'SQL_PIPE_CASE_FIXTURE_SAMPLE'
result=$(cat tests/fixtures/orders.csv | ./zig-out/bin/sql-pipe --sample 2 2>/dev/null)
expected=$(printf 'id,customer_id,product,amount,date\n1,1,Widget,150.00,2024-01-15\n2,2,Gadget,80.50,2024-02-20')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_SAMPLE

# Fixture test 18: --output with fixture file
run_case 'fixture_output' <<'SQL_PIPE_CASE_FIXTURE_OUTPUT'
tmp=$(mktemp)
./zig-out/bin/sql-pipe tests/fixtures/orders.csv --output "$tmp" 'SELECT COUNT(*) FROM orders'
result=$(cat "$tmp")
rm -f "$tmp"
[ "$result" = "7" ]
SQL_PIPE_CASE_FIXTURE_OUTPUT

# Fixture test 19: JSON output from CSV fixture
run_case 'fixture_json_output' <<'SQL_PIPE_CASE_FIXTURE_JSON_OUTPUT'
result=$(./zig-out/bin/sql-pipe tests/fixtures/customers.csv --json 'SELECT name, region FROM customers ORDER BY name')
expected='[{"name":"Alice","region":"East"},{"name":"Bob","region":"West"},{"name":"Carol","region":"East"}]'
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_JSON_OUTPUT

# Fixture test 20: --header with fixture file
run_case 'fixture_header' <<'SQL_PIPE_CASE_FIXTURE_HEADER'
result=$(./zig-out/bin/sql-pipe tests/fixtures/customers.csv --header 'SELECT name FROM customers ORDER BY name')
expected=$(printf 'name\nAlice\nBob\nCarol')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_HEADER

# Fixture test 21: --columns with file argument
run_case 'fixture_columns_file' <<'SQL_PIPE_CASE_FIXTURE_COLUMNS_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv --columns)
expected=$(printf 'id\ncustomer_id\nproduct\namount\ndate')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_COLUMNS_FILE

# Fixture test 22: --validate with file argument
run_case 'fixture_validate_file' <<'SQL_PIPE_CASE_FIXTURE_VALIDATE_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv --validate)
echo "$result" | grep -q 'OK: 7 rows, 5 columns'
SQL_PIPE_CASE_FIXTURE_VALIDATE_FILE

# Fixture test 23: --sample with file argument
run_case 'fixture_sample_file' <<'SQL_PIPE_CASE_FIXTURE_SAMPLE_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/orders.csv --sample 2 2>/dev/null)
expected=$(printf 'id,customer_id,product,amount,date\n1,1,Widget,150.00,2024-01-15\n2,2,Gadget,80.50,2024-02-20')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_SAMPLE_FILE

# Fixture test 168a: YAML file argument — auto-detected from .yaml extension
# Note: YAML preserves original number formatting (e.g., 25.00 stays 25.00)
run_case 'fixture_yaml_file' <<'SQL_PIPE_CASE_FIXTURE_YAML_FILE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/users.yaml 'SELECT name, price FROM users ORDER BY CAST(price AS REAL) DESC')
expected=$(printf 'Thingamajig,60.00\nDoohickey,50.00\nGadget,40.25\nWidget,25.00')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_YAML_FILE

# Fixture test 168b: YAML file argument — .yml extension alias
run_case 'fixture_yaml_yml_alias' <<'SQL_PIPE_CASE_FIXTURE_YAML_YML_ALIAS'
result=$(./zig-out/bin/sql-pipe tests/fixtures/users.yml 'SELECT name FROM users WHERE category = "hardware" ORDER BY name')
expected=$(printf 'Doohickey\nWidget')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_YAML_YML_ALIAS

# Fixture test 168c: YAML file via stdin with -I yaml
run_case 'fixture_yaml_stdin' <<'SQL_PIPE_CASE_FIXTURE_YAML_STDIN'
result=$(cat tests/fixtures/users.yaml | ./zig-out/bin/sql-pipe -I yaml 'SELECT name FROM t WHERE CAST(stock AS INTEGER) > 0 ORDER BY name')
expected=$(printf 'Doohickey\nGadget\nWidget')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_YAML_STDIN

# Fixture test 168d: YAML file — filter and aggregate
run_case 'fixture_yaml_aggregate' <<'SQL_PIPE_CASE_FIXTURE_YAML_AGGREGATE'
result=$(./zig-out/bin/sql-pipe tests/fixtures/users.yaml 'SELECT category, COUNT(*) FROM users GROUP BY category ORDER BY category')
expected=$(printf 'electronics,2\nhardware,2')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_YAML_AGGREGATE

# Fixture test 168e: YAML comments are transparent
run_case 'fixture_yaml_comments' <<'SQL_PIPE_CASE_FIXTURE_YAML_COMMENTS'
result=$(printf -- '# This is a comment\n# Another comment\n- name: Alice\n  age: 30\n# Mid comment\n- name: Bob\n  age: 25\n' \
    | ./zig-out/bin/sql-pipe -I yaml 'SELECT name FROM t ORDER BY name')
expected=$(printf 'Alice\nBob')
[ "$result" = "$expected" ]
SQL_PIPE_CASE_FIXTURE_YAML_COMMENTS

# Fixture test 168f: Malformed YAML — error exit 2 with line number
run_case 'fixture_yaml_malformed' <<'SQL_PIPE_CASE_FIXTURE_YAML_MALFORMED'
msg=$(printf -- '- name: Alice\n\tbad: indent\n' | ./zig-out/bin/sql-pipe -I yaml 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'YAML parse error at line' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_FIXTURE_YAML_MALFORMED

# Fixture test 168g: Empty YAML input — graceful (returns 0, no crash)
run_case 'fixture_yaml_empty' <<'SQL_PIPE_CASE_FIXTURE_YAML_EMPTY'
result=$(./zig-out/bin/sql-pipe -I yaml 'SELECT 1 AS one' < /dev/null 2>/dev/null)
[ "$result" = "1" ]
SQL_PIPE_CASE_FIXTURE_YAML_EMPTY

# Fixture test 168h: Multi-document YAML stream — error exit 2
run_case 'fixture_yaml_multidoc' <<'SQL_PIPE_CASE_FIXTURE_YAML_MULTIDOC'
msg=$(printf -- '- name: Alice\n---\n- name: Bob\n' | ./zig-out/bin/sql-pipe -I yaml 'SELECT 1' 2>&1 >/dev/null; echo "EXIT:$?")
echo "$msg" | grep -q 'multiple documents not supported' && echo "$msg" | grep -q 'EXIT:2'
SQL_PIPE_CASE_FIXTURE_YAML_MULTIDOC
