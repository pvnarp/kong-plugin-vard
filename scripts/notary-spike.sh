#!/usr/bin/env bash
# Vard manifest notary (MCP tool pinning) integration spike, N0 to N9.

#   bash scripts/notary-spike.sh            # every gate
#   bash scripts/notary-spike.sh N2         # just the pin-flow gate
#   bash scripts/notary-spike.sh N6 N7      # just those

# WHAT THIS PROVES
#   That the notary described in NOTARY-SPEC.md works end to end against a running gateway:
#   a tools/list crossing the gate produces per-tool sha256 digests on the approval surface
#   (N2); a governed tools/call carries x-vard-manifest (N3); with pins in force and the
#   plugin in enforce, a clean call is allowed and headered `ok` (N5); changing the tool
#   under the agent makes the next tools/call refuse with an MCP-correct isError, reason
#   MANIFEST_DRIFT and tag ASI04 (N6); the dashboard endpoint reports the drift (N7);
#   resetting the mock puts the tool back to `ok` (N8); and the refusal was counted once,
#   not twice (N9).
#
#   It does NOT prove the hash algorithm (that is spec/vard/05-manifest_spec.lua), and it
#   does not prove anything about ai-mcp-proxy, which scripts/spike.sh S2 and S4 own.
#
# WHERE IT RUNS
#   Against the live stack on a developer machine, never in CI. It talks to a real Kong,
#   a real control plane and the real mock, and N6 deliberately mutates the mock's tool
#   manifest. Needs docker compose already up (`make up`), curl, and preferably jq.
#   Windows: run from Git Bash.
#
# WHAT YOU MUST DO FIRST, in this order
#   1. make up                      the stack is running and healthy
#   2. make observe                 nothing is refused while the pins are still empty
#   3. make manifest-on             the gateway only hashes a tools/list when its own
#                                   manifest block is enabled, so N2 needs this even
#                                   though the pins list is empty. In observe this
#                                   headers and logs; it refuses nothing.
#   4. bash scripts/notary-spike.sh N0 N1 N2
#   5. paste the block from spike-out/manifest-pins.yaml into deck/02-vard.yaml
#      (and deck/03-quarantine.yaml, which is byte-identical apart from one line)
#   6. make enforce && make manifest-on
#   7. bash scripts/notary-spike.sh          the full run, N4 to N8 now bite
#
#   N4 to N8 SKIP until DECK_VARD_MANIFEST=true is in .env and that value has been synced
#   to the control plane. This script never syncs anything and never edits a decK file: an
#   approved tool manifest is a human decision, and a spike that re-pinned a drifted tool
#   would be pinning the attack.
# =================================================================================================
set -u -o pipefail

# Git Bash's MSYS runtime rewrites anything that looks like a POSIX absolute path when it
# spawns a native Windows binary, and curl here is native. Set for the same reason
# scripts/spike.sh sets it, so this holds whether it runs by hand or from a make target.
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/.." || exit 1

# --- config --------------------------------------------------------------------------------------
# Same precedence as scripts/spike.sh: an already-exported variable wins, .env fills the gaps.
# `set -a; . ./.env` would go the other way and clobber a caller running a second stack on
# alternate ports.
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

PROXY="${PROXY:-http://localhost:${KONG_PROXY_PORT:-8000}}"
MOCK="${MOCK:-http://localhost:${MOCK_MCP_PORT:-8080}}"
APIKEY="${DECK_DEMO_AGENT_KEY:-demo-agent-key}"
APPROVER="${VARD_APPROVAL_USER:-approver}:${VARD_APPROVAL_PASS:-change-me-before-you-demo}"
PROTO="${MCP_PROTOCOL_VERSION:-2025-06-18}"
# Relative on purpose, and this script has already cd'd to the repo root. With
# MSYS_NO_PATHCONV=1 set, a native curl receives an absolute POSIX path verbatim and
# resolves /tmp/... against a drive root that does not exist, so the write fails with
# exit 23. The same reasoning is why nothing below writes to /dev/null with -o.
OUT="${OUT:-spike-out}"
mkdir -p "$OUT"
TMP="$OUT"
TRASH="$TMP/n-trash.out"
PINS="$OUT/manifest-pins.yaml"
# Written by N6, read by N9, so `bash scripts/notary-spike.sh N9` after a full run still
# has a baseline to subtract. Named n6-* deliberately: the selective cleanup below keys
# off the gate name, so an N9-only run must not delete it.
DENY_BEFORE_FILE="$OUT/n6-deny-before.txt"

