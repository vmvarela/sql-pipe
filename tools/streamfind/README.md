# streamfind

Bash tool built on `sql-pipe` that finds where a movie or TV show is
available to stream, rent or buy in a given country, using the TMDB API.

Given a title it searches TMDB for the best match, then queries the TMDB
watch-providers endpoint for the selected country and prints the offers.
On a terminal it prints a short human block; piped output defaults to CSV;
`--json` emits a JSON array.

## Requirements

- `sql-pipe` on `PATH`, or set `SQL_PIPE` to its path.
- `TMDB_API_KEY`: a free TMDB v3 API key. Create one at
  <https://www.themoviedb.org/settings/api> (Settings → API). Export it as
  `TMDB_API_KEY=...`. On an interactive terminal the script prompts for it
  silently if it is unset; without a terminal it exits with an error.
- Network access to `api.themoviedb.org` for live mode (not needed with
  `--fixture`).

## Usage

```sh
export TMDB_API_KEY='...'

tools/streamfind/streamfind.sh "Dune: Part Two"
tools/streamfind/streamfind.sh --country US "Dune"
tools/streamfind/streamfind.sh --media tv "Severance"
tools/streamfind/streamfind.sh --id 693134
tools/streamfind/streamfind.sh --media tv --id 95396
tools/streamfind/streamfind.sh --all "Dune"
tools/streamfind/streamfind.sh --json "Dune: Part Two"
tools/streamfind/streamfind.sh --fixture "Dune: Part Two"
tools/streamfind/streamfind.sh --help
```

Flags:

- `-c`, `--country CC`: two-letter country code (default `ES`), uppercased.
- `--media movie|tv`: media type (default `movie`).
- `--id ID`: TMDB id to query directly instead of searching. Digits only;
  cannot be combined with a title query. Skips the search and picker.
- `--all`: list up to `--limit` search matches instead of picking one. No
  interactive picker.
- `--limit N`: positive integer, maximum matches for `--all` (default `3`).
  Ignored otherwise.
- `--json`: output a JSON array of offers.
- `--fixture`: use the bundled synthetic fixtures instead of the API.
- `--fixture-dir DIR`: use fixture files from `DIR` (implies `--fixture`).
- `-h`, `--help`: print usage and exit 0.

Title words are joined with single spaces; the query is URL-encoded before
being sent to TMDB. In single-title mode an exact case-insensitive title
match is picked automatically. Otherwise, with a terminal on stdin and
stdout, matching titles are listed on stderr and you pick a number; without
a terminal the first result is used.

## How it works

1. **Search** (or **Details** with `--id`): one `sql-pipe --url` call to
   `/3/search/{movie|tv}?query=...` with `-I json --json-path results`, or
   `/3/{movie|tv}/{id}` as a root JSON object with no `--json-path`, and the
   `Authorization: Bearer` header. `sql-pipe` runs the SELECT that trims the
   release date to a 4-digit year. With `--id` the returned `id` must match
   the requested one.
2. **Providers**: for the picked title (or requested id), four separate
   `sql-pipe --url` calls to `/3/{movie|tv}/{id}/watch/providers?watch_region=CC`, one per offer
   type (`flatrate`, `free`, `rent`, `buy`), each with
   `--json-path results.CC.<type>`.
3. `sql-pipe` dedupes and orders providers per type by TMDB
   `display_priority` ascending, then name; the shell assembles the rows and
   formats human/CSV/JSON output.

The providers endpoint is called once per offer type because TMDB omits the
offer-type keys that have no offers, and `sql-pipe --json-path` fails when a
key is missing. A failed non-auth call for one type is treated as "no offers
of that type"; HTTP 401/403 aborts with a key hint instead. The same
`--json-path` failure is what marks a fixture with no matching country/type
as empty.

## Output modes

- **Human** (stdout is a TTY, no `--json`): header line, one line per
  non-empty offer type in fixed order `Stream:` (flatrate), `Free:`, `Rent:`,
  `Buy:` with providers comma-separated, and a `Details:` link footer. Titles
  with no offers print `No offers in <CC>.` between header and footer.
  `--all` separates title blocks with one blank line.
- **CSV** (stdout is not a TTY, no `--json`): no header row; columns
  `tmdb_id,media_type,title,year,country,offer_type,provider_id,provider_name`.
  A title with no offers is one row with the last three fields empty. Fields
  containing commas, quotes or newlines are RFC 4180 quoted.
- **JSON** (`--json`): bare array of row objects in CSV order; numeric ids
  and year, `null` for missing year or offer fields; `[]` when nothing
  matches.

No search matches prints `No matches for "<query>".` in human mode, nothing
in CSV mode, and `[]` in JSON mode.

## Limitations

- TMDB does not provide prices or "leaving soon" dates; the tool only reports
  which providers carry the title.
- `Details:` links are constructed TMDB watch pages
  (`https://www.themoviedb.org/{movie|tv}/{id}/watch?region=CC`), not
  provider deep links.
- The API key is passed to `sql-pipe` as a `--http-header` argument, so it is
  visible in the process list while the command runs. Keep it in the
  environment only and treat this tool as personal use.
- **`--id` mode** queries TMDB details directly (no search, no picker);
  the details endpoint returns a root JSON object, which the `sql-pipe`
  loader accepts as a single row.

## Attribution

This product uses the TMDB API but is not endorsed or certified by TMDB.

## Fixture and tests

`fixtures/` contains small synthetic data (invented values, no real records):

- `fixtures/search.json` and `fixtures/providers.json`: Dune: Part Two with
  flatrate/rent/buy offers in ES and no `free` key (exercises the tolerant
  per-type path).
- `fixtures/514/providers.json`: per-title override for the second search
  result, only US offers, so `--all` shows no ES offers for it. Fixture mode
  looks for `<fixture-dir>/<id>/providers.json` before falling back to
  `<fixture-dir>/providers.json`.
- `fixtures/details.json`: root JSON object used by `--id` (id `999999`,
  title `Fixture Movie`, release date `2024-05-01`); its providers come from
  the default `fixtures/providers.json` since there is no `999999/` override.
- `fixtures/empty-search/search.json`: empty results array.
- `fixtures/no-offers/search.json` + `providers.json`: only US offers, so ES
  has none.

`test.sh` runs offline checks against the fixtures using the local `sql-pipe`
binary (`SQL_PIPE`, `PATH`, or `../../zig-out/bin/sql-pipe`):

```sh
SQL_PIPE=zig-out/bin/sql-pipe bash tools/streamfind/test.sh
```
