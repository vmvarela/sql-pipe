# zepp-weight

Bash tool built on `sql-pipe` that prints Zepp cloud body measurements
newest-first as CSV, a pretty table on a TTY, or JSON.

## Requirements

- `sql-pipe` on `PATH`, or set `SQL_PIPE` to its path.
- `ZEPP_TOKEN` (or its alias `ZEPP_APP_TOKEN`) and `ZEPP_USER_ID`. Both are
  required unless `--fixture FILE` is used. Values are never printed by the
  script. See below for how to obtain them.

## Getting your credentials

### `ZEPP_TOKEN` (the `apptoken` cookie)

1. Open <https://user.huami.com/privacy2/index.html> and sign in with your
   Zepp/Huami account (same source `zepp-life` documents).
2. Open DevTools (F12) → **Application** (Chrome/Edge) or **Storage** (Firefox)
   → **Cookies**, and copy the value of the `apptoken` cookie.

### `ZEPP_USER_ID` (numeric, digits only)

- **From the browser**: in the same signed-in session, open DevTools →
  **Network** and look for a `userid` query parameter in the request URLs
  (for example `band_data.json?userid=...`). Copy the digits.
- **If you already use `zepp-life`** (`setup` in cloud mode): it stores both
  values in your OS keyring under service `zepp-life-mcp`, accounts
  `zepp_auth_token` and `zepp_auth_user_id`. On macOS:
  `security find-generic-password -s zepp-life-mcp -a zepp_auth_user_id -w`
  (swap the account name for the token). On Linux/Windows, look the service up
  in your credential store (Secret Service / Credential Manager).
- **From a local `zepp-life` database** (if you have synced before):
  `zepp-life doctor --json` reports `database_path`; query the `user_id`
  column (`sync_state` / `body_measurements`) with `sqlite3`.

Tip: load them without leaving them in shell history:

```sh
read -rsp 'ZEPP_TOKEN: ' ZEPP_TOKEN; export ZEPP_TOKEN
read -rsp 'ZEPP_USER_ID: ' ZEPP_USER_ID; export ZEPP_USER_ID
```

When run interactively on a TTY, the script also prompts for any missing
credential (the token prompt hides input). If the Zepp API returns HTTP 401/403
it suggests copying a fresh `apptoken` cookie.

## Data source

```
GET https://api-mifit.zepp.com/users/{userId}/members/-1/weightRecords?limit=200
```

Request headers sent by `sql-pipe --url` (redirects are not followed when custom headers are present):

```
apptoken: <ZEPP_TOKEN>
appPlatform: web
appname: com.xiaomi.hm.health```

`sql-pipe` fetches the URL itself (`--url t=<url> -I json --json-path items
--http-header ...`) and extracts the nested `summary` JSON text with
`json_extract()`. The endpoint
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
tools/zepp-weight/zepp-weight.sh --days 7 --summary
tools/zepp-weight/zepp-weight.sh --limit 10
tools/zepp-weight/zepp-weight.sh --fixture tools/zepp-weight/fixture.json
tools/zepp-weight/zepp-weight.sh --help
```

Flags:

- `--json`: output a JSON array (or a JSON summary object with `--summary`).
- `--summary`: aggregate the filtered records: count, period, min/avg/max
  weight and latest measurement. Applies `--from`/`--to`/`--days`; ignores
  `--limit`. Human output is plain lines; `--json` emits one JSON object.
- `--from YYYY-MM-DD`, `--to YYYY-MM-DD`: inclusive UTC date range on
  `generatedTime`.
- `--days N`: positive integer; start date is today minus `N-1` days (UTC), so
  `--days 7` covers today and the previous 6 days. Cannot be combined with
  `--from`.
- `--limit N`: positive integer row limit (default: all returned rows, up to 200).
- `--fixture FILE`: read a local `{ "items": [...] }` JSON file instead of the
  API (no credentials or network needed).
- `-h`, `--help`: print usage and exit 0.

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
`No body measurements found.` in human mode and `[]` with `--json` (with
`--summary --json`, a JSON object with `"records":0` and null values).

## Fixture and tests

`fixture.json` is small synthetic data (invented values, no real records).
`test.sh` runs offline checks against it using the local `sql-pipe` binary
(`SQL_PIPE`, `PATH`, or `../../zig-out/bin/sql-pipe`):

```sh
tools/zepp-weight/test.sh
```

## Security warning

The token is passed to `sql-pipe` as a `--http-header 'apptoken: ...'` argument,
so it is visible in the process list while the command runs and in shell
command-line expansion/history if you put it on a command line. This is weaker
than `zepp-life`'s keyring storage. Keep the token in the environment only, and
treat this tool as personal use only.
