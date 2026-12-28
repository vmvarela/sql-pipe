sql-pipe(1)

NAME
	sql-pipe - Execute SQL queries on CSV/JSON/NDJSON/YAML/XML/Parquet data from stdin or files

SYNOPSIS
	*sql-pipe* [OPTIONS] [<file>...] <query>
	*sql-pipe* [OPTIONS] <query>
	*sql-pipe* --url <url> [OPTIONS] [<file>...] <query>
	*sql-pipe* -f <file> [OPTIONS] [<file>...]
	*sql-pipe* -f <file> [OPTIONS]
	*sql-pipe* --inspect <mode> [OPTIONS] [<file>]
	*sql-pipe* --columns [OPTIONS] [<file>]
	*sql-pipe* --sample [<n>] [OPTIONS] [<file>]
	*sql-pipe* --stats [OPTIONS] [<file>...]
	*sql-pipe* --schema [OPTIONS] [<file>...]
	*sql-pipe* --explain [OPTIONS] [<file>] <query>
	*sql-pipe* --repl [OPTIONS] [<file>...]
	*sql-pipe* --completions <shell>

DESCRIPTION
	sql-pipe reads CSV, JSON, NDJSON, YAML, XML, or Parquet data from standard input,
	files or HTTP URLs, loads it into an in-memory SQLite database,
	executes the provided SQL query, and prints results to standard output.
	By default, results are formatted as a table in an interactive terminal
	and as CSV when piped or redirected.

	Stdin alone creates a table named *t*. In a query with files or URLs,
	stdin creates a table named *stdin*. Each file creates a table named
	after its basename without extension. Each URL creates a table named
	by position (*url0*, *url1*, ...) or by an explicit alias.

	Input format for files is auto-detected from the file extension (*.csv*,
	*.tsv*, *.json*, *.ndjson*, *.yaml*, *.yml*, *.xml*, *.parquet*). Unrecognized or
	missing extensions default to CSV. Use *-I* to override auto-detection
	(e.g., when a TSV file has a *.txt* extension).

	Gzip-compressed inputs are supported transparently (gzip only). Files ending
	in *.gz* are decompressed automatically; the input format is then detected
	from the inner extension (e.g., *data.csv.gz* is read as CSV) and the table
	name comes from the inner basename (*data.csv.gz* becomes table *data*).
	Gzipped data piped to standard input is detected by its gzip magic bytes
	(*\x1f\x8b*), so compressed stdin works without any extra flags.

	This tool is useful for quick data transformations, filtering, grouping,
	aggregations, and multi-file joins without manual SQL database setup.

	All input columns are automatically loaded into the table with names derived
	from the CSV header row (or JSON keys). By default, column types (TEXT,
	INTEGER, REAL, DATE, DATETIME) are inferred from the first 100 rows of data.
	DATE and DATETIME values are normalized to ISO 8601 on insert, enabling
	SQLite date functions (*date()*, *strftime()*, *julianday()*) to work
	directly on those columns. Use *--no-type-inference* to disable this
	behavior and treat all columns as TEXT.

	By default, input fields are parsed as comma-separated values. Use
	*--delimiter* (or *-d*) to parse other delimiters (1–8 bytes), or *--tsv*
	for tab-separated input.

	Exit codes follow a structured convention for scripting integration (see EXIT CODES
	section).

