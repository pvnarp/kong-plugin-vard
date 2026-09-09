# Security policy

Vard decides whether a tool call proceeds, so a defect in it is a defect in an authorization control.

## Reporting a vulnerability

Report privately through GitHub Security Advisories:
**<https://github.com/pvnarp/kong-plugin-vard/security/advisories/new>**

That form is private to the maintainer. Do not open a public issue, a pull request or a discussion.

Include the `tools/call` body or the HTTP request that triggered it with real argument values
redacted, the `config` block of the plugin instance, the Kong Gateway version, and what happened
instead of the expected verdict. A failing case in `spec/vard/` is the strongest form of report.

Expect an acknowledgement within 3 working days, an assessment carrying a severity and a plan within
10 working days, and a fix or a documented mitigation within 90 days. The advisory is published on the
fix or at 90 days, whichever comes first. This is a single-maintainer project, so those targets are an
intent and not a contract. Disclosure is coordinated, and there is no bounty.

## Supported versions

| Version | Supported |
|---|---|
| 1.0.x | Yes. Security fixes land here. |

## Fail-closed behaviour

In `enforce` mode a governed `tools/call` is refused rather than passed under each condition below.
Every refusal answers HTTP 200 with `result.isError: true` and the `x-vard-*` verdict headers. In
`observe` mode each one is recorded and nothing is blocked.

- No rule matched: `default_tier` decides, and it defaults to `hold`.
- A predicate reads an absent path, or one whose shape moved: held with `<schema-drift>` under `on_missing_path: hold`.
- A rule cannot be evaluated, through an unknown operator, a missing operand or a pattern that does
  not compile: denied with the sentinel `<rule-invalid>`.
- The request body could not be buffered: refused with `<synthetic:unreadable-body>`.
- A JSON-RPC batch arrives on an MCP route: refused with `<synthetic:batch>`.
- The `Mcp-Method` header disagrees with the body: refused with `<synthetic:header-mismatch>`.
- A hold cannot be written to the approval store: refused rather than released.
- The body did not decode to a JSON object: refused with reason `UNPARSEABLE_BODY`.
- The JSON engine is unavailable: refused with reason `ENGINE_UNAVAILABLE`.
- `params.name` is not a string: refused with reason `SCHEMA_DRIFT`.
- Pending approvals are at `hold.max_pending`: refused with reason `HOLD_CAPACITY`.
- An approval token is used, denied, pending, expired, forged or from another node: `STATE_REJECTED`.
- A pinned tool's digest moved, or a pinned tool is no longer offered: refused with reason
  `MANIFEST_DRIFT`. A listed tool that no pin names is refused with `MANIFEST_UNPINNED`.

## Deployment notes

- The approval store is one per-node `lua_shared_dict`. It does not span data planes and does not
  survive a restart, so route the approval surface to a single node and never reload with a hold in flight.
- The approval routes are protected by stock Kong `basic-auth`: no MFA, no TLS in the local demo, no
  rate limit and no signed approval record. Put OIDC and TLS on the route and sign the record before
  this runs anywhere real. Rotate the shipped `approver` password on the first run.
- Any authenticated approver can decide any pending hold. The identity is recorded on the decision;
  it is not assigned in advance.
- The approval route carries `basic-auth` and not the `acl` plugin, so the quarantine kill switch
  covers the agent routes and not the approval surface.
- The `sse` and `mrtr` hold transports are unit-tested only. Use `block` in production.