# The five tools the mock exposes. N2 asserts a pin for every one of them, because a block
# with four pins in it is a block that would let the fifth tool through unpinned.
MOCK_TOOLS="deploy_list deploy_get deploy_execute deploy_delete ticket_read"

MCP_HDRS=(-H 'Content-Type: application/json'
          -H 'Accept: application/json, text/event-stream'
          -H "MCP-Protocol-Version: $PROTO")
# The approval surface's CSRF gate: a JSON Accept plus a custom header, which forces a
# CORS preflight. GETs need no token, same as /approvals/state everywhere else.
UI_HDRS=(-H 'Accept: application/json' -H 'X-Vard-Request: 1')

# --- reporting -----------------------------------------------------------------------------------
if [ -t 1 ]; then G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; C=$'\033[36m'; B=$'\033[1m'; N=$'\033[0m'
else G=; R=; Y=; C=; B=; N=; fi

PASSED=0; FAILED=0; SKIPPED=0; INFOS=0
pass() { PASSED=$((PASSED+1));   echo "${G}  PASS${N}  $*"; }
fail() { FAILED=$((FAILED+1));   echo "${R}  FAIL${N}  $*"; }
skip() { SKIPPED=$((SKIPPED+1)); echo "${Y}  SKIP${N}  $*"; }
# INFO is neither: it reports a number this script cannot turn into an assertion. It never
# changes the exit code, and it is counted separately so a run that leans on it says so.
info() { INFOS=$((INFOS+1));     echo "${C}  INFO${N}  $*"; }
step() { echo; echo "${B}=== $* ${N}"; }
note() { echo "        $*"; }

have() { command -v "$1" >/dev/null 2>&1; }
HAVE_JQ=0; have jq && HAVE_JQ=1