OPTIONS
	*-d, --delimiter* <string>
		Use a custom input field delimiter (1–8 bytes) instead of comma.
		Examples: *-d '|'* for pipe-separated files, *--delimiter '\\t'* for
		tab-separated files, *-d '||'* for double-pipe-separated files.
		Produces a usage error if the value is empty or longer than 8 bytes.

	*--tsv*
		Alias for *--delimiter '\\t'*. Parses tab-separated input.

	*-I, --input-format* <fmt>
		Set the input format explicitly: *csv* (default), *tsv*, *json*,
		*ndjson*, *yaml*, *xml*, or *parquet*. When set, overrides file extension

	*-O, --output-format* <fmt>
		Set the output format: *csv* (default), *tsv*, *json*, *ndjson*,
		*xml*, *markdown* (alias: *md*), *html*, or *sql*.
		Table and Markdown output use two passes: one to measure column widths
		and another to render rows. The statement runs again on the second pass,
		so volatile expressions such as *random()* or *CURRENT\_TIMESTAMP* may
		produce different values or widths. Use streaming CSV with *--no-table*
		when the query must be evaluated only once.

	*--sql-table* <name>
		Target table name for *-O sql* INSERT output (default: *t*).

	*--no-type-inference*
		Treat all columns as TEXT. Skips automatic type detection and uses plain
		TEXT affinity for all columns in the SQLite table. This can improve
		performance on very large datasets if type inference is not needed.

	*--no-stdin*
		Do not read from stdin. Prevents hangs in CI pipelines where
		stdin is a non-TTY pipe without EOF. Use with file arguments
		or standalone queries that don't need stdin input.

	*-H, --header*
		Print a header row with column names as the first line of output. Column
		names are taken from the SQL column alias or original name. The output
		remains valid CSV that can be piped back into sql-pipe. Header output is
		off by default. Cannot be combined with *--json*. Works with CSV, TSV,
		and HTML output formats. For *-O html*, controls whether a *<thead>*
		section is emitted.

	*--json*
		Output results as a JSON array of objects instead of CSV. Each row
		becomes a JSON object with column names as keys and typed values (string,
		number, or null). Mutually exclusive with *--delimiter*, *--tsv*, and
		*--header*.

	*--max-rows* <n>
		Stop reading input after inserting <n> data rows and exit with
		code 1 and an error message. Use this to guard against
		accidentally piping extremely large files into memory.

	*--sources* <yaml>
		Resolve requested @name inputs from a local YAML catalog with location
		and optional format. JSON entries may specify json_path. HTTP entries
		may reference a private headers_file. Relative locations are resolved
		relative to the catalog. Dots become underscores in SQL table names.
		HTTP entries use the same single-response behavior as *--url*,
		unless the entry sets *pagination: link*, which requires
		*format: json* and a remote location. Paginated entries follow
		same-origin HTTP *Link* header *rel="next"* targets (relative links
		are resolved against the response URL) and append every page to
		the same table, applying *json_path*, *--max-rows* and
		*--max-body-size* cumulatively. At most 100 pages are followed
		under one shared 30-second deadline; repeated links, malformed
		links, cross-origin targets, and HTTP or parse failures abort
		the whole source without partial rows. Paginated entries do
		not follow redirects. A Link chain reads a changing API over
		time and is not a consistent point-in-time snapshot. There is
		no persistent cache.

	*-u, --url* <url>
		Fetch one HTTP or HTTPS response. Use *NAME=URL* for a custom table
		name. Use *-I* after the URL to specify its input format. Each source
		has a 30-second whole-request timeout, including permitted redirects.
		No automatic pagination is performed for *--url*; use a named
		*--sources* entry with *pagination: link* to follow Link headers.

	*--json-path* <path>
		Select a JSON array by dot-separated keys (e.g. *data.items*).
		Before the first *--url*, set the default for JSON files, stdin and URLs.
		After *--url*, override the path for that URL only.

	*--http-header* <header>
		Add headers for the preceding *--url*. Pass *Key: Value* inline or
		*@PATH* to read one or more headers from a file, one per line, up to
		64 KiB. Blank lines are ignored. Repeat this option to mix inline and
		file headers in order. Use a private file to keep values out of process
		arguments.
		Descriptor paths such as */dev/fd/3* are platform-dependent. *@-*
		does not read headers from stdin. Requests with headers do not follow
		redirects; headerless requests follow up to five.

	*--max-body-size* <bytes>
		Limit each *--url* response body to <bytes>. For a paginated named
		source the limit is one cumulative budget across all pages. Default:
		*104857600* bytes (100 MiB).

	*-S, --save* <file>
		Use <file> as the SQLite database instead of an in-memory
		database. The file persists after sql-pipe exits and can be
		queried with *sqlite3* or sql-pipe itself. Implies disk-backed
		behavior (like *--disk*); cannot be combined with *--disk*.

		If <file> already exists and contains tables with conflicting
		names, the *CREATE TABLE* step fails. Remove the file first to
		start fresh.

		Cannot be combined with special modes (*--columns*,
		*--validate*, *--sample*, *--stats*, *--schema*, *--explain*).

	*-v, --verbose*
		Print "Loaded <n> rows in <t>s" to standard error after all rows
		are inserted. The message is shown automatically when stderr is a
		TTY; this flag forces it unconditionally (e.g. in scripts or
		pipes). Cannot be combined with *-s* / *--silent*.

	*-s, --silent*
		Suppress the "Loaded <n> rows in <t>s" message and the loading
		progress counter from standard error unconditionally, even when
		stderr is a TTY. Useful for producing clean stderr in interactive
		terminals. Cannot be combined with *-v* / *--verbose*.

	*--xml-root* <name>
		Root element name used when reading or writing XML (default: *results*).
		The output document is wrapped in *<name>...</name>*. Also used as the
		expected root tag when parsing XML input.

	*--xml-row* <name>
		Row element name used when reading or writing XML (default: *row*).
		Each result row is emitted as *<name><col>value</col>...</name>*.
		XML input must be well-formed UTF-8 XML; undefined entities and DTDs
		(DOCTYPE) are rejected. Nested XML and CDATA are preserved as raw markup.

	*--validate* [DEPRECATED]
		Use *--inspect validate* instead. Parse the entire input without
		executing a SQL query. On success, prints a one-line summary to
		standard output: *OK: <n> rows, <m> columns (<col> <TYPE>, ...)* and
		exits 0. On parse error, prints the error message and exits 2.
		Compatible with *--delimiter*, *--tsv*, *--no-type-inference*, and
		*-I* / *--input-format* (csv, tsv, json, ndjson, yaml, xml). JSON,
		NDJSON, YAML, and XML columns are reported as TEXT. Mutually
		exclusive with a query argument.

	*--columns* [DEPRECATED]
		Use *--inspect columns* instead. Read the input header, print each
		column name on its own line to standard output, and exit with code 0.
		Supported for CSV, TSV, JSON, NDJSON, YAML, and XML input. When
		combined with *-v* / *--verbose*, also shows the inferred type
		(INTEGER, REAL, DATE, DATETIME, or TEXT) for each column
		(CSV/TSV only; other formats always show TEXT), using the first 100
		data rows for inference. Respects *--delimiter* and *--tsv*.
		Mutually exclusive with a query argument.

	*--sample* [<n>] [DEPRECATED]
		Use *--inspect sample* instead. Print a schema comment block to
		standard error and the first <n> data rows to standard output as
		delimited text (default: 10 rows if no value is given). The schema
		block lists each column name and its inferred type (INTEGER, REAL,
		DATE, DATETIME, or TEXT), each line prefixed with *#* so it is
		ignored by downstream CSV parsers. Column header is always printed
		as the first output row (implies *--header*). Type inference reads
		up to 100 rows or <n> rows, whichever is larger, before emitting
		output. Compatible with *--delimiter* and *--tsv*. Mutually
		exclusive with *--json*, *--columns*, *--validate*, and a query
		argument. CSV and TSV input only.

	*--stats* [DEPRECATED]
		Use *--inspect stats* instead. Load input and print per-column
		statistics (column name, type, non-null count, min, max, mean) as a
		formatted table. Mean is blank for non-numeric columns. Compatible
		with *--delimiter*, *--tsv*, *--no-type-inference*, and *-I* /
		*--input-format* (csv, tsv, json, ndjson, yaml, xml). Mutually
		exclusive with a query argument, *--columns*, *--validate*,
		*--sample*, and *--output*. Alias: *--profile*.

	*--schema* [DEPRECATED]
		Use *--inspect schema* instead. Load input and print the inferred
		CREATE TABLE DDL to standard output. Each input file generates one
		DDL block; stdin alone uses table *t*. No query is required. Compatible
		with *--delimiter*, *--tsv*, *--no-type-inference*, and *-I* /
		*--input-format* (csv, tsv, json, ndjson, yaml, xml). Mutually
		exclusive with a query argument, *--columns*, *--validate*,
		*--sample*, *--stats*, *--explain*, and *--output*.

	*--inspect* <mode>
		Inspect input data without running a query. *<mode>* is one of:
		*columns* (list column names, one per line; with *-v* shows inferred types),
		*validate* (parse entire input, print summary: OK: <n> rows, <m> columns),
		*sample* [<n>] (print schema comment block and first <n> rows as CSV, default 10; <n> must
		be a positive integer placed directly after the mode — to sample a file whose name is a
		number, use ./N or put it after --),
		*stats* (per-column statistics: type, non-null count, min, max, mean),
		*schema* (print inferred CREATE TABLE DDL).
		Mutually exclusive with a query argument, *--output*, *--explain*, and
		other inspect modes. Compatible with *--delimiter*, *--tsv*, *--no-type-inference*,
		*-I* / *--input-format* (csv, tsv, json, ndjson, yaml, xml, parquet).
		*--sample* implies *--header*. *--sample* and *--stats* are mutually exclusive
		with *--json* output.

	*--output* <file>
		Write results to <file> instead of standard output. Creates or
		overwrites the file. Compatible with all output modes (*--json*,
		*--header*, CSV). Exits with code 1 and an error message if the file
		cannot be created (bad path or insufficient permissions).

	*--explain*
		Before executing the SQL query, run *EXPLAIN QUERY PLAN* and print
		the execution plan to standard error. Each line is prefixed with
		*QUERY PLAN:* so stdout remains clean for piping. The actual query
		still executes normally and results go to stdout. Mutually exclusive
		with *--columns*, *--validate*, *--sample*, *--stats*, *--schema*, and *--output*.

	*-p, --param* <NAME=VALUE>
		Bind the SQL named parameter *:NAME* to VALUE as TEXT. Repeatable;
		when the same NAME is given again, the last value wins. Also
		accepted as *--param=NAME=VALUE* and *-p=NAME=VALUE*. The value
		splits on the first *=*: it may be empty and may contain further
		*=* characters. Placeholders in the query that receive no
		*--param* keep SQLite's default (*NULL*). A supplied NAME the
		query does not reference is an SQL error (exit 3), with a
		suggestion when a similarly named parameter exists; unknown-name
		and binding diagnostics never echo values, but SQL execution
		errors may include them. Not compatible with *--inspect*
		modes or *--repl*.

		Values always bind as TEXT: plain column comparisons convert via
		column affinity, but expression and aggregate comparisons may not
		coerce the parameter numerically — cast explicitly when needed, e.g.
		*SUM(age) >= CAST(:min AS INTEGER)*.

	*--null-value* <string>
		Custom representation for SQL NULL values in CSV, TSV, table, and
		HTML output. By default, NULL values are printed as the string *NULL*
		in CSV/TSV/table, or as an empty cell in HTML/markdown. Pass an empty
		string (*--null-value ''*), *N/A*, or any other label. Has no effect on
		JSON output (JSON always outputs native *null*).

	*--html-class* <class>
		When using *-O html*, set a CSS class attribute on the *<table>*
		element. The value is escaped for safe insertion into the HTML
		attribute. Example: *--html-class 'data-table sortable'* produces
		*<table class="data-table sortable">*.

	*--checksum*
		Compute the SHA-256 hash of the result set and print it to standard
		error as *checksum: <hash>*. The hash covers the result bytes written
		to stdout or *--output*, not stderr messages. Works with all formats,
		*--output*, *--disk*, *--save*, *--repl*, *--explain*, and
		*--verbose*. Skipped in inspect modes (*--columns*, *--validate*,
		*--sample*, *--stats*, *--schema*) since they do not produce result
		sets.

		The checksum is computed as output is written, without buffering the
		full result for hashing. If the query or output fails, partial output
		may remain, but no checksum is printed for that result.

	*-r, --repl*
		Enter an interactive REPL (read-eval-print loop) after loading
		input data. All input files are loaded into SQLite tables once at startup,
		then the prompt *sql>* appears for interactive SQL queries. Results
		respect *-O* / *--json* / *--table* flags.

		Commands:
		- *.exit*, *.quit*, *.q* — exit the REPL
		- *.help* — show available commands
		- *.tables* — list all table names
		- *.schema* [table] — show CREATE TABLE DDL
		- *.read* <file> — load and execute every statement from a .sql file
		- *Ctrl-D* (EOF) or *Ctrl-C* — exit the REPL

		No history persistence (no arrow-key history). Multi-line queries:
		lines accumulate with their original whitespace and blank lines until
		the statement is complete (*;* required); a blank line doesn't
		execute incomplete SQL.

		Every *;*-terminated statement executes in order, including several
		on a single line; semicolons inside SQL string literals and comments
		do not split statements. Statements with side effects (e.g. *CREATE*,
		*INSERT*) execute even with *--table* or Markdown output; writable
		result statements (*INSERT ... RETURNING*) run once, and their rows
		stream as CSV when two-pass table or Markdown output would be required.
		Scripts and *.read* stop at the first SQL error; the prompt remains
		for the next statement.

		No query argument is required. Cannot be combined with *--inspect*,
		*--columns*, *--validate*, *--sample*, *--stats*, *--schema*, *--explain*,
		*-f* / *--file*, *--output*, or *--completions*. Compatible with
		*--save*, *--disk*, *-O*, and file arguments.

	*--completions* <shell>
		Generate a shell completion script and print it to standard
		output. Supported shells: *bash*, *zsh*, *fish*. The script
		is self-contained with no external dependencies. Redirect to
		the appropriate completions directory for your shell:
		*--completions bash > /usr/share/bash-completion/completions/sql-pipe*,
		*--completions zsh > /usr/share/zsh/site-functions/\_sql-pipe*,
		*--completions fish > ~/.config/fish/completions/sql-pipe.fish*.

	*-f, --file* <file>
		Read the SQL query from <file> instead of the command line. When
		this flag is used, all positional arguments are treated as data
		files (no positional query is needed). Exits with code 1 and an
		error message if the file does not exist, cannot be read, or is
		empty.

	*-h, --help*
		Print the help message and exit with code 0.

	*-V, --version*
		Print the version number and exit with code 0.

	*--*
		End of options. All remaining arguments are treated as positional
		arguments (files or query), even if they start with a dash. Use this
		when a filename begins with *-*.

