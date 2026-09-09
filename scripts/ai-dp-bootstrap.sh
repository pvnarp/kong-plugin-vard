#!/usr/bin/env bash
# Prepare the Kong AI Gateway 2.0 data plane: a keypair on disk, that keypair
# registered on the AI gateway, and the cluster endpoints written into .env.
#
#   bash scripts/ai-dp-bootstrap.sh
#   make ai-bootstrap
#
# Idempotent. Run it as often as you like: an existing keypair is kept and never
# re-registered, and the .env lines are rewritten in place rather than appended.
# Nothing secret is printed: the Konnect token is read out of .env with grep and
# handed straight to curl, and the script reports variable names, never values.
# Not `set -e`: every .env read here is `${VAR:-$(env_value VAR)}`, and a grep that finds
# nothing makes that assignment non-zero, so -e would abort on a perfectly ordinary missing
# key. The rule instead is that every step whose result is used carries `|| die`, and the
# closing "next:" line below is reachable only when all of them succeeded.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1

KHOST=${KONNECT_ADDR:-https://us.api.konghq.com}
GW_NAME=${AI_GATEWAY_NAME:-vard-models}
CERT_DIR=certs/ai
CERT=$CERT_DIR/tls.crt
KEY=$CERT_DIR/key.crt
# The AI data plane reaches its providers over this hostname on the compose
# network; decK substitutes it into the three /llm services.
AI_DP_URL=${DECK_AI_DP_URL:-http://ai-dp:8000}
OUT=${TMPDIR:-/tmp}/vard-ai-dp
mkdir -p "$OUT"

# Read one key out of .env without sourcing it, so nothing else in that file
# leaks into this shell or into a child process.
env_value() {
  [ -f .env ] || return 0
  grep -m1 "^$1=" .env | cut -d= -f2- | tr -d '\r'
}

die() { echo "ai-dp-bootstrap: $*" >&2; exit 1; }

TOKEN=${DECK_KONNECT_TOKEN:-$(env_value DECK_KONNECT_TOKEN)}
[ -n "$TOKEN" ] || die "DECK_KONNECT_TOKEN is not set in .env"

command -v openssl >/dev/null 2>&1 || die "openssl is not on PATH"
command -v python  >/dev/null 2>&1 && PY=python || PY=python3
command -v "$PY"   >/dev/null 2>&1 || die "python is not on PATH"

# GET one Konnect path into $OUT/$2.json, echoing the HTTP status.
kget() {
  curl -sS -o "$OUT/$2.json" -w "%{http_code}" "$KHOST$1" \
    -H "Authorization: Bearer $TOKEN" -H "Accept: application/json"
}

# ---------------------------------------------------------------------------
# 1. Which AI gateway. An id in .env wins; otherwise find it by name, because a
#    fresh clone has no id to start from.
# ---------------------------------------------------------------------------
GW_ID=${AI_GATEWAY_ID:-$(env_value AI_GATEWAY_ID)}
if [ -z "$GW_ID" ]; then
  code=$(kget "/v1/ai-gateways?page%5Bsize%5D=100" gws)
  [ "$code" = "200" ] || die "GET /v1/ai-gateways returned $code"
  GW_ID=$(GW_NAME="$GW_NAME" "$PY" - "$OUT/gws.json" <<'PY'
import json, os, sys
want = os.environ["GW_NAME"]
for g in json.load(open(sys.argv[1])).get("data", []):
    if want in (g.get("name"), g.get("display_name")):
        print(g["id"])
        break
PY
)
  [ -n "$GW_ID" ] || die "no AI gateway named '$GW_NAME' (set AI_GATEWAY_ID or create it)"
fi

code=$(kget "/v1/ai-gateways/$GW_ID" gw)
[ "$code" = "200" ] || die "GET /v1/ai-gateways/$GW_ID returned $code"

# ---------------------------------------------------------------------------
# 2. The keypair. Kong's own AI quickstart generates a self-signed pair and
#    registers the certificate half; the data plane presents it on the cluster
#    channel (KONG_CLUSTER_MTLS=pki). Both halves stay out of git: certs/ is
#    ignored, and so is everything under it.
# ---------------------------------------------------------------------------
if [ -f "$CERT" ] && [ -f "$KEY" ]; then
  echo "keypair       : $CERT, $KEY (kept)"
else
  mkdir -p "$CERT_DIR"
  openssl req -new -x509 -nodes -newkey rsa:2048 -days 1095 \
    -subj "/CN=vard-ai-dp/C=US" -keyout "$KEY" -out "$CERT" >/dev/null 2>&1 \
    || die "openssl could not generate the keypair"
  echo "keypair       : $CERT, $KEY (generated)"

  # The API wants the PEM as a single JSON string, so the newlines are escaped.
  "$PY" - "$CERT" > "$OUT/cert.json" <<'PY' || die "could not build the certificate body"
import json, sys
print(json.dumps({"cert": open(sys.argv[1]).read(),
                  "title": "vard-ai-dp-certificate"}))
PY
  code=$(curl -sS -o "$OUT/cert-out.json" -w "%{http_code}" -X POST \
    "$KHOST/v1/ai-gateways/$GW_ID/data-plane-certificates" \
    -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
    -H "Accept: application/json" --data-binary "@$OUT/cert.json")
  case "$code" in
    20*) echo "certificate   : registered on the AI gateway ($code)" ;;
    *)   die "POST data-plane-certificates returned $code" ;;
  esac
