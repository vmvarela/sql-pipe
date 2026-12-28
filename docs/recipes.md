# sql-pipe recipes

### Shell tools built on sql-pipe

- **[llm-price-compare](../tools/llm-price-compare/)** estimates monthly text token costs from OpenRouter's public catalog. Filter by context window, tool calling, image input, provider and budget. Includes a sample catalog and offline tests.
- **[zepp-weight](../tools/zepp-weight/)**: bash tool demonstrating `--url` with HTTP headers, `--json-path`, `json_extract()` and named parameters. Prints Zepp body measurements newest-first; includes a synthetic fixture and offline checks.
- **[live-dashboard](../tools/live-dashboard/)**: bash tool that polls the USGS earthquake GeoJSON feed with `--url`/`--json-path` and writes a self-refreshing HTML table; includes a synthetic fixture, offline checks and a local-server demo.

**Compare a release across GitHub, PyPI and a local CSV**

Use a reusable source catalog to compare a pinned expected version with live public
metadata from GitHub and PyPI. Save the expected version in `expected.csv`:

```sh
printf 'version\n0.31.0\n' > expected.csv
```

Save the following catalog as `sources.yaml`:

```yaml
expected:
  location: expected.csv
github:
  location: https://api.github.com/repos/vmvarela/sql-pipe/releases/latest
  format: json
pypi:
  location: https://pypi.org/pypi/vmvarela-sql-pipe/json
  format: json
```

```sh
sql-pipe --sources sources.yaml @expected @github @pypi --no-stdin --no-table -H \
  "WITH versions AS (
     SELECT expected.version AS expected,
            ltrim(github.tag_name, 'v') AS github,
            json_extract(pypi.info, '$.version') AS pypi
     FROM expected CROSS JOIN github CROSS JOIN pypi
   )
   SELECT *, CASE WHEN expected = github AND expected = pypi
                  THEN 'ok' ELSE 'mismatch' END AS status
   FROM versions"
```

Example output (the live release versions may change):

```csv
expected,github,pypi,status
0.31.0,0.31.0,0.31.0,ok
```

Each execution downloads both HTTP responses anew. A version mismatch is reported
in the result; a failed HTTP request or malformed input exits nonzero without a result.
For paginated JSON APIs, a named source with `pagination: link` follows same-origin
HTTP `Link` header `rel="next"` targets and appends every page to one table; use an
external client for any other pagination or authentication flow, then pass its
structured output through stdin.

**Weekly CI failure rates from the GitHub Actions API**

The workflow-runs endpoint returns at most 100 runs per page, so a two-week view
needs Link pagination. A reusable catalog entry does the fetching; update the
`created` range in the URL per run:

```yaml
ci.runs:
  location: 'https://api.github.com/repos/vmvarela/sql-pipe/actions/workflows/ci.yml/runs?created=2026-12-14..2026-12-27&per_page=100'
  format: json
  json_path: workflow_runs
  pagination: link
```

```sh
$ sql-pipe --sources sources.yaml @ci.runs \
    "SELECT date(created_at, 'weekday 0', '-6 days') AS week,
            COUNT(*) AS runs,
            SUM(conclusion = 'failure') AS failures,
            ROUND(100.0 * SUM(conclusion = 'failure') / COUNT(*), 1) AS failure_pct
     FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY id ORDER BY updated_at DESC, rowid DESC) AS rn
           FROM ci_runs)
     WHERE rn = 1 AND conclusion IN ('success', 'failure')
     GROUP BY week ORDER BY week"
2026-12-14,17,1,5.9
2026-12-21,90,7,7.8
```

The subquery keeps only the latest observation per run id (by `updated_at`, with
insertion order breaking ties), so a run repeated across
pages is counted and rated exactly once. This replaces the equivalent
`gh api --paginate --jq '.workflow_runs[]' | sql-pipe -I ndjson` pipeline: same
number of requests (one per page), with the shell pipe and the `jq` step removed.

Reading only the first page (100 runs) would miss the earlier week's
only failure and report 0.0% instead of 5.9%. Add `headers_file` to the entry for
authenticated requests. Pagination shares one 30-second deadline, one cumulative
byte and row budget, and at most 100 pages; a failure on any page aborts the source
without partial rows. A Link chain reads a changing API over time, so the result is
not a consistent point-in-time snapshot.

**Repository hotspots: which files change the most**

`git log` already knows; SQL does the counting:

```sh
$ { echo file; git log --since='6 months ago' --name-only --pretty=format: \
      | grep -v '^$'; } \
  | sql-pipe 'SELECT file, COUNT(*) AS changes FROM t
              GROUP BY file ORDER BY changes DESC, file LIMIT 20'
src/main.zig,4
src/http.zig,3
README.md,1
```

