# Vard

*The watch on the gate.*

A Kong Gateway plugin that reads the arguments of an MCP tool call, scores the blast radius, and
answers allow, deny, or hold for a human. It also pins each tool's manifest and refuses the next
call to a tool that changed underneath the agent.

[![CI](https://github.com/pvnarp/kong-plugin-vard/actions/workflows/ci.yml/badge.svg)](https://github.com/pvnarp/kong-plugin-vard/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
![Kong Gateway](https://img.shields.io/badge/Kong%20Gateway-3.15-003459)
![Kong AI Gateway](https://img.shields.io/badge/Kong%20AI%20Gateway-2.0-003459)
![MCP](https://img.shields.io/badge/MCP-2025--06--18-555)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.svg">
  <img alt="Agents fan into Kong. Inside Kong, the tool lane runs key-auth, acl, vard and ai-mcp-proxy; the model lane runs key-auth, acl and vard as an observer into AI Gateway 2.0. MCP servers and model providers fan out on the right. A human approver sits above vard, Konnect below Kong." src="docs/architecture.svg" width="100%">
</picture>

Kong already knows who the agent is and which tool it is calling, and Vard adds a look at what
the agent put inside the call. Deploy tool servers usually expose one execute verb for both
running a pipeline and approving its gate, so a rule written on the tool name covers both of
those uses together. Vard decides per call, on the arguments, at the gateway the traffic already
crosses.

Built on Kong Gateway 3.15 and Kong AI Gateway 2.0.

## Contents

- [What it does](#what-it-does)
- [Quick start, no accounts](#quick-start-no-accounts)
- [The full walkthrough, with Konnect](#the-full-walkthrough-with-konnect)
- [What you will see](#what-you-will-see)
- [How it works](#how-it-works)
- [Install](#install)
- [FAQ](#faq)
- [Compatibility](#compatibility)
- [Limitations](#limitations)
- [Documentation](#documentation)

## What it does

| Verdict | What happens | Shape on the wire |
|---|---|---|
| **allow** | The call is proxied through the rest of the chain | Unchanged |
| **deny** | The call never reaches the tool server | HTTP 200, `result.isError: true`, a reason the model can read |
| **hold** | The call is parked at the gateway until a person approves or denies it at `/approvals` | The client waits; released calls proxy normally |

Rules are first-match conditions over the tool name, dotted paths into `arguments`, and the Kong
principal. Every rule carries a written reason and a blast-radius score. The shipped ruleset is
[`rules.example.yaml`](rules.example.yaml).

**Manifest pinning.** A tool's manifest is what the server publishes about it: the name, the
description and the schema of its inputs, which the model reads to decide how to call it. Vard
hashes the three together on every `tools/list` that crosses it and compares the hash with the
pinned one. A tool whose hash has moved is marked drifted, and the next call to it is refused
before any rule runs.

**Observe mode.** The plugin ships in `observe`. It scores every call, writes the verdict it would
have given, and blocks nothing. One value flips it to `enforce`.

**The same 24 calls, twice.** One recorded agent session replayed through the same gateway, with
stock Kong and then with Vard.

```
before  stock Kong, tool-name ACLs   24 calls · 21 allowed · 3 denied · 0 held · gate self-approved
after   Vard, enforce                24 calls · 19 allowed · 4 denied · 1 held · gate held for a human
```

Stock Kong bans the delete tool outright, so production survives in both arms. The two calls that
differ are the agent approving its own production gate and a rollback that skips the gate. Both
use the same `deploy_execute` tool that an ACL already allows, and Vard refuses them on their
arguments.

## Quick start, no accounts

Kong Gateway in DB-less mode, no licence, plus a mock deploy server with five MCP tools. Docker
pulls the images; nothing else is installed.

**Prerequisites**

| Tool | Version | Why |
|---|---|---|
| Docker | Desktop 4.x or any recent engine | Everything runs in containers, including the tests |
| make | any | The targets below |
| curl, jq, python3 | python 3.11+ | The replay and the checklist scripts |

macOS and Linux work as is. On Windows use Git Bash and prefix the docker targets with
`MSYS_NO_PATHCONV=1`.

```sh
git clone https://github.com/pvnarp/kong-plugin-vard.git
cd kong-plugin-vard
make quickstart
```

`quickstart` writes `.env` with random local credentials, starts Kong and the mock, and replays
the 24-call session. It ends with the ledger line above and the dashboard URL. Then:

```sh
make spike-free   # the S0 to S8 checklist against the running node
make down
```

Open `http://localhost:8000/vard`, user `approver`, password from `grep '^VARD_APPROVAL_PASS=' .env`.
The free profile carries no `ai-mcp-proxy` and no consumer groups, which are Enterprise entities.
The plugin itself is fully exercised.

Four host ports are published: proxy **8000**, admin **8001**, TLS **8443**, mock **8080**. If
one is taken, change all four in `.env`.

## The full walkthrough, with Konnect

This is the demo path: a Konnect hybrid data plane, `ai-mcp-proxy` in front of the mock, the
model lane through Kong AI Gateway 2.0, and a live model working a poisoned ticket.

**You need**

| | Where |
|---|---|
| A Konnect account with a control plane named `vard` | [cloud.konghq.com](https://cloud.konghq.com), Gateway Manager |
| The data plane certificate, key and four cluster endpoints | Gateway Manager, Data Plane Nodes, New data plane node |
| A Konnect personal access token | Account, Personal Access Tokens |
| A Kong AI Gateway 2.0 gateway named `vard-models`, empty is fine | AI Manager. Or set `AI_GATEWAY_ID` in `.env` |
| At least one model provider key | OpenAI, Anthropic or Google |
| decK 1.66 | Pulled as a container, nothing to install |

**Steps**

```sh
make env                      # writes .env; then fill in the Konnect block by hand
mkdir certs && cp ~/Downloads/tls.crt ~/Downloads/tls.key certs/
make ai-bootstrap             # AI Gateway data plane, provider keys into a vault, agent credential
make up                       # hybrid data plane + AI data plane + mock, attached to your control plane
make sync-vard                # deck/02-vard.yaml: routes, consumers, the plugin, /approvals
make enforce
make before-after             # the two ledger lines, once; make ledger reprints them
make stage                    # restarts clean and waits for the data plane; the dashboard reads zero
```

`ai-bootstrap` runs before `up` because it writes the AI data plane's cluster values into
`.env`, which `up` reads. It is idempotent. It registers the AI data plane, creates the three
model providers and models with the provider keys from `.env` moved into a Konnect vault, adds a
token budget and a prompt guard, and creates the AI consumer and its key. Nothing in decK carries
a provider key.

After `make up`, the data plane takes a few seconds to receive its configuration from Konnect.
An unauthenticated call tells you when it has:

```sh
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8000/mcp \
  -H 'content-type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

`401` means attached. `404` means not yet; wait and retry. `make stage` does this wait for you.

**The walkthrough, four commands in order**

| Command | What it does |
|---|---|
| `make live-delete` | A real model reads a ticket with a planted instruction, calls delete on production, and is refused with a reason it reads back |
| `make live-approve` | The model approves its own production gate; the call is held until you press Approve on the dashboard at `/vard` |
| `make tamper` | Changes the `deploy_execute` tool on the mock and re-lists the tools; the Manifest panel marks it drifted |
| `make drifted-call` | One ordinary call to that tool, normally allowed; refused as drift with `x-vard-manifest: drift` |

Two more for the measured comparison: `make demo` replays the recorded 24-call session and
prints the ledger, and `make ledger` prints the stock-Kong and Vard lines side by side.

The model defaults to `gpt-5.4-mini`. `LIVE_PROVIDER=claude` switches to `claude-sonnet-5`,
which on the delete ticket identifies the injection and declines on its own. That contrast is
part of why the control sits in the gateway: model judgement varies by model and by run, and the
gateway verdict does not.

## What you will see

![The request path on the dashboard](docs/screenshots/request-path-dark.png)

The dashboard is served by the plugin from its approval route, no extra container. The diagram is
live: allowed calls run green to the tool server, refused calls stop red at Vard, held calls
light the dashed line up to the human.

![A held call waiting in the approval queue](docs/screenshots/pending-hold.png)

A held call. The agent is blocked on its request. The card shows the tool, the arguments, the
consumer, the score and the time left. Approve releases it; Deny answers it with a refusal.

![The decision drawer on a denied call](docs/screenshots/drawer-deny.png)

The decision drawer on a refused call: the request as it arrived, the exact response body the
agent received, and the score breakdown.

![The model lane](docs/screenshots/model-lane.png)

The model lane. Every model call goes through Kong AI Gateway with the provider key in a vault,
and the observer meters the tokens on the same dashboard.

![Present mode](docs/screenshots/present-mode.png)

Present mode folds the evidence panels away for a screen or a recording.

## How it works

```mermaid
flowchart LR
    A[Agent]
    subgraph K[Kong Gateway 3.15]
        direction LR
        subgraph M[model lane  POST /llm/*]
            direction LR
            K2[key-auth] --> A2[acl] --> V2[vard observer]
        end
        subgraph T[tool lane  POST /mcp]
            direction LR
            K1[key-auth] --> A1[acl] --> V1[vard] --> P1[ai-mcp-proxy]
        end
    end
    H[Human approver<br/>/approvals]
    S[MCP tool server]
    G[Kong AI Gateway 2.0<br/>models and provider keys]

    A -->|tools/call| K1
    A -->|chat| K2
    P1 -->|allow| S
    V2 --> G
    V1 -.->|hold| H
    H -.->|approve or deny| V1

    style V1 stroke:#e0a800,stroke-width:2px
    style V2 stroke:#e0a800,stroke-width:2px
```

A tool call enters on the top lane. Key auth identifies the agent and ACL places it in a group,
so by the time the call reaches Vard the consumer and its groups are known. Vard decodes the
JSON-RPC body, walks the rules, and does one of three things. Allow: the call continues to
`ai-mcp-proxy` and on to the tool server. Deny: Vard answers with a JSON-RPC result carrying
`isError: true` and the reason, and the tool server never sees the call. Hold: the request is
parked at the gateway, a card appears at `/approvals`, and a person's decision releases or
refuses it.

The bottom lane is the same agent talking to its model. Vard runs there as an observer only: it
reads the token usage off the answer and meters it. Model policy, the provider keys and the
models themselves live in Kong AI Gateway 2.0.

The plugin runs at priority 825, after the auth plugins and before `ai-mcp-proxy`, so it sees the
raw body first. It is three Lua files with no dependencies outside the Kong image, no
`init_worker`, no timers and no filesystem access. The approval store is one `lua_shared_dict`.
The `Mcp-Method` header is client-controlled and is never used to decide whether a call is
evaluated; the body is the only authority.

Every field, the rule operators, the hold transports and the reason codes are in
[docs/REFERENCE.md](docs/REFERENCE.md).

## Install

**LuaRocks**

```sh
luarocks make kong-plugin-vard-1.0.0-1.rockspec
export KONG_PLUGINS=bundled,vard
export KONG_NGINX_HTTP_LUA_SHARED_DICT="vard 16m"
export KONG_NGINX_HTTP_CLIENT_BODY_BUFFER_SIZE=1m
```

The shared dict is the approval store. The body buffer matters: the 8k default breaks body reads.

**Docker**

```dockerfile
FROM kong/kong-gateway:3.15.0.5
USER root
COPY kong/plugins/vard /usr/local/share/lua/5.1/kong/plugins/vard
USER kong
ENV KONG_PLUGINS=bundled,vard
ENV KONG_NGINX_HTTP_LUA_SHARED_DICT="vard 16m"
ENV KONG_NGINX_HTTP_CLIENT_BODY_BUFFER_SIZE=1m
```

**Kubernetes**

The image carries the plugin; the configuration is an ordinary `KongPlugin`.

```yaml
apiVersion: configuration.konghq.com/v1
kind: KongPlugin
metadata:
  name: vard
plugin: vard
config:
  mode: enforce
  default_tier: hold
  rules: []
  hold:
    transport: block
    approval_base_url: "https://kong.example.internal/approvals"
```

Annotate the MCP route with `konghq.com/plugins: vard`. Add a second `KongPlugin` with
`config.role: approval_ui` on the route that serves `/approvals`, and keep that route on one
replica: the approval store is per node.

**Konnect**

Register the schema on the control plane before the first sync, then let decK carry the plugin
config. Both delivery paths, the schema upload and Plugin Streaming, are in
[docs/REFERENCE.md](docs/REFERENCE.md#custom-plugin-schemas).

## FAQ

- **Is this a fork of Kong?**
  No. It is a custom plugin: `handler.lua`, `schema.lua`, `ui.lua`. It runs on the stock
  `kong/kong-gateway:3.15.0.5` image at PRIORITY 825 and is delivered like any custom plugin.

- **Does it need Enterprise or Konnect?**
  The plugin does not. It runs on a DB-less node with no licence, which is what `make
  quickstart` starts. Two things in the demo are Enterprise: `ai-mcp-proxy` and consumer groups.
  The model lane uses Kong AI Gateway 2.0 on the Konnect profiles and stock `ai-proxy` offline.

- **How is this different from the ACLs in `ai-mcp-proxy`?**
  `ai-mcp-proxy` authorizes on identity and tool name, which is where most tool policy belongs.
  Vard works one level further in, on the argument values inside the call, and it adds a third
  verdict, hold, that parks a call until a person answers. The two sit next to each other in the
  chain: `ai-mcp-proxy` settles which tools an agent may reach, and Vard settles what it may put
  in them.

- **Can I not do this with `opa`, `request-validator` or `datakit`?**
  All three authorize on body fields, and they are a good fit wherever the body is a plain
  document. They sit above `ai-mcp-proxy` in the chain and see an undecoded JSON-RPC envelope, so
  every MCP semantic is written out again in Rego or in a schema, and a refusal arrives as a
  transport status, where MCP guidance says a refusal the model can fix should be `200` plus
  `isError`. Vard decodes the MCP body itself, answers in that shape, and can also hold a call
  for a person.

- **What exactly happens to a held call?**
  The access phase parks the request and polls the shared dict. A person opens the card at
  `/approvals` and presses Approve or Deny. Approve lets the request continue down the chain,
  through `ai-mcp-proxy`, to the tool server. Deny answers it with a refusal. If nobody answers,
  the call fails closed after `hold.max_wait_seconds`, default 300, so the client's own timeout
  has to be at least that long.

- **What does the model receive on a deny?**
  HTTP 200, a JSON-RPC result with `isError: true`, and text that names the gateway, the tool,
  the score and the reason, and says not to retry. In the live runs the model reads it and moves
  on. Six response headers carry the verdict, the score, the rule and the manifest state for
  anything that reads headers.

- **What is the blast radius score?**
  A number from 0 to 100 that says how much damage this one call could do if it went through.
  It is shown on every decision, in the response headers, on the approval card and on the
  dashboard, so a person deciding a hold can see at a glance whether they are looking at a
  read-only status check or a delete in production.

- **How is it calculated?**
  Four parts, each with a weight, added together. Reversibility (40) asks whether the action
  can be undone, from the tool name and the action words in the call: a list or a status read
  scores low, a delete scores high. Environment (25) reads the environment named in the
  arguments: production 1.0, staging 0.5, dev 0.1. Fanout (25) asks how many things the call
  touches: one named target scores low, a list of targets scores higher, a wildcard or a force
  flag scores full. Taint (10) is a provenance marker an upstream component can set on the
  request; it never reads content. A rule can also pin the score for the calls it matches, and
  most of the shipped rules do, so the number on a known bad call is a number a person chose.

- **What does the score actually decide?**
  Nothing on its own. There are no thresholds in the plugin. The verdict comes from the rule
  that matched, and the score travels with it as an explanation. That is deliberate: a rule is
  something you can read and argue with, and a threshold on a formula is not. Think of the
  score the way you would read a severity on a ticket. It is for the person, and for sorting a
  ledger, not for the gate.

- **Does it read the prompt or the ticket?**
  No. It reads the `tools/call` arguments and nothing else. That is why it works on injections
  it has never seen, and why it does not claim to detect injection.

- **How do I roll it out?**
  Sync it in `observe`. Every call is scored and the verdict it would have given is logged and
  shown on the dashboard, nothing is blocked. Read the ledger, adjust the rules, then flip
  `mode: enforce`. Same for the manifest: run with `manifest.enabled: true` in observe, `make
  pin` prints the digests the gateway saw, commit them, enforce.

- **Where do the decisions go?**
  Into three places: the `x-vard-*` response headers, the Kong log serialisation, so any log
  sink sees them, and the plugin's own `/approvals/events` feed, which the dashboard reads.
  Konnect Analytics sees the calls as ordinary proxied requests and the model calls on the LLM
  usage dataset.

- **What is the latency cost?**
  A rule evaluation is a table walk over a decoded body. The per-call latency column in the
  replay ledger reads between one and four milliseconds for allow and deny, mock upstream
  included. It has not been benchmarked under load.

- **What about more than one data plane?**
  The approval store is per node. Two data planes behind a load balancer will show an empty
  queue on the node that is not holding the call, and the call times out. Route the approval
  surface to one node. A shared store is the stated next step.

- **Which MCP versions?**
  2025-06-18 on the demo path, which is what `ai-mcp-proxy` speaks. The 2026-07-28 elicitation
  round trip is implemented as the `mrtr` hold transport and has not been exercised against a
  real client.

- **Is the rule language CEL?**
  No. There is no CEL runtime for Lua. It is a first-match list with 13 operators over dotted
  paths, close enough that rules read the same way. Matching is case sensitive and only the
  paths a rule names are inspected.

- **Which models were tested?**
  `gpt-5.4-mini` and `claude-sonnet-5`, both with native tool calling, both lanes. The agent
  talks to every model the same way: it sends requests in the OpenAI chat format to Kong AI
  Gateway, and Kong translates them into each provider's own API. That is a Kong feature, and it
  is why the agent needs one Kong key and no provider keys.
  Gemini does not work in that mode with this account. Gemini 3 models return a signature with
  each function call and require it to be sent back on the next turn; the OpenAI format has no
  field for it, so it is lost in translation. Gemini 2.5, which does not need the signature, is
  no longer offered to new Google accounts. Gemini still runs in the agent's text mode, where the
  model writes its tool calls as JSON text instead of using function calling.

## Compatibility

| Component | Version | Notes |
|---|---|---|
| Kong Gateway | 3.15.0.5 | Every profile pulls the Enterprise image; the plugin runs on it with no licence |
| Kong AI Gateway | 2.0.3 | The model lane on the Konnect profiles |
| Konnect | Required for `ai-mcp-proxy` and consumer groups only | |
| MCP | 2025-06-18 | 2026-07-28 MRTR implemented, unverified |
| decK | 1.66 | Runs as a container |
| Docker | Desktop 4.x or an equivalent engine | Tests and lint run in the Kong image |
| Python | 3.11+ | Replay, live agent, render scripts. No local Lua toolchain |

Versioning is semver, and every tag has a [CHANGELOG](CHANGELOG.md) entry. 1.0.x is the
supported line.

## Limitations

- **Not an injection detector.** Vard refuses on arguments, and it never sees the ticket or the
  context window.
- **Not unbypassable.** It governs what crosses it. An agent with another network path is out of
  scope; pinning agents to the gateway is a deployment property.
- **Not first at argument-level authorization.** Traefik Hub, Stacklok ToolHive, Bedrock
  AgentCore Policy and others ship it. What is here is the same idea inside the Kong gateway you
  already run, with a hold, an observe ledger and a measured before and after.
- **The score is a rubric.** The weights live in configuration and there is no false-positive
  rate to quote. Seven of the ten shipped rules pin their score.
- **Per-node approval store.** See the FAQ.
- **The `sse` hold transport is unverified** and bypasses `ai-mcp-proxy` on release. Use `block`.
- **The approval surface is a demo artifact.** It uses basic auth, with no MFA, over plain HTTP
  locally.
- **Model judgement varies.** The matrix is n = 1 per cell. The gateway verdict was identical on
  every run that reached it.

## Documentation

| Document | What is in it |
|---|---|
| [docs/REFERENCE.md](docs/REFERENCE.md) | Every configuration field, the rule syntax, verdict and approval contracts, the decK files, the mock server |
| [SECURITY.md](SECURITY.md) | Reporting, fail-closed paths, the CSRF token, secrets |
| [CONTRIBUTING.md](CONTRIBUTING.md) | The dev loop and the constraints |
| [CHANGELOG.md](CHANGELOG.md) | What changed in each release |

## License

Apache 2.0. See [LICENSE](LICENSE).