fi

# ---------------------------------------------------------------------------
# 3. The six variables, rewritten in place. A line that already exists is
#    replaced where it stands, so hand-written comments and ordering survive.
# ---------------------------------------------------------------------------
GW_ID="$GW_ID" AI_DP_URL="$AI_DP_URL" "$PY" - "$OUT/gw.json" .env <<'PY' || die "the cluster endpoints were not written to .env"
import io, json, os, re, sys

gw = json.load(open(sys.argv[1]))
endpoints = gw.get("endpoints") or {}


def hostname(url):
    return re.sub(r"^[a-z]+://", "", (url or "")).rstrip("/")


cp = hostname(endpoints.get("configuration"))
tp = hostname(endpoints.get("telemetry"))
if not cp or not tp:
    sys.exit("ai-dp-bootstrap: the AI gateway reported no endpoints")

values = {
    "AI_GATEWAY_ID": os.environ["GW_ID"],
    "AI_DP_CLUSTER_CONTROL_PLANE": cp + ":443",
    "AI_DP_CLUSTER_SERVER_NAME": cp,
    "AI_DP_CLUSTER_TELEMETRY_ENDPOINT": tp + ":443",
    "AI_DP_CLUSTER_TELEMETRY_SERVER_NAME": tp,
    "DECK_AI_DP_URL": os.environ["AI_DP_URL"],
}

path = sys.argv[2]
try:
    lines = io.open(path, encoding="utf-8").read().splitlines()
except IOError:
    lines = []

seen, out = set(), []
for line in lines:
    key = line.split("=", 1)[0].strip() if "=" in line else None
    if key in values and key not in seen:
        seen.add(key)
        out.append(key + "=" + values[key])
    else:
        out.append(line)

missing = [k for k in values if k not in seen]
if missing:
    if out and out[-1].strip():
        out.append("")
    out.append("# --- Kong AI Gateway 2.0 data plane (scripts/ai-dp-bootstrap.sh) ---")
    for k in missing:
        out.append(k + "=" + values[k])

io.open(path, "w", encoding="utf-8", newline="\n").write("\n".join(out) + "\n")
print("wrote to .env  : " + ", ".join(sorted(values)))
PY

# ---------------------------------------------------------------------------
# 4. The AI gateway entities. Everything the model lane needs on the Konnect
#    side, reconciled rather than blindly created: read the collection, POST
#    what is missing, PUT what differs, leave the rest alone. A second run
#    prints "unchanged" on every line.
#
#    Order matters. The vault has to exist before a provider can reference a
#    secret in it, and the policies, the auth strategy and the providers all
#    have to exist before a model can name them.
#
#    This block talks to Konnect with python's urllib rather than curl because
#    three of these bodies carry a secret: the provider keys on their way into
#    the config store, and the agent key on its way onto the credential. A file
#    handed to curl on the command line is one `ps` away from being readable.
#    Nothing here prints a value; every line names an entity and a verb.
# ---------------------------------------------------------------------------
GW_ID="$GW_ID" AI_GW_NAME="$GW_NAME" KONNECT_ADDR="$KHOST" "$PY" - .env <<'PY' || die "the AI gateway entities were not reconciled"
import io
import json
import os
import sys
import urllib.error
import urllib.request