The `echo file` header names the single column. Add `-O markdown` to paste
the ranking into an issue or a pull request. The same trick counts commits
per author and month:

```sh
$ { echo 'month,author'; \
    git log --since='6 months ago' --pretty=format:'%ad,%an' \
            --date=format:'%Y-%m'; } \
  | sql-pipe 'SELECT month, author, COUNT(*) AS commits FROM t
              GROUP BY month, author ORDER BY month DESC, commits DESC'
```

**Multi-file join:**

```sh
$ sql-pipe orders.csv customers.csv \
    'SELECT c.name, SUM(o.amount) as total
     FROM orders o JOIN customers c ON o.cust_id = c.id
     GROUP BY c.name ORDER BY total DESC'
```

**Top N rows by a column:**

```sh
$ cat sales.csv | sql-pipe 'SELECT product, revenue FROM t ORDER BY revenue DESC LIMIT 10'
```

**Deduplicate rows:**

```sh
$ cat contacts.csv | sql-pipe 'SELECT DISTINCT email FROM t'
```

**Find rows with missing values:**

```sh
$ cat users.csv | sql-pipe 'SELECT * FROM t WHERE email = "" OR email IS NULL'
```

**Date range filter:**

```sh
$ cat logs.csv | sql-pipe 'SELECT * FROM t WHERE ts >= "2024-01-01" AND ts < "2024-02-01"'
```

Date columns are auto-detected and stored as ISO 8601 text, so comparison operators and `strftime()` / `julianday()` work without any preprocessing.

**Compute a derived column:**

```sh
$ cat products.csv | sql-pipe 'SELECT name, price, ROUND(price * 0.9, 2) as discounted FROM t'
```

**Pivot-like aggregation with conditional sums:**

```sh
$ cat orders.csv | sql-pipe 'SELECT region, SUM(CASE WHEN status="paid" THEN amount ELSE 0 END) as paid, SUM(CASE WHEN status="refunded" THEN amount ELSE 0 END) as refunded FROM t GROUP BY region'
```

**Quick data profiling with --stats:**

```sh
$ printf 'name,age\nAlice,30\nBob,25\nCarol,35\n' | sql-pipe --stats
┌────────┬─────────┬──────────┬─────┬─────┬──────┐
│ column │ type    │ non-null │ min │ max │ mean │
├────────┼─────────┼──────────┼─────┼─────┼──────┤
│ age    │ INTEGER │        3 │ 25  │ 35  │ 30.0 │
│ name   │ TEXT    │        3 │ Alice│Carol│      │
└────────┴─────────┴──────────┴─────┴─────┴──────┘
```

Same as running `SELECT MIN(col), MAX(col), AVG(col), COUNT(*)` per column — but in one command.

### Inspect data without queries (--inspect)

```sh
# List column names
$ sql-pipe --inspect columns data.csv
id
name
age

# With verbose: show inferred types
$ sql-pipe --inspect columns -v data.csv
id INTEGER
name TEXT
age INTEGER

# Validate input (parse check)
$ sql-pipe --inspect validate data.csv
OK: 1000 rows, 5 columns (id INTEGER, name TEXT, age INTEGER, ...)

# Sample first 5 rows with schema
$ sql-pipe --inspect sample 5 data.csv
# id INTEGER
# name TEXT
# age INTEGER
id,name,age
1,Alice,30
2,Bob,25
3,Carol,35
4,David,40
5,Eve,28

# Per-column statistics
$ sql-pipe --inspect stats data.csv
┌────────┬─────────┬──────────┬─────┬─────┬──────┐
│ column │ type    │ non-null │ min │ max │ mean │
├────────┼─────────┼──────────┼─────┼─────┼──────┤
│ age    │ INTEGER │        3 │ 25  │ 35  │ 30.0 │
│ name   │ TEXT    │        3 │ Alice│Carol│      │
└────────┴─────────┴──────────┴─────┴─────┴──────┘

# Inferred CREATE TABLE DDL
$ sql-pipe --inspect schema data.csv
CREATE TABLE t (id INTEGER, name TEXT, age INTEGER);
```

All `--inspect` modes support `--delimiter`, `--tsv`, `--no-type-inference`, `-I`/`--input-format` (csv, tsv, json, ndjson, yaml, xml, parquet). `--inspect sample` implies `--header`. `--inspect sample` and `--inspect stats` are mutually exclusive with `--json` output. In sample mode, the optional count must be a positive integer placed directly after the mode (default: 10); to sample a file whose name is a number, use `./N` or put it after `--` (e.g. `sql-pipe --inspect sample -- 2`).

### Interactive REPL with --repl