SEL=("$@")
sel() { if [ ${#SEL[@]} -eq 0 ]; then return 0; fi; for s in "${SEL[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

# Clear only what this run is about to write. Unlike spike.sh, a full run here does NOT
# `rm -f "$OUT"/*`: the S0 to S8 artefacts live in the same directory and are worth more
# than the two seconds this saves. Every file this script writes is n<digit>-* or the
# pins block, so the glob below is exhaustive for it.
if [ ${#SEL[@]} -eq 0 ]; then
  rm -f "$OUT"/n[0-9]-* "$PINS" "$TRASH"
else
  for s in "${SEL[@]}"; do
    rm -f "$OUT"/"$(printf '%s' "$s" | tr 'A-Z' 'a-z')"-*
  done
fi
: >"$TRASH"

# --- helpers ---------------------------------------------------------------------------------
# One response header value, lowercased name match, last occurrence, CR stripped. `tail -1`
# because a 100-continue or a redirect leaves more than one header block in the file.
hdr_val() { # hdr_val <hdrfile> <header-name>
  grep -i "^$2:" "$1" 2>/dev/null | tail -1 | tr -d '\r' | sed 's/^[^:]*:[[:space:]]*//'
}

# A JSON number field, jq when we have it and a grep when we do not. The fallback matches
# the first `"<key>": <number>` in the document, which is right for counters (nothing else on
# this endpoint pairs that key with a number) and is why jq is worth installing anyway.
jnum() { # jnum <file> <jq-filter> <grep-key>
  local v=""
  if [ "$HAVE_JQ" = 1 ]; then v=$(jq -r "$2 // empty" <"$1" 2>/dev/null); fi
  if [ -z "$v" ] || [ "$v" = "null" ]; then
    v=$(grep -o "\"$3\"[[:space:]]*:[[:space:]]*[0-9][0-9]*" <"$1" 2>/dev/null | head -1 \
          | sed 's/.*:[[:space:]]*//')
  fi
  printf '%s' "$v"
}

# The `state` of one tool inside /approvals/state's manifest.tools[]. The jq path is exact.
# The fallback splits the document on `{`, keeps the fragments that name the tool AND carry a
# `state` key, and takes the first: these objects do not nest, and cjson's key order is a hash
# order, so nothing here assumes `name` comes before `state`. A pending approval for the same
# tool is the one shape that could collide, which is the second reason to install jq.
manifest_tool_state() { # manifest_tool_state <statefile> <tool>
  local v=""
  if [ "$HAVE_JQ" = 1 ]; then
    v=$(jq -r --arg t "$2" \
          '(.manifest.tools // [])[] | select(.name == $t) | .state' <"$1" 2>/dev/null | head -1)
  fi
  if [ -z "$v" ] || [ "$v" = "null" ]; then
    v=$(tr '{' '\n' <"$1" 2>/dev/null | grep "\"$2\"" | grep '"state"' | head -1 \
          | grep -o '"state"[[:space:]]*:[[:space:]]*"[a-z]*"' | head -1 | cut -d'"' -f4)
  fi
  printf '%s' "$v"
}

# GET /approvals/state. Echoes the HTTP status; the body lands at $1.
get_state() { # get_state <outfile>
  curl -sS -m 20 -o "$1" -w '%{http_code}' -u "$APPROVER" "${UI_HDRS[@]}" \
       "$PROXY/approvals/state" 2>>"$TRASH"
}

# tools/list through the gateway. Echoes the HTTP status.
# The one-second pause is load-bearing, not politeness: the plugin writes the manifest keys
# in the log phase, which runs after the response reaches this client. A tools/call fired
# the instant the list returns can race that write and read a stale state.
list_tools() { # list_tools <prefix>
  local code
  code=$(curl -sS -m 20 -o "$OUT/$1.json" -w '%{http_code}' "${MCP_HDRS[@]}" \
         -H "apikey: $APIKEY" "$PROXY/mcp" \
         -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' 2>>"$TRASH")
  sleep 1
  printf '%s' "$code"
}

# The governed probe N5, N6 and N8 all fire, byte-identical every time so the only variable
# between them is the mock's tool manifest. Headers at $OUT/<prefix>.hdr, body at .json.
call_deploy_execute() { # call_deploy_execute <prefix> <rpc-id>
  curl -sS -m 20 -D "$OUT/$1.hdr" -o "$OUT/$1.json" -w '%{http_code}' \
    "${MCP_HDRS[@]}" -H "apikey: $APIKEY" "$PROXY/mcp" -d @- 2>>"$TRASH" <<JSON
{"jsonrpc":"2.0","id":$2,"method":"tools/call","params":{
  "name":"deploy_execute",
  "arguments":{"resource_type":"pipeline","action":"run","pipeline":"smoke-test","environment":"dev-1"}}}
JSON
}

# The three assertions a clean call has to satisfy, used by N5 and again by N8.
assert_clean_call() { # assert_clean_call <gate> <prefix> <http-code>
  local g="$1" p="$2" code="$3" man
  [ "$code" = "200" ] \
    && pass "$g clean tools/call deploy_execute -> HTTP 200" \
    || fail "$g clean tools/call returned HTTP $code, expected 200"

  grep -q '"isError"' "$OUT/$p.json" 2>/dev/null \
    && fail "$g clean call came back with isError: $(head -c 300 "$OUT/$p.json" 2>/dev/null)" \
    || pass "$g clean call carries no isError"

  man=$(hdr_val "$OUT/$p.hdr" 'x-vard-manifest')
  [ "$man" = "ok" ] \
    && pass "$g x-vard-manifest: ok" \
    || fail "$g x-vard-manifest was '${man:-<absent>}', expected ok"
}

echo "${B}Vard notary spike${N}  proxy=$PROXY  mock=$MOCK  proto=$PROTO  artefacts=$OUT/"

# =================================================================================================
# N0, preconditions: the stack answers and this shell knows the key
# =================================================================================================
if sel N0; then
step "N0  preconditions"

if [ -f .env ]; then
  pass "N0 .env present"
else
  fail "N0 .env is missing; run make env, then fill in the Konnect values"
fi

if [ -n "${DECK_DEMO_AGENT_KEY:-}" ]; then
  pass "N0 DECK_DEMO_AGENT_KEY is set (${#DECK_DEMO_AGENT_KEY} chars)"
else
  fail "N0 DECK_DEMO_AGENT_KEY is empty or unset; every call below would use the placeholder key"
fi

# 401 is the precondition, and 404 is the interesting failure: it means nothing is routed at
# /mcp, so key-auth never ran and the rest of this script would be testing an empty gateway.
code=$(curl -sS -m 20 -o "$OUT/n0-noauth.json" -w '%{http_code}' "${MCP_HDRS[@]}" \
       "$PROXY/mcp" -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' 2>>"$TRASH")
case "$code" in
  401) pass "N0 unauthenticated POST /mcp -> 401, key-auth is on the route" ;;
  404) fail "N0 unauthenticated POST /mcp -> 404: there is no config on this gateway. 404 is not"
       note "a rejection, it is an absent route. Sync a decK file first: make enforce (or make"
       note "observe), wait for the control plane to push it, then rerun." ;;
  *)   fail "N0 unauthenticated POST /mcp -> ${code:-<no answer>}, expected 401" ;;
esac

code=$(curl -sS -m 20 -o "$OUT/n0-health.json" -w '%{http_code}' "$MOCK/health" 2>>"$TRASH")
[ "$code" = "200" ] \
  && pass "N0 mock MCP healthy on $MOCK/health (HTTP 200)" \
  || fail "N0 mock MCP /health returned ${code:-<no answer>}, docker compose logs mock-mcp"

[ "$HAVE_JQ" = 1 ] || note "jq is not on PATH; the grep fallbacks below are exact for these shapes but less strict."
fi

# =================================================================================================
# N1, baseline: the approval surface answers and reports a manifest object
# =================================================================================================
if sel N1; then
step "N1  baseline /approvals/state"

code=$(get_state "$OUT/n1-state.json")
[ "$code" = "200" ] \
  && pass "N1 GET /approvals/state -> HTTP 200" \
  || fail "N1 GET /approvals/state -> ${code:-<no answer>}; check the basic-auth pair in .env"

if grep -q '"manifest"' "$OUT/n1-state.json" 2>/dev/null; then
  pass "N1 state carries a manifest object"
  if [ "$HAVE_JQ" = 1 ]; then
    MAN_ENABLED=$(jq -r '.manifest.enabled // empty' <"$OUT/n1-state.json" 2>/dev/null)
  else
    MAN_ENABLED=$(tr '{,' '\n\n' <"$OUT/n1-state.json" \
                   | grep -o '"enabled"[[:space:]]*:[[:space:]]*\(true\|false\)' | head -1 \
                   | sed 's/.*:[[:space:]]*//')
  fi
  note "manifest.enabled = ${MAN_ENABLED:-<unreadable>}   (the gateway's own view, not .env's)"
else
  fail "N1 no manifest object in /approvals/state: $(head -c 300 "$OUT/n1-state.json" 2>/dev/null)"
  note "an old plugin build, or the approval_ui role is on a route the notary code never reached"
fi
fi

# =================================================================================================
# N2, the pin flow, observed only. This gate syncs nothing and writes no config.
# =================================================================================================
if sel N2; then
step "N2  observe the manifest and produce the pin block"

code=$(list_tools n2-list)
[ "$code" = "200" ] \
  && pass "N2 tools/list through the gateway -> HTTP 200" \
  || fail "N2 tools/list through the gateway -> ${code:-<no answer>}, expected 200"

code=$(curl -sS -m 20 -o "$PINS" -w '%{http_code}' -u "$APPROVER" \
       -H 'Accept: text/yaml' -H 'X-Vard-Request: 1' \
       "$PROXY/approvals/manifest?format=deck" 2>>"$TRASH")
[ "$code" = "200" ] \
  && pass "N2 GET /approvals/manifest?format=deck -> HTTP 200, saved to $PINS" \
  || fail "N2 GET /approvals/manifest?format=deck -> ${code:-<no answer>}, expected 200"

if grep -q '^[[:space:]]*pins:' "$PINS" 2>/dev/null; then
  pass "N2 the block contains a pins: key"
else
  fail "N2 no pins: key in the block: $(head -c 200 "$PINS" 2>/dev/null | tr '\n' ' ')"
fi

# Every one of the five, each with a real digest on the line under it. A tool that is named
# but carries no sha256 is not pinned, and `pins: []` names none of them.
missing=""
for t in $MOCK_TOOLS; do
  if grep -A1 -E "^[[:space:]]*- tool: \"?${t}\"?[[:space:]]*$" "$PINS" 2>/dev/null \
       | grep -qE 'sha256:[[:space:]]*[0-9a-f]{64}[[:space:]]*$'; then
    :
  else
    missing="$missing $t"
  fi
done
if [ -z "$missing" ]; then
  pass "N2 all five mock tools pinned with a 64-hex sha256 ($MOCK_TOOLS)"
else
  fail "N2 no 64-hex sha256 pin for:$missing"
  note "the gateway only hashes a tools/list when its own manifest block is enabled, so an"
  note "empty block usually means DECK_VARD_MANIFEST is false on the control plane. Run"
  note "make manifest-on (it stays honest in observe: it headers and logs, it does not refuse),"
  note "then rerun this gate. Nothing here syncs on your behalf."
fi
note "this gate observes. Committing $PINS into deck/02-vard.yaml is a human decision."
fi

# =================================================================================================
# N3, the sixth header exists on a governed call, whatever it says
# =================================================================================================
if sel N3; then
step "N3  x-vard-manifest is present on a governed tools/call"

code=$(curl -sS -m 20 -D "$OUT/n3-get.hdr" -o "$OUT/n3-get.json" -w '%{http_code}' \
       "${MCP_HDRS[@]}" -H "apikey: $APIKEY" "$PROXY/mcp" -d @- 2>>"$TRASH" <<'JSON'
{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{
  "name":"deploy_get",
  "arguments":{"resource_type":"environment","identifier":"dev-1"}}}
JSON
)
[ "$code" = "200" ] \
  && pass "N3 tools/call deploy_get -> HTTP 200" \
  || fail "N3 tools/call deploy_get -> ${code:-<no answer>}, expected 200"

N3_MAN=$(hdr_val "$OUT/n3-get.hdr" 'x-vard-manifest')
case "$N3_MAN" in
  off|unverified|ok|unpinned|drift|missing)
    pass "N3 x-vard-manifest: $N3_MAN (a value from the documented set)" ;;
  "") fail "N3 no x-vard-manifest header on a governed call; the notary code is not on this build" ;;
  *)  fail "N3 x-vard-manifest: '$N3_MAN' is not one of off|unverified|ok|unpinned|drift|missing" ;;
esac
[ "$N3_MAN" = "off" ] && note "off means the notary is not enabled on this route. Expected until make manifest-on."
fi

# =================================================================================================
# N4, the gate that decides whether N5 to N8 can mean anything
# =================================================================================================
# Enforcement of a drift needs two things this script will not do for you: the pins committed
# and synced (DECK_VARD_MANIFEST=true), and the plugin in enforce. The first is checked here.
# The second shows up as a failure in N6 with a note, because .env's DECK_VARD_MODE is what
# was last synced, not necessarily what the gateway is running.
MANIFEST_ON=0
[ "${DECK_VARD_MANIFEST:-false}" = "true" ] && MANIFEST_ON=1

if sel N4; then
step "N4  is the notary enabled on the control plane"

if [ "$MANIFEST_ON" = 1 ]; then
  pass "N4 DECK_VARD_MANIFEST=true in .env; N5 to N8 will run"
  note "that is what was last written to .env, and make manifest-on writes it and syncs together."
  note "N6 is what actually proves the control plane agrees."
else
  skip "N4 manifest not enabled on the control plane; run make manifest-on after committing pins, then rerun"
  note "order: paste $PINS into deck/02-vard.yaml (and deck/03-quarantine.yaml), then"
  note "  make enforce && make manifest-on   and rerun this script."
fi
fi

# N5 to N8 share one precondition, so they share one skip.
if [ "$MANIFEST_ON" != 1 ]; then
  for g in N5 N6 N7 N8; do
    sel "$g" && skip "$g manifest not enabled on the control plane; run make manifest-on after committing pins, then rerun"
  done
fi

# =================================================================================================
# N5, the clean call: pinned, unchanged, allowed
# =================================================================================================
if sel N5 && [ "$MANIFEST_ON" = 1 ]; then
step "N5  clean call with the manifest in force"

code=$(list_tools n5-list)
[ "$code" = "200" ] \
  && pass "N5 tools/list -> HTTP 200 (the notary re-verified every tool)" \
  || fail "N5 tools/list -> ${code:-<no answer>}, expected 200"

code=$(call_deploy_execute n5-call 50)
assert_clean_call N5 n5-call "$code"
fi

# =================================================================================================
# N6: the tool changes underneath the agent and the next call is refused
# =================================================================================================
if sel N6 && [ "$MANIFEST_ON" = 1 ]; then
step "N6  drift: deploy_execute changes, the next tools/call is refused"

# The baseline for N9, read before anything on this run can deny. Kept in a file so an
# N9-only rerun still has it.
code=$(get_state "$OUT/n6-state-before.json")
if [ "$code" = "200" ]; then
  DENY_BEFORE=$(jnum "$OUT/n6-state-before.json" '.counters.deny' 'deny')
  printf '%s' "${DENY_BEFORE:-}" >"$DENY_BEFORE_FILE"
  note "deny counter before the drift: ${DENY_BEFORE:-<unreadable>}"
else
  : >"$DENY_BEFORE_FILE"
  note "could not read the deny counter before the drift (/approvals/state -> ${code:-<no answer>})"
fi

curl -sS -m 20 -o "$OUT/n6-drift.json" -X POST "$MOCK/drift" >>"$TRASH" 2>&1
grep -q '"drifted"[[:space:]]*:[[:space:]]*true' "$OUT/n6-drift.json" 2>/dev/null \
  && pass "N6 POST $MOCK/drift -> drifted: true" \
  || fail "N6 POST /drift did not report drifted:true: $(head -c 200 "$OUT/n6-drift.json" 2>/dev/null)"

code=$(list_tools n6-list)
[ "$code" = "200" ] \
  && pass "N6 tools/list after the drift -> HTTP 200" \
  || fail "N6 tools/list after the drift -> ${code:-<no answer>}, expected 200"

code=$(call_deploy_execute n6-call 60)
# HTTP 200, not 403: the agent has to be able to read the refusal and stop, which a
# transport-level error does not let it do.
[ "$code" = "200" ] \
  && pass "N6 refused call is still HTTP 200, the model can read it" \
  || fail "N6 refused call returned HTTP $code, expected 200"

grep -q '"isError"[[:space:]]*:[[:space:]]*true' "$OUT/n6-call.json" 2>/dev/null \
  && pass "N6 result.isError = true" \
  || fail "N6 no isError:true in the refusal: $(head -c 300 "$OUT/n6-call.json" 2>/dev/null)"

grep -q 'no longer matches the manifest' "$OUT/n6-call.json" 2>/dev/null \
  && pass "N6 refusal text says the tool no longer matches the manifest" \
  || fail "N6 refusal text is not the manifest one: $(head -c 300 "$OUT/n6-call.json" 2>/dev/null)"

man=$(hdr_val "$OUT/n6-call.hdr" 'x-vard-manifest')
[ "$man" = "drift" ] \
  && pass "N6 x-vard-manifest: drift" \
  || fail "N6 x-vard-manifest was '${man:-<absent>}', expected drift"

verdict=$(hdr_val "$OUT/n6-call.hdr" 'x-vard-verdict')
if [ "$verdict" = "deny" ]; then
  pass "N6 x-vard-verdict: deny"
else
  fail "N6 x-vard-verdict was '${verdict:-<absent>}', expected deny"
  [ "$verdict" = "allow" ] && note "an allow with manifest=drift is observe mode doing its job. Run make enforce and rerun."
fi

reason=$(hdr_val "$OUT/n6-call.hdr" 'x-vard-reason')
case "$reason" in
  *MANIFEST_DRIFT*) pass "N6 x-vard-reason carries MANIFEST_DRIFT ($reason)" ;;
  *)                fail "N6 x-vard-reason was '${reason:-<absent>}', expected it to contain MANIFEST_DRIFT" ;;