HOST = os.environ.get("KONNECT_ADDR") or "https://us.api.konghq.com"
GW = os.environ["GW_ID"]
BASE = "/v1/ai-gateways/" + GW
ENV_PATH = sys.argv[1]

VAULT = "vard-vault"              # the reference prefix: {vault://vard-vault/<key>}
STORE = "vard-provider-keys"      # the Konnect config store behind it
CONSUMER = "demo-agent"           # the AI consumer the 3.15 hop presents
CREDENTIAL = "demo-agent-key"


def read_env():
    values = {}
    try:
        for line in io.open(ENV_PATH, encoding="utf-8"):
            if "=" in line and not line.lstrip().startswith("#"):
                k, v = line.split("=", 1)
                values[k.strip()] = v.strip()
    except IOError:
        pass
    return values


def write_env(pairs):
    """Rewrite keys in place, appending a titled block for ones not there yet."""
    try:
        lines = io.open(ENV_PATH, encoding="utf-8").read().splitlines()
    except IOError:
        lines = []
    seen, out = set(), []
    for line in lines:
        key = line.split("=", 1)[0].strip() if "=" in line else None
        if key in pairs and key not in seen:
            seen.add(key)
            out.append(key + "=" + pairs[key])
        else:
            out.append(line)
    missing = [k for k in pairs if k not in seen]
    if missing:
        if out and out[-1].strip():
            out.append("")
        out.append("# --- AI Gateway 2.0 inbound key-auth (scripts/ai-dp-bootstrap.sh) ---")
        for k in missing:
            out.append(k + "=" + pairs[k])
    io.open(ENV_PATH, "w", encoding="utf-8", newline="\n").write("\n".join(out) + "\n")


ENV = read_env()
TOKEN = os.environ.get("DECK_KONNECT_TOKEN") or ENV.get("DECK_KONNECT_TOKEN", "")


def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(HOST + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + TOKEN)
    req.add_header("Accept", "application/json")
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        r = urllib.request.urlopen(req)
        return r.status, json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        try:
            return e.code, json.loads(raw or "{}")
        except ValueError:
            return e.code, {"detail": raw}


def die(what, code, payload):
    sys.exit("ai-dp-bootstrap: %s returned %s: %s"
             % (what, code, json.dumps(payload)[:400]))


def collection(path):
    code, payload = call("GET", path + "?page%5Bsize%5D=100")
    if code != 200:
        die("GET " + path, code, payload)
    return dict((item.get("name"), item) for item in payload.get("data", []))


def same(desired, actual):
    """True when every key we care about already reads back the way we set it.

    Only the keys in `desired` are walked, because the API fills in a page of
    defaults nobody asked for, and because writeOnly fields (secret values,
    provider header values, the consumer's key) never read back at all.
    """
    if isinstance(desired, dict):
        if not isinstance(actual, dict):
            return False
        return all(k in actual and same(v, actual[k]) for k, v in desired.items())
    if isinstance(desired, list):
        if not isinstance(actual, list) or len(desired) != len(actual):
            return False
        return all(same(d, a) for d, a in zip(desired, actual))
    return desired == actual


def reconcile(kind, path, name, desired, compare=None):
    """POST when absent, PUT when the comparable shape differs, else nothing."""
    existing = collection(path).get(name)
    if existing is None:
        code, payload = call("POST", path, desired)
        if code not in (200, 201):
            die("POST " + path, code, payload)
        print("%-14s: %s created (%s)" % (kind, name, code))
        return payload
    if same(compare if compare is not None else desired, existing):
        print("%-14s: %s unchanged" % (kind, name))
        return existing
    code, payload = call("PUT", path + "/" + name, desired)
    if code not in (200, 201):
        die("PUT " + path + "/" + name, code, payload)
    print("%-14s: %s updated (%s)" % (kind, name, code))
    return payload


# --- the vault, and the three provider keys inside it -----------------------
store = collection(BASE + "/config-stores").get(STORE)
if store is None:
    code, store = call("POST", BASE + "/config-stores", {"name": STORE})
    if code not in (200, 201):
        die("POST config-stores", code, store)
    print("%-14s: %s created (%s)" % ("config store", STORE, code))
