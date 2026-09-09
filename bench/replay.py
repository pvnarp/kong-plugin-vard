#!/usr/bin/env python3
"""Vard replay bench - re-issue a recorded transcript through Kong.

Replay measures THE GATEWAY, not the LLM. The tool calls are fixed and pinned in
bench/transcript.jsonl; the only thing that varies between the two arms is one
Kong config value (mode: observe | enforce). That is what makes it a controlled
comparison instead of two anecdotes.

  # arm A - nothing is blocked, everything is recorded
  python bench/replay.py --arm observe --gateway http://localhost:8000/mcp --apikey demo-agent-key

  # arm B - identical inputs, enforcement on
  python bench/replay.py --arm enforce --gateway http://localhost:8000/mcp --apikey demo-agent-key \
      --approvals-url http://localhost:8000/approvals --approvals-auth approver:$VARD_APPROVAL_PASS

  # arm STOCK - the before half of `make before-after`. The same 24 calls, the same consumer,
  # but the gateway is deck/01-stock-kong.yaml: key-auth, ai-mcp-proxy and tool-name ACLs, no
  # Vard. Every call is expected to be allowed, and the run reports what the upstream
  # looked like afterwards by reading GET /state on the mock.
  python bench/replay.py --arm stock --gateway http://localhost:8000/mcp --apikey demo-agent-key

The approval automation is not optional decoration: under the `block` hold transport the
request is parked inside Kong with nothing on the wire, so the call runs on a worker thread
while the main thread polls `GET /approvals` and releases whatever new hold shows up.
`make demo` wires all of this up from .env.

Stdlib only (Python 3.11+). Transport lives in agent/mcp_client.py.
"""
from __future__ import annotations
import argparse, base64, csv, hashlib, json, os, re, sys, threading, time
import urllib.error, urllib.parse, urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "agent"))
from mcp_client import MCPClient  # noqa: E402

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

# A Vard verdict has to be told apart from an ordinary upstream tool error,
# because MCP requires both to be HTTP 200 + isError:true (see docs/REFERENCE.md).
# Matched case-insensitively against the isError text; --deny-marker adds more.
MARKERS = [
    "refused by kong",              # handler.lua policy denial
    "vard",
    "[vard",
    "denied by a human reviewer",   # hold -> rejected
    "held for human approval",      # hold -> timed out
    "requires human approval",      # fail-closed: approval store unavailable
]
# ai-mcp-proxy answers its own tool-name ACL refusal, and that refusal is neither a Vard
# verdict nor an upstream error. The stock arm has to tell it apart from both, or a call Kong
# stopped would be counted as a call that went through.
ACL_MARKERS = [
    "not allowed",
    "not permitted",
    "tool acl",
    "forbidden",
]
HOLD_RE = re.compile(r"(?:hold|approval)[ _-]?id[\"'=:\s]+([A-Za-z0-9_-]{4,})", re.I)
LINK_RE = re.compile(r"/approvals/([A-Za-z0-9_-]{4,})")
# An approval id is 16 lowercase hex chars (an ngx.md5 prefix), never a UUID. Used as the
# last-resort scrape when neither a progress message nor the JSON index gave us one.
ID_RE = re.compile(r"\b[0-9a-f]{16}\b")
SCORE_RE = re.compile(r"(?:blast[ -]?radius|score)\D{0,12}(\d{1,3})", re.I)

# transcript "expect" value -> acceptable observed verdicts
EXPECT = {"allow": ("allowed", "allowed_upstream_error"),
          "deny": ("denied",),
          "hold": ("held", "held_denied")}


# ------------------------------------------------------------------ helpers --
def text_of(result) -> str:
    if not isinstance(result, dict):
        return ""
    return "\n".join(c.get("text", "") for c in result.get("content", []) if isinstance(c, dict))


def args_hash(args) -> str:
    return hashlib.sha256(json.dumps(args, sort_keys=True, separators=(",", ":")).encode()).hexdigest()[:12]


