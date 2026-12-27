# sql-pipe

[![CI](https://github.com/vmvarela/sql-pipe/actions/workflows/ci.yml/badge.svg)](https://github.com/vmvarela/sql-pipe/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/vmvarela/sql-pipe)](https://github.com/vmvarela/sql-pipe/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

`sql-pipe` reads CSV, JSON, NDJSON, YAML, XML, or Parquet from stdin or file arguments, loads it into an in-memory SQLite database, runs a SQL query, and prints the results. No server, no schema files, no setup. Use `--save` to persist the database to a file for later reuse.

It exists because `awk` is cryptic, spinning up a Python interpreter for a one-liner feels wrong, and `sqlite3 :memory:` takes four commands before you can query anything. If you know SQL and work with CSV in the terminal, this is the tool you've been reaching for.

```sh
$ sql-pipe --url https://example.com/data.csv 'SELECT region, SUM(revenue) FROM url0 GROUP BY region ORDER BY 2 DESC'

# Or pass files directly — each file becomes a table named after its basename
$ sql-pipe orders.csv 'SELECT * FROM orders WHERE amount > 100'
```

![sql-pipe demo: joining two CSV files, counting errors in NDJSON logs, and profiling a CSV with --inspect stats](docs/demo.gif)

## Install

```sh
# macOS / Linux (Homebrew)
brew tap vmvarela/homebrew-tap && brew install sql-pipe

# Linux / macOS (shell installer)
curl -sSL https://raw.githubusercontent.com/vmvarela/sql-pipe/master/install.sh | sh

# npm (Node.js >= 18)
npm install -g @vmvarela/sql-pipe
```

Pre-built binaries for Linux, macOS and Windows are on the [Releases page](https://github.com/vmvarela/sql-pipe/releases). PyPI, OCI containers, APT, RPM, APK, AUR, Nix, Scoop, WinGet (pending review) and building from source are covered in [docs/install.md](docs/install.md).

## Usage

Input comes from stdin or file arguments. For CSV and TSV, the first row must be a header — those column names become the schema. Results go to stdout as comma-separated values by default.

### Named sources

Use a local YAML catalog to reuse file and HTTP inputs without repeating their locations:

```yaml
ventas:
  location: data/sales.csv
github.release:
  location: https://api.github.com/repos/vmvarela/sql-pipe/releases/latest
  format: json
```

```sh
sql-pipe --sources sources.yaml @ventas @github.release \
    'SELECT COUNT(*), tag_name FROM ventas CROSS JOIN github_release'
```

Each entry has a `location` and optional `format`. For nested JSON, `json_path: data.items` selects the rows for that source, whether local or HTTP. Local paths are relative to the catalog.
HTTP sources can also specify `headers_file: private.headers` (relative to the catalog);
it uses the existing private header-file mechanism. Keep credential values out of the catalog
and do not commit the header file. Use only catalogs you trust.
HTTP inputs use the same fetching and loading logic as `--url`.
Dots in source names become underscores in SQL table names.
Only requested entries are loaded; other file arguments continue to work as before.
References are resolved only when `--sources` is supplied (use `./@filename` for a literal file).
Quote references in PowerShell, e.g. `'@github.release'`.
This initial catalog is local and read-only; pagination and persistent caching are not part of it.
If input loading fails, an existing output file is not truncated and imports into a saved database are rolled back.

### URL input

Each `--url` creates a table named by its position, starting with `url0`. Use `NAME=URL` to choose a name. The format override `-I` and repeated `--http-header` options apply to the preceding URL. The default response limit is 100 MiB per URL. Each HTTP source has a 30-second whole-request timeout, including redirects. The conventional proxy environment variables are honored (`http_proxy`/`HTTP_PROXY`, `https_proxy`/`HTTPS_PROXY`, `all_proxy`/`ALL_PROXY`, with `no_proxy`/`NO_PROXY` bypass rules) for `http://` and `https://` proxies only; SOCKS proxies are rejected. HTTPS is tunneled with `CONNECT`, so TLS stays end-to-end with the origin. Redirects are followed only without custom headers, never downgrade `https://` to `http://`, and never hop from a public origin into loopback, private, or link-local address space. `Accept-Encoding` is negotiated by the client (gzip/deflate decompression is transparent), and framing headers such as `Content-Length` cannot be set with `--http-header`.

```sh
$ sql-pipe --url 'https://example.com/orders.csv?page=2' 'SELECT * FROM url0'
$ sql-pipe --url orders=https://example.com/orders.csv --http-header @headers.txt \
    'SELECT * FROM orders'
```

Use `--http-header @PATH` for credentials so the process arguments contain only
the path, not the header values. Keep the file private. It must contain at
least one header, with one `Key: Value` pair per line, and be no larger than
64 KiB. Blank lines are ignored. File and inline headers can be mixed in order
for the preceding URL.
On supported systems, `@/dev/fd/3` can point to an inherited descriptor; `@-`
does not read headers from stdin. Requests with custom headers never follow
redirects.

Use `--json-path` to select a nested array of rows. Each URL can use a different path.

```sh
$ sql-pipe --url users=https://example.com/users -I json --json-path data.users \
    --url orders=https://example.com/orders -I json --json-path results.orders \
    'SELECT users.name, orders.total FROM users JOIN orders ON users.id = orders.user_id'
```

### Stdin input (table `t`)

When reading from stdin, data is loaded into a table called `t`:

```sh
$ printf 'name,age\nAlice,30\nBob,25\nCarol,35' | sql-pipe 'SELECT * FROM t'
Alice,30
Bob,25
Carol,35
```

When stdout is a terminal (not piped), results are automatically formatted as an aligned table:

```sh
$ printf 'name,age\nAlice,30\nBob,25\nCarol,35' | sql-pipe 'SELECT * FROM t'
┌───────┬─────┐
│ name  │ age │
├───────┼─────┤
│ Alice │  30 │
│ Bob   │  25 │
│ Carol │  35 │
└───────┴─────┘
```

Numeric columns are right-aligned, text columns left-aligned. Pipe the output and it stays CSV — no behavior change for scripts. Use `--table` to force table output or `--no-table` to force CSV.

For read-only queries, table and Markdown output use two passes: one to measure column widths and another to render rows. The statement is run again for the second pass, so volatile expressions such as `random()` or `CURRENT_TIMESTAMP` may produce different values or widths. Use streaming CSV output with `--no-table` to evaluate the query once. Writes with `RETURNING` run once and buffer the returned rows for alignment.

### Custom NULL representation

SQL NULL values show as the literal string `NULL` in CSV, TSV, and table output by default. Use `--null-value` to pick your own:

```sh
$ printf 'name,email\nAlice,alice@example.com\nBob,\nCarol,carol@example.com' \
  | sql-pipe --null-value '' 'SELECT * FROM t'
Alice,alice@example.com
Bob,
Carol,carol@example.com
```

Pass `--null-value ''` for an empty string, `--null-value 'N/A'`, or any other label that better fits your downstream tool. Has no effect on JSON output (JSON always uses native `null`).

For JSON and NDJSON input, pass `-I json` (an array of objects or one non-empty object) or `-I ndjson` (one object per line). Column names are taken from the keys of the first object:

```sh
$ printf '[{"name":"Alice","score":95},{"name":"Bob","score":72}]' \
  | sql-pipe -I json 'SELECT name, score FROM t WHERE score > 80'
Alice,95
```

A root JSON object becomes one row, including for JSON URL input. Nested objects and arrays are kept as JSON text, so `json_each` can expand an array without dropping its sibling fields:

```sh
$ printf '%s\n' '{"next_page":"cursor-2","items":[{"id":1}]}' \
  | sql-pipe -I json "SELECT t.next_page, json_extract(j.value, '$.id') FROM t, json_each(t.items) AS j"
cursor-2,1
```

If you specify `--json-path`, it must still select an array of objects.

For YAML input, pass `-I yaml` (reads a top-level sequence of mappings). Both `.yaml` and `.yml` extensions are auto-detected. All values are loaded as `TEXT`:

```sh
$ cat users.yaml
- name: Alice
  country: US
- name: Bob
  country: UK
- name: Carol
  country: DE

$ cat users.yaml | sql-pipe -I yaml 'SELECT name FROM t WHERE country != "US" ORDER BY name'
Bob
Carol
```

YAML is auto-detected from the `.yaml` and `.yml` extensions, or use `-I yaml` explicitly. Comments (`#`), flow-style mappings (`[{name: Alice}]`), and standard scalar types (strings, numbers, booleans) work transparently. Multi-document streams and anchors/aliases are rejected with a clear error.

Columns are auto-detected as `INTEGER`, `REAL`, `DATE`, `DATETIME`, or `TEXT` based on the first 100 rows. Date and datetime values are normalized to ISO 8601 on insert, so SQLite date functions (`date()`, `strftime()`, `julianday()`) work immediately. Use `--no-type-inference` to force all columns to `TEXT`:

```sh
$ cat orders.csv | sql-pipe 'SELECT COUNT(*), AVG(amount) FROM t WHERE status = "paid"'
142,87.35
```

Column names with spaces work — quote them in SQL:

```sh
$ cat report.csv | sql-pipe 'SELECT "first name", "last name" FROM t WHERE "dept id" = "42"'
```

Use a custom input delimiter with `-d` / `--delimiter` (1–8 characters), or `--tsv` for tab-separated files:

```sh
$ cat data.psv | sql-pipe -d '|' 'SELECT * FROM t'
$ cat data.tsv | sql-pipe --tsv 'SELECT * FROM t'
# equivalent:
$ cat data.tsv | sql-pipe --delimiter '\t' 'SELECT * FROM t'
# multi-character delimiters:
$ cat data.psv | sql-pipe -d '||' 'SELECT * FROM t'
$ cat report.txt | sql-pipe --delimiter '  ' 'SELECT * FROM t'   # two spaces
```

Output results as a JSON array of objects with `--json`:

```sh
$ printf 'name,age\nAlice,30\nBob,25' | sql-pipe --json 'SELECT * FROM t'
[{"name":"Alice","age":30},{"name":"Bob","age":25}]
```

`--json` is mutually exclusive with `-H`/`--header`. It can be combined with `-d`/`--delimiter` and `--tsv` to read non-comma-separated input.

For XML input and output, use `-I xml` / `-O xml`. By default the root element is `<results>` and each row is `<row>`. Override with `--xml-root` and `--xml-row`:

```sh
$ printf 'name,age\nAlice,30\nBob,25' | sql-pipe -O xml 'SELECT * FROM t'
<?xml version="1.0" encoding="UTF-8"?>
<results>
<row><name>Alice</name><age>30</age></row>
<row><name>Bob</name><age>25</age></row>
</results>

$ cat data.xml | sql-pipe -I xml 'SELECT name FROM t WHERE age > 25'
```

XML input must be well-formed UTF-8 XML. Undefined entities (e.g. `&copy;`), unescaped ampersands, invalid tags or attributes, and trailing content are errors. Use numeric character references (e.g. `&#169;`) or literal UTF-8 characters instead. DTDs (DOCTYPE) are not supported. Element names retain their namespace prefixes as literal column names; namespace resolution and schema validation are not performed. Nested XML and CDATA are preserved as raw markup, and self-closing columns remain NULL rather than empty strings.

Real-world XML documents (RSS feeds, API responses) nest rows inside a container element. Use `--xml-root` to navigate to the row container and `--xml-row` to filter by element tag:

```sh
# Query an RSS feed: channel/item → rows
$ sql-pipe --url https://feeds.feedburner.com/TheHackersNews -I xml \
    --xml-root channel --xml-row item 'SELECT title FROM url0 LIMIT 5'

# Query XML with a custom root and row name
$ cat events.xml | sql-pipe -I xml --xml-root events --xml-row event \
    'SELECT name, date FROM t WHERE type = "conference"'
```

### File arguments

Pass files as positional arguments instead of piping through stdin. Each file becomes a table named after its basename (without extension). The input format is auto-detected from the file extension (`.csv`, `.tsv`, `.json`, `.ndjson`, `.yaml`, `.yml`, `.xml`, `.parquet`):

```sh
# Single file — no more cat
$ sql-pipe orders.csv 'SELECT * FROM orders WHERE amount > 100'

# Parquet file — extension auto-detected, no -I needed
$ sql-pipe data.parquet 'SELECT name FROM data WHERE active = true'

# YAML file — .yaml and .yml both auto-detect
$ sql-pipe users.yaml 'SELECT name FROM users WHERE country = "US"'

# Multi-file join — the #1 reason people reach for DuckDB
$ sql-pipe orders.csv customers.csv \
    'SELECT c.name, SUM(o.amount) FROM orders o
     JOIN customers c ON o.cust_id = c.id GROUP BY c.name'
```

Gzip-compressed inputs are handled transparently (gzip only). A file ending in `.gz`
is decompressed automatically; the format is detected from the inner extension, and
the table name comes from the inner basename:

```sh
$ sql-pipe data.csv.gz 'SELECT COUNT(*) FROM data'
```

Gzipped stdin is detected by its magic bytes, so both decompressed and compressed
pipes work:

```sh
$ zcat huge.csv.gz | sql-pipe 'SELECT * FROM t'          # decompressed by zcat
$ gzip -c data.ndjson | sql-pipe 'SELECT * FROM t'       # gzip stdin magic detection
```

Use `-I` to override auto-detection when the extension is wrong or ambiguous (`.txt`, `.dat`):

```sh
$ sql-pipe -I tsv data.txt 'SELECT * FROM data'
```

In a query, stdin is named `stdin` alongside files or URLs and `t` when used alone.

```sh
$ cat events.csv | sql-pipe users.csv 'SELECT * FROM stdin JOIN users ON stdin.uid = users.id'

$ cat data.csv | sql-pipe 'SELECT * FROM t'
```

Use `--` to separate files from the query when needed (e.g. if a filename starts with `-`):

```sh
$ sql-pipe -- data.csv 'SELECT * FROM data'
```

Chain queries by piping back in — useful for two-pass aggregations. Pass `-H` to the first call so the second one sees column names:

```sh
$ cat events.csv \
  | sql-pipe -H 'SELECT user_id, COUNT(*) as n FROM t GROUP BY user_id' \
  | sql-pipe 'SELECT * FROM t WHERE n > 100'
```

### Query from file

For complex queries, store the SQL in a file and pass it with `-f` / `--file`:

```sh
$ sql-pipe -f analysis.sql orders.csv
$ cat data.csv | sql-pipe -f analysis.sql
$ sql-pipe --file=query.sql orders.csv customers.csv
```

When `-f` is used, all positional arguments are treated as data files (no positional query needed).

### Before asking for a flag: SQL and the shell already do it

sql-pipe pipes data into SQLite — column transformation and file comparison are
solved by SQL and standard shell tools, no dedicated flags needed.

**Select, rename, or cast columns** — use plain SQL instead of load-time flags:

```sh
# select + rename
sql-pipe data.csv 'SELECT name, amount AS revenue FROM t'
# cast (e.g. keep ZIP leading zeros)
sql-pipe data.csv 'SELECT CAST(zip AS TEXT) AS zip, amount FROM t'
```

**Compare schemas of two files** — compose `--schema` with `diff`:

```sh
diff <(sql-pipe --schema v1.csv) <(sql-pipe --schema v2.csv)
```

### Flags

| Flag | Description |
|------|-------------|
| `-d`, `--delimiter <string>` | Input field delimiter (1-8 characters, default `,`) |
| `--tsv` | Alias for `--delimiter '\t'` |
| `-I`, `--input-format <fmt>` | Input format: `csv` (default), `tsv`, `json`, `ndjson`, `yaml`, `xml`, `parquet`. Overrides file extension auto-detection. Both `.yaml` and `.yml` file extensions auto-detect to `yaml`. |
| `-O`, `--output-format <fmt>` | Output format: `csv` (default), `tsv`, `json`, `ndjson`, `xml`, `markdown` (alias: `md`), `html`, `sql` |
| `--sql-table <name>` | Target table name for `-O sql` INSERT output (default: `t`) |
| `--no-type-inference` | Treat all columns as TEXT (skip auto-detection) |
| `-H`, `--header` | Print column names as the first output row (CSV/TSV/HTML) |
| `--json` | Alias for `--output-format json` (mutually exclusive with `-H`) |
| `--max-rows <n>` | Stop if more than `n` data rows are read (exit 1) |
| `-u`, `--url <url>` | Fetch HTTP/HTTPS input as `url0`, `url1`, etc. Use `NAME=URL` for an explicit table name. |
| `--sources <file>` | Load named sources from a local YAML catalog; reference entries as `@name` |
| `--json-path <path>` | Select a JSON array by dot-separated keys, e.g. `data.items`. Before the first `--url`, set the default for JSON files, stdin and URLs. After a URL, override only that URL’s path. |
| `--http-header <header>` | Request header for the preceding `--url`, in `Key: Value` or `@PATH` form (one header per line, up to 64 KiB per file). Repeat to combine both forms. Requests with headers do not follow redirects; headerless requests follow up to five. |
| `--max-body-size <bytes>` | Maximum `--url` response body size (default: `104857600`, 100MB). |
| `--validate` | Parse the entire input and print a summary (`OK: <n> rows, <m> columns (col TYPE, ...)`) to stdout. Exit 0 on success, exit 2 on parse error. No query required. Compatible with `--delimiter`, `--tsv`, `--no-type-inference`, `-I`/`--input-format` (csv, tsv, json, ndjson, yaml, xml). JSON/NDJSON/YAML/XML columns are reported as TEXT. |
| `--columns` | **Deprecated.** Use `--inspect columns` instead. Read the input header, print each column name on its own line, and exit 0. Supports CSV, TSV, JSON, NDJSON, YAML, and XML input. With `-v`/`--verbose`, also shows the inferred type per column (`name INTEGER`). Respects `--delimiter` and `--tsv`. Mutually exclusive with a query argument. |
| `--sample [<n>]` | **Deprecated.** Use `--inspect sample` instead. Print a schema comment block to stderr and the first `<n>` data rows to stdout as CSV (default: `n=10`). The schema block lists each column name and its inferred type, prefixed with `#`. Implies `--header`. Compatible with `--delimiter` and `--tsv`. Mutually exclusive with `--json` and a query argument. No query required. |
| `--stats` | **Deprecated.** Use `--inspect stats` instead. Load input and print per-column statistics (column name, type, non-null count, min, max, mean) as a formatted table. Mean is blank for non-numeric columns. Compatible with `--delimiter`, `--tsv`, `--no-type-inference`, `-I`/`--input-format`. Mutually exclusive with a query, `--columns`, `--validate`, `--sample`, and `--output`. |
| `--profile` | Alias for `--stats` |
| `--schema` | **Deprecated.** Use `--inspect schema` instead. Load input and print the inferred `CREATE TABLE` DDL to stdout. One DDL block per input file; stdin alone uses table `t`. Compatible with `--delimiter`, `--tsv`, `--no-type-inference`, `-I`/`--input-format`. Mutually exclusive with a query, `--columns`, `--validate`, `--sample`, `--stats`, `--output`, `--save`, and `-f`/`--file`. |
| `--inspect <mode>` | Inspect input data without running a query. `<mode>` is one of: `columns` (list column names, one per line; with `-v` shows inferred types), `validate` (parse entire input, print summary: `OK: <n> rows, <m> columns`), `sample` [`<n>`] (print schema comment block and first `<n>` rows as CSV, default 10; `<n>` must be a positive integer placed directly after the mode — to sample a file whose name is a number, use `./N` or put it after `--`), `stats` (per-column statistics: type, non-null count, min, max, mean), `schema` (print inferred CREATE TABLE DDL). Mutually exclusive with a query argument, `--output`, `--explain`, and other inspect modes. Compatible with `--delimiter`, `--tsv`, `--no-type-inference`, `-I`/`--input-format` (csv, tsv, json, ndjson, yaml, xml, parquet). `--sample` implies `--header`. `--sample` and `--stats` are mutually exclusive with `--json` output. |
| `-S`, `--save <file>` | Use `<file>` as the SQLite database instead of an in-memory database. The file persists after sql-pipe exits and can be queried with `sqlite3`. Implies disk-backed behavior; cannot be combined with `--disk` or special modes (`--columns`, `--validate`, `--sample`, `--stats`, `--schema`, `--explain`). |
| `--disk` | Use a file-backed temporary database instead of `:memory:`. Enables processing datasets larger than available RAM. Cannot be combined with `--save`. |
| `--no-stdin` | Do not read from stdin. Prevents hangs in CI pipelines where stdin is a non-TTY pipe without EOF. |
| `--explain` | Print the SQLite query plan to stderr before executing the query. Each line is prefixed with `QUERY PLAN: `. The actual query still runs and results go to stdout. Mutually exclusive with `--columns`, `--validate`, `--sample`, `--stats`, `--schema`, and `--output`. |
| `-p`, `--param <NAME=VALUE>` | Bind the SQL named parameter `:NAME` to `VALUE` as TEXT. Repeatable; the last value for a repeated `NAME` wins (also accepted as `--param=NAME=VALUE` / `-p=NAME=VALUE`). The value splits on the first `=`, may be empty, and may contain further `=`. Placeholders not supplied keep SQLite's default (`NULL`). A supplied name the query does not reference is an SQL error (exit 3); unknown-name and binding diagnostics never echo values, but SQL execution errors may include them. Not compatible with `--inspect` modes or `--repl`. Values always bind as TEXT: plain column comparisons convert via column affinity, but expression and aggregate comparisons may not coerce the parameter numerically — cast explicitly when needed, e.g. `SUM(age) >= CAST(:min AS INTEGER)`. |
| `-r`, `--repl` | Enter interactive REPL mode after loading input data. Loads input once into SQLite, then presents a `sql>` prompt for interactive queries. Type `.exit`, `.quit`, `.q`, Ctrl-D, or Ctrl-C to exit. No query argument required. Cannot be combined with special modes, `-f`/`--file`, `--explain`, or `--output`. Compatible with `--save`, `--disk`, `-O`, and file arguments. |
| `--xml-root <name>` | Root element name for XML I/O (default: `results`) |
| `--xml-row <name>` | Row element name for XML I/O (default: `row`) |
| `--output <file>` | Write results to the given file instead of stdout. Creates or overwrites the file. Exits 1 if the file cannot be created. Unless `-O`/`--output-format` is given, the output format is inferred from the file extension (unknown extension → CSV). |
| `--table` | Force pretty-printed table output (auto-detected when stdout is a TTY). Requires CSV/TSV output format. |
| `--no-table` | Force CSV output even when stdout is a TTY |
| `--null-value <string>` | Custom NULL representation in CSV/TSV/table output (default: `NULL`). JSON always uses native `null`. |
| `--html-class <class>` | CSS class name for the HTML `<table>` element (`-O html` only) |
| `--checksum` | Compute the SHA-256 hash of the result set and print it to stderr as `checksum: <hash>`. The hash covers the result bytes written to stdout or `--output`, not stderr messages. Works with all output formats, `--output`, `--disk`, `--save`, `--repl`, `--explain`, and `--verbose`. Skipped in inspect modes (`--columns`, `--validate`, `--sample`, `--stats`, `--schema`) since they don't produce result sets. |
| `-f`, `--file <file>` | Read SQL query from file instead of command line |
| `-v`, `--verbose` | Print `Loaded <n> rows in <t>s` to stderr after loading (always on TTY; forced with flag) |
| `-s`, `--silent` | Suppress `Loaded <n> rows in <t>s` and the progress counter from stderr unconditionally. Cannot be combined with `-v`/`--verbose` |
| `--completions <shell>` | Generate shell completion script for `bash`, `zsh`, or `fish` to stdout |
| `-h`, `--help` | Show usage help and exit |
| `-V`, `--version` | Print version and exit |
| `--` | End of options — treat all remaining arguments as files or query |

After loading, `sql-pipe` prints `Loaded <n> rows in <t>s` to stderr whenever stderr is a TTY (interactive terminal). The message is suppressed in scripts and pipes to keep them noise-free. Use `-v` / `--verbose` to force it regardless of TTY, or `-s` / `--silent` to suppress it unconditionally (e.g. when stderr is a TTY but you want clean output):

```sh
$ cat sales.csv | sql-pipe --verbose 'SELECT region, SUM(revenue) FROM t GROUP BY region'
# stderr: Loaded 42,317 rows in 1.2s
```

When stderr is a TTY and the input exceeds 10,000 rows, a running counter updates in place on stderr during loading:

```
Loading... 10,000 rows
Loading... 20,000 rows
...
Loaded 42,317 rows in 1.2s
```

When `--max-rows` is set, the total limit is shown alongside the current count:

```
Loading... 10,000 / 100,000 rows
```

The counter is suppressed in pipes and scripts (zero overhead when stderr is not a TTY). The count uses thousands separators (`42,317` not `42317`). It is always written to stderr so stdout remains clean for piping.

### Exit Codes

| Code | Meaning |
|------|----------|
| `0` | Success |
| `1` | Usage error (missing query, bad arguments) |
| `2` | Input parse error (with 1-based row number where applicable) |
| `3` | SQL error (with sqlite3 error message, available columns, and a "did you mean?" hint when applicable) |

All error messages are prefixed with `error:` and written to stderr.

On SQL error, `sql-pipe` also prints the list of columns available in table `t` and,
when the unknown identifier closely matches a column name (edit distance ≤ 2), a hint:

```
error: no such column: amout
  table "t" has columns: id, amount, region
  hint: did you mean "amount"?
```


## Recipes

Worked examples — git churn, log analysis, `--inspect`, the REPL, checksums and tools built on sql-pipe — live in [docs/recipes.md](docs/recipes.md).

## How it works

Each run opens a fresh `:memory:` SQLite database. The header row drives a `CREATE TABLE t (...)` with types inferred from the first 100 rows — `INTEGER`, `REAL`, `DATE`, `DATETIME`, or `TEXT`. Date variants use TEXT affinity so ISO 8601 string semantics are preserved and all SQLite date functions work correctly. Rows are loaded in a single transaction via a prepared `INSERT` statement, then `sqlite3_exec` runs your query and prints rows one by one.

The database is in-memory by default and vanishes when the process exits. Use `--save <file>` to persist it to disk for later queries with `sqlite3`, or `--disk` for a file-backed temporary database when processing datasets larger than available RAM.

## Limitations

- **File format auto-detection** is based on file extension. Files without a recognized extension (`.csv`, `.tsv`, `.json`, `.ndjson`, `.yaml`, `.yml`, `.xml`, `.parquet`) default to CSV. Use `-I` to override.
- **Parquet column types** are mapped from physical types: INT32/INT64→INTEGER, FLOAT/DOUBLE→REAL, BYTE_ARRAY→TEXT, BOOLEAN→INTEGER (0/1). Logical types (DATE, TIMESTAMP, DECIMAL) are converted to their ISO/text representation. Nested types (LIST, MAP, STRUCT) are not supported.

## Related

- **[q](https://harelba.github.io/q/)** — Python-based SQL on tabular data. Similar concept, but requires Python runtime. Better if you're already in a Python environment or need Python-specific integrations.
- **[trdsql](https://github.com/noborus/trdsql)** — Go alternative with broader format support (LTSV, TBLN) and more output options. Better if you need formats beyond CSV/JSON/NDJSON/YAML/XML or want more output formatting choices.
- **[sqlite-utils](https://sqlite-utils.datasette.io/)** — better if you need persistent databases, schema management, or Python scripting. sql-pipe is designed for one-shot queries on ephemeral in-memory data.
