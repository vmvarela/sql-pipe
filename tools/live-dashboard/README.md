# live-dashboard

Bash tool built on `sql-pipe` that polls the public USGS earthquake GeoJSON
feed and writes a static, self-refreshing HTML page. It shows recent
earthquakes above a configurable magnitude, newest first.

## How it works

```
poll.sh (every --interval seconds)
  -> sql-pipe --url <USGS geojson> -I json --json-path features
       runs SQL with json_extract() and named parameters
  -> -O html -H --html-class quakes  (HTML table)
  -> assembles a complete page (title, timestamp, meta refresh) and atomically
     replaces index.html (temp file + mv)
  -> the browser reloads the page via <meta http-equiv="refresh">
```

No server-side component or JavaScript is needed. `sql-pipe` fetches the data
itself with `--url`; the shell script only runs the query, wraps the resulting
HTML table in a minimal page and repeats.

## Requirements

- `sql-pipe` on `PATH`, or set `SQL_PIPE` to its path.
- Network access to `earthquake.usgs.gov` for live mode (not needed with
  `--fixture`).
- `python3` (or any static file server) to serve the generated page locally.

## Quickstart

```sh
# Poll the live feed once (writes ./index.html)
SQL_PIPE=zig-out/bin/sql-pipe tools/live-dashboard/poll.sh --once

# Or keep polling every 60 seconds in the background
SQL_PIPE=zig-out/bin/sql-pipe tools/live-dashboard/poll.sh &

# Serve the page; the browser refreshes it once per --interval
python3 -m http.server --directory .
```

Then open <http://localhost:8000/>.

Try it offline with the synthetic fixture:

```sh
SQL_PIPE=zig-out/bin/sql-pipe tools/live-dashboard/poll.sh \
  --once --fixture tools/live-dashboard/fixtures/earthquakes.json \
  --output /tmp/earthquakes.html
```

## Flags

- `--interval SECONDS`: seconds between polls (default `60`). Also sets the
  page meta-refresh interval.
- `--once`: run a single poll and exit nonzero on failure (no meta refresh).
  Without it the script loops, warning on stderr and keeping the previous page
  when a poll fails.
- `--min-mag X`: minimum magnitude to include (default `4.5`); must be numeric.
- `--limit N`: maximum rows shown (default `20`, positive integer).
- `--output FILE`: HTML file to write (default `index.html` in the current
  directory).
- `--fixture FILE`: read a local GeoJSON `{ "features": [...] }` file instead
  of fetching the API. Still loops unless `--once` is given.
- `-h`, `--help`: print usage and exit 0.

`Ctrl-C` stops the polling loop cleanly.

## Adapting to another API

The tool is deliberately small; three spots at the top of `poll.sh` are
specific to USGS:

1. `URL`: the JSON endpoint to fetch with `--url t=<URL>`.
2. `--json-path features`: the path to the JSON array whose items become rows
   in table `t` (change it to match the new response shape).
3. `QUERY`: the SQL selecting columns with `json_extract(...)` and filtering
   with `--min-mag`/`--limit` parameters. Adjust column names and
   `json_extract()` paths to the new item fields.

The page template, atomic write and polling loop need no changes.

## Fixture and tests

`fixtures/earthquakes.json` is synthetic GeoJSON (invented places and
magnitudes, example.com URLs). `test.sh` runs offline checks against it using
the local `sql-pipe` binary (`SQL_PIPE`, `PATH`, or
`../../zig-out/bin/sql-pipe`):

```sh
tools/live-dashboard/test.sh
```

## Limitations

- It is polling, not push: the page only updates every `--interval` seconds
  with whatever the API returned at that moment.
- USGS public feeds have rate limits and usage expectations; keep `--interval`
  reasonably large (60s is plenty) and do not hammer the endpoint.
- The generated `index.html` is a build artifact; it is listed in
  `tools/live-dashboard/.gitignore`.
- The live feed is `2.5_day.geojson` (earthquakes in the past day), so
  `--min-mag` values below 2.5 will not show more events from that feed.
