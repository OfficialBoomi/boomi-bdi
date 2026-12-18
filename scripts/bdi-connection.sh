#!/usr/bin/env bash
# BDI connection operations (BDI-native source/target credentials).

source "$(dirname "$0")/bdi-common.sh"

usage() {
  cat <<'EOF'
Usage: bdi-connection.sh <subcommand> [args]

Connections (environment-scoped; id = cross_id from list/get):
  list [paging]                 list connections
  get <id>                      fetch one connection
  tables <id> [paging]          list a DB source's tables + their cursor-eligible columns
  columns <id> --datasource <api-name> (--schema S… | --all-schemas)
                                a DB source's FULL column schema, via an async metadata pull
  create --body <file.json>     create from a complete JSON body
  edit <id> --body <file.json>  update in place (full-body PUT)
  add-file <type> --file <p>    upload a connection file, e.g. a .pem (3/min); returns its file_path
  link (--source-name S | --connection-type T | --connection <id>) [--segment source|target] --out <file>
                                mint a single-use console link (expires within 24h, spent on first
                                use) for someone to fill in credentials without account access;
                                --connection opens an existing connection with its values prefilled
  test <id>                     trigger a live connectivity test (async; polls to a terminal state)
  source-names                  the source_names you can create a connection for, each with its
                                resolved connection_type — the entry point for building a flow
Catalog discovery (read-only; needs only BDI_API_URL/BDI_API_TOKEN):
  connection-types [paging]               list connection types
  type <type>                             fetch one connection type
  source-types    [paging] [--segment S]  list data source types
  target-types    [paging]                list target types
  source-sections [paging] [--segment S]  list source sections and their types
[paging] = --all | --page N | --items N | --max-pages N. Default: first page (200) with
a stderr NOTE when more exist; --all follows every page into a JSON array of envelopes
(cap --max-pages, default 100); --all/--page are exclusive. An environment can hold far more
connections than one page — pass --all before concluding a connection isn't there. Deleting
isn't supported — use the BDI console. Reads BDI_* from .env; emits the raw API response on stdout.

columns is asynchronous: it triggers a metadata pull and polls the operation to a terminal
state, emitting the settled operation (its `result` is keyed by schema, then table, with a
full `columns[]` per table). --datasource takes the source `api_name`, which is not the
connection's type slug — resolve it from `source-types` (see the connector-discriminator
rule in references/source_to_target_authoring.md). Name a schema with --schema (repeatable)
or pass --all-schemas; naming one keeps the response small, while --all-schemas returns every
schema including `information_schema`. A pull that doesn't settle in 180s leaves the operation
running server-side; re-check it with bdi-flow.sh operation.

link writes the url to --out (a new owner-only file; an existing path is refused) and prints only
the saved path and expires_at. Name the file .html and it is written as a page that forwards to
the link, so `open link.html` (or xdg-open) launches it in the browser. The url is single-use — it
dies on first use or at expires_at (at most 24h out) — so mint a fresh one per connection and per
attempt. It carries its own scoped access: whoever opens it fills in that one connection and gets
nothing else in the account beyond a list of the environment's connections (names, types,
descriptions, ids and who last updated each; the list carries no credentials), which makes it
the way to stand up a connection with no secret passing through the caller. The spec states it
works for every connection type including browser-consent OAuth sources; if one does not
complete, fall back to the console. Needs the `connection:share` token scope; --connection
needs the cross_id.

NEVER print the url. It is a credential until it is used or expires: keep the file out of the
repository and delete it once the connection exists or the attempt is abandoned. It also runs
past 1500 characters, so a terminal soft-wraps it and copying turns the wrap points into newlines and indent whitespace — the
token splits and the console rejects it with "contact the person who shared this link", which
reads like an expired or spent link rather than a mangled one. Open a .html --out file by its
path; never pass the url itself on a command line. Any other --out name holds the url alone. Same
rule as any presigned url. Before concluding the platform rejected a link, rule out the delivery
path.

