#!/usr/bin/env bash
set -euo pipefail

die() { printf 'zepp-weight: %s\n' "$1" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: zepp-weight.sh [OPTIONS]

Print Zepp cloud body measurements.

Options:
  --json                 Output a JSON array (or a JSON summary object with --summary).
  --summary              Aggregate the filtered records; ignores --limit.
  --from YYYY-MM-DD      Inclusive UTC start date.
  --to YYYY-MM-DD        Inclusive UTC end date.
  --days N               Start = today - (N-1) days (UTC); cannot be combined with --from.
  --limit N              Positive integer row limit (default: all returned rows).
  --fixture FILE         Read a local { "items": [...] } JSON file instead of the API.
  -h, --help             Show this help and exit.

Environment:
  ZEPP_TOKEN (alias ZEPP_APP_TOKEN)  Zepp apptoken cookie (required unless --fixture).
  ZEPP_USER_ID                       Numeric Zepp user id (required unless --fixture).
  SQL_PIPE                           Path to the sql-pipe binary (default: sql-pipe on PATH).

Example:
  ZEPP_TOKEN=... ZEPP_USER_ID=123456789 tools/zepp-weight/zepp-weight.sh --days 7 --summary
EOF
}

epoch_to_utc_date() {
  local epoch=$1 out
  if out=$(date -u -d "@$epoch" +%F 2>/dev/null); then
    printf '%s\n' "$out"
    return 0
  fi
  if out=$(date -u -j -f %s "$epoch" +%F 2>/dev/null); then
    printf '%s\n' "$out"
    return 0
  fi
  return 1
}

json_mode=0
summary_mode=0
from=""
to=""
days=""
limit=""
fixture=""

while (( $# )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --json)
      json_mode=1
      shift
      ;;
    --summary)
      summary_mode=1
      shift
      ;;
    --from|--to|--days|--limit|--fixture)
      if (( $# < 2 )); then die "missing value for $1"; fi
      case "$1" in
        --from) from=$2 ;;
        --to) to=$2 ;;
        --days) days=$2 ;;
        --limit) limit=$2 ;;
        --fixture) fixture=$2 ;;
      esac
      shift 2
      ;;
    *)
      die "unknown argument: $1 (try --help)"
      ;;
  esac
done

date_re='^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$'
if [[ -n $from && ! $from =~ $date_re ]]; then die "--from must be YYYY-MM-DD"; fi
if [[ -n $to && ! $to =~ $date_re ]]; then die "--to must be YYYY-MM-DD"; fi
if [[ -n $limit && ! $limit =~ ^[1-9][0-9]*$ ]]; then die "--limit must be a positive integer"; fi
if [[ -n $days ]]; then
  if [[ ! $days =~ ^[1-9][0-9]*$ ]]; then die "--days must be a positive integer"; fi
  if [[ -n $from ]]; then die "--days cannot be combined with --from"; fi
  now_epoch=$(date +%s)
  from_epoch=$((now_epoch - (days - 1) * 86400))
  from=$(epoch_to_utc_date "$from_epoch") || die "--days: cannot compute date on this system; use --from instead"
fi

if [[ -n $fixture ]]; then
  if [[ ! -f $fixture || ! -r $fixture ]]; then die "fixture file not readable: $fixture"; fi
else
  token=${ZEPP_TOKEN:-${ZEPP_APP_TOKEN:-}}
  user_id=${ZEPP_USER_ID:-}
  if [[ -z $token ]]; then
    if [[ -t 0 ]]; then
      read -rsp 'ZEPP_TOKEN: ' token || true
      printf '\n' >&2
    fi
    [[ -n $token ]] || die "ZEPP_TOKEN (or ZEPP_APP_TOKEN) is not set: copy the apptoken cookie from https://user.huami.com/privacy2/index.html (see README Getting your credentials)"
  fi
  if [[ -z $user_id ]]; then
    if [[ -t 0 ]]; then
      read -rsp 'ZEPP_USER_ID: ' user_id || true
      printf '\n' >&2
    fi
    [[ -n $user_id ]] || die "ZEPP_USER_ID is not set: find the userid parameter in DevTools Network on a signed-in Zepp/Huami page (see README Getting your credentials)"
  fi
  [[ $user_id =~ ^[0-9]+$ ]] || die "ZEPP_USER_ID must be digits only"
fi