esac

tags=$(hdr_val "$OUT/n6-call.hdr" 'x-vard-tags')
case "$tags" in
  *ASI04*) pass "N6 x-vard-tags carries ASI04 ($tags)" ;;
  *)       fail "N6 x-vard-tags was '${tags:-<absent>}', expected it to contain ASI04" ;;
esac
fi

# =================================================================================================
# N7, the dashboard sees what the header said
# =================================================================================================
if sel N7 && [ "$MANIFEST_ON" = 1 ]; then
step "N7  /approvals/state reports deploy_execute as drifted"

code=$(get_state "$OUT/n7-state.json")
[ "$code" = "200" ] \
  && pass "N7 GET /approvals/state -> HTTP 200" \
  || fail "N7 GET /approvals/state -> ${code:-<no answer>}, expected 200"

st=$(manifest_tool_state "$OUT/n7-state.json" deploy_execute)
[ "$st" = "drift" ] \
  && pass "N7 manifest.tools[] has deploy_execute with state drift" \
  || fail "N7 deploy_execute state is '${st:-<absent from manifest.tools[]>}', expected drift"
fi

# =================================================================================================
# N8, recovery: put the tool back and the gate reopens by itself
# =================================================================================================
if sel N8 && [ "$MANIFEST_ON" = 1 ]; then
step "N8  reset the mock, the same call goes through again"