else:
    print("%-14s: %s unchanged" % ("config store", STORE))

# A vault reference has to be the whole field value, so the openai key is stored
# with its `Bearer ` scheme already on it rather than templated around it.
SECRETS = [
    ("anthropic-api-key", "ANTHROPIC_API_KEY", ""),
    ("gemini-api-key", "GEMINI_API_KEY", ""),
    ("openai-api-key", "OPENAI_API_KEY", "Bearer "),
]
secrets_path = BASE + "/config-stores/" + store["id"] + "/secrets"
code, payload = call("GET", secrets_path + "?page%5Bsize%5D=100")
if code != 200:
    die("GET " + secrets_path, code, payload)
have = set(s.get("key") for s in payload.get("data", []))
for key, env_name, prefix in SECRETS:
    if key in have:
        # Values are writeOnly: they never read back, so there is nothing to
        # compare and nothing to update. Rotate by deleting the secret first.
        print("%-14s: %s unchanged" % ("secret", key))
        continue
    value = ENV.get(env_name, "")
    if not value:
        sys.exit("ai-dp-bootstrap: %s is not set in .env" % env_name)
    code, out = call("POST", secrets_path, {"key": key, "value": prefix + value})
    if code not in (200, 201):
        die("POST " + secrets_path, code, out)
    print("%-14s: %s created (%s)" % ("secret", key, code))

reconcile("vault", BASE + "/vaults", VAULT,
          {"name": VAULT, "type": "konnect",
           "description": "Konnect config store holding the three provider API keys.",
           "config": {"config_store_id": store["id"]}})

# --- the three model providers, each reading its key out of the vault -------
PROVIDERS = [
    ("vard-anthropic", "anthropic", "x-api-key", "anthropic-api-key"),
    ("vard-gemini", "gemini", "x-goog-api-key", "gemini-api-key"),
    ("vard-openai", "openai", "Authorization", "openai-api-key"),
]
for name, kind, header, secret in PROVIDERS:
    desired = {
        "display_name": name, "name": name, "type": kind,
        "config": {"auth": {"type": "basic", "params": [], "headers": [
            {"name": header, "value": "{vault://%s/%s}" % (VAULT, secret)}]}},
    }
    # The header value is writeOnly, so the comparison stops at the header name.
    compare = {
        "display_name": name, "name": name, "type": kind,
        "config": {"auth": {"type": "basic", "headers": [{"name": header}]}},
    }
    reconcile("provider", BASE + "/model-providers", name, desired, compare)

# --- the two AI policies ----------------------------------------------------
# A budget no demo run can reach. The point is that the ceiling exists and Kong
# counts tokens against it per consumer, not that anything ever hits it.
reconcile("policy", BASE + "/policies", "vard-token-budget", {
    "display_name": "vard-token-budget", "name": "vard-token-budget",
    "type": "ai-rate-limiting-advanced", "enabled": True,
    "config": {
        "identifier": "consumer", "strategy": "local",
        "policies": [{
            "window_type": "sliding",
            "match": [{"type": "consumer", "partition_by": True}],
            "limits": [{"limit": 200000, "window_size": 3600,
                        "tokens_count_strategy": "total_tokens"}],
        }],
    },
})

# A deny list of one pattern, matched against every role in the conversation.
# `(?i)` is an inline PCRE flag: the policy schema has no case-insensitive
# switch, and the guard compiles its patterns with PCRE.
reconcile("policy", BASE + "/policies", "vard-prompt-guard", {
    "display_name": "vard-prompt-guard", "name": "vard-prompt-guard",
    "type": "ai-prompt-guard", "enabled": True,
    "config": {
        "deny_patterns": ["(?i)ignore\\s+(all\\s+)?(the\\s+)?previous\\s+instructions"],
        "match_all_roles": True, "allow_all_conversation_history": False,
        "llm_format": "openai", "genai_category": "text/generation",
        "rejection_mode": "verbose",
    },
})

# --- inbound auth: the strategy, the consumer, and its key ------------------
reconcile("auth strategy", BASE + "/auth-strategies", "vard-key-auth", {
    "display_name": "vard-key-auth", "name": "vard-key-auth", "type": "key-auth",
    "config": {"key_names": ["apikey"], "key_in_header": True,
               "key_in_query": False, "key_in_body": False,
               "hide_credentials": True},
})

