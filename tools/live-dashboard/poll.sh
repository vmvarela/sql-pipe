#!/usr/bin/env bash
set -euo pipefail

die() { printf 'live-dashboard: %s\n' "$1" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: poll.sh [OPTIONS]

Poll the USGS earthquake GeoJSON feed via sql-pipe and write an HTML page.

Options:
  --interval SECONDS  Refresh interval in seconds (default: 60).
  --once              Run a single poll and exit nonzero on failure.
  --min-mag X         Minimum magnitude to include (default: 4.5).
  --limit N           Maximum rows to show (default: 20).
  --output FILE       Output HTML file (default: index.html).
  --fixture FILE      Read a local GeoJSON file instead of fetching the API.
  -h, --help          Show this help and exit.

Environment:
  SQL_PIPE  Path to the sql-pipe binary (default: sql-pipe on PATH).

Example:
  SQL_PIPE=zig-out/bin/sql-pipe tools/live-dashboard/poll.sh --once --output out.html
EOF
}

URL='https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/2.5_day.geojson'

# One row per GeoJSON feature; adapt the json_extract() paths to another API.
read -r -d '' QUERY <<'SQL' || true
SELECT
  json_extract(properties, '$.mag') AS magnitude,
  json_extract(properties, '$.place') AS place,
  datetime(json_extract(properties, '$.time') / 1000, 'unixepoch') AS time_utc,
  json_extract(properties, '$.url') AS url
FROM t
WHERE json_extract(properties, '$.mag') >= CAST(:min_mag AS REAL)
ORDER BY json_extract(properties, '$.time') DESC
LIMIT CAST(:limit AS INTEGER)
SQL

interval=60
once=0
min_mag=4.5
limit=20
output=index.html
fixture=""

while (( $# )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --once)
      once=1
      shift
      ;;
    --interval|--min-mag|--limit|--output|--fixture)
      if (( $# < 2 )); then die "missing value for $1"; fi
      case "$1" in
        --interval) interval=$2 ;;
        --min-mag) min_mag=$2 ;;
        --limit) limit=$2 ;;
        --output) output=$2 ;;
        --fixture) fixture=$2 ;;
      esac
      shift 2
      ;;
    *)
      die "unknown argument: $1 (try --help)"
      ;;
  esac
done

[[ $interval =~ ^[1-9][0-9]*$ ]] || die "--interval must be a positive integer"
[[ $limit =~ ^[1-9][0-9]*$ ]] || die "--limit must be a positive integer"
[[ $min_mag =~ ^-?[0-9]+([.][0-9]+)?$ ]] || die "--min-mag must be numeric"
if [[ -n $fixture && ( ! -f $fixture || ! -r $fixture ) ]]; then
  die "fixture file not readable: $fixture"
fi
if [[ ! -d $(dirname -- "$output") ]]; then
  die "output directory not found: $(dirname -- "$output")"
fi

sql_pipe_bin=${SQL_PIPE:-sql-pipe}
if [[ $sql_pipe_bin == */* ]]; then
  [[ -x $sql_pipe_bin ]] || die "sql-pipe binary not found or not executable: $sql_pipe_bin"
else
  command -v "$sql_pipe_bin" >/dev/null 2>&1 || die "sql-pipe binary not found: $sql_pipe_bin (set SQL_PIPE)"
fi

tmp_table=""
tmp_err=""
tmp_page=""
cleanup() {
  rm -f -- "$tmp_table" "$tmp_err" "$tmp_page" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' INT TERM

run_once() {
  local status updated
  tmp_table=$(mktemp) || die "cannot create temporary table file"
  tmp_err=$(mktemp) || die "cannot create temporary error file"

  set +e
  if [[ -n $fixture ]]; then
    "$sql_pipe_bin" -I json --json-path features \
      -p "min_mag=$min_mag" -p "limit=$limit" \
      -O html -H --html-class quakes "$QUERY" \
      < "$fixture" > "$tmp_table" 2> "$tmp_err"
  else
    "$sql_pipe_bin" --url "t=$URL" -I json --json-path features --no-stdin \
      -p "min_mag=$min_mag" -p "limit=$limit" \
      -O html -H --html-class quakes "$QUERY" \
      > "$tmp_table" 2> "$tmp_err"
  fi
  status=$?
  set -e

  if (( status != 0 )); then
    if [[ -s $tmp_err ]]; then cat "$tmp_err" >&2; fi
    rm -f -- "$tmp_table" "$tmp_err"
    tmp_table=""
    tmp_err=""
    return "$status"
  fi
  rm -f -- "$tmp_err"
  tmp_err=""

  updated=$(date -u '+%Y-%m-%d %H:%M:%S UTC')
  tmp_page=$(mktemp "${output}.tmp.XXXXXX") || die "cannot create temporary page file for $output"
  {
    printf '<!doctype html>\n'
    printf '<html lang="en">\n<head>\n'
    printf '<meta charset="utf-8">\n'
    printf '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
    printf '<title>Live earthquakes (USGS via sql-pipe)</title>\n'
    if (( ! once )); then
      printf '<meta http-equiv="refresh" content="%s">\n' "$interval"
    fi
    cat <<'HTML'
<style>
body { font-family: system-ui, sans-serif; margin: 2rem auto; max-width: 960px; padding: 0 1rem; color: #222; }
h1 { font-size: 1.4rem; }
.updated { color: #666; font-size: 0.9rem; }
table.quakes { border-collapse: collapse; width: 100%; font-size: 0.95rem; }
table.quakes th, table.quakes td { border-bottom: 1px solid #ddd; padding: 0.4rem 0.6rem; text-align: left; vertical-align: top; }
table.quakes th { background: #f4f4f4; }
table.quakes td:nth-child(1) { font-weight: 600; }
</style>
</head>
<body>
<h1>Live earthquakes (USGS via sql-pipe)</h1>
HTML
    printf '<p class="updated">Updated %s</p>\n' "$updated"
    cat "$tmp_table"
    printf '</body>\n</html>\n'
  } > "$tmp_page" || die "cannot write temporary page file"
  mv -f -- "$tmp_page" "$output" || die "cannot replace $output"
  tmp_page=""
  rm -f -- "$tmp_table"
  tmp_table=""
}

if (( once )); then
  status=0
  run_once || status=$?
  if (( status != 0 )); then
    printf 'live-dashboard: sql-pipe failed (exit %d)\n' "$status" >&2
    exit "$status"
  fi
  exit 0
fi

while :; do
  if ! run_once; then
    printf 'live-dashboard: sql-pipe failed; keeping previous page\n' >&2
  fi
  sleep "$interval"
done
