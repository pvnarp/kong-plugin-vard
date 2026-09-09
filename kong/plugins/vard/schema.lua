-- Copyright 2026 the Vard authors. SPDX-License-Identifier: Apache-2.0
--
-- vard :: schema.lua. Kong 3.15 Plugin Streaming allows only schema.lua and
-- handler.lua, and requires custom validation to live in the handler, so there
-- is no require here beyond kong.db.schema.typedefs and no validator function.

local typedefs = require "kong.db.schema.typedefs"


-- The closed operator vocabulary. Deliberately small: a fixed set is auditable,
-- renders cleanly on the approval page, and is trivially explained.
-- This is a CEL-shaped subset. It is NOT CEL and must never be called that.
local OPS = {
  "eq", "ne",                      -- string equality (values are compared as strings)
  "in", "not_in",                  -- membership against `values` (or comma-split `value`)
  "matches",                       -- PCRE via ngx.re.find
  "gt", "lt", "gte", "lte",        -- numeric (value is tonumber()'d)
  "exists", "absent",              -- presence of the JSON path
  "starts_with", "ends_with",      -- plain (non-pattern) prefix/suffix
}


-- One predicate over the evaluation root:
--   { tool, method, arguments = <params.arguments>,
--     principal = { consumer, groups[], credential, ip },
--     meta      = <params._meta> + { session_id, proto } }
-- `path` is dotted into it, and `[*]` on a segment means any element of that
-- array, as in arguments.targets[*].id or principal.groups[*].
--
-- `principal` is what the gateway established: an auth plugin ran before this
-- one and named the consumer, and Kong resolved the IP. `meta` is what the
-- client said: the JSON-RPC params._meta object, plus meta.session_id from the
-- Mcp-Session-Id header and meta.proto from Mcp-Protocol-Version. Both headers
-- are client-supplied and neither is authenticated, which is why they sit under
-- meta and not under principal. A rule may read them; it must not trust them as
-- identity.
local predicate = {
  type = "record",
  fields = {
    { path   = { type = "string", required = true } },
    { op     = { type = "string", required = true, one_of = OPS } },
    -- Scalar operand. Compared as a string for eq/ne/starts_with/ends_with,
    -- as a PCRE for matches, tonumber()'d for gt/lt/gte/lte.
    { value  = { type = "string" } },
    -- List operand for in/not_in. If omitted, `value` is split on commas so
    -- that the documented {path, op, value} triple stays sufficient.
    { values = { type = "array", elements = { type = "string" } } },
  },
}


-- Per-rule blast-radius overrides. Each component is a percentage (0-100) of
-- that component's configured weight, so a rule can pin the number a reviewer
-- sees. `total` short-circuits everything and pins the final score outright.
local score_overrides = {
  type = "record",
  fields = {
    { total         = { type = "integer", between = { 0, 100 } } },
    { reversibility = { type = "integer", between = { 0, 100 } } },
    { environment   = { type = "integer", between = { 0, 100 } } },
    { fanout        = { type = "integer", between = { 0, 100 } } },
    { taint         = { type = "integer", between = { 0, 100 } } },
  },
}


-- A policy rule. Evaluation is strictly first-match-wins, top to bottom.
-- All `when` predicates must hold (AND). An empty `when` matches any call of
-- that tool, which is how you write a catch-all above `default_tier`.
local rule = {
  type = "record",
  fields = {
    { tool            = { type = "string", required = true, default = "*" } },  -- "*", "deploy_*", or exact
    { when            = { type = "array", elements = predicate, default = {} } },
    { tier            = { type = "string", required = true, one_of = { "allow", "deny", "hold" } } },
    { reason          = { type = "string" } },
    -- Opaque labels carried through to the log line, the response headers and
    -- the approval card. Vard never reads them and they never change a verdict:
    -- they exist so an operator can join a decision to their own taxonomy.
    { tags            = { type = "array", elements = { type = "string" }, default = {} } },
    { score_overrides = score_overrides },
  },
}


-- One pinned tool. `sha256` is the hex digest the gateway itself produced over
-- the tool's name, description and inputSchema, which is why the match is
-- narrow: a pin is copied out of GET /approvals/manifest, never typed, and a
-- digest from some other canonicaliser would verify against nothing.
local manifest_pin = {
  type = "record",
  fields = {
    { tool   = { type = "string", required = true } },
    -- `match` is a Lua pattern, not a regex: `{64}` would be four literal characters and every real
    -- digest would fail validation. Shape is carried by `len_eq` and the character class by `match`.
    { sha256 = { type = "string", required = true, len_eq = 64, match = "^[0-9a-f]+$" } },
  },
}


return {
  name = "vard",
  fields = {
    { protocols = typedefs.protocols_http },
    { config = {
      type = "record",
      fields = {

        -- Which part of the plugin this instance is:
        --   gateway      policy enforcement on the MCP route
        --   approval_ui  the approval pages, the dashboard and /approvals/metrics
        --   llm_observer a read-only meter on an ai-proxy route, which governs
        --                nothing and needs no config field but shm_name
        { role = { type = "string", required = true, default = "gateway",
                   one_of = { "gateway", "approval_ui", "llm_observer" } } },

        -- observe = evaluate, score and log everything, block nothing. The
        -- default on purpose: installing Vard is never an outage. Flip to
        -- enforce once the ledger looks right.
        { mode = { type = "string", required = true, default = "observe",
                   one_of = { "observe", "enforce" } } },

        -- Applied when no rule matches. Defaults to `hold`: unknown calls get a
        -- human, they do not get a free pass.
        { default_tier = { type = "string", required = true, default = "hold",
                           one_of = { "allow", "deny", "hold" } } },

        { rules = { type = "array", elements = rule, default = {} } },

        -- Schema drift: the MCP server renames an argument, every predicate
        -- that reads it stops resolving, and the rules silently stop biting.
        -- `hold` turns that silence into a SCHEMA_DRIFT decision for a human.
        { on_missing_path = { type = "string", required = true, default = "hold",
                              one_of = { "hold", "skip" } } },

        -- Tags for every decision that matched no tagged rule: the default_tier
        -- fall-through and the synthetic verdicts. A matched rule's own `tags`
        -- win outright and are never merged into these.
        { default_tags = { type = "array", elements = { type = "string" }, default = {} } },

        -- Human-in-the-loop settings.
        { hold = {
          type = "record",
          fields = {
            -- block : sleep-poll, no bytes written, Kong proxies normally on
            --         approval. Capped by the client's first-byte timer.
            -- sse   : early first byte, progress keepalives, then the plugin
            --         relays upstream itself.
            -- mrtr  : stateless, resultType "input_required" plus a signed
            --         requestState, for MCP 2026-07-28 clients.
            { transport = { type = "string", required = true, default = "block",
                            one_of = { "block", "sse", "mrtr" } } },
            { max_wait_seconds        = { type = "integer", default = 300, between = { 5, 3600 } } },
            { progress_interval_seconds = { type = "integer", default = 5, between = { 1, 60 } } },
            -- Admission control. A held call costs a record, a queue slot and,
            -- on the block transport, a connection for max_wait_seconds. Past
            -- this many pending holds the gateway refuses the new call with
            -- HOLD_CAPACITY rather than pushing the oldest one out of the
            -- queue: the calls a reviewer is already looking at win. The
            -- ceiling of 200 is the index's own cap.
            { max_pending = { type = "integer", default = 50, between = { 1, 200 } } },
            -- How much of a held call's arguments the approval record keeps.
            -- Redacted either way; past this many bytes of encoded JSON the
            -- record stores the text cut to the cap and flags it as truncated,
            -- so one large call cannot park a large payload in the shared dict
            -- for the life of the hold.
            { max_stored_argument_bytes = { type = "integer", default = 4096,
                                            between = { 512, 65536 } } },
            { approval_base_url       = { type = "string", default = "http://localhost:8000/approvals" } },
            -- HMAC key for the MRTR requestState. Referenceable so it can be a
            -- vault ref: {vault://env/VARD_HMAC_SECRET}
            { hmac_secret = { type = "string", referenceable = true, encrypted = true } },
            -- Optional override for the SSE relay target. When unset the plugin
            -- reconstructs it from kong.router.get_service() + the request path.
            { upstream_url = { type = "string" } },
            -- Extra headers for that relay. An approved sse hold leaves the
            -- gateway from the plugin, so it misses whatever ai-mcp-proxy would
            -- have injected: this is the seam for the upstream's own headers.
            { upstream_headers = { type = "map",
                                   keys   = { type = "string" },
                                   values = { type = "string" },
                                   default = {} } },
          },
        } },

        -- lua_shared_dict name. Injected node-wide with:
        --   KONG_NGINX_HTTP_LUA_SHARED_DICT="vard 16m"
        -- Shared across all workers on the node, which is all a single DP needs.
        { shm_name = { type = "string", required = true, default = "vard" } },

        -- Blast-radius scoring. A static tier is a property of the tool;
        -- blast radius is a property of the call.
        { score = {
          type = "record",
          fields = {
            { weights = {
              type = "record",
              fields = {
                { reversibility = { type = "number", default = 40 } },
                { environment   = { type = "number", default = 25 } },
                { fanout        = { type = "number", default = 25 } },
                { taint         = { type = "number", default = 10 } },
              },
            } },
            -- PCREs matched against every value found at `env_paths`.
            { prod_pattern    = { type = "string", default = "^(prod|production|prd)" } },
            { staging_pattern = { type = "string", default = "^(stag|stg|uat|preprod|pre-prod)" } },
            { dev_pattern     = { type = "string", default = "^(dev|test|qa|local|sandbox|sbx)" } },
            { env_paths = { type = "array", elements = { type = "string" }, default = {
                "arguments.environment",
                "arguments.env",
                "arguments.env_id",
                "arguments.environmentIdentifier",
                "arguments.identifier",
                "arguments.target",
            } } },
            -- Provenance marker set by an upstream trust-marking component.
            -- Taint is metadata about where a call came from, not a classifier.
            { taint_header = { type = "string", default = "x-vard-taint" } },
          },
        } },

        -- MCP notary. Pin the tool manifest an operator approved, and verify it
        -- on every tools/list that crosses the gate: a tool whose name,
        -- description or inputSchema changed after it was pinned has drifted,
        -- and a drifted tool is not the tool that was reviewed. OWASP ASI04.
        --
        -- Off by default, and enforcement follows the plugin's own `mode`:
        -- there is no separate manifest mode. Observe never refuses.
        { manifest = {
          type = "record",
          fields = {
            { enabled = { type = "boolean", default = false } },
            -- A tool that appeared in a tools/list with no pin against it. The
            -- default is `deny`: a tool no operator approved does not run.
            { on_unpinned = { type = "string", default = "deny",
                              one_of = { "allow", "deny", "hold" } } },
            -- Produced by the plugin, not by hand: GET /approvals/manifest
            -- serves this block ready to paste, so the code that pins is the
            -- code that later verifies.
            { pins = { type = "array", elements = manifest_pin, default = {} } },
          },
        } },

        -- Emit the structured `vard` object through kong.log.set_serialize_value,
        -- so every decision reaches http-log, Konnect Analytics or OTel.
        { log_fields = { type = "boolean", required = true, default = true } },
      },
    } },
  },
}