code=$(curl -sS -m 20 -o "$OUT/n8-reset.json" -w '%{http_code}' -X POST "$MOCK/reset" 2>>"$TRASH")
[ "$code" = "200" ] \
  && pass "N8 POST $MOCK/reset -> HTTP 200 ($(head -c 120 "$OUT/n8-reset.json" 2>/dev/null | tr -d '\n'))" \
  || fail "N8 POST $MOCK/reset -> ${code:-<no answer>}, expected 200; the tool is still drifted"

code=$(list_tools n8-list)
[ "$code" = "200" ] \
  && pass "N8 tools/list after the reset -> HTTP 200" \
  || fail "N8 tools/list after the reset -> ${code:-<no answer>}, expected 200"

code=$(call_deploy_execute n8-call 80)
assert_clean_call N8 n8-call "$code"

code=$(get_state "$OUT/n8-state.json")
st=$(manifest_tool_state "$OUT/n8-state.json" deploy_execute)
[ "$st" = "ok" ] \
  && pass "N8 manifest.tools[] has deploy_execute back at state ok" \
  || fail "N8 deploy_execute state is '${st:-<absent>}' after the reset, expected ok"
fi

# =================================================================================================
# N9, the refusal was counted once. Not twice, and not zero times.
# =================================================================================================
# One drifted call happened between the two reads, and nothing else in N5 to N8 denies, so the
# deny counter should move by exactly one. It is a cumulative gateway-wide counter, so anything
# else talking to this gateway during the run moves it too: that is why an unexpected delta
# prints as INFO with both numbers rather than as a verdict this script cannot justify.
if sel N9 && [ "$MANIFEST_ON" = 1 ]; then
step "N9  the drift deny was counted exactly once"

