#!/usr/bin/env bash
# BDI dataframe operations (named, environment-scoped data stores used by logic flows).

source "$(dirname "$0")/bdi-common.sh"

usage() {
  cat <<'EOF'
Usage: bdi-dataframe.sh <subcommand> [args]

Dataframe operations (environment-scoped; keyed by dataframe name):
  list [paging]                      list dataframes in the environment
  get <name>                         fetch one dataframe
  add --body <file.json>             create a dataframe ({"name":"...", optional connection_settings})
  update <name> --body <file.json>   update a dataframe's connection_settings (full-body PUT)
  clear <name>                       clear a dataframe's values (async; waits for the operation)
  download <name> [--out <dir>]      download a dataframe's parquet file(s) into <dir> (default
                                     active-development/dataframes/<name>); prints one path per line.
                                     Removes <dir>'s NNN-*.parquet files from an earlier download first

[paging] = --all | --page N | --items N | --max-pages N. The first page is returned by default and a
stderr NOTE fires when more pages exist. --all follows every page and emits a JSON array of page
envelopes (capped by --max-pages, default 100). --page N fetches one page; --items N sets the page
size. --all and --page are mutually exclusive.

clear/download are asynchronous: the call returns 202 with an operation that this script polls to a
terminal state, exiting non-zero on error. clear emits the settled operation on stdout; download
fetches each parquet file in-process and prints the saved paths instead.
Deleting dataframes isn't supported here; have the user delete them in the BDI console. Reads BDI_*
from .env. The other subcommands emit the API's raw response on stdout.
EOF
}
[[ -z "${1:-}" ]] && { usage; exit 0; }
help_requested "$@"

sub="$1"; shift

load_env
require_env BDI_API_URL BDI_API_TOKEN BDI_ACCOUNT_ID BDI_ENVIRONMENT_ID

# Poll backstop for the async clear/download operations.
DF_TIMEOUT=300
DF_INTERVAL=5

# Fire an async dataframe op (202 + operation), then poll the operation to a terminal state.
# Leaves the settled operation in RESPONSE_BODY. WITHHOLD=1 keeps post-poll bodies off stderr.
# args: <verb> <bdi_api args...>
do_async_df() {
  local verb="$1"; shift
  bdi_api "$@"
  if (( RESPONSE_CODE < 200 || RESPONSE_CODE >= 300 )); then
    echo "ERROR: HTTP $RESPONSE_CODE" >&2; echo "$RESPONSE_BODY" >&2; exit 1
  fi
  local op_id
  op_id=$(json_str "$RESPONSE_BODY" operation_id)
  [[ -n "$op_id" ]] || { echo "ERROR: no operation_id in the $verb response; cannot confirm completion." >&2; echo "$RESPONSE_BODY" >&2; exit 1; }
  echo "$verb acknowledged (HTTP $RESPONSE_CODE); polling operation '$op_id' until it settles (up to ${DF_TIMEOUT}s)..." >&2
  local rc=0 body_note
  poll_operation "$op_id" "$DF_TIMEOUT" "$DF_INTERVAL" || rc=$?
  body_note="$RESPONSE_BODY"
  [[ "${WITHHOLD:-0}" == 1 ]] && body_note="(operation body withheld: it may carry presigned URLs)"
  if (( rc == 2 )); then echo "ERROR: could not read operation status while polling." >&2; echo "$body_note" >&2; exit 1; fi
  if (( rc == 1 )); then echo "ERROR: $verb operation did not settle within ${DF_TIMEOUT}s." >&2; echo "$body_note" >&2; exit 1; fi
  local status
  status=$(json_str "$RESPONSE_BODY" status)
  if [[ "$status" == "E" ]]; then
    echo "ERROR: $verb operation failed (status E)." >&2; echo "$body_note" >&2; exit 1
  fi
  echo "$verb operation settled (status ${status:-unknown})." >&2
}

case "$sub" in
  list)
    while [[ $# -gt 0 ]]; do
      if pg_flag "$@"; then shift "$PG_SHIFT"; continue; fi
      echo "ERROR: unexpected argument '$1'" >&2; exit 1
    done
    pg_validate
    [[ -z "$PG_ITEMS" ]] && PG_ITEMS=50   # default page size
    paginate_get "$(bdi_env_url dataframes)"
    exit 0
    ;;
  get)
    [[ -n "${1:-}" ]] || { echo "Need <name>" >&2; exit 1; }
    bdi_api "$(bdi_env_url "dataframes/$1")"
    ;;
  add)
    [[ "${1:-}" == "--body" ]] || { echo "Need --body <file.json>" >&2; exit 1; }
    need_val "$1" "${2:-}"
    bdi_api -X POST --data-binary @"$2" "$(bdi_env_url dataframes)"
    ;;
  update)
    [[ -n "${1:-}" ]] || { echo "Need <name>" >&2; exit 1; }
    name="$1"; shift
    [[ "${1:-}" == "--body" ]] || { echo "Need --body <file.json>" >&2; exit 1; }
    need_val "$1" "${2:-}"
    bdi_api -X PUT --data-binary @"$2" "$(bdi_env_url "dataframes/$name")"
    ;;
  clear)
    [[ -n "${1:-}" ]] || { echo "Need <name>" >&2; exit 1; }
    do_async_df "clear" -X POST -d '{}' "$(bdi_env_url "dataframes/$1/clear")"
    echo "$RESPONSE_BODY"; exit 0
    ;;
  download)
    [[ -n "${1:-}" && "$1" != -* && "$1" != */* ]] || { echo "Need <name> [--out <dir>] (name must not contain '/')" >&2; exit 1; }
    name="$1"; shift
    out="active-development/dataframes/$name"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --out) need_val "$1" "${2:-}"; out="$2"; shift 2 ;;
        *) echo "ERROR: unexpected argument '$1'" >&2; exit 1 ;;
      esac
    done
    xtrace_off   # guards the settled operation body and the presigned URLs in its result, through the fetches
    WITHHOLD=1 do_async_df "download" "$(bdi_env_url "dataframes/$name/download")"
    urls=$(printf '%s' "$RESPONSE_BODY" \
      | grep -oE '"result"[[:space:]]*:[[:space:]]*\[[^]]*\]' \
      | grep -oE '"https://[^"]+"' | sed -e 's/^"//' -e 's/"$//' | json_unescape) || true
    [[ -n "$urls" ]] || { echo "ERROR: no file URLs in the download result (body withheld: it may carry presigned URLs)." >&2; exit 1; }
    set -f; IFS=$'\n'; url_list=($urls); unset IFS; set +f
    mkdir -p -- "$out"
    rm -f -- "$out"/[0-9][0-9][0-9]-*.parquet
    i=0
    for u in "${url_list[@]}"; do
      i=$(( i + 1 ))
      f="$out/$(printf '%03d' "$i")-$(basename "${u%%\?*}")"
      fetch_presigned "$u" "$f"
      printf '%s\n' "$f"
    done
    xtrace_on
    echo "downloaded $i file(s) to $out" >&2
    exit 0
    ;;
  *) usage >&2; exit 1 ;;
esac

if (( RESPONSE_CODE < 200 || RESPONSE_CODE >= 300 )); then
  echo "ERROR: HTTP $RESPONSE_CODE" >&2
  echo "$RESPONSE_BODY" >&2
  exit 1
fi
echo "HTTP $RESPONSE_CODE" >&2
echo "$RESPONSE_BODY"
