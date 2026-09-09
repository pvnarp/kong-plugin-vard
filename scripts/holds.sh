#!/usr/bin/env bash
# Fill the Pending approvals panel with more than one card.

#   bash scripts/holds.sh fire [N]   N detached tools/call requests that the shipped
#                                    rules hold, so the queue shows N cards at once
#   bash scripts/holds.sh clear      deny every pending id through the JSON endpoint

# Each call gets --max-time 320, past the plugin's max_wait_seconds ceiling, so the
# gateway decides the outcome rather than the client.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1

# Read one key out of .env without sourcing it, so nothing else in that file
# leaks into this shell or into a child process.
env_value() {
  [ -f .env ] || return 0
  grep -m1 "^$1=" .env | cut -d= -f2- | tr -d '\r'
}

# A caller-exported VARD_PROXY_URL always wins (a second stack on alternate ports sets this);
# otherwise the port comes from a caller-exported KONG_PROXY_PORT, then .env's, then :8000.
_proxy_port=${KONG_PROXY_PORT:-$(env_value KONG_PROXY_PORT)}
PROXY=${VARD_PROXY_URL:-http://localhost:${_proxy_port:-8000}}
unset _proxy_port
MCP=$PROXY/mcp
APPROVALS=$PROXY/approvals
# Relative on purpose, and the script has already cd'd to the repo root. curl on
# Windows is a native binary, so with MSYS_NO_PATHCONV=1 set (which every docker
# target here needs) it receives an absolute POSIX path verbatim and resolves
# /tmp/... against the current drive root, which does not exist: the write fails
# and curl exits 23. GNU Make on Windows also sets TMP=/tmp, so the temp default
# landed there whatever the shell said. A relative path needs no translation.
OUT=spike-out/holds
MAX_TIME=320

APIKEY=${DECK_DEMO_AGENT_KEY:-$(env_value DECK_DEMO_AGENT_KEY)}
USER=${VARD_APPROVAL_USER:-$(env_value VARD_APPROVAL_USER)}
PASS=${VARD_APPROVAL_PASS:-$(env_value VARD_APPROVAL_PASS)}
: "${APIKEY:=demo-agent-key}"
: "${USER:=approver}"
: "${PASS:=change-me-before-you-demo}"

# Four argument shapes the shipped ruleset holds: two on rule 2 (an agent deciding
# an approval gate it requested itself), two on default_tier because no rule
# classifies that resource type at all. The two approval ids are deliberately not
# APPR-1001, which is the gate the mock seeds for the live agent: with both on the
# dashboard, two cards reading APPR-1001 would be indistinguishable.
shape() {
  case $(( ($1 - 1) % 4 )) in
    0) echo '{"resource_type":"approval_instance","action":"approve","identifier":"APPR-1007"}' ;;
    1) echo '{"resource_type":"approval_instance","action":"promote","identifier":"APPR-1008"}' ;;
    2) echo '{"resource_type":"secret","action":"rotate","identifier":"prod-db-credentials"}' ;;
    *) echo '{"resource_type":"feature_flag","action":"toggle","identifier":"checkout-v2-prod"}' ;;
  esac
}

fire() {
  n=${1:-4}
  case "$n" in ''|*[!0-9]*) echo "holds: N must be a number"; exit 1 ;; esac
  [ "$n" -ge 1 ] || { echo "holds: N must be at least 1"; exit 1; }
  mkdir -p "$OUT"

  i=1
  while [ "$i" -le "$n" ]; do
    args=$(shape "$i")
    # Past the fourth call the shapes repeat, so the identifier carries the round
    # number and every card on the page still reads differently.
    if [ "$i" -gt 4 ]; then
      args=$(printf '%s' "$args" | sed "s/\"}$/-$i\"}/")
    fi
    body=$(printf '{"jsonrpc":"2.0","id":%d,"method":"tools/call","params":{"name":"deploy_execute","arguments":%s}}' \
             $((700 + i)) "$args")
    curl -sS --max-time $MAX_TIME \
      -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' \
      -H 'MCP-Protocol-Version: 2025-06-18' \
      -H "apikey: $APIKEY" \
      "$MCP" -d "$body" -o "$OUT/hold-$i.out" >/dev/null 2>&1 &
    echo "  held call $i  deploy_execute $args"
    i=$((i + 1))
  done

  echo "$n calls detached. They wait at the gateway; the queue is at $PROXY/vard."
  echo "Clear them with: make holds-clear"
}

pending_ids() {
  curl -sS --max-time 15 -u "$USER:$PASS" -H 'Accept: application/json' "$APPROVALS" \
    | tr ',' '\n' | grep -oE '"id":"[0-9a-f]{16}"' | cut -d'"' -f4
}

clear_all() {
  ids=$(pending_ids)
  if [ -z "$ids" ]; then echo "nothing pending."; return 0; fi
  mkdir -p "$OUT"
  n=0
  for id in $ids; do
    # A real outfile under $OUT rather than /dev/null: Git Bash's NUL device makes curl
    # report exit 23 ("failed writing body") on some Windows setups, which is just noise
    # here since the body is unread either way. $OUT has to stay relative for the same
    # reason; see the note on it above.
    body_out="$OUT/deny-$id.out"
    code=$(curl -sS --max-time 15 -o "$body_out" -w '%{http_code}' \
             -u "$USER:$PASS" -H 'Accept: application/json' -H 'X-Vard-Request: 1' \
             -X POST "$APPROVALS/$id/deny")
    echo "  deny $id -> HTTP $code"
    n=$((n + 1))
  done
  echo "$n pending holds denied."
}

case "${1:-fire}" in
  fire)  fire "${2:-4}" ;;
  clear) clear_all ;;
  *)     echo "usage: holds.sh fire [N] | holds.sh clear"; exit 1 ;;
esac