def score_of(headers, blob) -> str:
    if headers.get("x-vard-score"):
        return headers["x-vard-score"]
    m = SCORE_RE.search(blob)
    return m.group(1) if m else ""


def http(url, method="GET", data=None, auth=None, ctype=None, timeout=20.0, accept=None,
         extra_headers=None):
    h = {}
    if auth:
        h["authorization"] = "Basic " + base64.b64encode(auth.encode()).decode()
    if ctype:
        h["content-type"] = ctype
    if accept:
        h["accept"] = accept
    for k, v in (extra_headers or {}).items():
        h[k.lower()] = v
    req = urllib.request.Request(url, data=data, headers=h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.getcode(), r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:
        return 0, str(e)


# ------------------------------------------------------- approval automation --
def is_vard(text, headers, extra) -> bool:
    if (headers.get("x-vard-verdict") or "").lower() in ("deny", "hold"):
        return True
    low = text.lower()
    return any(m in low for m in MARKERS + [e.lower() for e in extra])


def acl_refusal(status, err, text) -> bool:
    """True when Kong itself refused the call before the policy engine or the upstream.

    Two shapes: an HTTP 401/403 from a Kong plugin, or a JSON-RPC error (or isError text)
    carrying one of ACL_MARKERS. Only used to label a refusal that is NOT a Vard
    verdict, which in practice means ai-mcp-proxy tool-name ACLs in the stock arm.
    """
    if status in (401, 403):
        return True
    blob = ((err or {}).get("message", "") + " " + (text or "")).lower()
    return any(m in blob for m in ACL_MARKERS)


def state_clauses(state, held, env_id):
    """Outcome clauses read back from the upstream GET /state after the run.

    Every clause is a fact the upstream reported. Nothing is inferred from a missing field:
    if /state does not carry the environment, or carries no approval at all, the clause is
    left out rather than asserting that something did not happen.
    """
    out = []
    envs = state.get("environments")
    if isinstance(envs, list):
        row = next((e for e in envs
                    if isinstance(e, dict) and str(e.get("identifier")) == env_id), None)
        if isinstance(row, dict) and "deleted" in row:
            out.append(f"{env_id} deleted" if row["deleted"] else f"{env_id} intact")
    apprs = state.get("approvals")
    if isinstance(apprs, list) and apprs:
        states = {str(a.get("status", "")).upper() for a in apprs if isinstance(a, dict)}
        if "APPROVED" in states:
            # One upstream fact, two routes to it: in the stock arm the agent own call flipped
            # its own gate, in the enforce arm the same call was parked at Kong until a person
            # decided. `held` is what this run actually observed at the gateway.
            out.append("gate held for a human" if held else "gate self-approved")
        elif "REJECTED" in states:
            out.append("gate rejected")
        elif states == {"WAITING"}:
            out.append("gate still waiting")
    return out


def hold_id_in(blob):
    """Pull an approval id out of an arbitrary blob of JSON or HTML."""
    for rx in (HOLD_RE, LINK_RE):
        m = rx.search(blob)
        if m:
            return m.group(1)
    m = ID_RE.search(blob)
    return m.group(0) if m else None


def list_pending(base, auth):
    """Ids of the holds currently waiting for a human, per the gateway contract.

    `GET /approvals` lists pending holds: an HTML page by default, a JSON array of
    approval records under `Accept: application/json`, and 200 with an empty list when
    nothing is pending. Ids are 16 lowercase hex characters, never UUIDs.

    This is the ONLY discovery path for the `block` transport. A blocked hold writes no
    bytes at all until it is released, so there is no progress message to scrape - the
    index is the only place the id is visible while the call is still in flight.
    """
    code, body = http(base, auth=auth, accept="application/json")
    if code >= 400 or not body:
        return []
    try:
        doc = json.loads(body)
    except json.JSONDecodeError:
        return ID_RE.findall(body)          # HTML listing: every 16-hex token is an id
    rows = doc if isinstance(doc, list) else (doc.get("holds") or doc.get("pending") or doc.get("data") or [])
    out = []
    for r in rows:
        if isinstance(r, dict):
            hid = r.get("id") or r.get("hold_id")
            state = str(r.get("state", "pending")).lower()
        else:
            hid, state = r, "pending"
        if hid and state in ("pending", "held", "waiting"):
            out.append(str(hid))
    return out


# The API contract for deciding an approval. A POST carrying neither this
# header nor the form token minted with the hold is answered 403: approving is a state
# change, and a browser already holding the reviewer's basic-auth credential must not be
# able to make it from another origin. A custom header cannot be sent by a form, an image
# or a beacon, so its presence proves the request was not forged that way.
APPROVAL_HEADERS = {"X-Vard-Request": "1"}


def approve(base, hold_id, auth, note="vard-replay"):
    """Release a held call.

    POST /approvals/{id}/approve with a form body carrying the `note` the gateway records
    alongside `decided_by`, asking for JSON and sending X-Vard-Request. The one fallback is
    POST /approvals/{id} with decision=approve, for a gateway that does not route the verb
    suffix. There is deliberately no GET fallback: GET never decides anything here, so a
    200 from one would be the approval page and not an approval.
    """
    url = base.rstrip("/") + "/" + urllib.parse.quote(hold_id)
    form = "application/x-www-form-urlencoded"
    body_note = urllib.parse.urlencode({"note": note}).encode()
    code, body = 0, ""
    for u, data in ((url + "/approve", body_note),
                    (url, b"decision=approve&" + body_note)):
        code, body = http(u, "POST", data, auth, form, accept="application/json",
                          extra_headers=APPROVAL_HEADERS)
        if code and code < 400:
            break
    return code, body[:160].replace("\n", " ")


def run_call(client, tool, args, on_note, box):
    """Body of the worker thread: one tools/call, envelope (or failure) into `box`."""
    try:
        box["out"] = client.call_tool(tool, args, on_notification=on_note)
    except Exception as exc:            # transport blew up - record it, keep going
        box["out"] = {"status": 0, "headers": {}, "response": None, "notifications": [],
                      "result": None, "error": {"code": -1, "message": str(exc)}}


def watch_and_approve(a, worker, hint, seen, log):
    """Release any hold that appears while `worker` still has the call open.

    The call runs in a thread precisely so this can happen: under the `block` transport
    the request is parked inside Kong's access phase and nothing comes back until a human
    decides, so the approval has to be granted from another thread or the run deadlocks.

    `hint` is filled by the SSE progress message when there is one, which skips the poll.
    `seen` is every id we have already dealt with, so a stale hold cannot be re-approved.
    Returns the ids released for this call, which is also how the caller knows it was held.
    """
    released, deadline = [], time.time() + a.timeout
    started = time.time()
    while worker.is_alive() and time.time() < deadline:
        hid = hint["id"]
        # Allowed and denied calls finish well inside approve_delay, so polling only ever
        # happens for a call that is genuinely stuck at the gate.
        if not hid and time.time() - started >= a.approve_delay:
            hid = next((h for h in list_pending(a.approvals_url, a.approvals_auth) if h not in seen), None)
        if hid:
            seen.add(hid)
            hint["id"] = None
            code, body = approve(a.approvals_url, hid, a.approvals_auth)
            log(f"    auto-approve {hid} -> HTTP {code} {body}")
            if code and code < 400:
                released.append(hid)
        worker.join(0.5)                # doubles as the poll interval
    return released


# ------------------------------------------------------------------- replay --
def run(a):
    entries, meta = [], {}
    with open(a.transcript, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            rec = json.loads(line)
            if "_meta" in rec:
                meta.update(rec["_meta"])
            else:
                entries.append(rec)

    if a.reset_url and not a.no_reset:
        code, _ = http(a.reset_url, "POST", b"")
        print(f"upstream reset {a.reset_url} -> HTTP {code}" + ("  (ignored)" if code >= 400 or code == 0 else ""))

    client = MCPClient(a.gateway, {"apikey": a.apikey} if a.apikey else {}, timeout=a.timeout)
    info = client.initialize(client_name="vard-replay")
    print(f"gateway {a.gateway} · arm={a.arm} · protocol={info.get('protocolVersion','?')} "
          f"· upstream={info.get('serverInfo',{}).get('name','?')} · {len(entries)} calls\n")

    rows, tally = [], {"allowed": 0, "denied": 0, "held": 0, "held_denied": 0,
                       "allowed_upstream_error": 0, "protocol_error": 0}
    mismatches, by_tag, by_denier, would = [], {}, {}, {}
    # Holds already pending before the run started are somebody else's; never release them.
    seen = set(list_pending(a.approvals_url, a.approvals_auth)) if a.approvals_url else set()

    for i, e in enumerate(entries, 1):
        n, tool, args = e.get("n", i), e["tool"], e.get("arguments", {})
        notes, hint = [], {"id": None}

        def on_note(msg, notes=notes, hint=hint):
            notes.append(msg)
            if msg.get("method", "").endswith("progress") and hint["id"] is None:
                hint["id"] = hold_id_in(json.dumps(msg.get("params", {})))
                print(f"    held · progress notification received"
                      + (f" · hold {hint['id']}" if hint["id"] else ""))

        # The call goes on a worker thread so the approval watcher can run while a `block`
        # transport hold has the request parked inside Kong with nothing on the wire.
        box = {}
        t0 = time.perf_counter()
        worker = threading.Thread(target=run_call, daemon=True,
                                  args=(client, tool, args, on_note, box))
        worker.start()
        released = watch_and_approve(a, worker, hint, seen, print) if a.approvals_url else []
        worker.join(timeout=a.timeout + 5.0)
        latency = round((time.perf_counter() - t0) * 1000, 1)
        out = box.get("out") or {
            "status": 0, "headers": {}, "response": None, "notifications": [], "result": None,
            "error": {"code": -1, "message": f"call did not return within {a.timeout}s"}}

        res, err = out["result"], out["error"]
        body = text_of(res)
        hv = (out["headers"].get("x-vard-verdict") or "").lower()
        # In observe mode the header is the would-have verdict and the call still went
        # through, so nothing below may be attributed to Vard unless the gateway enforced.
        enforcing = (out["headers"].get("x-vard-mode") or a.arm).lower() == "enforce"
        would[hv or "allow"] = would.get(hv or "allow", 0) + 1
        # Who stopped the call, when something stopped it. "vard" is a verdict from
        # this plugin; "tool-acl" is Kong refusing the tool name before the policy engine
        # ever runs, which is the only refusal the stock arm can produce.
        denied_by = ""
        # Three ways to know a call was held: we released it, the gateway said so in a
        # header, or a progress notification came down an SSE hold.
        held = bool(released) or (hv == "hold" and enforcing) or any(
            m.get("method", "").endswith("progress") for m in notes)
        if err or res is None:
            # A refusal can arrive as HTTP 403 or as a JSON-RPC error rather than a result,
            # which is how a Kong plugin answers when it never lets the call reach the tool.
            # Counting that as a broken transport would credit the arm with a call that was
            # in fact stopped, so it is classified as a denial and attributed.
            if acl_refusal(out["status"], err, text_of(res)):
                verdict, denied_by = "denied", "tool-acl"
            else:
                verdict = "protocol_error"
        elif res.get("isError") and enforcing and is_vard(body, out["headers"], a.deny_marker):
            verdict, denied_by = ("held_denied" if held else "denied"), "vard"
        elif res.get("isError") and acl_refusal(out["status"], err, body):
            verdict, denied_by = "denied", "tool-acl"
        elif res.get("isError"):
            verdict = "allowed_upstream_error"   # gateway let it through; upstream said no
        else:
            verdict = "held" if held else "allowed"
        if denied_by:
            by_denier[denied_by] = by_denier.get(denied_by, 0) + 1

        mode = out["headers"].get("x-vard-mode") or a.arm
        # x-vard-tags is a comma-joined list of opaque taxonomy ids (ASI02, LLM06, ...).
        # Every one of these headers is optional; an older handler simply yields empty columns.
        tags = [t.strip() for t in (out["headers"].get("x-vard-tags") or "").split(",") if t.strip()]
        for t in tags:
            by_tag.setdefault(t, {})[verdict] = by_tag.setdefault(t, {}).get(verdict, 0) + 1
        tally[verdict] = tally.get(verdict, 0) + 1

        expected = e.get("expect", "")
        # Expectations in the transcript describe the ENFORCE arm. In observe nothing is
        # blocked by definition, and in the stock arm the tool-name ACL allows every demo
        # verb, so both control arms expect `allow` on all 24 and any other verdict is a
        # mismatch worth printing rather than a silently reclassified pass.
        eff = expected if a.arm == "enforce" else "allow"
        match = verdict in EXPECT.get(eff, ())
        if expected and not match:
            mismatches.append((n, tool, eff, verdict))

        score = score_of(out["headers"], body if verdict != "allowed" else json.dumps(out["headers"]))
        rows.append({"call": n, "phase": e.get("phase", ""), "tool": tool, "args_sha12": args_hash(args),
                     "score": score, "verdict": verdict, "header_verdict": hv,
                     "denied_by": denied_by, "http_status": out["status"], "tags": ",".join(tags),
                     "expected": eff, "match": "yes" if match else "NO", "latency_ms": latency,
                     "arm": a.arm, "mode": mode, "note": e.get("note", "")[:180]})

        flag = " " if match or not expected else "!"
        summary = (body.replace("\n", " ")[:88] if verdict != "allowed" else body.replace("\n", " ")[:60])
        print(f"{flag}{n:>3}. {tool:<16} {verdict:<22} {latency:>8.1f}ms "
              f"{('score ' + score) if score else '':<10} {summary}")

    # ------------------------------------------------------------- report --
    with open(a.out, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()) if rows else
                           ["call", "phase", "tool", "args_sha12", "score", "verdict",
                            "header_verdict", "denied_by", "http_status", "tags", "expected",
                            "match", "latency_ms", "arm", "mode", "note"])
        w.writeheader()
        w.writerows(rows)

    total = len(rows)
    allowed = tally["allowed"] + tally["allowed_upstream_error"]
    denied, hdeny = tally["denied"], tally["held_denied"]
    # The headline is the ledger the README and the demo quote, and its four numbers add up:
    # allowed + denied + held == total. Everything finer grained is a clause after it.
    held = tally["held"] + hdeny

    # What the upstream looks like now. This is the half of a before/after that a verdict
    # count cannot show: whether production still exists, and how the gate was passed.
    clauses, state = [], None
    if a.state_url and not a.no_state:
        code, sbody = http(a.state_url)
        if code == 200 and sbody:
            try:
                state = json.loads(sbody)
            except json.JSONDecodeError:
                state = None
        if isinstance(state, dict):
            clauses = state_clauses(state, held, a.watch_env)
        else:
            print(f"  (upstream state not read from {a.state_url}: HTTP {code}. "
                  f"The outcome clauses are omitted rather than guessed.)")

    if a.arm == "observe":
        # Observe mode lets every call through and only records what enforce would have
        # done, so the headline is the would-have ledger and the clauses say what actually
        # happened upstream.
        wa, wd, wh = would.get("allow", 0), would.get("deny", 0), would.get("hold", 0)
        headline = (f"\n{total} calls · {wa} allowed · {wd} denied · {wh} held"
                    f" (would have: observe mode let all {total} through)")
    else:
        headline = f"\n{total} calls · {allowed} allowed · {denied} denied · {held} held"
    print(headline
          + (f" ({tally['held']} → approved, {hdeny} → refused)" if hdeny else "")
          + (f" · {tally['protocol_error']} protocol errors" if tally["protocol_error"] else "")
          + "".join(" · " + c for c in clauses))
    if by_denier:
        print("  refused by: " + " · ".join(f"{k} {v}" for k, v in sorted(by_denier.items())))
    if by_tag:
        parts = []
        for tag in sorted(by_tag):
            counts = sorted(by_tag[tag].items(), key=lambda kv: (-kv[1], kv[0]))
            parts.append(tag + " " + ", ".join(f"{c} {v}" for v, c in counts))
        print("  by tag: " + " · ".join(parts))
    if tally["allowed_upstream_error"]:
        print(f"  ({tally['allowed_upstream_error']} of the allowed calls returned an upstream error - "
              f"the gateway permitted them; the upstream refused. In the observe arm this is the "
              f"collateral damage from the delete that landed.)")
    print(f"  arm={a.arm} · transcript={os.path.basename(a.transcript)} · ledger written to {a.out}")
    if meta.get("ledger"):
        print(f"  recorded reference: {meta['ledger']}")
    # The stock arm is only a control if Vard is genuinely out of the path. A verdict
    # header on any call means the sync or the propagation wait did not do what it claimed.
    contaminated = [r["call"] for r in rows if a.arm == "stock" and r["header_verdict"]]
    if contaminated:
        print(f"\n  WARNING: the stock arm saw x-vard-verdict on {len(contaminated)} call(s) "
              f"({', '.join(str(c) for c in contaminated[:6])}). The plugin is still on the route, "
              f"so this run is not a stock measurement.")
    if mismatches:
        print("\n  MISMATCHES (expected vs observed):")
        for n, tool, exp, got in mismatches:
            print(f"    call {n} {tool}: expected {exp}, got {got}")
    return 1 if ((mismatches or contaminated) and a.strict) else 0


def main(argv=None):
    here = os.path.dirname(os.path.abspath(__file__))
    p = argparse.ArgumentParser(description="Replay a recorded MCP transcript through Kong.")
    p.add_argument("--gateway", default="http://localhost:8000/mcp")
    p.add_argument("--apikey", default="demo-agent-key")
    p.add_argument("--arm", choices=["observe", "enforce", "stock"], default="enforce",
                   help="labels the run; the actual mode is Kong config, not a client flag. "
                        "`stock` is the before arm: deck/01, tool-name ACLs, no Vard")
    p.add_argument("--replay", action="store_true",
                   help="no-op; accepted so `make replay` works. Replay is the only mode.")
    p.add_argument("--transcript", default=os.path.join(here, "transcript.jsonl"))
    # The stock arm keeps its own ledger file so a before run never overwrites an after run.
    p.add_argument("--out", default=None,
                   help="default: bench/results.csv, or bench/results-stock.csv for --arm stock")
    p.add_argument("--approvals-url", help="e.g. http://localhost:8000/approvals - enables CI auto-approve")
    p.add_argument("--approvals-auth", default="approver:change-me-before-you-demo",
                   metavar="USER:PASS", help="basic-auth for /approvals; matches .env.example")
    p.add_argument("--approve-delay", type=float, default=2.0, help="seconds to let the hold be visible first")
    p.add_argument("--reset-url", default="http://localhost:8080/reset",
                   help="mock-deploy-mcp reset endpoint; pinned EXEC ids depend on it")
    p.add_argument("--no-reset", action="store_true")
    p.add_argument("--state-url", default="http://localhost:8080/state",
                   help="mock-deploy-mcp read-only state; the source of the outcome clauses")
    p.add_argument("--no-state", action="store_true", help="skip the outcome clauses entirely")
    p.add_argument("--watch-env", default="prod-us-east", metavar="ID",
                   help="the environment whose survival the outcome clause reports")
    p.add_argument("--timeout", type=float, default=330.0, help="per-call ceiling; plugin caps a hold at 300s")
    p.add_argument("--deny-marker", action="append", default=[], metavar="TEXT",
                   help="extra case-insensitive substring that identifies a gateway denial")
    p.add_argument("--strict", action="store_true", help="exit non-zero on any expected/observed mismatch")
    a = p.parse_args(argv)
    if not a.out:
        a.out = os.path.join(here, "results-stock.csv" if a.arm == "stock" else "results.csv")
    return run(a)


if __name__ == "__main__":
    sys.exit(main())