```sh
$ sql-pipe --repl sales.csv
```

Loads the file once into SQLite, then enters an interactive prompt:

```
Loaded 12,543 rows
Entering interactive mode. Type .exit, .quit, Ctrl-D, or Ctrl-C to quit.
sql> SELECT region, SUM(revenue) FROM sales GROUP BY region;
+--------+-------------+
| region | SUM(revenue)|
+--------+-------------+
| APAC   | 2345999.00  |
| EMEA   | 3123400.00  |
| NA     | 1890234.00  |
+--------+-------------+
sql> .exit
```

Output respects `-O`/`--json`/`--table` flags. No history persistence (no arrow-key history). Compatible with `--save`/`--disk`. Pipe scripts non-interactively with `--no-stdin`:

```sh
$ printf 'SELECT 1+1;\n.exit\n' | sql-pipe --repl --no-stdin
2
```

**Dot commands:** `.help`, `.tables`, `.schema [table]`, `.read <file>` (executes every statement in the file). **Multiple statements:** every `;`-terminated statement executes in order, even several on one line; semicolons inside SQL string literals and comments don't split statements. **Multi-line queries:** lines accumulate with their original whitespace and blank lines until the statement is complete (`;` required); a blank line doesn't execute incomplete SQL. Statements with side effects (e.g. `CREATE`, `INSERT`) execute even with `--table`/Markdown output; writable-result statements (`INSERT ... RETURNING`) run once, and their rows stream as CSV when `--table`/Markdown would require a two-pass read. Scripts and `.read` stop at the first SQL error; the REPL prompt remains for the next statement.

### Debug query performance with --explain

```sh
$ printf 'region,amount\nEast,100\nWest,200\nNorth,300\n' | sql-pipe --explain 'SELECT region, SUM(amount) FROM t GROUP BY region'
```

Prints the SQLite execution plan to stderr (prefixed with `QUERY PLAN:`) before running the query:

```
QUERY PLAN: SCAN t
```

The actual query results still go to stdout:

```
East,100
North,300
West,200
```

Useful for understanding how SQLite handles complex JOINs, aggregations, and subqueries — plan goes to stderr so stdout stays machine-parseable.

### Verify result integrity with --checksum

```sh
$ printf 'name,age\nAlice,30\nBob,25\n' | sql-pipe --checksum 'SELECT name FROM t ORDER BY age'
checksum: 081a774cb12f7bd5ea746c3b516da7b5bb8d6e7f62a30c6416f1e79c8958aef7
Bob
Alice
```

The SHA-256 hash of the result set is printed to stderr as `checksum: <hash>`. The hash covers the result bytes written to stdout or `--output`, not diagnostics such as `--verbose` or `--explain`. Skipped in inspect modes (`--columns`, `--validate`, `--sample`, `--stats`, `--schema`).

The checksum is computed as output is written, without buffering the full result for hashing. If the query or output fails, partial output may remain, but no checksum is printed for that result.

## Real-world examples

These run against live public URLs — no local files needed.

**La Liga: all-time home wins (1929–present)**