EXAMPLES
	Select all rows from stdin:

		$ cat people.csv | sql-pipe 'SELECT name, age FROM t'

	Output:++
	Alice,30++
	Bob,25

	Query a file directly (table named after basename):

		$ sql-pipe orders.csv 'SELECT \* FROM orders WHERE amount > 100'

	Fetch URL input into table url0:

		$ sql-pipe --url https://example.com/orders.csv 'SELECT \* FROM url0'

	Join two files:

		$ sql-pipe orders.csv customers.csv ++
		    'SELECT c.name, SUM(o.amount) FROM orders o ++
		     JOIN customers c ON o.cust_id = c.id GROUP BY c.name'

	Query a JSON file (format auto-detected from extension):

		$ sql-pipe data.json 'SELECT \* FROM data WHERE score > 80'

	Query a Parquet file (format auto-detected, requires -Dparquet=true build):

		$ sql-pipe data.parquet 'SELECT name FROM data WHERE active = true'

	Query a gzip-compressed CSV file (format detected from inner extension):

		$ sql-pipe data.csv.gz 'SELECT COUNT(\*) FROM data'

	Pipe decompressed stdin (zcat decompresses, stdin reads as plain CSV):

		$ zcat huge.csv.gz | sql-pipe 'SELECT \* FROM t'

	Pipe gzip-compressed stdin (detected by magic bytes):

		$ gzip -c data.ndjson | sql-pipe 'SELECT \* FROM t'

	Override auto-detection when the extension is wrong:

		$ sql-pipe -I tsv data.txt 'SELECT \* FROM data'

	Mix stdin (as table stdin) with a file argument:

		$ cat events.csv | sql-pipe users.csv ++
		    'SELECT \* FROM stdin JOIN users ON stdin.uid = users.id'

	Read query from a file:

		$ sql-pipe -f analysis.sql orders.csv

	Combine -f with stdin:

		$ cat data.csv | sql-pipe -f analysis.sql

	Group data by region and sum revenue:

		$ cat sales.csv | sql-pipe 'SELECT region, SUM(revenue) FROM t GROUP BY region'

	Filter rows where age is greater than 25:

		$ sql-pipe 'SELECT name FROM t WHERE age > 25' < data.csv

	Include a header row in the output:

		$ cat data.csv | sql-pipe --header 'SELECT name, age FROM t'

	Pipe output with header back into sql-pipe:

		$ cat data.csv | sql-pipe -H 'SELECT \* FROM t' | sql-pipe 'SELECT name FROM t'

	Process data with type inference disabled:

		$ cat numbers.csv | sql-pipe --no-type-inference 'SELECT name, id FROM t WHERE id = "001"'

	Process pipe-separated input:

		$ cat data.psv | sql-pipe -d '|' 'SELECT \* FROM t'

	Process tab-separated input (TSV):

		$ cat data.tsv | sql-pipe --tsv 'SELECT \* FROM t'

	Output results as JSON:

		$ printf 'name,age\nAlice,30\nBob,25' | sql-pipe --json 'SELECT \* FROM t'

	Output:++
	[{"name":"Alice","age":30},{"name":"Bob","age":25}]

	Convert CSV to XML:

		$ printf 'name,age\nAlice,30\nBob,25' | sql-pipe -O xml 'SELECT \* FROM t'

	Output:++
	<?xml version="1.0" encoding="UTF-8"?>++
	<results>++
	<row><name>Alice</name><age>30</age></row>++
	<row><name>Bob</name><age>25</age></row>++
	</results>

	Query XML input:

		$ cat data.xml | sql-pipe -I xml 'SELECT name FROM t WHERE age > 25'

	Query XML input with nested structure using --xml-root and --xml-row (e.g. RSS feeds):

		$ sql-pipe --url https://feeds.example.com/news.rss -I xml --xml-root channel --xml-row item 'SELECT title FROM url0 LIMIT 5'

	Output results as XML with custom element names:

		$ cat data.csv \
		    | sql-pipe -O xml --xml-root feed --xml-row entry 'SELECT \* FROM t'

	Output results as a Markdown table:

		$ printf 'name,age\nAlice,30\nBob,25\nCarol,35' \
		    | sql-pipe -O markdown 'SELECT \* FROM t'

	Output:++
	| name  | age |++
	|-------|-----|++
	| Alice |  30 |++
	| Bob   |  25 |++
	| Carol |  35 |

	Output results as an HTML table:

		$ printf 'name,age\nAlice,30\nBob,25' \
		    | sql-pipe -O html 'SELECT \* FROM t'

	Output:++
	<table>++
	<tbody>++
	<tr><td>Alice</td><td>30</td></tr>++
	<tr><td>Bob</td><td>25</td></tr>++
	</tbody>++
	</table>

	Output with column headers and a CSS class:

		$ printf 'name,age\nAlice,30\nBob,25' \
		    | sql-pipe -O html --header --html-class 'results' 'SELECT \* FROM t'

	Output:++
	<table class="results">++
	<thead><tr><th>name</th><th>age</th></tr></thead>++
	<tbody>++
	<tr><td>Alice</td><td>30</td></tr>++
	<tr><td>Bob</td><td>25</td></tr>++
	</tbody>++
	</table>

	Custom NULL representation (replace NULL with empty string):

		$ printf 'name,email\nAlice,a@b.com\nBob,\nCarol,c@d.com' \
		    | sql-pipe --null-value '' 'SELECT \* FROM t'

	Output:++
	Alice,a@b.com++
	Bob,++
	Carol,c@d.com

	Preview schema and first 3 rows of a CSV file:

		$ cat sales.csv | sql-pipe --sample 3

	Output on stderr:++
	# Schema (3 columns):++
	#   id       INTEGER++
	#   region   TEXT++
	#   amount   REAL++
	Output on stdout:++
	id,region,amount++
	1,North,1250.00++
	2,South,875.50++
	3,East,2100.75

	Inspect query execution plan before running (plan goes to stderr,
	results to stdout):

		$ printf 'region,amount\nEast,100\nWest,200\n' | sql-pipe --explain 'SELECT region, SUM(amount) FROM t GROUP BY region'
		QUERY PLAN: SCAN t
		East,100
		West,200

	Compute a SHA-256 checksum of the result set (hash goes to stderr):

		$ printf 'name,age\nAlice,30\nBob,25\n' | sql-pipe --checksum 'SELECT name FROM t ORDER BY age'
		checksum: 081a774cb12f7bd5ea746c3b516da7b5bb8d6e7f62a30c6416f1e79c8958aef7
		Bob
		Alice

	Interactive REPL mode (explore data iteratively):

		$ sql-pipe --repl sales.csv
		Loaded 12,543 rows
		Entering interactive mode. Type .exit, .quit, Ctrl-D, or Ctrl-C to quit.
		sql> SELECT region, SUM(revenue) FROM sales GROUP BY region;
		+--------+-------------+
		\| region \| SUM(revenue)|
		+--------+-------------+
		\| APAC   | 2345999.00  |
		\| EMEA   | 3123400.00  |
		\| NA     | 1890234.00  |
		+--------+-------------+
		sql> .exit

	Pipe a script to the REPL for non-interactive use:

		$ printf 'SELECT 1+1;\n.exit\n' | sql-pipe --repl --no-stdin
		2

	Print inferred CREATE TABLE DDL without running a query:

		$ printf 'name,age\nAlice,30\nBob,25\n' | sql-pipe --schema
		CREATE TABLE "t" ("name" TEXT, "age" INTEGER);

EXIT CODES
	*0*
		Success: query executed successfully and results were output.

	*1*
		Usage, network or HTTP error: missing query, invalid arguments or
		failed HTTP request.

	*2*
		Input parse error: malformed structured input.

	*3*
		SQL error: query execution failed in SQLite (e.g., invalid SQL syntax,
		type mismatch, or missing table).

AUTHORS
	Victor Varela <https://github.com/vmvarela>

SEE ALSO
	*sqlite3*(1), *csv*(5)

	For more information, visit https://github.com/vmvarela/sql-pipe