sql_pipe_bin=${SQL_PIPE:-sql-pipe}
if [[ $sql_pipe_bin == */* ]]; then
  [[ -x $sql_pipe_bin ]] || die "sql-pipe binary not found or not executable: $sql_pipe_bin"
else
  command -v "$sql_pipe_bin" >/dev/null 2>&1 || die "sql-pipe binary not found: $sql_pipe_bin (set SQL_PIPE)"
fi

read -r -d '' records_query <<'SQL' || true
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

read -r -d '' summary_query <<'SQL' || true
WITH filtered AS (
  SELECT
    generatedTime,
    json_extract(summary, '$.weight') AS weight
  FROM t
  WHERE CASE WHEN json_valid(summary) THEN json_extract(summary, '$.weight') END IS NOT NULL
    AND (:from IS NULL OR date(generatedTime, 'unixepoch') >= :from)
    AND (:to IS NULL OR date(generatedTime, 'unixepoch') <= :to)
)
SELECT
  COUNT(*) AS records,
  COALESCE(strftime('%Y-%m-%d %H:%M:%S', MIN(generatedTime), 'unixepoch'), '') AS first_measured_at_utc,
  COALESCE(strftime('%Y-%m-%d %H:%M:%S', MAX(generatedTime), 'unixepoch'), '') AS last_measured_at_utc,
  COALESCE(MIN(weight), '') AS weight_min,
  COALESCE(ROUND(AVG(weight), 2), '') AS weight_avg,
  COALESCE(MAX(weight), '') AS weight_max,
  COALESCE((SELECT strftime('%Y-%m-%d %H:%M:%S', generatedTime, 'unixepoch') FROM filtered ORDER BY generatedTime DESC LIMIT 1), '') AS latest_measured_at_utc,
  COALESCE((SELECT weight FROM filtered ORDER BY generatedTime DESC LIMIT 1), '') AS latest_weight
FROM filtered
SQL

args=(-I json --json-path items)
if [[ -z $fixture ]]; then
  url="https://api-mifit.zepp.com/users/${user_id}/members/-1/weightRecords?limit=200"
  args=(--url "t=$url" -I json --json-path items
    --http-header "apptoken: $token"
    --http-header "appPlatform: web"
    --http-header "appname: com.xiaomi.hm.health"
    --no-stdin)
fi
if [[ -n $from ]]; then args+=(-p "from=$from"); fi
if [[ -n $to ]]; then args+=(-p "to=$to"); fi

if (( summary_mode )); then
  query=$summary_query
else
  args+=(-p "limit=${limit:--1}")
  query=$records_query
  if (( json_mode )); then
    args+=(--json)
  elif [[ -t 1 ]]; then
    args+=(--table)
  fi
fi

err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT
set +e
if [[ -n $fixture ]]; then
  output=$("$sql_pipe_bin" "${args[@]}" "$query" < "$fixture" 2>"$err_file")
else
  output=$("$sql_pipe_bin" "${args[@]}" "$query" 2>"$err_file")
fi
status=$?
set -e
if (( status != 0 )); then
  if [[ -s $err_file ]]; then cat "$err_file" >&2; fi
  if [[ -z $fixture ]] && grep -Eq 'HTTP (401|403)' "$err_file"; then
    printf 'zepp-weight: hint: the Zepp token may have expired; copy a fresh apptoken cookie (see README Getting your credentials)\n' >&2
  fi
  exit "$status"
fi

if (( summary_mode )); then
  if [[ -z $output ]]; then output="0,,,,,,,"; fi
  IFS=, read -r records first_measured_at last_measured_at weight_min weight_avg weight_max latest_measured_at latest_weight <<< "$output"
  if (( records == 0 )); then
    if (( json_mode )); then
      printf '{"records":0,"first_measured_at_utc":null,"last_measured_at_utc":null,"weight_min":null,"weight_avg":null,"weight_max":null,"latest_measured_at_utc":null,"latest_weight":null}\n'
    else
      printf 'No body measurements found.\n'
    fi
    exit 0
  fi
  if (( json_mode )); then
    printf '{"records":%s,"first_measured_at_utc":"%s","last_measured_at_utc":"%s","weight_min":%s,"weight_avg":%s,"weight_max":%s,"latest_measured_at_utc":"%s","latest_weight":%s}\n' \
      "$records" "$first_measured_at" "$last_measured_at" "$weight_min" "$weight_avg" "$weight_max" "$latest_measured_at" "$latest_weight"
  else
    printf 'records: %s\n' "$records"
    printf 'period: %s .. %s\n' "$first_measured_at" "$last_measured_at"
    printf 'weight kg: min %s, avg %s, max %s\n' "$weight_min" "$weight_avg" "$weight_max"
    printf 'latest: %s, %s kg\n' "$latest_measured_at" "$latest_weight"
  fi
  exit 0
fi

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