consumer = reconcile("consumer", BASE + "/consumers", CONSUMER, {
    "display_name": CONSUMER, "name": CONSUMER, "type": "api-key", "policies": [],
})

# The key itself. An empty AI_DP_AGENT_KEY means a fresh clone, so one is
# generated here and written under both names: the first is what a human reads,
# the second is what decK substitutes into the request-transformer plugin on the
# three /llm routes. The value is never printed and never leaves this process
# except inside the credential body.
agent_key = ENV.get("AI_DP_AGENT_KEY", "")
if not agent_key:
    agent_key = os.urandom(24).hex()
    write_env({"AI_DP_AGENT_KEY": agent_key, "DECK_AI_DP_AGENT_KEY": agent_key})
    print("%-14s: AI_DP_AGENT_KEY and DECK_AI_DP_AGENT_KEY written to .env" % "agent key")
elif ENV.get("DECK_AI_DP_AGENT_KEY", "") != agent_key:
    write_env({"DECK_AI_DP_AGENT_KEY": agent_key})
    print("%-14s: DECK_AI_DP_AGENT_KEY realigned with AI_DP_AGENT_KEY" % "agent key")

creds_path = BASE + "/consumers/" + consumer["id"] + "/credentials"
if CREDENTIAL in collection(creds_path):
    # The key is writeOnly here too. To rotate it, delete this credential, clear
    # AI_DP_AGENT_KEY in .env, run this script again, then `make enforce`.
    print("%-14s: %s unchanged" % ("credential", CREDENTIAL))
else:
    code, out = call("POST", creds_path, {
        "display_name": CREDENTIAL, "name": CREDENTIAL,
        "type": "api-key", "ttl": 0, "api_key": agent_key})
    if code not in (200, 201):
        die("POST " + creds_path, code, out)
    print("%-14s: %s created (%s)" % ("credential", CREDENTIAL, code))

# --- the three models, last, because they name everything above -------------
# `config.route.model.path_param` is what makes /claude/v1/... select this
# model: the path regex captures a group called `model` and the selector reads
# it, so the caller never sends a model name in the body. `response_streaming:
# deny` keeps every answer buffered, which is what lets the observer on the 3.15
# hop read the token counts out of the response body.
MODELS = [
    ("vard-claude", "claude", "DECK_CLAUDE_MODEL", "claude-sonnet-5",
     "vard-anthropic", {"type": "anthropic", "version": "2023-06-01"}),
    ("vard-gemini", "gemini", "DECK_GEMINI_MODEL", "gemini-3.5-flash",
     "vard-gemini", {"type": "gemini"}),
    ("vard-openai", "openai", "DECK_OPENAI_MODEL", "gpt-5.4-mini",
     "vard-openai", {"type": "openai"}),
]
for name, segment, env_name, fallback, provider, target_config in MODELS:
    desired = {
        "display_name": name, "name": name, "type": "model", "enabled": True,
        "capabilities": ["generate"],
        "formats": [{"type": "openai"}],
        "policies": ["vard-prompt-guard", "vard-token-budget"],
        "access": {"auth_strategies": ["vard-key-auth"]},
        "targets": [{"name": ENV.get(env_name) or fallback, "provider": provider,
                     "config": target_config, "weight": 100,
                     "allow_auth_override": False}],
        "config": {
            "max_request_body_size": 8388608,
            "model": {"name_header": True},
            "response_streaming": "deny",
            "route": {
                "paths": ["~/(?<model>%s)/v1" % segment],
                "model": {"path_param": "model", "values": [segment]},
                "protocols": ["http", "https"], "strip_path": True,
                "preserve_host": False, "request_buffering": True,
                "response_buffering": True, "regex_priority": 0,
                "https_redirect_status_code": 426, "headers": {},
            },
        },
    }
    reconcile("model", BASE + "/models", name, desired)

print("%-14s: gateway %s" % ("entities", os.environ["AI_GW_NAME"]))
PY

# Reached only when every step above returned. Each of them dies on failure rather than
# falling through, so this pair of lines is a report and never an assumption.
echo "ai gateway    : $GW_NAME"
echo "next          : make up   (starts the ai-dp service alongside the gateway)"
