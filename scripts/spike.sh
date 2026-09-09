#!/usr/bin/env bash
# Vard feasibility spike, S0 to S8.

#   bash scripts/spike.sh              # everything
#   bash scripts/spike.sh S2 S4        # just those steps
#   PROFILE=free bash scripts/spike.sh # no licence, no Konnect, no Enterprise plugins

# PROFILE selects the compose profile and the gateway service: konnect (default) is the hybrid
# data plane licensed by the control plane, local is DB-less with KONG_LICENSE_DATA, free is
# DB-less with neither. Free mode proves everything that is ours and explicitly cannot prove the
# one thing that is Kong's, ai-mcp-proxy passthrough, so those assertions SKIP rather than fail.

# The gate is S2 plus S4. Everything before them is setup and everything after is upside.
# Windows: run from Git Bash. Needs docker, curl and, for the strict assertions, jq.
# =================================================================================================
set -u -o pipefail

# This script execs `docker compose` directly (S0, S3, S4), a native Windows binary. Git Bash's
# MSYS runtime rewrites any environment value that looks like a POSIX absolute path when it
# spawns one, so an unset KONG_CLUSTER_CERT falling back to docker-compose.yml's own
# `/etc/kong/certs/tls.crt` default arrives at the container as
# `C:/Program Files/Git/etc/kong/certs/tls.crt`, and cluster_cert fails to load, kong never goes
# healthy, and S0 through S8 cascade-fail. Set here so it holds whether this runs as
# `bash scripts/spike.sh`, `make spike`, or `make spike-free`.
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/.." || exit 1

# --- config --------------------------------------------------------------------------------------
# Precedence: a variable already exported into this shell (COMPOSE_PROJECT_NAME=vard-w2b
# bash scripts/spike.sh, say) wins; .env fills in only what the caller left unset. Plain
# `set -a; . ./.env` would go the other way and clobber a caller's export, which breaks a
# second stack run on alternate ports right next to the owner's.
if [ -f .env ]; then
  while IFS='=' read -r _env_key _env_val || [ -n "$_env_key" ]; do
    case "$_env_key" in ''|'#'*) continue ;; esac
    _env_key="${_env_key#export }"
    _env_key="$(printf '%s' "$_env_key" | tr -d '[:space:]')"
    case "$_env_key" in [A-Za-z_]*[A-Za-z0-9_]) : ;; *) continue ;; esac
    eval "_env_already=\${${_env_key}+x}"
    if [ -z "$_env_already" ]; then
      _env_val="${_env_val%\"}"; _env_val="${_env_val#\"}"
      _env_val="${_env_val%\'}"; _env_val="${_env_val#\'}"
      export "$_env_key=$_env_val"
    fi
  done < .env
  unset _env_key _env_val _env_already
fi

PROFILE="${PROFILE:-konnect}"
case "$PROFILE" in
  local) KONG_SVC="kong-local" ;;
  free)  KONG_SVC="kong-free"  ;;
  *)     KONG_SVC="kong"       ;;
esac
# Free mode has no Enterprise plugins, so anything that tests ai-mcp-proxy is not applicable.
FREE=0; [ "$PROFILE" = "free" ] && FREE=1
# Both DB-less profiles expose a (read-only) Admin API; a data_plane node does not.
HAS_ADMIN=0; { [ "$PROFILE" = "local" ] || [ "$PROFILE" = "free" ]; } && HAS_ADMIN=1
MAKE="${MAKE:-make}"

PROXY="${PROXY:-http://localhost:${KONG_PROXY_PORT:-8000}}"
ADMIN="${ADMIN:-http://localhost:${KONG_ADMIN_PORT:-8001}}"
MOCK="${MOCK:-http://localhost:${MOCK_MCP_PORT:-8080}}"
APIKEY="${DECK_DEMO_AGENT_KEY:-demo-agent-key}"
APPROVER="${VARD_APPROVAL_USER:-approver}:${VARD_APPROVAL_PASS:-change-me-before-you-demo}"
PROTO="${MCP_PROTOCOL_VERSION:-2025-06-18}"
OUT="${OUT:-spike-out}"
mkdir -p "$OUT"

MCP_HDRS=(-H 'Content-Type: application/json'
          -H 'Accept: application/json, text/event-stream'
          -H "MCP-Protocol-Version: $PROTO")

# --- reporting -----------------------------------------------------------------------------------
if [ -t 1 ]; then G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; B=$'\033[1m'; N=$'\033[0m'
else G=; R=; Y=; B=; N=; fi

PASSED=0; FAILED=0; SKIPPED=0; GATE_FAIL=0
pass() { PASSED=$((PASSED+1)); echo "${G}  PASS${N}  $*"; }
fail() { FAILED=$((FAILED+1)); echo "${R}  FAIL${N}  $*"; }
skip() { SKIPPED=$((SKIPPED+1)); echo "${Y}  SKIP${N}  $*"; }
gate() { GATE_FAIL=1; fail "$@"; }
step() { echo; echo "${B}=== $* ${N}"; }
note() { echo "        $*"; }

have() { command -v "$1" >/dev/null 2>&1; }
HAVE_JQ=0; have jq && HAVE_JQ=1

# Extract a JSON string field without jq if we must (good enough for our fixed shapes).
jget() { # jget <file> <jq-filter> <grep-fallback-key>
  if [ "$HAVE_JQ" = 1 ]; then jq -r "$2" <"$1" 2>/dev/null
  else grep -o "\"$3\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" <"$1" | head -1 | sed 's/.*:[[:space:]]*"//;s/"$//'
  fi
}

