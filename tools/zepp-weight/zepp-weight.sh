#!/usr/bin/env bash
set -euo pipefail

die() { printf 'zepp-weight: %s\n' "$1" >&2; exit 1; }

json_mode=0
from=""
to=""
limit=""
fixture=""

while (( $# )); do
  case "$1" in
    --json)
      json_mode=1
      shift
      ;;
    --from|--to|--limit|--fixture)
      if (( $# < 2 )); then die "missing value for $1"; fi
      case "$1" in
        --from) from=$2 ;;
        --to) to=$2 ;;
        --limit) limit=$2 ;;
        --fixture) fixture=$2 ;;
      esac
      shift 2
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

date_re='^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$'
if [[ -n $from && ! $from =~ $date_re ]]; then die "--from must be YYYY-MM-DD"; fi
if [[ -n $to && ! $to =~ $date_re ]]; then die "--to must be YYYY-MM-DD"; fi
if [[ -n $limit && ! $limit =~ ^[1-9][0-9]*$ ]]; then die "--limit must be a positive integer"; fi

if [[ -n $fixture ]]; then
  if [[ ! -f $fixture || ! -r $fixture ]]; then die "fixture file not readable: $fixture"; fi
else
  token=${ZEPP_TOKEN:-${ZEPP_APP_TOKEN:-}}
  user_id=${ZEPP_USER_ID:-}
  [[ -n $token ]] || die "ZEPP_TOKEN (or ZEPP_APP_TOKEN) is not set"
  [[ -n $user_id ]] || die "ZEPP_USER_ID is not set"
  [[ $user_id =~ ^[0-9]+$ ]] || die "ZEPP_USER_ID must be digits only"
fi

sql_pipe_bin=${SQL_PIPE:-sql-pipe}
if [[ $sql_pipe_bin == */* ]]; then
  [[ -x $sql_pipe_bin ]] || die "sql-pipe binary not found or not executable: $sql_pipe_bin"
else
  command -v "$sql_pipe_bin" >/dev/null 2>&1 || die "sql-pipe binary not found: $sql_pipe_bin (set SQL_PIPE)"
fi

read -r -d '' query <<'SQL' || true
SELECT
  strftime('%Y-%m-%d %H:%M:%S', generatedTime, 'unixepoch') AS measured_at_utc,
  json_extract(summary, '$.weight') AS weight,
  json_extract(summary, '$.bmi') AS bmi,
  json_extract(summary, '$.fatRate') AS body_fat_pct,
  json_extract(summary, '$.muscleRate') AS muscle_mass_kg,
  json_extract(summary, '$.bodyWaterRate') AS water_pct,
  json_extract(summary, '$.boneMass') AS bone_mass_kg,
  json_extract(summary, '$.visceralFat') AS visceral_fat,
  json_extract(summary, '$.metabolism') AS basal_metabolism_kcal,
  json_extract(summary, '$.muscleAge') AS metabolic_age
FROM t
WHERE CASE WHEN json_valid(summary) THEN json_extract(summary, '$.weight') END IS NOT NULL
  AND (:from IS NULL OR date(generatedTime, 'unixepoch') >= :from)
  AND (:to IS NULL OR date(generatedTime, 'unixepoch') <= :to)
ORDER BY generatedTime DESC
LIMIT CAST(:limit AS INTEGER)
SQL

# Fetch with curl, then feed sql-pipe on stdin: sql-pipe's TLS client cannot
# complete the ECDSA handshake with api-mifit.zepp.com, curl can.
payload=""
if [[ -z $fixture ]]; then
  command -v curl >/dev/null 2>&1 || die "curl is required in live mode but was not found on PATH"
  url="https://api-mifit.zepp.com/users/${user_id}/members/-1/weightRecords?limit=200"
  set +e
  payload=$(curl -sS -f --max-time 30 \
    -H "apptoken: $token" \
    -H "appPlatform: web" \
    -H "appname: com.xiaomi.hm.health" \
    -H "Content-Type: application/json" \
    "$url" 2>/dev/null)
  curl_status=$?
  set -e
  (( curl_status == 0 )) || die "failed to fetch Zepp body measurements (curl exit $curl_status)"
fi

args=(-I json --json-path items)
args+=(-p "limit=${limit:--1}")
if [[ -n $from ]]; then args+=(-p "from=$from"); fi
if [[ -n $to ]]; then args+=(-p "to=$to"); fi
if (( json_mode )); then
  args+=(--json)
elif [[ -t 1 ]]; then
  args+=(--table)
fi

set +e
if [[ -n $fixture ]]; then
  output=$("$sql_pipe_bin" "${args[@]}" "$query" < "$fixture")
else
  output=$(printf '%s' "$payload" | "$sql_pipe_bin" "${args[@]}" "$query")
fi
status=$?
set -e
if (( status != 0 )); then exit "$status"; fi

if (( json_mode )); then
  if [[ -z $output ]]; then output='[]'; fi
elif [[ -t 1 ]]; then
  # --table still renders the header box (4 lines) for an empty result.
  if [[ $(printf '%s\n' "$output" | wc -l | tr -d ' ') -le 4 ]]; then output=""; fi
fi

if [[ -z $output ]]; then
  if (( json_mode )); then
    printf '[]\n'
  else
    printf 'No body measurements found.\n'
  fi
  exit 0
fi

printf '%s\n' "$output"