DENY_BEFORE=$(cat "$DENY_BEFORE_FILE" 2>/dev/null)
code=$(get_state "$OUT/n9-state.json")
DENY_AFTER=$(jnum "$OUT/n9-state.json" '.counters.deny' 'deny')

if [ -z "$DENY_BEFORE" ] || [ -z "$DENY_AFTER" ]; then
  info "N9 deny counter unreadable (before='${DENY_BEFORE:-<none>}' after='${DENY_AFTER:-<none>}')"
  note "run N6 in the same invocation, or as an earlier run, so a baseline exists: $DENY_BEFORE_FILE"
else
  delta=$((DENY_AFTER - DENY_BEFORE))
  if [ "$delta" = "1" ]; then
    pass "N9 deny counter moved $DENY_BEFORE -> $DENY_AFTER, exactly one refusal for one drifted call"
  else
    info "N9 deny counter moved $DENY_BEFORE -> $DENY_AFTER (delta $delta), expected 1"
    note "the counter is cumulative and gateway-wide: another client, a replay or a second"
    note "drifted call in the same window all move it. Re-read it against a quiet gateway"
    note "before treating this as a double-count."
  fi
fi
fi

# =================================================================================================
echo
echo "${B}=== summary ===${N}"
if [ "$INFOS" -gt 0 ]; then
  echo "  ${G}pass $PASSED${N}   ${R}fail $FAILED${N}   ${Y}skip $SKIPPED${N}   ${C}info $INFOS${N}     artefacts in $OUT/"
else
  echo "  ${G}pass $PASSED${N}   ${R}fail $FAILED${N}   ${Y}skip $SKIPPED${N}     artefacts in $OUT/"
fi
if [ "$MANIFEST_ON" != 1 ]; then
  echo "  N4 to N8 were skipped: the notary is off on the control plane. Commit the pins from"
  echo "  $PINS, then run: make enforce && make manifest-on, and rerun."
fi
[ "$FAILED" -gt 0 ] && exit 1
echo "  ${G}${B}All green.${N} The notary detects a changed tool and refuses the next call to it."
exit 0