test is asynchronous and polls the operation to a terminal state. A connection that cannot reach
its system settles as status E — a successful call reporting a failed test, not an HTTP error —
and the script exits 1 on it, so read the operation body, not just the exit code. Needs
`connection:edit`. It tests a saved connection, so it cannot pre-validate credentials you have
not stored yet.
EOF
}
[[ -z "${1:-}" ]] && { usage; exit 0; }
help_requested "$@"

sub="$1"; shift
load_env
require_env BDI_API_URL BDI_API_TOKEN
case "$sub" in list|get|tables|columns|create|edit|add-file|link|test|source-names) require_env BDI_ACCOUNT_ID BDI_ENVIRONMENT_ID ;; esac

case "$sub" in
  get)
    [[ -n "${1:-}" ]] || { echo "Need <connection-id>" >&2; exit 1; }
    bdi_api "$(bdi_env_url "connections/$1")" ;;
  type)
    [[ -n "${1:-}" ]] || { echo "Need <connection-type>" >&2; exit 1; }
    bdi_api "$(bdi_root_url "connections_types/$1")" ;;
  create)
    [[ "${1:-}" == "--body" ]] || { echo "Need --body <file.json>" >&2; exit 1; }
    need_val "$1" "${2:-}"
    bdi_api -X POST --data-binary @"$2" "$(bdi_env_url connections)" ;;
  edit)
    [[ -n "${1:-}" ]] || { echo "Need <connection-id>" >&2; exit 1; }
    id="$1"; shift
    [[ "${1:-}" == "--body" ]] || { echo "Need --body <file.json>" >&2; exit 1; }
    need_val "$1" "${2:-}"
    bdi_api -X PUT --data-binary @"$2" "$(bdi_env_url "connections/$id")" ;;
  columns)
    [[ -n "${1:-}" ]] || { echo "Need <connection-id>" >&2; exit 1; }
    conn="$1"; shift
    datasource=""; all_schemas=""; schemas=()
    # Poll backstop for the async metadata pull; healthy sources settle in under a minute.
    timeout=180 interval=5
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --datasource)   need_val "$1" "${2:-}"; datasource="$2"; shift 2 ;;
        --schema)       need_val "$1" "${2:-}"; schemas+=("$2"); shift 2 ;;
        --all-schemas)  all_schemas=1; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    [[ -n "$datasource" ]] || { echo "ERROR: --datasource <api-name> is required — the source api_name from source-types, not the connection's type slug." >&2; exit 1; }
    [[ -n "$all_schemas" && ${#schemas[@]} -gt 0 ]] && { echo "ERROR: --schema and --all-schemas are mutually exclusive" >&2; exit 1; }
    [[ -z "$all_schemas" && ${#schemas[@]} -eq 0 ]] && { echo "ERROR: name a schema with --schema, or pass --all-schemas to pull every schema" >&2; exit 1; }

    inputs="\"connection_id\":\"$conn\""
    if [[ ${#schemas[@]} -gt 0 ]]; then
      schema_list=""
      for s in "${schemas[@]}"; do
        [[ -n "$schema_list" ]] && schema_list="$schema_list,"
        schema_list="$schema_list\"$s\""
      done
      inputs="$inputs,\"schemas\":[$schema_list]"
    fi
    bdi_api -X POST -d "{\"pull_request_inputs\":{$inputs},\"task\":\"get_db_metadata\",\"task_type\":\"source\",\"datasource_id\":\"$datasource\"}" \
      "$(bdi_env_url pull_requests)"
    if (( RESPONSE_CODE < 200 || RESPONSE_CODE >= 300 )); then
      echo "ERROR: HTTP $RESPONSE_CODE" >&2; echo "$RESPONSE_BODY" >&2; exit 1
    fi
    op_id=$(printf '%s' "$RESPONSE_BODY" \
      | grep -oE '"operation_id"[[:space:]]*:[[:space:]]*"[^"]+"' \
      | head -1 | sed -E 's/.*"([^"]+)"$/\1/') || true
    [[ -n "$op_id" ]] || { echo "ERROR: no operation_id in the trigger response; cannot poll." >&2; echo "$RESPONSE_BODY" >&2; exit 1; }
    echo "metadata pull accepted (HTTP $RESPONSE_CODE); polling operation '$op_id' (up to ${timeout}s)..." >&2
    rc=0
    poll_operation "$op_id" "$timeout" "$interval" || rc=$?
    if (( rc == 2 )); then
      echo "ERROR: could not read operation status while polling. The pull keeps running server-side as operation '$op_id' — re-check it with 'bdi-flow.sh operation $op_id'." >&2
      echo "$RESPONSE_BODY" >&2; exit 1
    fi
    if (( rc == 1 )); then
      echo "ERROR: the pull did not settle within ${timeout}s. It keeps running server-side as operation '$op_id' — an unreachable source can sit for tens of minutes before failing. Re-check it later with 'bdi-flow.sh operation $op_id'." >&2
      echo "$RESPONSE_BODY" >&2
      exit 1
    fi
    status=$(printf '%s' "$RESPONSE_BODY" \
      | grep -oE '"status"[[:space:]]*:[[:space:]]*"[^"]+"' \
      | head -1 | sed -E 's/.*"([^"]+)"$/\1/') || true
    # error_message may contain escaped quotes.
    msg=$(printf '%s' "$RESPONSE_BODY" \
      | grep -oE '"error_message"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' \
      | head -1 | sed -E 's/^"error_message"[[:space:]]*:[[:space:]]*"//; s/"$//; s/\\"/"/g') || true
    if [[ "$status" == "E" ]]; then
      echo "ERROR: the metadata pull failed (status E): ${msg:-no message}" >&2
      echo "$RESPONSE_BODY" >&2; exit 1
    fi
    # A settled pull can report a per-object problem while still returning the data.
    [[ -n "$msg" ]] && echo "WARNING: the pull settled but reported: $msg" >&2
    echo "$RESPONSE_BODY"
    exit 0 ;;
  source-names)
    [[ $# -eq 0 ]] || { echo "Unknown option: $1" >&2; exit 1; }
    bdi_api "$(bdi_env_url connections/source_names)" ;;
  link)
    src_name=""; conn_type=""; conn_id=""; segment=""; out=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --source-name)     need_val "$1" "${2:-}"; src_name="$2"; shift 2 ;;
        --connection-type) need_val "$1" "${2:-}"; conn_type="$2"; shift 2 ;;
        --connection)      need_val "$1" "${2:-}"; conn_id="$2"; shift 2 ;;
        --segment)         need_val "$1" "${2:-}"; segment="$2"; shift 2 ;;
        --out)             need_val "$1" "${2:-}"; out="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    [[ -n "$out" ]] || { echo "ERROR: need --out <file> — the link is a credential and is written there, never to stdout" >&2; exit 1; }
    [[ "$out" != *[\"\\]* && "$out" != *[[:cntrl:]]* ]] || { echo "ERROR: --out path may not contain a quote, backslash, or control character" >&2; exit 1; }
    # Checked before the link is minted: a link is single-use, so a failed write would waste it.
    [[ ! -e "$out" && ! -L "$out" ]] || { echo "ERROR: --out '$out' already exists — name a new file; an existing one is never overwritten" >&2; exit 1; }
    [[ -d "$(dirname -- "$out")" ]] || { echo "ERROR: the directory for --out '$out' does not exist" >&2; exit 1; }
    [[ "$out" != */ && -w "$(dirname -- "$out")" ]] || { echo "ERROR: --out '$out' must name a file in a writable directory" >&2; exit 1; }
    # Values are interpolated into the JSON body, so restrict them to identifier characters.
    for v in "$src_name" "$conn_type" "$conn_id" "$segment"; do
      [[ -z "$v" || ( "$v" =~ ^[A-Za-z0-9_.-]+$ && "$v" =~ [A-Za-z0-9] ) ]] || { echo "ERROR: invalid value '$v'" >&2; exit 1; }
    done
    if [[ -n "$conn_id" ]]; then
      [[ -z "$src_name$conn_type" ]] || { echo "ERROR: --connection opens one existing connection; don't also pass --source-name/--connection-type." >&2; exit 1; }
      body="\"connection_id\":\"$conn_id\""
    else
      [[ -n "$src_name" || -n "$conn_type" ]] || { echo "ERROR: need --source-name <name> or --connection-type <type>, or --connection <id> to open an existing connection." >&2; exit 1; }
      body=""
      [[ -n "$src_name" ]] && body="\"source_name\":\"$src_name\""
      if [[ -n "$conn_type" ]]; then
        [[ -n "$body" ]] && body="$body,"
        body="$body\"connection_type\":\"$conn_type\""
      fi
    fi
    if [[ -n "$segment" ]]; then
      [[ "$segment" == source || "$segment" == target ]] || { echo "ERROR: --segment must be 'source' or 'target'" >&2; exit 1; }
      body="$body,\"segment\":\"$segment\""
    fi
    bdi_api -X POST -d "{$body}" "$(bdi_env_url connections/links)"
    if (( RESPONSE_CODE < 200 || RESPONSE_CODE >= 300 )); then
      echo "ERROR: HTTP $RESPONSE_CODE" >&2; echo "$RESPONSE_BODY" >&2; exit 1
    fi
    xtrace_off   # guards the signed link from extraction through the write
    url=$(json_str "$RESPONSE_BODY" url)
    [[ -n "$url" ]] || { xtrace_on; echo "ERROR: no url in the link response (body withheld: it may carry the link)." >&2; exit 1; }
    # Written to a fresh 0600 temp file, then hard-linked into place: the link fails if anything already sits at the target, so nothing is written through it.
    case "$out" in
      *.[Hh][Tt][Mm][Ll]|*.[Hh][Tt][Mm])
        # A forwarding page: opening the file by path launches the link without the url in any argv.
        url=$(printf '%s' "$url" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g')
        url="<!doctype html><meta charset=\"utf-8\"><title>BDI connection link</title><a id=\"l\" href=\"$url\">Open the BDI connection form</a><script>location.replace(document.getElementById('l').href)</script>" ;;
    esac
    tmp=$(mktemp "$(dirname -- "$out")/.bdi-link.XXXXXX" 2>/dev/null) || tmp=""
    if [[ -n "$tmp" ]] && printf '%s\n' "$url" > "$tmp" && ln -n -- "$tmp" "$out" 2>/dev/null && [[ -f "$out" && ! -L "$out" ]]; then
      rm -f -- "$tmp"
    else
      [[ -n "$tmp" ]] && rm -f -- "$tmp" "$out/${tmp##*/}" 2>/dev/null
      url=""; xtrace_on; echo "ERROR: could not write the link to '$out'" >&2; exit 1
    fi
    url=""
    expires=$(json_str "$RESPONSE_BODY" expires_at)
    xtrace_on
    echo "HTTP $RESPONSE_CODE" >&2
    printf '{"saved_to":"%s","expires_at":"%s"}\n' "$out" "$expires"
    exit 0 ;;
  test)
    [[ -n "${1:-}" ]] || { echo "Need <connection-id>" >&2; exit 1; }
    conn="$1"; shift
    [[ "$conn" =~ ^[A-Za-z0-9_.-]+$ && "$conn" =~ [A-Za-z0-9] ]] || { echo "ERROR: invalid connection id '$conn'" >&2; exit 1; }
    [[ $# -eq 0 ]] || { echo "Unknown option: $1" >&2; exit 1; }
    # Poll backstop for the async connectivity test; an unreachable host can sit until its own timeout.
    timeout=180 interval=5
    bdi_api -X POST "$(bdi_env_url "connections/$conn/test")"
    if (( RESPONSE_CODE < 200 || RESPONSE_CODE >= 300 )); then
      echo "ERROR: HTTP $RESPONSE_CODE" >&2; echo "$RESPONSE_BODY" >&2; exit 1
    fi
    op_id=$(printf '%s' "$RESPONSE_BODY" \
      | grep -oE '"operation_id"[[:space:]]*:[[:space:]]*"[^"]+"' \
      | head -1 | sed -E 's/.*"([^"]+)"$/\1/') || true
    [[ -n "$op_id" ]] || { echo "ERROR: no operation_id in the test response; cannot poll." >&2; echo "$RESPONSE_BODY" >&2; exit 1; }
    echo "test accepted (HTTP $RESPONSE_CODE); polling operation '$op_id' (up to ${timeout}s)..." >&2
    rc=0
    poll_operation "$op_id" "$timeout" "$interval" || rc=$?
    if (( rc == 2 )); then
      echo "ERROR: could not read operation status while polling. The test keeps running server-side as operation '$op_id' — re-check it with 'bdi-flow.sh operation $op_id'." >&2
      echo "$RESPONSE_BODY" >&2; exit 1
    fi
    if (( rc == 1 )); then
      echo "ERROR: the test did not settle within ${timeout}s. It keeps running server-side as operation '$op_id' — re-check it later with 'bdi-flow.sh operation $op_id'." >&2
      echo "$RESPONSE_BODY" >&2; exit 1
    fi
    status=$(printf '%s' "$RESPONSE_BODY" \
      | grep -oE '"status"[[:space:]]*:[[:space:]]*"[^"]+"' \
      | head -1 | sed -E 's/.*"([^"]+)"$/\1/') || true
    echo "$RESPONSE_BODY"
    # A connection that fails to connect settles as status E — a successful call reporting a failed test, not an HTTP error.
    [[ "$status" == "E" ]] && exit 1
    exit 0 ;;
  add-file)
    [[ -n "${1:-}" ]] || { echo "Need <connection-type>" >&2; exit 1; }
    type="$1"; shift
    [[ "${1:-}" == "--file" ]] || { echo "Need --file <path>" >&2; exit 1; }
    need_val "$1" "${2:-}"
    [[ -f "$2" ]] || { echo "File not found: $2" >&2; exit 1; }
    bdi_api -X POST -F "file=@$2" "$(bdi_env_url "connections/$type/files")" ;;
  list|tables|connection-types|source-types|target-types|source-sections)
    case "$sub" in
      list) url="$(bdi_env_url connections)" ;;
      tables)
        [[ -n "${1:-}" ]] || { echo "Need <connection-id>" >&2; exit 1; }
        url="$(bdi_env_url "connections/$1/tables")"; shift ;;
      connection-types) url="$(bdi_root_url connections_types)" ;;
      source-types)     url="$(bdi_root_url data_source_types)" ;;
      target-types)     url="$(bdi_root_url target_types)" ;;
      source-sections)  url="$(bdi_root_url data_source_sections)" ;;
    esac
    q=()
    while [[ $# -gt 0 ]]; do
      if pg_flag "$@"; then shift "$PG_SHIFT"; continue; fi
      case "$1" in
        --segment)
          [[ "$sub" == source-types || "$sub" == source-sections ]] || { echo "--segment is only valid for source-types/source-sections" >&2; exit 1; }
          need_val "$1" "${2:-}"
          q+=(--data-urlencode "segment=$2"); shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
      esac
    done
    pg_validate
    [[ -z "$PG_ITEMS" ]] && PG_ITEMS=200
    paginate_get "$url" ${q[@]+"${q[@]}"}
    exit 0 ;;
  *) usage >&2; exit 1 ;;
esac

if (( RESPONSE_CODE < 200 || RESPONSE_CODE >= 300 )); then
  echo "ERROR: HTTP $RESPONSE_CODE" >&2
  echo "$RESPONSE_BODY" >&2
  exit 1
fi
echo "HTTP $RESPONSE_CODE" >&2
echo "$RESPONSE_BODY"
