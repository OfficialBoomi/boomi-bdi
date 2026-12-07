#!/usr/bin/env bash
# Verify .env vars and reach the BDI API; lists the environments only when BDI_ENVIRONMENT_ID is unset.

source "$(dirname "$0")/bdi-common.sh"

usage() {
  cat <<'EOF'
Usage: bdi-env-check.sh [--help]

Checks BDI_* vars in .env and makes a live API round-trip to the environments
the token can access. Prints the API host and each var's SET/UNSET state.

With BDI_ENVIRONMENT_ID set: prints how many environments the token can see and
whether the selected one is among them, with no listing and no account or
environment ids.
With it unset: prints the listing (one page; says so if more exist --
bdi-env.sh list --all enumerates them) so you can pick an environment _id. Each
environment's variables map is replaced with "[omitted]"; read one
environment's variables with bdi-variable.sh env-list.

Exit 0 on success, and when the selected environment isn't on the fetched page
but more pages exist. Exit 1 on an HTTP failure, or when the selected
environment isn't among them and no more pages exist.
EOF
}
help_requested "$@"

load_env
require_env BDI_API_URL BDI_API_TOKEN BDI_ACCOUNT_ID

state() { [[ -n "${1:-}" ]] && echo SET || echo UNSET; }
url="${BDI_API_URL}/v1/accounts/${BDI_ACCOUNT_ID}/environments"
echo "  GET ${BDI_API_URL}/v1/accounts/<BDI_ACCOUNT_ID>/environments"
echo "  BDI_API_URL: SET  BDI_API_TOKEN: SET  BDI_ACCOUNT_ID: SET  BDI_ENVIRONMENT_ID: $(state "${BDI_ENVIRONMENT_ID:-}")"
BDI_DROP_VARIABLES=1 bdi_api -G --data-urlencode "items_per_page=200" "$url"

if (( RESPONSE_CODE < 200 || RESPONSE_CODE >= 300 )); then
  echo "  HTTP $RESPONSE_CODE -- FAIL" >&2
  echo "  Response: $RESPONSE_BODY" >&2
  if (( RESPONSE_CODE == 401 )); then
    echo "  A bad token and the wrong region host both return this 401 -- the response can't tell them apart." >&2
    echo "  You can't read .env, so ask the user: re-paste BDI_API_TOKEN first (truncated pastes are the" >&2
    echo "  common cause), then confirm BDI_API_URL is the API host for their console's region." >&2
  elif (( RESPONSE_CODE == 403 )); then
    echo "  Token authenticated but lacks scope or environment access for this call. Listing an environment" >&2
    echo "  does not mean the token can act in it -- try another environment before changing the token." >&2
  fi
  exit 1
fi
echo "  HTTP $RESPONSE_CODE -- OK"
more=""; [[ -n "$(paginate_next "$RESPONSE_BODY")" ]] && more=1

if [[ -z "${BDI_ENVIRONMENT_ID:-}" ]]; then
  echo "$RESPONSE_BODY"
  [[ -n "$more" ]] && echo "  NOTE: more environments exist beyond this page -- enumerate them with 'bdi-env.sh list --all'." >&2
  echo "Pick an environment _id above and add to .env: BDI_ENVIRONMENT_ID=<id>" >&2
  exit 0
fi

total=$(printf '%s' "$RESPONSE_BODY" | grep -oE '"total_items"[[:space:]]*:[[:space:]]*[0-9]+' | head -1 | grep -oE '[0-9]+$') || true
if [[ -n "$total" ]]; then echo "  $total environments visible to the token."; else echo "  Environment count unavailable."; fi
ids=$(printf '%s' "$RESPONSE_BODY" | grep -oE '"(_id|cross_id)"[[:space:]]*:[[:space:]]*"[^"]*"' | sed -E 's/.*"([^"]*)"$/\1/') || true
if grep -qxF -- "$BDI_ENVIRONMENT_ID" <<<"$ids"; then
  echo "  Selected environment: found among them."
elif [[ -n "$more" ]]; then
  echo "  Selected environment: not on this page; more exist -- check with 'bdi-env.sh list --all'." >&2
elif [[ -z "$ids" ]]; then
  echo "  The token sees no environments -- grant it environment access in the BDI console." >&2
  exit 1
else
  echo "  Selected environment: NOT among them -- fix BDI_ENVIRONMENT_ID in .env (unset it to list the choices)." >&2
  exit 1
fi