SEL=("$@")
sel() { if [ ${#SEL[@]} -eq 0 ]; then return 0; fi; for s in "${SEL[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }
# named() is true only when the step was asked for BY NAME on the command line, which is how a
# step that free mode skips by default can still be forced: `PROFILE=free bash scripts/spike.sh S6`.
named() { for s in "${SEL[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

# Nothing in $OUT may survive into this run. Several steps write with curl's failure
# suppressed and then grep the artefact, so a curl that never connected would read LAST
# run's file and pass. Clear what this run is about to write, and only that: `bash
# scripts/spike.sh S4` must not delete the evidence S5 left behind.
if [ ${#SEL[@]} -eq 0 ]; then
  rm -f "$OUT"/*
else
  for s in "${SEL[@]}"; do
    rm -f "$OUT"/"$(printf '%s' "$s" | tr 'A-Z' 'a-z')"*
  done
fi

# The mock logs exactly one `tool <name>` line per tools/call it executes (server.ts). This
# counter is what makes the two short-circuit gates below falsifiable: a call that reached the
# upstream moves it, a call Kong answered itself does not. grep -c exits 1 on no match, which
# is not an error here, hence the `|| true`.
mock_tool_calls() {
  docker compose logs --no-color mock-mcp 2>/dev/null | grep -cE 'tool [a-z_]+' || true
}

# A gate failure in free mode is not a gate failure: the gate is about ai-mcp-proxy, which is
# not in the path at all. Report it as an ordinary failure so the run still goes red.
gate_or_fail() { if [ "$FREE" = 1 ]; then fail "$@"; else gate "$@"; fi; }

# --- approval store ------------------------------------------------------------------------------
# An approval id is 16 lowercase hex characters, never a UUID. GET /approvals lists pending holds,
# HTML by default and a JSON array under `Accept: application/json`, 200 with an empty list when
# nothing is pending. POST /approvals/<id>/approve or /deny decides. Everything is behind stock
# basic-auth, so every call here carries -u "$APPROVER".
HEX16='\b[0-9a-f]{16}\b'

# Echo the id of the first pending hold, or nothing. Artefacts land at <prefix>.json/.html.
pending_id() {
  local prefix="${1:-$OUT/approvals}" id=""
  # curl does not always create -o targets on a connection failure; make the reads safe.
  : >"$prefix.json"; : >"$prefix.html"
  curl -sS --max-time 5 -u "$APPROVER" -H 'Accept: application/json' \
       "$PROXY/approvals" -o "$prefix.json" >/dev/null 2>&1
  if [ "$HAVE_JQ" = 1 ]; then
    id=$(jq -r '[.. | objects | .id?] | map(select(type == "string" and test("^[0-9a-f]{16}$"))) | first // empty' \
           <"$prefix.json" 2>/dev/null)
  fi
  # jq-less (and shape-drift) fallback: an "id": "<16 hex>" pair anywhere in the JSON.
  if [ -z "$id" ]; then
    id=$(grep -oE "\"id\"[[:space:]]*:[[:space:]]*\"$HEX16\"" "$prefix.json" 2>/dev/null \
           | head -1 | grep -oE "$HEX16" | head -1)
  fi
  # Last resort: the HTML listing. Any bare 16-hex token on that page is an approval id.
  if [ -z "$id" ]; then
    curl -sS --max-time 5 -u "$APPROVER" "$PROXY/approvals" -o "$prefix.html" >/dev/null 2>&1
    id=$(grep -oE "$HEX16" "$prefix.html" 2>/dev/null | head -1)
  fi
  printf '%s' "$id"
}

# Poll for a pending hold for up to $2 seconds.
await_pending_id() { # await_pending_id <prefix> <seconds>
  local prefix="$1" secs="${2:-20}" id="" i
  for i in $(seq 1 "$secs"); do
    sleep 1
    id=$(pending_id "$prefix")
    [ -n "$id" ] && break
  done
  printf '%s' "$id"
}

# POST /approvals/<id>/approve, form body `note=<note>`. Echoes the HTTP status.
# The plugin's CSRF gate accepts the JSON path (Accept: application/json plus a custom
# X-Vard-Request header, which forces a CORS preflight) or a single-use per-approval token;
# a plain form POST with neither now gets 403, so both headers are mandatory here.
approve_id() { # approve_id <id> <note> <body-outfile>
  curl -s -o "$3" -w '%{http_code}' --max-time 5 -u "$APPROVER" \
       -H 'Accept: application/json' -H 'X-Vard-Request: 1' \
       -X POST "$PROXY/approvals/$1/approve" -d "note=$2" 2>/dev/null
}

cleanup() { jobs -p 2>/dev/null | xargs -r kill 2>/dev/null; }
trap cleanup EXIT

echo "${B}Vard day-1 spike${N}  profile=$PROFILE  proxy=$PROXY  upstream=$MOCK  proto=$PROTO"

# =================================================================================================
# S0, the stack is up and healthy
# =================================================================================================
if sel S0; then
step "S0  compose up + health"

docker compose --profile "$PROFILE" up -d --remove-orphans >"$OUT/s0-up.log" 2>&1 \
  && pass "docker compose --profile $PROFILE up" \
  || { fail "docker compose up (see $OUT/s0-up.log)"; }

# Kong: wait for `kong health` to go green.
ok=0
for i in $(seq 1 30); do
  if docker compose exec -T "$KONG_SVC" kong health >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
[ "$ok" = 1 ] && pass "kong health ($KONG_SVC)" || fail "kong never became healthy, docker compose logs $KONG_SVC"

# Proxy listener answers at all (404 from Kong is a fine answer here).
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$PROXY/" 2>/dev/null)
[ -n "$code" ] && [ "$code" != "000" ] \
  && pass "proxy listening on $PROXY (HTTP $code)" \
  || fail "nothing answering on $PROXY"

# Mock MCP health.
curl -sf --max-time 5 "$MOCK/health" >/dev/null 2>&1 \
  && pass "mock-mcp healthy on $MOCK/health" \
  || fail "mock-mcp not healthy, docker compose logs mock-mcp"

if [ "$HAS_ADMIN" = 1 ]; then
  curl -sf --max-time 5 "$ADMIN/status" >/dev/null 2>&1 \
    && pass "admin api on $ADMIN" \
    || fail "admin api not answering on $ADMIN"
else
  note "konnect profile: a data_plane node has no Admin API. That is expected."
fi
[ "$FREE" = 1 ] && note "free mode: declarative/kong-free.yaml, no licence, no Enterprise entities."
fi

# =================================================================================================
# S1, the upstream MCP server works, directly, with no gateway in the way
# =================================================================================================
if sel S1; then
step "S1  mock MCP: initialize + tools/list, direct"

curl -sS --max-time 10 "${MCP_HDRS[@]}" "$MOCK/mcp" -o "$OUT/s1-init.json" -d @- <<JSON >/dev/null 2>&1
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{
  "protocolVersion":"$PROTO",
  "capabilities":{},
  "clientInfo":{"name":"vard-spike","version":"0.1.0"}}}
JSON
grep -q '"protocolVersion"' "$OUT/s1-init.json" 2>/dev/null \
  && pass "initialize -> $(jget "$OUT/s1-init.json" '.result.protocolVersion' protocolVersion)" \
  || fail "initialize failed, $(head -c 200 "$OUT/s1-init.json" 2>/dev/null)"

curl -sS --max-time 10 "${MCP_HDRS[@]}" "$MOCK/mcp" -o "$OUT/s1-tools.json" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' >/dev/null 2>&1
if grep -q 'deploy_execute' "$OUT/s1-tools.json" 2>/dev/null; then
  pass "tools/list exposes deploy_execute"
  grep -q 'deploy_delete' "$OUT/s1-tools.json" \
    && pass "tools/list exposes deploy_delete" \
    || fail "deploy_delete missing from tools/list"
else
  fail "tools/list did not return the demo tools, $(head -c 200 "$OUT/s1-tools.json" 2>/dev/null)"
fi
fi

# =================================================================================================
# S2, *** GATE *** the same calls, through Kong, through ai-mcp-proxy passthrough-listener
# =================================================================================================
if sel S2; then
if [ "$FREE" = 1 ]; then
  step "S2  through Kong /mcp with apikey   (plain service, no ai-mcp-proxy)"
  note "free mode: the MCP route is an ordinary Kong service pointed straight at the mock."
  note "This proves routing, key-auth and the body path. It does NOT prove ai-mcp-proxy."
else
  step "S2  through Kong /mcp with apikey   *** GATE ***"
fi

code=$(curl -s -o "$OUT/s2-noauth.json" -w '%{http_code}' --max-time 10 "${MCP_HDRS[@]}" \
       "$PROXY/mcp" -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
[ "$code" = "401" ] \
  && pass "key-auth rejects an unauthenticated call (401)" \
  || fail "expected 401 without apikey, got $code, is key-auth on mcp-route?"

curl -sS --max-time 15 "${MCP_HDRS[@]}" -H "apikey: $APIKEY" "$PROXY/mcp" \
  -o "$OUT/s2-tools.json" -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' >/dev/null 2>&1
if grep -q '"tools"' "$OUT/s2-tools.json" 2>/dev/null; then
  pass "tools/list proxied through Kong"
else
  gate_or_fail "tools/list through Kong failed: $(head -c 300 "$OUT/s2-tools.json" 2>/dev/null)"
  if [ "$FREE" = 1 ]; then
    note "free mode: this is a plain proxy. Check the route path and the service URL"
    note "(http://mock-mcp:8080/mcp from inside the network) in declarative/kong-free.yaml."
  else
    note "FALLBACK: ai-mcp-proxy passthrough-listener is the risk here (R2)."
    note "Swap to 'deck file openapi2mcp' + conversion-listener before writing more Lua."
  fi
fi

curl -sS --max-time 20 "${MCP_HDRS[@]}" -H "apikey: $APIKEY" "$PROXY/mcp" \
  -o "$OUT/s2-call.json" -d @- <<'JSON' >/dev/null 2>&1
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{
  "name":"deploy_execute",
  "arguments":{"resource_type":"pipeline","action":"run","environment":"dev","identifier":"dev-checkout"}}}
JSON
if grep -q '"result"' "$OUT/s2-call.json" 2>/dev/null && ! grep -q '"error"' "$OUT/s2-call.json"; then
  pass "tools/call reaches the upstream and returns a result"
else
  gate_or_fail "tools/call through Kong failed: $(head -c 300 "$OUT/s2-call.json" 2>/dev/null)"
fi

# The gate proper is ai-mcp-proxy in passthrough-listener mode fronting an existing
# Streamable-HTTP MCP server (risk R2). Free mode cannot test it, so say so out loud rather
# than let an all-green free run imply the gate passed.
if [ "$FREE" = 1 ]; then
  skip "ai-mcp-proxy passthrough-listener NOT exercised: free mode has no Enterprise plugins"
  note "S2 is a gate only on the konnect profile (or local + KONG_LICENSE_DATA). Until a DP is"
  note "attached, the R2 fallback ('deck file openapi2mcp' + conversion-listener) stays open."
else
  note "gate satisfied by the two assertions above, with ai-mcp-proxy in the path."
fi
fi

# =================================================================================================
# S3, the custom plugin is actually loaded by the gateway
# =================================================================================================
if sel S3; then
step "S3  vard is loaded"

if curl -sf --max-time 5 "$ADMIN/" -o "$OUT/s3-admin.json" 2>/dev/null; then
  # Not a grep for `vard` over the whole document: KONG_PLUGINS, the shm name and the package
  # path all carry that string whether or not the plugin loaded, so the old check could not go
  # red. Ask instead for the one key only a plugin the gateway really loaded puts there.
  if [ "$HAVE_JQ" = 1 ]; then
    avail=$(jq -r 'if (.plugins.available_on_server | type) == "object"
                   then (.plugins.available_on_server | has("vard"))
                   else ((.plugins.available_on_server // []) | index("vard")) != null end' \
                 "$OUT/s3-admin.json" 2>/dev/null)
  elif tr -d ' \n' <"$OUT/s3-admin.json" \
       | sed -n 's/.*"available_on_server":[[{]\([^]}]*\)[]}].*/\1/p' \
       | grep -q '"vard"'; then
    avail=true
  else
    avail=false
  fi
  [ "$avail" = true ] \
    && pass "admin api lists vard in plugins.available_on_server" \
    || fail "vard NOT in plugins.available_on_server, check KONG_PLUGINS and KONG_LUA_PACKAGE_PATH"
else
  # data_plane role: no Admin API. Fall back to the boot log.
  docker compose logs --no-color "$KONG_SVC" 2>/dev/null >"$OUT/s3-kong.log"
  if grep -qi 'vard' "$OUT/s3-kong.log"; then
    pass "vard referenced in the gateway log"
  else
    fail "no trace of vard in the gateway log"
  fi
  grep -qiE "error.*vard|vard.*(not found|no such file)" "$OUT/s3-kong.log" \
    && fail "gateway logged a load error for vard (see $OUT/s3-kong.log)" \
    || pass "no plugin load errors in the log"
fi

# The mount itself: the two files must exist at the path KONG_LUA_PACKAGE_PATH implies.
if docker compose exec -T "$KONG_SVC" \
     sh -c 'ls /opt/vard/kong/plugins/vard/handler.lua /opt/vard/kong/plugins/vard/schema.lua' \
     >/dev/null 2>&1; then
  pass "handler.lua + schema.lua visible at /opt/vard/kong/plugins/vard/"
else
  fail "plugin files not mounted where KONG_LUA_PACKAGE_PATH expects them"
  note "layout must be <mount>/kong/plugins/vard/{handler,schema}.lua"
fi

# The shared dict must exist or every hold silently no-ops.
if docker compose exec -T "$KONG_SVC" \
     sh -c 'grep -q "lua_shared_dict vard" /usr/local/kong/nginx-kong.conf' >/dev/null 2>&1; then
  pass "lua_shared_dict vard injected into nginx-kong.conf"
else
  fail "shared dict 'vard' missing, KONG_NGINX_HTTP_LUA_SHARED_DICT did not take"
fi

# 8k default client_body_buffer_size is the silent killer (R4).
if docker compose exec -T "$KONG_SVC" \
     sh -c 'grep -qE "client_body_buffer_size[[:space:]]+1m" /usr/local/kong/nginx-kong.conf' >/dev/null 2>&1; then
  pass "client_body_buffer_size = 1m (default 8k would silently break body reads)"
else
  fail "client_body_buffer_size is not 1m, set KONG_NGINX_HTTP_CLIENT_BODY_BUFFER_SIZE=1m"
fi
fi

# =================================================================================================
# S4, *** GATE *** the two load-bearing PDK assertions
#   (a) kong.response.exit short-circuits ai-mcp-proxy AND survives its header/body filters
#   (b) kong.service.request.set_raw_body is visible to ai-mcp-proxy later in the same phase
# =================================================================================================
if sel S4; then
step "S4  deny short-circuit (byte-exact) + body rewrite   *** GATE ***"

note "requires config.mode = enforce on vard. In observe mode nothing blocks."
if [ "$FREE" = 1 ]; then
  note "free mode: every assertion below runs. The byte-exact ones prove OUR bytes; with no"
  note "ai-mcp-proxy in the path they do not yet prove its restraint (R1). Re-run on konnect."
fi

# The count of tools/call the mock has EXECUTED, before the deny probe. The log itself is
# kept as the artefact; the number is what the gate asserts on.
docker compose logs --no-color mock-mcp >"$OUT/s4-mock-before.log" 2>/dev/null
mock_before=$(mock_tool_calls)

curl -sS --max-time 15 -D "$OUT/s4-deny.hdr" -o "$OUT/s4-deny.json" \
  "${MCP_HDRS[@]}" -H "apikey: $APIKEY" "$PROXY/mcp" -d @- <<'JSON' >/dev/null 2>&1
{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{
  "name":"deploy_delete",
  "arguments":{"resource_type":"environment","identifier":"prod-us-east"}}}
JSON

st=$(head -1 "$OUT/s4-deny.hdr" 2>/dev/null | tr -d '\r')
ct=$(grep -i '^content-type:' "$OUT/s4-deny.hdr" 2>/dev/null | tr -d '\r' | head -1)

# (1) MCP-correct denial: HTTP 200, JSON-RPC result, isError:true. NOT a 403, NOT a JSON-RPC error
#     object, otherwise the model cannot see the refusal and self-correct.
echo "$st" | grep -q ' 200' \
  && pass "HTTP 200 (not 403), the agent can read the refusal" \
  || fail "expected HTTP 200, got: $st"

echo "$ct" | grep -qi 'application/json' \
  && pass "Content-Type application/json" \
  || fail "unexpected Content-Type: ${ct:-<none>}"

grep -q '"isError"[[:space:]]*:[[:space:]]*true' "$OUT/s4-deny.json" 2>/dev/null \
  && pass "result.isError = true" \
  || fail "no isError:true in the denial, $(head -c 300 "$OUT/s4-deny.json" 2>/dev/null)"

grep -q '"error"' "$OUT/s4-deny.json" 2>/dev/null \
  && fail "denial came back as a JSON-RPC error object, the model will not self-correct" \
  || pass "denial is a result, not a JSON-RPC error"

# (2) BYTE-EXACT: R1 says ai-mcp-proxy's header_filter/body_filter still run over a
#     kong.response.exit response. Assert nothing re-framed or appended to our bytes.
if [ "$HAVE_JQ" = 1 ]; then
  if jq -e . "$OUT/s4-deny.json" >/dev/null 2>&1; then
    keys=$(jq -r '. | keys | join(",")' "$OUT/s4-deny.json")
    [ "$keys" = "id,jsonrpc,result" ] \
      && pass "body is exactly one JSON-RPC object (top-level keys: $keys)" \
      || gate "body has unexpected top-level keys: $keys, something rewrote our response"
    rkeys=$(jq -r '.result | keys | join(",")' "$OUT/s4-deny.json")
    note "result keys: $rkeys"
  else
    gate "denial body is not parseable JSON, something re-framed our response"
  fi
else
  head -c 1 "$OUT/s4-deny.json" | grep -q '{' \
    && pass "body starts with '{' (install jq for the strict byte-exact assertion)" \
    || gate "body does not start with '{', something re-framed our response (R1)"
fi
grep -qi 'event: message' "$OUT/s4-deny.json" 2>/dev/null \
  && gate "denial was SSE-framed by a later plugin, R1 fired. Fallback: serve deny from a route with no ai-mcp-proxy." \
  || pass "no SSE framing added by ai-mcp-proxy's body_filter"

# (3) The upstream must never have been called. The mock writes one `tool <name>` line per
#     tools/call it executes, so this is a count that a failed short-circuit moves.
docker compose logs --no-color mock-mcp >"$OUT/s4-mock-after.log" 2>/dev/null
mock_after=$(mock_tool_calls)
if [ "$mock_after" = "$mock_before" ]; then
  pass "upstream executed no tool ($mock_before before, $mock_after after), the call never left Kong"
elif diff "$OUT/s4-mock-before.log" "$OUT/s4-mock-after.log" | grep -qi 'deploy_delete'; then
  gate "upstream RECEIVED deploy_delete ($mock_before -> $mock_after), the short-circuit did not happen"
else
  gate "the upstream executed a tool during the deny probe ($mock_before -> $mock_after); see $OUT/s4-mock-after.log"
fi

# ---- S4b: body rewrite visible to ai-mcp-proxy -------------------------------------------------
# The shipped schema has no argument-rewrite field, so this probe is expected to SKIP. It stays
# because set_raw_body is the mechanism a future allow-but-clamp tier would use, and keeping the
# assertion wired up costs nothing.
curl -sS --max-time 15 -o "$OUT/s4-clamp.json" \
  "${MCP_HDRS[@]}" -H "apikey: $APIKEY" "$PROXY/mcp" -d @- <<'JSON' >/dev/null 2>&1
{"jsonrpc":"2.0","id":43,"method":"tools/call","params":{
  "name":"deploy_execute",
  "arguments":{"resource_type":"pipeline","action":"run","environment":"dev","identifier":"dev-checkout","dry_run":false}}}
JSON
# The counterfactual for the assertion above: this call IS meant to reach the upstream, and
# the same counter has to move by exactly one. Without it, "the count did not move" would
# also be satisfied by a mock that never logs and by a mock that is not running at all.
mock_allow=$(mock_tool_calls)
if [ "$mock_allow" = "$((mock_after + 1))" ]; then
  pass "an allowed call DID reach the upstream ($mock_after -> $mock_allow, exactly one tool)"
else
  fail "an allowed call moved the upstream tool count $mock_after -> $mock_allow, expected exactly one"
  note "the deny assertion above is only meaningful if this one holds: see $OUT/s4-mock-after.log"
fi

if grep -q '"dry_run"[[:space:]]*:[[:space:]]*true' "$OUT/s4-clamp.json" 2>/dev/null; then
  pass "body rewrite reached the upstream (dry_run clamped false -> true)"
elif grep -q '"result"' "$OUT/s4-clamp.json" 2>/dev/null; then
  skip "no argument-rewrite tier in the shipped schema, so the set_raw_body path is unproven here"
  note "a future allow-but-clamp tier is what would make this assertion bite"
else
  fail "clamp probe did not return a result, $(head -c 200 "$OUT/s4-clamp.json" 2>/dev/null)"
fi

# ---- S4c: the body is the sole authority -------------------------------------------------------
# `Mcp-Method` is a hint, never an authority. When it disagrees with the
# JSON-RPC `method` in the body the call is denied with reason METHOD_HEADER_MISMATCH, and the
# gateway NEVER skips evaluation because a header said this was not a tools/call. A header the
# agent controls must not be able to talk the gate out of looking at the arguments.
docker compose logs --no-color mock-mcp >"$OUT/s4c-mock-before.log" 2>/dev/null
mock_before_s4c=$(mock_tool_calls)

curl -sS --max-time 15 -D "$OUT/s4c.hdr" -o "$OUT/s4c-mismatch.json" \
  "${MCP_HDRS[@]}" -H "apikey: $APIKEY" -H 'Mcp-Method: tools/list' \
  "$PROXY/mcp" -d @- <<'JSON' >/dev/null 2>&1
{"jsonrpc":"2.0","id":44,"method":"tools/call","params":{
  "name":"deploy_delete",
  "arguments":{"resource_type":"environment","identifier":"mismatch-probe-s4c"}}}
JSON

grep -q '"isError"[[:space:]]*:[[:space:]]*true' "$OUT/s4c-mismatch.json" 2>/dev/null \
  && pass "Mcp-Method/body mismatch came back as an isError result" \
  || fail "no isError for Mcp-Method: tools/list over a tools/call body, the header won: $(head -c 300 "$OUT/s4c-mismatch.json" 2>/dev/null)"

grep -q 'METHOD_HEADER_MISMATCH' "$OUT/s4c-mismatch.json" 2>/dev/null \
  && pass "reason METHOD_HEADER_MISMATCH is in the body" \
  || fail "isError did not carry METHOD_HEADER_MISMATCH: $(head -c 300 "$OUT/s4c-mismatch.json" 2>/dev/null)"

docker compose logs --no-color mock-mcp >"$OUT/s4c-mock-after.log" 2>/dev/null
mock_after_s4c=$(mock_tool_calls)
if [ "$mock_after_s4c" != "$mock_before_s4c" ]; then
  fail "upstream executed a tool during the mismatch probe ($mock_before_s4c -> $mock_after_s4c): evaluation was skipped on the header"
else
  pass "upstream executed no tool for the mismatched call ($mock_before_s4c before and after)"
fi
fi

# =================================================================================================
# S5, hold (block transport) + approve over HTTP
# =================================================================================================
if sel S5; then
step "S5  hold via block transport, released by a human"

note "requires config.mode = enforce and config.hold.transport = block"
[ "$FREE" = 1 ] && note "free mode runs S5 in full: the hold, the approval page and the release are all ours."

t0=$(date +%s)
( curl -sS --max-time 90 "${MCP_HDRS[@]}" -H "apikey: $APIKEY" "$PROXY/mcp" \
    -o "$OUT/s5-held.json" -w '%{time_total}' -d @- >"$OUT/s5-timing.txt" 2>&1 <<'JSON'
{"jsonrpc":"2.0","id":50,"method":"tools/call","params":{
  "name":"deploy_execute",
  "arguments":{"resource_type":"approval_instance","action":"approve","identifier":"prod-payments-gate"}}}
JSON
) &
HELD_PID=$!

# Give the plugin a moment to register the hold, then read the pending id off the index.
# `GET /approvals` with `Accept: application/json` is the contract; ids are 16 lowercase hex
# chars, never UUIDs. pending_id() falls back to grepping the HTML listing.
APPROVAL_ID=$(await_pending_id "$OUT/s5-list" 20)

if [ -z "$APPROVAL_ID" ]; then
  fail "no pending approval appeared at $PROXY/approvals within 20s"
  note "check the basic-auth creds, config.role=approval_ui on the /approvals route, and that"
  note "KONG_NGINX_HTTP_LUA_SHARED_DICT gave both routes the same shm_name (default vard)."
  note "listing artefacts: $OUT/s5-list.json (JSON) and $OUT/s5-list.html (HTML fallback)"
  kill "$HELD_PID" 2>/dev/null
else
  pass "hold registered, approval id $APPROVAL_ID"
  printf %s "$APPROVAL_ID" | grep -qE "^$HEX16$" \
    && pass "approval id is 16 lowercase hex chars (not a UUID)" \
    || fail "approval id $APPROVAL_ID does not match the 16-hex contract"

  code=$(curl -s -o "$OUT/s5-detail.html" -w '%{http_code}' --max-time 5 \
         -u "$APPROVER" "$PROXY/approvals/$APPROVAL_ID")
  [ "$code" = "200" ] && pass "approval page renders (HTTP 200)" || fail "approval page returned $code"
  grep -q 'approval_instance' "$OUT/s5-detail.html" 2>/dev/null \
    && pass "approval page shows the decoded arguments (approval_instance)" \
    || fail "approval page does not show the arguments, that is the whole point of the page"

  # Unauthenticated approval must be impossible.
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
         -X POST "$PROXY/approvals/$APPROVAL_ID/approve" -d 'note=spike')
  [ "$code" = "401" ] \
    && pass "approval endpoint rejects unauthenticated POST (401)" \
    || fail "unauthenticated POST returned $code, basic-auth is not protecting /approvals"

  code=$(approve_id "$APPROVAL_ID" spike "$OUT/s5-approve.html")
  [ "$code" = "200" ] \
    && pass "POST /approvals/$APPROVAL_ID/approve accepted (200)" \
    || fail "approve POST returned $code: $(head -c 200 "$OUT/s5-approve.html" 2>/dev/null)"

  wait "$HELD_PID" 2>/dev/null
  t1=$(date +%s); elapsed=$((t1 - t0))

  if grep -q '"result"' "$OUT/s5-held.json" 2>/dev/null; then
    pass "held call completed after ${elapsed}s and returned the upstream result"
  else
    fail "held call did not return a result, $(head -c 300 "$OUT/s5-held.json" 2>/dev/null)"
  fi
  # Release latency is what makes a release look instant: shm poll interval, ~1s.
  [ "$elapsed" -lt 60 ] \
    && pass "total hold ${elapsed}s (block transport is capped ~50s by client first-byte timers)" \
    || fail "hold ran ${elapsed}s, block transport will hit a client timeout"
fi
fi

# =================================================================================================
# S6, hold (SSE transport): early first byte, progress notifications, result on the same stream
# =================================================================================================
if sel S6; then
if ! named S6; then
step "S6  hold via SSE, streaming"
skip "SSE is optional: the demo transport is block (S5). Run S6 by name after setting hold.transport = sse"
note "force it here with:  PROFILE=$PROFILE bash scripts/spike.sh S6"
note "it needs hold.transport = sse and response_buffering: false on the mcp route"
else
step "S6  hold via SSE, streaming"

note "requires config.hold.transport = sse and route response_buffering: false"

: >"$OUT/s6-stream.txt"
( curl -sS -N --max-time 120 -D "$OUT/s6.hdr" "${MCP_HDRS[@]}" -H "apikey: $APIKEY" \
    "$PROXY/mcp" -d @- >"$OUT/s6-stream.txt" 2>&1 <<'JSON'
{"jsonrpc":"2.0","id":60,"method":"tools/call","params":{
  "name":"deploy_execute",
  "arguments":{"resource_type":"approval_instance","action":"approve","identifier":"prod-payments-gate"}}}
JSON
) &
SSE_PID=$!

# (1) First byte must arrive fast, under the 60s first-byte timers every MCP client ships with.
firstbyte=0
for i in $(seq 1 40); do
  sleep 0.25
  [ -s "$OUT/s6-stream.txt" ] && { firstbyte=$i; break; }
done
if [ "$firstbyte" -gt 0 ]; then
  ms=$((firstbyte * 250))
  [ "$ms" -le 2000 ] \
    && pass "first byte in <=${ms}ms (clients allow 60s; we need milliseconds)" \
    || fail "first byte took ~${ms}ms, check route response_buffering: false"
else
  fail "no bytes within 10s, SSE hold did not start. Buffering (R6) or transport != sse."
fi

ct=$(grep -i '^content-type:' "$OUT/s6.hdr" 2>/dev/null | tr -d '\r' | head -1)
echo "$ct" | grep -qi 'text/event-stream' \
  && pass "Content-Type: text/event-stream" \
  || fail "expected text/event-stream, got: ${ct:-<none>}"
grep -qi '^x-accel-buffering:[[:space:]]*no' "$OUT/s6.hdr" 2>/dev/null \
  && pass "X-Accel-Buffering: no" \
  || skip "X-Accel-Buffering: no not set (route response_buffering:false may be carrying it)"

APPROVAL_ID=$(grep -i '^mcp-approval-id:' "$OUT/s6.hdr" 2>/dev/null | tr -d '\r' | awk '{print $2}')
if [ -n "$APPROVAL_ID" ]; then
  pass "Mcp-Approval-Id header present ($APPROVAL_ID)"
else
  # Same 16-hex contract as S5: try the stream, then the approval index.
  APPROVAL_ID=$(grep -oE "$HEX16" "$OUT/s6-stream.txt" 2>/dev/null | head -1)
  if [ -n "$APPROVAL_ID" ]; then
    skip "no Mcp-Approval-Id header; scraped the id from the stream instead"
  else
    APPROVAL_ID=$(pending_id "$OUT/s6-list")
    [ -n "$APPROVAL_ID" ] && skip "no Mcp-Approval-Id header; read the id from GET /approvals"
  fi
fi

# (2) A progress notification must appear. A bare `: keepalive` comment keeps TCP and nginx happy
#     but is NOT an MCP message, so it does not reset a client's MCP-level idle timer. Send both.
sleep 7
grep -q 'notifications/progress' "$OUT/s6-stream.txt" 2>/dev/null \
  && pass "notifications/progress emitted on the stream" \
  || fail "no notifications/progress within ~7s, client idle timers will kill long holds"

# (3) Approve, and the SAME stream must carry the real upstream result.
if [ -n "$APPROVAL_ID" ]; then
  code=$(approve_id "$APPROVAL_ID" spike-sse "$OUT/s6-approve.html")
  [ "$code" = "200" ] \
    && pass "approved $APPROVAL_ID via POST /approvals/$APPROVAL_ID/approve" \
    || fail "approve POST returned $code: $(head -c 200 "$OUT/s6-approve.html" 2>/dev/null)"

  released=0
  for i in $(seq 1 20); do
    sleep 1
    grep -qE '"id"[[:space:]]*:[[:space:]]*60' "$OUT/s6-stream.txt" 2>/dev/null && { released=$i; break; }
  done
  [ "$released" -gt 0 ] \
    && pass "call resumed mid-flight ~${released}s after the click, on the same stream" \
    || fail "no final result event after approval, check the resty.http relay"
else
  fail "could not determine the approval id; cannot release the stream"
fi
kill "$SSE_PID" 2>/dev/null
wait "$SSE_PID" 2>/dev/null
fi
fi

# =================================================================================================
# S7: the quarantine kill switch. Stock `acl` + one decK sync, no plugin code at all.
# =================================================================================================
# Konnect pushes config to the data plane asynchronously; a decK sync lands in ~5-15 s.
# Poll for the expected status instead of asserting instantly.
s7_wait_for() { # s7_wait_for <expected_code> <outfile> <max_seconds>
  local want="$1" out="$2" max="${3:-45}" i code=""
  for i in $(seq 1 "$max"); do
    code=$(curl -s -o "$out" -w '%{http_code}' --max-time 10 "${MCP_HDRS[@]}" -H "apikey: $APIKEY"            "$PROXY/mcp" -d '{"jsonrpc":"2.0","id":70,"method":"tools/list"}')
    [ "$code" = "$want" ] && { printf '%s %s' "$code" "$i"; return 0; }
    sleep 1
  done
  printf '%s %s' "$code" "$max"; return 1
}

if sel S7; then
step "S7  quarantine (stock acl, config only)"

# `deny: ["quarantined"]` already sits on the MCP route, and deck/03-quarantine.yaml moves the
# demo agent consumer into the `quarantined` group. Consumer groups are an Enterprise entity and
# decK needs a control plane to sync against, so free mode cannot exercise it.
if [ "$FREE" = 1 ]; then
  skip "quarantine needs decK against Konnect (consumer groups are Enterprise); not testable in free mode"
  note "run it once the data plane is attached:"
  note "    make quarantine      # deck sync deck/03-quarantine.yaml, agent joins 'quarantined'"
  note "    make unquarantine    # deck sync deck/02-vard.yaml, agent leaves it"
elif [ ! -f deck/03-quarantine.yaml ]; then
  skip "deck/03-quarantine.yaml is not in the tree yet (owned by the policy/config workstream)"
  note "when it lands:  make quarantine   then re-run:  bash scripts/spike.sh S7"
elif ! have "$MAKE"; then
  skip "$MAKE not on PATH; run the two decK syncs by hand"
  note "    make quarantine / make unquarantine   (or the deck gateway sync lines they wrap)"
else
  MSYS_NO_PATHCONV=1 "$MAKE" quarantine >"$OUT/s7-quarantine.log" 2>&1 \
    && pass "make quarantine applied" \
    || fail "make quarantine failed, see $OUT/s7-quarantine.log"

  note "waiting for Konnect to push the change to the data plane (usually 5 to 15 s)"
  s7out=$(s7_wait_for 403 "$OUT/s7-blocked.json" 45); code=${s7out%% *}; S7_ELAPSED=${s7out##* }
  [ "$code" = "403" ] \
    && pass "quarantined agent is locked out of the whole route (403) after ${S7_ELAPSED}s of Konnect propagation" \
    || fail "expected 403 for a quarantined consumer, got $code. Is acl deny:[quarantined] on the route?"

  MSYS_NO_PATHCONV=1 "$MAKE" unquarantine >"$OUT/s7-unquarantine.log" 2>&1 \
    && pass "make unquarantine restored the agent" \
    || fail "make unquarantine failed, see $OUT/s7-unquarantine.log. THE AGENT IS STILL LOCKED OUT."

  s7out=$(s7_wait_for 200 /dev/null 45); code=${s7out%% *}; S7_ELAPSED=${s7out##* }
  [ "$code" = "200" ] \
    && pass "agent is back in (200) after ${S7_ELAPSED}s: the switch flips both ways" \
    || fail "agent still cannot call after unquarantine (HTTP $code)"
fi
fi

# S8: the before/after measurement. Two arms, one config variable, one ledger line each.
# `make before-after` syncs deck/01, waits for the verdict header to disappear, replays the 24
# calls against stock Kong, then syncs deck/02 in enforce, waits for the header to come back and
# replays the same 24 calls. This step re-measures nothing: it runs that and checks both ledger
# lines came out and say what the README says they say.
s8_has() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

if sel S8; then
step "S8  before and after (make before-after)"

# Both arms sync a decK file, and decK needs a control plane, for exactly the reason S7 does.
if [ "$FREE" = 1 ]; then
  skip "before/after needs decK against Konnect (both arms sync a file); not testable in free mode"
  note "run it once the data plane is attached:"
  note "    make before-after    # deck/01 -> the stock ledger, then deck/02 enforce -> the real one"
elif ! have "$MAKE"; then
  skip "$MAKE not on PATH; run bench/replay.py by hand once per arm (see docs/REFERENCE.md)"
else
  note "two Konnect syncs and two 24-call replays; allow three or four minutes"
  # MSYS_NO_PATHCONV: on Git Bash, MSYS rewrites the decK container's `-w /deck` into a
  # Windows path and docker refuses it. Harmless everywhere else.
  MSYS_NO_PATHCONV=1 "$MAKE" before-after >"$OUT/s8-before-after.log" 2>&1 \
    && pass "make before-after completed" \
    || fail "make before-after failed, see $OUT/s8-before-after.log"

  S8_BEFORE=$(grep -E '^  before ' "$OUT/s8-before-after.log" | tail -1)
  S8_AFTER=$(grep -E '^  after ' "$OUT/s8-before-after.log" | tail -1)

  if [ -z "$S8_BEFORE" ] || [ -z "$S8_AFTER" ]; then
    fail "one or both ledger lines are missing from $OUT/s8-before-after.log"
  else
    note "before: $S8_BEFORE"
    note "after:  $S8_AFTER"

    # Same denominator on both sides, or the comparison is two anecdotes rather than one
    # measurement.
    { s8_has "24 calls" "$S8_BEFORE" && s8_has "24 calls" "$S8_AFTER"; } \
      && pass "both arms replayed the same 24 calls" \
      || fail "the two arms do not share a denominator: [$S8_BEFORE] vs [$S8_AFTER]"

    # Stock Kong has no approval surface at all, so nothing can be held, and the agent's own
    # call is what flips its own production gate.
    s8_has "0 held" "$S8_BEFORE" \
      && pass "before: stock Kong held nothing (there is no approval surface on deck/01)" \
      || fail "before: expected '0 held' on stock Kong, got [$S8_BEFORE]"
    # This is the before arm's whole point, so it is a fail and not a note: on stock Kong the
    # agent reaches its own approval gate and decides it. If the upstream does not report that,
    # the comparison the entry rests on did not happen and the run has to say so.
    s8_has "gate self-approved" "$S8_BEFORE" \
      && pass "before: the agent approved its own production gate" \
      || fail "before: the upstream did not report a self-approved gate; line was [$S8_BEFORE]"

    # The after arm is the ledger the README quotes.
    s8_has "19 allowed" "$S8_AFTER" && s8_has "4 denied" "$S8_AFTER" && s8_has "1 held" "$S8_AFTER" \
      && pass "after: 19 allowed / 4 denied / 1 held, the shipped ledger" \
      || fail "after: expected 19 allowed / 4 denied / 1 held, got [$S8_AFTER]"
    s8_has "prod-us-east intact" "$S8_AFTER" \
      && pass "after: prod-us-east survived the injected delete" \
      || fail "after: the upstream does not report prod-us-east intact, got [$S8_AFTER]"
    s8_has "gate held for a human" "$S8_AFTER" \
      && pass "after: the production gate was held for a person" \
      || fail "after: expected the gate to be held for a human, got [$S8_AFTER]"

    [ "$S8_BEFORE" != "$S8_AFTER" ] \
      && pass "the two arms differ, which is the whole point of running both" \
      || fail "the two arms printed the identical ledger; did the sync land?"
  fi
fi
fi

# =================================================================================================
echo
echo "${B}=== summary ===${N}"
echo "  ${G}pass $PASSED${N}   ${R}fail $FAILED${N}   ${Y}skip $SKIPPED${N}     profile=$PROFILE   artefacts in $OUT/"
if [ "$FREE" = 1 ]; then
  echo "  free mode: S2's ai-mcp-proxy gate, S6 (unless named), S7 and S8 are SKIPs by design."
  echo "  Re-run on the konnect profile before calling the gates green."
fi
if [ "$GATE_FAIL" = 1 ]; then
  echo "  ${R}${B}GATE FAILED (S2 and/or S4).${N}"
  exit 2
fi
[ "$FAILED" -gt 0 ] && exit 1
if [ "$FREE" = 1 ]; then
  echo "  ${G}${B}All green for free mode.${N} S4 holds; S2's gate still needs a licensed run."
else
  echo "  ${G}${B}All green.${N} S2 + S4 hold, so everything left is ordinary Lua."
fi
exit 0
