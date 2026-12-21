#!/usr/bin/env bash
set -euo pipefail

die() { printf 'streamfind: %s\n' "$1" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: streamfind.sh [OPTIONS] TITLE...

Find where a movie or TV show is available to stream via TMDB.

Options:
  -c, --country CC       ISO 3166-1 two-letter country code (default: ES).
      --media TYPE       movie or tv (default: movie).
      --id ID            TMDB id to query directly instead of searching.
      --all              List up to --limit matches instead of picking one.
      --limit N          Maximum matches for --all (default: 3).
      --json             Output a JSON array of offers.
      --fixture          Use bundled offline fixtures instead of the TMDB API.
      --fixture-dir DIR  Use fixture files from DIR (implies --fixture).
  -h, --help             Show this help and exit.

Environment:
  TMDB_API_KEY  TMDB v3 API key (required unless --fixture; prompted on a TTY).
  SQL_PIPE      Path to the sql-pipe binary (default: sql-pipe on PATH).

Example:
  TMDB_API_KEY=... tools/streamfind/streamfind.sh "Dune: Part Two"
EOF
}

urlencode() {
  local LC_ALL=C s=$1 out='' c i
  for (( i = 0; i < ${#s}; i++ )); do
    c=${s:i:1}
    case $c in
      [a-zA-Z0-9._~-]) out+=$c ;;
      *) printf -v c '%%%02X' "'$c"; out+=$c ;;
    esac
  done
  printf '%s' "$out"
}

csv_field() {
  local v=$1
  if [[ $v == *[,\"]* || $v == *$'\n'* ]]; then
    v=${v//\"/\"\"}
    printf '"%s"' "$v"
  else
    printf '%s' "$v"
  fi
}

type_label() {
  case $1 in
    flatrate) printf 'Stream:' ;;
    free) printf 'Free:' ;;
    rent) printf 'Rent:' ;;
    buy) printf 'Buy:' ;;
  esac
}

country=ES
media=movie
all_mode=0
limit=3
json_mode=0
fixture=0
fixture_dir=''
query=''
id=''

while (( $# )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    -c|--country)
      (( $# >= 2 )) || die "missing value for $1"
      country=$2
      shift 2
      ;;
    --media)
      (( $# >= 2 )) || die "missing value for $1"
      media=$2
      shift 2
      ;;
    --id)
      (( $# >= 2 )) || die "missing value for $1"
      id=$2
      shift 2
      ;;
    --all)
      all_mode=1
      shift
      ;;
    --limit)
      (( $# >= 2 )) || die "missing value for $1"
      limit=$2
      shift 2
      ;;
    --json)
      json_mode=1
      shift
      ;;
    --fixture)
      fixture=1
      shift
      ;;
    --fixture-dir)
      (( $# >= 2 )) || die "missing value for $1"
      fixture=1
      fixture_dir=$2
      shift 2
      ;;
    --)
      shift
      while (( $# )); do
        if [[ -n $query ]]; then query+=" $1"; else query=$1; fi
        shift
      done
      ;;
    -*)
      die "unknown argument: $1 (try --help)"
      ;;
    *)
      if [[ -n $query ]]; then query+=" $1"; else query=$1; fi
      shift
      ;;
  esac
done

[[ $country =~ ^[A-Za-z]{2}$ ]] || die "--country must be a two-letter country code"
country=$(printf '%s' "$country" | tr '[:lower:]' '[:upper:]')
[[ $media == movie || $media == tv ]] || die "--media must be movie or tv"
[[ $limit =~ ^[1-9][0-9]*$ ]] || die "--limit must be a positive integer"
[[ -z $id || $id =~ ^[0-9]+$ ]] || die "--id must be digits only"
[[ -z $id || -z $query ]] || die "--id cannot be combined with a search query"
[[ -n $query || -n $id ]] || die "missing title query (try --help)"

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
if (( fixture )); then
  [[ -n $fixture_dir ]] || fixture_dir="$script_dir/fixtures"
  [[ -d $fixture_dir ]] || die "fixture directory not readable: $fixture_dir"
  if [[ -n $id ]]; then
    [[ -f $fixture_dir/details.json && -r $fixture_dir/details.json ]] \
      || die "fixture file not readable: $fixture_dir/details.json"
  else
    [[ -f $fixture_dir/search.json && -r $fixture_dir/search.json ]] \
      || die "fixture file not readable: $fixture_dir/search.json"
  fi
fi

key=''
if (( ! fixture )); then
  key=${TMDB_API_KEY:-}
  if [[ -z $key ]] && [[ -t 0 ]]; then
    read -rsp 'TMDB_API_KEY: ' key || true
    printf '\n' >&2
  fi
  [[ -n $key ]] || die "TMDB_API_KEY is not set: get a free key at https://www.themoviedb.org/settings/api and export TMDB_API_KEY=..."
fi

sql_pipe_bin=${SQL_PIPE:-sql-pipe}
if [[ $sql_pipe_bin == */* ]]; then
  [[ -x $sql_pipe_bin ]] || die "sql-pipe binary not found or not executable: $sql_pipe_bin"
else
  command -v "$sql_pipe_bin" >/dev/null 2>&1 || die "sql-pipe binary not found: $sql_pipe_bin (set SQL_PIPE)"
fi

err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT

human_mode=0
if (( ! json_mode )) && [[ -t 1 ]]; then human_mode=1; fi

if [[ -n $id ]]; then
  if [[ $media == movie ]]; then
    details_query="SELECT id, title, COALESCE(substr(release_date,1,4),'') AS year FROM details"
  else
    details_query="SELECT id, name AS title, COALESCE(substr(first_air_date,1,4),'') AS year FROM details"
  fi
  if (( fixture )); then
    set +e
    details_out=$("$sql_pipe_bin" -I json --null-value '' -O tsv "$fixture_dir/details.json" "$details_query" 2>"$err_file")
    status=$?
    set -e
    if (( status != 0 )); then
      if [[ -s $err_file ]]; then cat "$err_file" >&2; fi
      die "failed to read details from fixture: $fixture_dir/details.json"
    fi
  else
    set +e
    details_out=$("$sql_pipe_bin" --no-stdin --url "details=https://api.themoviedb.org/3/${media}/${id}" -I json --http-header "Authorization: Bearer $key" --null-value '' -O tsv "$details_query" 2>"$err_file")
    status=$?
    set -e
    if (( status != 0 )); then
      if grep -Eq 'HTTP (401|403)' "$err_file"; then
        die "TMDB_API_KEY was rejected (HTTP 401/403): check your key at https://www.themoviedb.org/settings/api"
      fi
      if [[ -s $err_file ]]; then cat "$err_file" >&2; fi
      die "failed to fetch details from TMDB"
    fi
  fi
  IFS=$'\t' read -r did dtitle dyear <<< "$details_out"
  [[ -n $did ]] || die "empty details response"
  [[ $did == "$id" ]] || die "details id mismatch"
  ids=("$did")
  titles=("$dtitle")
  years=("$dyear")
  count=1
else
if (( fixture )); then
  search_table=search
else
  search_table=s
fi

if [[ $media == movie ]]; then
  search_query="SELECT id, title, COALESCE(substr(release_date,1,4),'') AS year FROM $search_table ORDER BY rowid"
else
  search_query="SELECT id, name AS title, COALESCE(substr(first_air_date,1,4),'') AS year FROM $search_table ORDER BY rowid"
fi

if (( fixture )); then
  set +e
  search_out=$("$sql_pipe_bin" -I json --json-path results --null-value '' -O tsv "$fixture_dir/search.json" "$search_query" 2>"$err_file")
  status=$?
  set -e
  if (( status != 0 )); then
    if grep -q 'empty input file' "$err_file"; then
      search_out=''
    else
      if [[ -s $err_file ]]; then cat "$err_file" >&2; fi
      die "failed to read search results from fixture: $fixture_dir/search.json"
    fi
  fi
else
  enc=$(urlencode "$query")
  set +e
  search_out=$("$sql_pipe_bin" --no-stdin --url "s=https://api.themoviedb.org/3/search/${media}?query=${enc}" -I json --json-path results --http-header "Authorization: Bearer $key" --null-value '' -O tsv "$search_query" 2>"$err_file")
  status=$?
  set -e
  if (( status != 0 )); then
    if grep -Eq 'HTTP (401|403)' "$err_file"; then
      die "TMDB_API_KEY was rejected (HTTP 401/403): check your key at https://www.themoviedb.org/settings/api"
    fi
    if grep -q 'empty input file' "$err_file"; then
      search_out=''
    else
      if [[ -s $err_file ]]; then cat "$err_file" >&2; fi
      die "failed to fetch search results from TMDB"
    fi
  fi
fi

ids=()
titles=()
years=()
count=0
while IFS=$'\t' read -r rid rtitle ryear; do
  [[ -n $rid ]] || continue
  ids[count]=$rid
  titles[count]=$rtitle
  years[count]=$ryear
  count=$((count + 1))
done <<< "$search_out"
fi

if (( count == 0 )); then
  if (( json_mode )); then
    printf '[]\n'
  elif [[ -t 1 ]]; then
    printf 'No matches for "%s".\n' "$query"
  fi
  exit 0
fi

selected=()
if [[ -n $id ]]; then
  selected[0]=0
  sel_count=1
elif (( all_mode )); then
  sel_count=$count
  if (( limit < sel_count )); then sel_count=$limit; fi
  i=0
  while (( i < sel_count )); do
    selected[i]=$i
    i=$((i + 1))
  done
else
  query_lc=$(printf '%s' "$query" | tr '[:upper:]' '[:lower:]')
  pick=-1
  i=0
  while (( i < count )); do
    title_lc=$(printf '%s' "${titles[i]}" | tr '[:upper:]' '[:lower:]')
    if [[ $title_lc == "$query_lc" ]]; then
      pick=$i
      break
    fi
    i=$((i + 1))
  done
  if (( pick < 0 )); then
    if (( count > 1 && json_mode == 0 )) && [[ -t 0 ]]; then
      listed=$count
      if (( listed > 10 )); then listed=10; fi
      printf 'Multiple matches for "%s":\n' "$query" >&2
      i=0
      while (( i < listed )); do
        n=$((i + 1))
        if [[ -n ${years[i]} ]]; then
          printf '  %d. %s (%s)\n' "$n" "${titles[i]}" "${years[i]}" >&2
        else
          printf '  %d. %s\n' "$n" "${titles[i]}" >&2
        fi
        i=$((i + 1))
      done
      while :; do
        printf 'Pick a number [1]: ' >&2
        if IFS= read -r answer; then :; else
          answer=''
          printf '\n' >&2
        fi
        if [[ -z $answer ]]; then
          pick=0
          break
        fi
        if [[ $answer =~ ^[0-9]+$ ]] && (( 10#$answer >= 1 && 10#$answer <= listed )); then
          pick=$((10#$answer - 1))
          break
        fi
        printf 'Enter a number between 1 and %d.\n' "$listed" >&2
      done
    else
      pick=0
    fi
  fi
  selected[0]=$pick
  sel_count=1
fi

offer_types=(flatrate free rent buy)
providers_query="SELECT provider_id, provider_name FROM providers WHERE provider_id IS NOT NULL AND provider_id <> '' GROUP BY provider_id ORDER BY MIN(CASE WHEN display_priority IS NULL OR display_priority = '' THEN 1 ELSE 0 END), MIN(CAST(display_priority AS INTEGER)), provider_name"

csv_lines=()
csv_count=0
json_rows=()
row_count=0
blocks=()
block_idx=0

s=0
while (( s < sel_count )); do
  pick_idx=${selected[$s]}
  id=${ids[$pick_idx]}
  title=${titles[$pick_idx]}
  year=${years[$pick_idx]}

  any_offer=0
  section_lines=()
  section_count=0

  for type in "${offer_types[@]}"; do
    if (( fixture )); then
      provider_file="$fixture_dir/providers.json"
      if [[ -f $fixture_dir/$id/providers.json ]]; then
        provider_file="$fixture_dir/$id/providers.json"
      fi
      set +e
      pout=$("$sql_pipe_bin" -I json --json-path "results.${country}.${type}" --null-value '' -O tsv "$provider_file" "$providers_query" 2>"$err_file")
      status=$?
      set -e
      if (( status != 0 )); then pout=''; fi
    else
      set +e
      pout=$("$sql_pipe_bin" --no-stdin --url "providers=https://api.themoviedb.org/3/${media}/${id}/watch/providers?watch_region=${country}" -I json --json-path "results.${country}.${type}" --http-header "Authorization: Bearer $key" --null-value '' -O tsv "$providers_query" 2>"$err_file")
      status=$?
      set -e
      if (( status != 0 )); then
        if grep -Eq 'HTTP (401|403)' "$err_file"; then
          die "TMDB_API_KEY was rejected (HTTP 401/403): check your key at https://www.themoviedb.org/settings/api"
        fi
        pout=''
      fi
    fi

    pnames=''
    pc=0
    while IFS=$'\t' read -r pid pname; do
      [[ -n $pid ]] || continue
      json_rows[row_count]="$id"$'\t'"$media"$'\t'"$title"$'\t'"$year"$'\t'"$country"$'\t'"$type"$'\t'"$pid"$'\t'"$pname"
      row_count=$((row_count + 1))
      line="$(csv_field "$id"),$(csv_field "$media"),$(csv_field "$title"),$(csv_field "$year"),$(csv_field "$country"),$(csv_field "$type"),$(csv_field "$pid"),$(csv_field "$pname")"
      csv_lines[csv_count]=$line
      csv_count=$((csv_count + 1))
      if (( human_mode )); then
        if (( pc == 0 )); then pnames=$pname; else pnames+=", $pname"; fi
      fi
      pc=$((pc + 1))
    done <<< "$pout"

    if (( pc > 0 )); then
      any_offer=1
      if (( human_mode )); then
        section_lines[section_count]="$(type_label "$type") $pnames"
        section_count=$((section_count + 1))
      fi
    fi
  done

  if (( ! any_offer )); then
    json_rows[row_count]="$id"$'\t'"$media"$'\t'"$title"$'\t'"$year"$'\t'"$country"$'\t\t\t'
    row_count=$((row_count + 1))
    csv_lines[csv_count]="$(printf '%s,%s,%s,%s,%s,,,' "$(csv_field "$id")" "$(csv_field "$media")" "$(csv_field "$title")" "$(csv_field "$year")" "$(csv_field "$country")")"
    csv_count=$((csv_count + 1))
  fi

  if (( human_mode )); then
    if [[ -n $year ]]; then
      hblock="$title ($year) — $country · $media"
    else
      hblock="$title — $country · $media"
    fi
    j=0
    while (( j < section_count )); do
      hblock+=$'\n'"${section_lines[$j]}"
      j=$((j + 1))
    done
    if (( ! any_offer )); then
      hblock+=$'\n'"No offers in $country."
    fi
    hblock+=$'\n'"Details: https://www.themoviedb.org/$media/$id/watch?region=$country"
    blocks[block_idx]=$hblock
    block_idx=$((block_idx + 1))
  fi

  s=$((s + 1))
done

if (( human_mode )); then
  b=0
  while (( b < block_idx )); do
    if (( b > 0 )); then printf '\n'; fi
    printf '%s\n' "${blocks[$b]}"
    b=$((b + 1))
  done
  exit 0
fi

if (( ! json_mode )); then
  i=0
  while (( i < csv_count )); do
    printf '%s\n' "${csv_lines[i]}"
    i=$((i + 1))
  done
  exit 0
fi

json_query="SELECT CAST(tmdb_id AS INTEGER) AS tmdb_id, media_type, title, CASE WHEN year IS NULL OR year = '' THEN NULL ELSE CAST(year AS INTEGER) END AS year, country, CASE WHEN offer_type IS NULL OR offer_type = '' THEN NULL ELSE offer_type END AS offer_type, CASE WHEN provider_id IS NULL OR provider_id = '' THEN NULL ELSE CAST(provider_id AS INTEGER) END AS provider_id, CASE WHEN provider_name IS NULL OR provider_name = '' THEN NULL ELSE provider_name END AS provider_name FROM t ORDER BY rowid"

json_input=$'tmdb_id\tmedia_type\ttitle\tyear\tcountry\toffer_type\tprovider_id\tprovider_name\n'
i=0
while (( i < row_count )); do
  json_input+="${json_rows[i]}"$'\n'
  i=$((i + 1))
done

set +e
json_out=$(printf '%s' "$json_input" | "$sql_pipe_bin" -I tsv -O json "$json_query" 2>"$err_file")
status=$?
set -e
if (( status != 0 )); then
  if [[ -s $err_file ]]; then cat "$err_file" >&2; fi
  die "failed to format JSON output"
fi
printf '%s\n' "$json_out"