The [engsoccerdata](https://github.com/jalapic/engsoccerdata) dataset covers
Spanish first-division football since the inaugural season:

```sh
$ sql-pipe --url https://raw.githubusercontent.com/jalapic/engsoccerdata/master/data-raw/spain.csv \
  'SELECT home AS team, COUNT(*) AS wins
            FROM url0 WHERE CAST(hgoal AS INTEGER) > CAST(vgoal AS INTEGER) AND tier=1
            GROUP BY home ORDER BY wins DESC LIMIT 8'
Real Madrid,1174
FC Barcelona,1163
Atletico Madrid,956
Athletic Bilbao,942
Valencia CF,917
Sevilla FC,815
Espanyol Barcelona,777
Real Sociedad,721
```

**La Liga: highest-scoring seasons as JSON**

Same dataset, different angle — output as JSON for downstream tools:

```sh
$ sql-pipe --url https://raw.githubusercontent.com/jalapic/engsoccerdata/master/data-raw/spain.csv --json \
    'SELECT Season, COUNT(*) AS matches,
            ROUND(CAST(SUM(CAST(hgoal AS INTEGER)+CAST(vgoal AS INTEGER)) AS REAL)/COUNT(*),2) AS avg_goals
     FROM url0 WHERE tier=1 GROUP BY Season ORDER BY avg_goals DESC LIMIT 5'
[{"Season":1929,"matches":90,"avg_goals":4.67},{"Season":1932,"matches":90,"avg_goals":4.44},...]
```

**Gapminder: countries with the highest life expectancy (2007)**

This stable 7 KB CSV has country, continent, population, life expectancy, and
GDP-per-capita columns. Find countries with the highest life expectancy:

```sh
$ sql-pipe --url https://raw.githubusercontent.com/plotly/datasets/master/gapminder2007.csv \
  'SELECT country, ROUND(lifeExp,1) AS life_expectancy,
          ROUND(gdpPercap) AS gdp_per_capita
   FROM url0 ORDER BY life_expectancy DESC LIMIT 8'
Japan,82.6,31656.0
"Hong Kong, China",82.2,39725.0
Iceland,81.8,36181.0
Switzerland,81.7,37506.0
Australia,81.2,34435.0
Spain,80.9,28821.0
Sweden,80.9,33860.0
Canada,80.7,36319.0
```

**Gapminder: continental overview — two-pass query**

First pass aggregates each continent. `-H` sends headers to second pass, which
sorts population numerically:

```sh
$ DATA=https://raw.githubusercontent.com/plotly/datasets/master/gapminder2007.csv
$ sql-pipe --url "$DATA" -H 'SELECT continent,
                         COUNT(*) AS countries,
                         ROUND(SUM(pop)/1000000.0,1) AS population_millions,
                         ROUND(AVG(lifeExp),1) AS avg_life_expectancy
                  FROM url0 GROUP BY continent' \
  | sql-pipe 'SELECT continent, countries, population_millions, avg_life_expectancy
              FROM t ORDER BY CAST(population_millions AS REAL) DESC'
Asia,33,3812.0,70.7
Africa,52,929.5,54.8
Americas,25,898.9,73.6
Europe,30,586.1,77.6
Oceania,2,24.5,80.7
```

**JSON: fuel efficiency by origin**

[Vega datasets](https://github.com/vega/vega-datasets) provides this 100 KB
JSON array, which `sql-pipe` consumes directly with `-I json`:

```sh
$ sql-pipe --url https://raw.githubusercontent.com/vega/vega-datasets/main/data/cars.json -I json \
  'SELECT Origin, COUNT(*) AS cars,
          ROUND(AVG("Miles_per_Gallon"),1) AS avg_mpg
   FROM url0 WHERE "Miles_per_Gallon" IS NOT NULL
   GROUP BY Origin ORDER BY avg_mpg DESC'
Japan,79,30.5
Europe,70,27.9
USA,249,20.1
```

**Live weather: 7-day Madrid forecast**

[Open-Meteo](https://open-meteo.com) serves free forecasts as JSON. The daily
arrays need transposing into objects — `jq` handles that, then `-I ndjson` loads
the result:

```sh
$ curl -s "https://api.open-meteo.com/v1/forecast?latitude=40.4168&longitude=-3.7038&daily=temperature_2m_max,temperature_2m_min,precipitation_sum&timezone=Europe%2FMadrid&forecast_days=7" \
  | jq -c '.daily
    | [.time, .temperature_2m_max, .temperature_2m_min, .precipitation_sum]
    | transpose
    | .[] | {day:.[0], max_c:.[1], min_c:.[2], rain_mm:.[3]}' \
  | sql-pipe -I ndjson 'SELECT day, max_c, min_c, rain_mm FROM t ORDER BY day'
2026-05-01,24.3,11.8,0.0
2026-05-02,19.2,14.5,3.9
2026-05-03,20.5,12.5,7.0
2026-05-04,19.3,11.3,0.2
2026-05-05,16.9,9.1,1.8
2026-05-06,19.7,7.3,0.0
2026-05-07,19.6,10.7,2.1
```

**La Liga: season lengths reveal COVID and the World Cup**

The same [engsoccerdata](https://github.com/jalapic/engsoccerdata) dataset has a
`Date` column in `YYYY-MM-DD` format. `sql-pipe` auto-detects it as `DATE` and
stores it as ISO 8601 text, so `julianday()` works directly — no preprocessing:

```sh
$ sql-pipe --url https://raw.githubusercontent.com/jalapic/engsoccerdata/master/data-raw/spain.csv \
  'SELECT Season,
                 MIN(Date) AS start,
                 MAX(Date) AS end,
                 CAST(julianday(MAX(Date)) - julianday(MIN(Date)) AS INTEGER) AS days
          FROM url0 WHERE tier=1 AND Season BETWEEN 2018 AND 2022
          GROUP BY Season ORDER BY Season'
2018,2018-08-17,2019-05-19,275
2019,2019-08-16,2020-07-19,338
2020,2020-09-12,2021-05-23,253
2021,2021-08-13,2022-05-22,282
2022,2022-08-12,2023-06-04,296
```

The 2019–20 season spans 338 days: COVID suspended play in March 2020 and pushed
the final round to July. The 2022–23 season runs 296 days due to the November
World Cup break. A normal season is ~275 days.

