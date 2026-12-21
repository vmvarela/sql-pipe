# zepp-weight

Bash tool built on `sql-pipe` that prints Zepp cloud body measurements
newest-first as CSV, a pretty table on a TTY, or JSON.

## Requirements

- `sql-pipe` on `PATH`, or set `SQL_PIPE` to its path.
- `curl` on `PATH` (live mode only): `sql-pipe`'s TLS client cannot complete
  the ECDSA handshake with `api-mifit.zepp.com`, so the tool downloads with
  `curl` and feeds the JSON to `sql-pipe` on stdin.
- `ZEPP_TOKEN` (or its alias `ZEPP_APP_TOKEN`): the `apptoken` cookie value
  from <https://user.huami.com/privacy2/index.html> (same source `zepp-life`
  documents).
- `ZEPP_USER_ID`: numeric Zepp user ID.

Both environment variables are required unless `--fixture FILE` is used.
Values are never printed by the script.

## Data source

```
GET https://api-mifit.zepp.com/users/{userId}/members/-1/weightRecords?limit=200
```

Request headers sent by `curl` (redirects are not followed):

```
apptoken: <ZEPP_TOKEN>
appPlatform: web
appname: com.xiaomi.hm.health
Content-Type: application/json
```

The JSON is piped to `sql-pipe -I json --json-path items`, which then
extracts the nested `summary` JSON text with `json_extract()`. The endpoint
returns at most 200 records per request; there is no pagination, so older
records beyond the latest 200 are not fetched. Cloud daily activity is not
included.

## Usage

```sh
export ZEPP_TOKEN='...'
export ZEPP_USER_ID='123456789'

tools/zepp-weight/zepp-weight.sh
tools/zepp-weight/zepp-weight.sh --json
tools/zepp-weight/zepp-weight.sh --from 2026-01-01 --to 2026-01-31
tools/zepp-weight/zepp-weight.sh --limit 10
tools/zepp-weight/zepp-weight.sh --fixture tools/zepp-weight/fixture.json
```

Flags:

- `--json`: output a JSON array.
- `--from YYYY-MM-DD`, `--to YYYY-MM-DD`: inclusive UTC date range on
  `generatedTime`.
- `--limit N`: positive integer row limit (default: all returned rows, up to 200).
- `--fixture FILE`: read a local `{ "items": [...] }` JSON file instead of the
  API (no credentials or network needed).

## Output fields

`generatedTime` (Unix epoch seconds, fractions allowed) becomes a UTC timestamp
column `measured_at_utc`. The `summary` fields map as:

| Zepp field | Column |
|------------|--------|
| `weight` (required) | `weight` |
| `bmi` | `bmi` |
| `fatRate` | `body_fat_pct` |
| `muscleRate` | `muscle_mass_kg` |
| `bodyWaterRate` | `water_pct` |
| `boneMass` | `bone_mass_kg` |
| `visceralFat` | `visceral_fat` |
| `metabolism` | `basal_metabolism_kcal` |
| `muscleAge` | `metabolic_age` |

Rows without a valid `summary` and `weight` are skipped. An empty result prints
`No body measurements found.` in human mode and `[]` with `--json`.

## Fixture and tests

`fixture.json` is small synthetic data (invented values, no real records).
`test.sh` runs offline checks against it using the local `sql-pipe` binary
(`SQL_PIPE`, `PATH`, or `../../zig-out/bin/sql-pipe`):

```sh
tools/zepp-weight/test.sh
```

## Security warning

The token is passed to `curl` as an `-H 'apptoken: ...'` argument,
so it is visible in the process list while the command runs and in shell
command-line expansion/history if you put it on a command line. This is weaker
than `zepp-life`'s keyring storage. Keep the token in the environment only, and
treat this tool as personal use only.
