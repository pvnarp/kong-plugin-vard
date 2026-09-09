# Changelog

## 1.0.0: initial release

A Kong Gateway 3.15 plugin that reads the arguments of an MCP `tools/call`, scores the blast
radius of the call, and answers allow, deny, or hold for a human.

- Three verdicts on the tool lane: allow proxies the call, deny answers with a JSON-RPC result
  carrying `isError: true` and a written reason, hold parks the call at the gateway until a
  person approves or denies it at `/approvals`.
- First-match rules over the tool name, dotted paths into `arguments`, and the Kong principal,
  with 13 operators. Every rule carries a reason and a blast-radius score, and can pin the score.
- Observe mode: every call is scored and logged with the verdict it would have received, and
  nothing is blocked. One value flips it to enforce.
- Manifest pinning: each tool's name, description and input schema are hashed on every
  `tools/list`, compared with the pinned digest, and a drifted tool is refused on its next call.
  `GET /approvals/manifest` prints the observed digests, as JSON or as a decK block.
- An approval surface and a live dashboard served by the plugin itself at `/approvals` and
  `/vard`, behind basic auth: pending cards, counters, a decision drawer with the request, the
  response, the `x-vard-*` headers and the score breakdown, and the manifest state per tool.
- Six response headers on every governed call: verdict, score, mode, reason, tags, manifest.
- An observer role for the model lane that meters token usage off Kong AI Gateway answers.
- A recorded 24-call session with a replay tool, a live agent that drives a real model through
  Kong AI Gateway, a mock deploy server with five MCP tools, decK profiles for Konnect, and
  DB-less profiles that run with no licence.
- 438 tests under busted, luacheck clean, both run inside the Kong image.
