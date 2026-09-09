-- Copyright 2026 the Vard authors. SPDX-License-Identifier: Apache-2.0
--
-- vard :: handler.lua. PRIORITY 825 puts this after key-auth (1250),
-- ai-mcp-oauth2 (1015) and acl (950), so principal.* is populated, and before
-- ai-mcp-proxy (820), so the raw JSON-RPC body is still readable here.

-- Roles: gateway on the MCP route, approval_ui on the approval surface,
-- llm_observer on the ai-proxy routes. Kong 3.15 Plugin Streaming constrains
-- the file: two modules, no custom require, no init_worker, no timer, no
-- filesystem. Phases: access for the verdict, body_filter and log to capture
-- the answer.

-- Sections, in this order:
--   header and requires
--   utilities             pure helpers, no PDK, no shared state
--   policy engine         paths, predicates, rules, verdicts, blast radius
--   wire shapes           JSON-RPC results and the x-vard-* headers
--   shared state          the lua_shared_dict: counters, approvals, events, locks
--   identity and signing  principal, request meta, HMAC, argument binding
--   access phase          guard_request, evaluate, dispatch
--   hold transports       block, sse, mrtr
--   approval surface      the approval_ui role's endpoints and pages
--   observer              the llm_observer role
--   log and body_filter phases
--   exports
--
-- The single-file layout is deliberate: Kong 3.15 Plugin Streaming ships only
-- handler.lua and schema.lua to a data plane, so anything a decision depends on
-- has to live here. ui.lua is the one optional extra and is loaded with pcall.

local cjson_ok, cjson = pcall(require, "cjson.safe")
-- The Plugin Streaming sandbox's require whitelist is undocumented, so a missing
-- resty.http degrades the SSE relay to an isError result rather than failing to
-- load the plugin.
local http_ok, http = pcall(require, "resty.http")

if not cjson_ok then cjson = nil end
if not http_ok then http = nil end

-- The JSON engine, held in a table as well as in the local above. The access
-- phase asks `engine.cjson` whether it can inspect a body at all, which is the
-- one gate that decides the ENGINE_UNAVAILABLE refusal, and a spec can take it
-- away there without unloading cjson from the rest of the file.
local engine = { cjson = cjson }

local ngx = ngx  -- luacheck: ignore

local Vard = {
  PRIORITY = 825,
  VERSION  = "1.0.0",
}

local JSON_CT = { ["Content-Type"] = "application/json" }
local HTML_CT = { ["Content-Type"] = "text/html; charset=utf-8" }


-- Forward declarations. Each of these four is defined in the section it
-- reads best in rather than the one that first calls it: respond() encodes
-- a response body, and the access phase hands off to the hold transports
-- and to the approval surface.
local encode_response_body
local hold_block, hold_sse, hold_mrtr
local serve_approval_ui


-- =======================================================================
-- Utilities
-- =======================================================================

-- No Kong PDK and no ngx at load time, so they unit-test.


-- PCRE via ngx.re inside OpenResty. True or false when the pattern compiled,
-- and nil plus the engine's complaint when it did not: a regex the engine
-- refuses is a rule the gateway cannot evaluate, and reading that as "no match"
-- turns a broken deny rule into an allow. validate_predicate compiles every
-- `matches` pattern up front, so the nil branch is only reachable for a rule
-- that arrived from a config source which never ran it. The plain-Lua branch
-- exists only so the busted spec can run outside resty, and understands far
-- less pattern syntax.
local function re_find(subject, regex)
  if ngx and ngx.re then
    local from, _, err = ngx.re.find(subject, regex, "jo")
    if err then return nil, tostring(err) end
    return from ~= nil
  end
  local ok, from = pcall(string.find, subject, regex)
  if not ok then return nil, tostring(from) end
  return from ~= nil
end


-- Compile one `matches` pattern and say what is wrong with it, or nil when it
-- is usable. ngx.re caches compiled patterns under the `o` flag, so the compile
-- a rule pays for here is the one the evaluation path reuses.
local function re_compile_error(pattern)
  local ok, hit, err = pcall(re_find, "", pattern)
  if not ok then return tostring(hit) end
  if hit == nil then return tostring(err or "the pattern does not compile") end
  return nil
end


local function split_commas(s)
  local out = {}
  for part in tostring(s or ""):gmatch("[^,]+") do
    out[#out + 1] = part:match("^%s*(.-)%s*$")
  end
  return out
end


-- Deterministic JSON with sorted keys, for the argument binding digest: an
-- approval minted for one set of arguments cannot be replayed against another.
local function canonical(v)
  local t = type(v)
  if t ~= "table" then
    if v == nil or (cjson and v == cjson.null) then return "null" end
    if t == "string" then return string.format("%q", v) end
    return tostring(v)
  end
  if #v > 0 or next(v) == nil then
    local parts = {}
    for i = 1, #v do parts[i] = canonical(v[i]) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  local parts = {}
  for i, k in ipairs(keys) do
    parts[i] = string.format("%q", k) .. ":" .. canonical(v[k])
  end
  return "{" .. table.concat(parts, ",") .. "}"
end


-- cjson encodes an empty Lua table as `{}`, and several of these payloads
-- promise `[]`. cjson.empty_array is the sentinel that says so.
local function json_array(list)
  if type(list) == "table" and #list > 0 then return list end
  if cjson and cjson.empty_array ~= nil then return cjson.empty_array end
  return type(list) == "table" and list or {}
end


-- A small JSON writer for the `args` field the dashboard shows. Not cjson: this
-- one sorts object keys, so the same arguments always render the same way, and
-- it is pure Lua, so the offline spec can assert on real JSON text.
--
-- ui.lua has a second small writer, deliberately not shared: that one escapes
-- `<`, `>` and `&` because its output is spliced into a <script> element, and
-- it never sorts. One writer doing both jobs would be wrong at both of them.
local JSON_ESC = {
  ["\""] = "\\\"", ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n",  ["\r"] = "\\r",  ["\t"] = "\\t",
}

local function json_string(s)
  return "\"" .. (tostring(s):gsub("[%c\"\\]", function(c)
    return JSON_ESC[c] or string.format("\\u%04x", c:byte())
  end)) .. "\""
end

local JSON_MAX_DEPTH = 12

local function json_value(v, depth)
  if v == nil or (cjson and v == cjson.null) then return "null" end
  local t = type(v)
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "null" end
    if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%d", v) end
    return string.format("%.14g", v)
  end
  if t ~= "table" then return json_string(v) end

  depth = (depth or 0) + 1
  if depth > JSON_MAX_DEPTH then return "\"...\"" end
  if #v > 0 then
    local parts = {}
    for i = 1, #v do parts[i] = json_value(v[i], depth) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  if next(v) == nil then return "{}" end

  local order, keys = {}, {}
  for k in pairs(v) do
    local sk = tostring(k)
    order[#order + 1] = sk
    keys[sk] = k
  end
  table.sort(order)
  local parts = {}
  for i, sk in ipairs(order) do
    parts[i] = json_string(sk) .. ":" .. json_value(v[keys[sk]], depth)
  end
  return "{" .. table.concat(parts, ",") .. "}"
end


-- The manifest canonicaliser: one tool object, one byte string, every time.
-- A third writer, and deliberately so. `canonical` above quotes with %q, which
-- is Lua escaping and not JSON; json_value caps its depth and rounds numbers to
-- %.14g, which is right for a dashboard field and wrong for a digest that has to
-- survive a decK round trip. This one has no cap, no rounding a JSON number
-- would not survive, and no dependence on the JSON engine: a hash the gateway
-- cannot reproduce on a node where cjson is missing is a hash it cannot verify.
--
-- Objects are emitted with bytewise-sorted keys, which is the whole point: an
-- MCP server that reorders its inputSchema between two lists has not changed the
-- tool, and must not read as drift.
local CANON_INT_MAX = 9007199254740992   -- 2^53, past which a float is not exact

local function canonical_json(v)
  if v == nil or (cjson and v == cjson.null) then return "null" end
  local t = type(v)
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then
    -- Neither NaN nor an infinity is expressible in JSON, so neither can have
    -- come out of a decoded body. Answering "null" keeps the function total.
    if v ~= v or v == math.huge or v == -math.huge then return "null" end
    if v == math.floor(v) and math.abs(v) < CANON_INT_MAX then
      return string.format("%d", v)
    end
    return string.format("%.17g", v)
  end
  if t ~= "table" then return json_string(v) end

  -- A Lua table is an array when its integer keys run 1..#v with nothing after
  -- them. cjson can also mark one, and does when a decoder is configured to,
  -- so an explicitly marked empty array is still an array.
  local arr = (#v > 0 and next(v, #v) == nil)
  if not arr and cjson and cjson.array_mt and getmetatable(v) == cjson.array_mt then
    arr = true
  end
  if arr then
    local parts = {}
    for i = 1, #v do parts[i] = canonical_json(v[i]) end
    return "[" .. table.concat(parts, ",") .. "]"
  end

  -- Everything else is an object, the empty table included: inputSchema is an
  -- object, and `{}` is what an MCP server that takes no arguments sends.
  local order, keys = {}, {}
  for k in pairs(v) do
    local sk = tostring(k)
    order[#order + 1] = sk
    keys[sk] = k
  end
  table.sort(order)
  local parts = {}
  for i, sk in ipairs(order) do
    parts[i] = json_string(sk) .. ":" .. canonical_json(v[keys[sk]])
  end
  return "{" .. table.concat(parts, ",") .. "}"
end


-- SHA-256 for the manifest digests, through the same resty.sha256 the argument
-- binding uses. Held in a table so a spec can take it away, which is exactly
-- what a Plugin Streaming sandbox without the module does. There is no md5
-- fallback here: a pin is a 64-hex string in an operator's config, and quietly
-- producing something else would make every pin fail to verify.
local manifest_engine = { sha256 = select(2, pcall(require, "resty.sha256")),
                          warned = false }

local function hex(s)
  return (tostring(s):gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

-- The digest of one tool as the manifest understands it: name, description and
-- inputSchema, newline separated. `annotations` are excluded on purpose; they
-- are hints to a client, not the contract the operator approved. nil when this
-- node cannot hash at all, which is what makes the whole feature inert rather
-- than wrong.
local function hash_tool(tool)
  if type(tool) ~= "table" or type(tool.name) ~= "string" then return nil end
  local mod = manifest_engine.sha256
  if type(mod) ~= "table" or type(mod.new) ~= "function" then
    if not manifest_engine.warned then
      manifest_engine.warned = true
      pcall(function()
        kong.log.warn("[vard] resty.sha256 is unavailable here, so the tool manifest ",
                      "cannot be hashed and manifest verification is inert. Add ",
                      "resty.sha256 to the plugin's sandbox list.")
      end)
    end
    return nil
  end
  local ok, digest = pcall(function()
    local d = mod:new()
    d:update(tostring(tool.name) .. "\n" ..
             (type(tool.description) == "string" and tool.description or "") .. "\n" ..
             canonical_json(type(tool.inputSchema) == "table" and tool.inputSchema or {}))
    return d:final()
  end)
  if not ok or type(digest) ~= "string" then return nil end
  return hex(digest)
end


-- Argument values that must never reach a log line, a dashboard or a browser
-- cache. Substring match on the lowercased key name, so `authToken`,
-- `X_APIKEY` and `HTTP_COOKIE` are all caught by the same short list.
local SECRET_KEY_PARTS = {
  "password", "passwd", "token", "secret", "apikey", "api_key", "api-key", "credential", "private_key", "private-key",
  "authorization", "cookie",
}
local REDACTED = "***"

local function is_secret_key(k)
  if type(k) ~= "string" then return false end
  local lk = k:lower()
  for _, part in ipairs(SECRET_KEY_PARTS) do
    if lk:find(part, 1, true) then return true end
  end
  return false
end

-- Deep copy with secret-like values replaced. Non-destructive: the original
-- table still feeds the binding digest and the approval record. Arrays are
-- walked too, because a secret one level inside a list is still a secret.
local function redact(tbl, depth)
  if type(tbl) ~= "table" then return tbl end
  depth = (depth or 0) + 1
  if depth > JSON_MAX_DEPTH then return REDACTED end
  local out = {}
  for k, v in pairs(tbl) do
    if is_secret_key(k) then
      out[k] = REDACTED
    elseif type(v) == "table" then
      out[k] = redact(v, depth)
    else
      out[k] = v
    end
  end
  return out
end


-- The arguments as the dashboard shows them: redacted, deterministically
-- encoded, and capped at 600 bytes, which is enough to see what the agent asked
-- for and small enough that 500 of them cost nothing in a 16m dict.
local ARGS_MAX = 600

local function encode_args(arguments)
  if type(arguments) ~= "table" then return nil, false end
  local ok, s = pcall(json_value, redact(arguments))
  if not ok or type(s) ~= "string" then return nil, false end
  if #s > ARGS_MAX then
    return s:sub(1, ARGS_MAX - 3) .. "...", true
  end
  return s, false
end


-- The approval record's own copy of the arguments. The decisions feed redacts
-- and caps what it shows; the record a reviewer opens has to do the same, or
-- one of the two surfaces prints a secret the other one hides, uncapped, for
-- the whole life of the hold. Returns the redacted table when it fits under the
-- cap, and the encoded JSON cut to the cap plus a truncation flag when it does
-- not: a reviewer sees what there was room for and is told bytes were dropped.
local STORED_ARGS_MAX = 4096

local function stored_arguments(arguments, cap)
  local red = redact(arguments)
  if type(red) ~= "table" then return red, false end
  cap = tonumber(cap) or STORED_ARGS_MAX
  local ok, s = pcall(json_value, red)
  if not ok or type(s) ~= "string" or #s <= cap then return red, false end
  return s:sub(1, cap - 3) .. "...", true
end


-- =======================================================================
-- Policy engine
-- =======================================================================

-- Pure policy logic. Exported on Vard._internal for the busted spec.

-- Synthetic rule names. Every decision names the rule it came from, and these
-- are the answers for the cases where no rule in conf.rules did. Exactly one
-- string per case, and the same string in the log object, the dashboard event
-- and the approval card, so a reader never has to learn two names for one thing.
local SENTINEL = {
  default            = "<default>",                      -- no rule matched: default_tier
  unreadable_body    = "<synthetic:unreadable-body>",    -- fail-closed, body not readable
  unparseable_body   = "<synthetic:unparseable-body>",   -- fail-closed, body not JSON
  engine_unavailable = "<synthetic:engine-unavailable>", -- fail-closed, no JSON engine here
  batch              = "<synthetic:batch>",              -- fail-closed, JSON-RPC batch
  header_mismatch    = "<synthetic:header-mismatch>",    -- Mcp-Method contradicts the body
  hold_capacity      = "<synthetic:hold-capacity>",      -- fail-closed, approval queue full
  state_rejected     = "<synthetic:state-rejected>",     -- requestState replayed or invalid
  rule_invalid       = "<rule-invalid>",                 -- a predicate cannot be evaluated
  schema_drift       = "<schema-drift>",                 -- a path the rules read is gone
  mrtr_approved      = "<mrtr-approved>",                -- released by a signed requestState
  manifest_drift     = "<manifest-drift>",               -- the pinned tool is not this tool
  manifest_unpinned  = "<manifest-unpinned>",            -- the tool was never pinned
}


-- Resolve a dotted JSON path against `root`, returning a LIST of matches.
-- `[*]` on a segment fans out over an array, so `targets[*].id` yields every id.
local function resolve_path(root, path)
  local cur = { root }
  for seg in tostring(path):gmatch("[^%.]+") do
    local key = seg:match("^(.-)%[%*%]$")
    local star = key ~= nil
    key = key or seg
    local nxt = {}
    for _, node in ipairs(cur) do
      if type(node) == "table" then
        local v = node[key]
        if star then
          if type(v) == "table" then
            for _, e in ipairs(v) do nxt[#nxt + 1] = e end
          end
        elseif v ~= nil then
          nxt[#nxt + 1] = v
        end
      end
    end
    cur = nxt
    if #cur == 0 then return cur end
  end
  return cur
end


-- Compare one resolved value against a predicate. Nil-safe by construction: a
-- rule is operator input, and a Lua error here would 500 a tool call, which is
-- the one verdict an agent gateway must never produce. Structurally broken
-- rules are caught earlier by validate_predicate and denied with RULE_INVALID.
local function compare(op, v, pred)
  if v == nil or type(v) == "table" or type(v) == "userdata" then return false end
  local sv = tostring(v)
  local operand = pred.value
  if operand ~= nil and type(operand) ~= "string" then operand = tostring(operand) end

  if op == "in" or op == "not_in" then
    local list = pred.values
    if type(list) ~= "table" or #list == 0 then list = split_commas(operand) end
    local hit = false
    for _, c in ipairs(list) do
      if sv == tostring(c) then hit = true break end
    end
    if op == "in" then return hit end
    return not hit
  end

  if op == "gt" or op == "lt" or op == "gte" or op == "lte" then
    local n, m = tonumber(sv), tonumber(operand)
    if not n or not m then return false end
    if op == "gt"  then return n >  m end
    if op == "lt"  then return n <  m end
    if op == "gte" then return n >= m end
    return n <= m
  end

  -- Everything below needs an operand. Without one the predicate simply does
  -- not hold; it never errors.
  if operand == nil then return false end

  if op == "eq"  then return sv == operand end
  if op == "ne"  then return sv ~= operand end
  -- A pattern the engine refuses propagates as nil plus its error, which
  -- eval_predicate turns into RULE_INVALID. It is never quietly a false.
  if op == "matches"     then return re_find(sv, operand) end
  if op == "starts_with" then return sv:sub(1, #operand) == operand end
  if op == "ends_with"   then return #operand <= #sv and sv:sub(-#operand) == operand end

  return false
end


-- The operator vocabulary, mirrored from schema.lua. Kept here too because a
-- rule can reach the data plane from a config source the schema never validated,
-- and "the rules I cannot evaluate" must be a decision, not a crash.
local KNOWN_OPS = {
  eq = true, ne = true, ["in"] = true, not_in = true, matches = true,
  gt = true, lt = true, gte = true, lte = true, exists = true, absent = true,
  starts_with = true, ends_with = true,
}

-- Operators whose meaning depends on a scalar operand.
local NEEDS_VALUE = {
  eq = true, ne = true, matches = true, starts_with = true, ends_with = true,
  gt = true, lt = true, gte = true, lte = true,
}


-- Structural validation of one predicate: nil when usable, otherwise a reason
-- the caller turns into RULE_INVALID. An unevaluable rule is a policy failure,
-- and a policy failure is never silently an allow.
local function validate_predicate(pred)
  if type(pred) ~= "table" then
    return "predicate is not an object"
  end
  if type(pred.path) ~= "string" or pred.path == "" then
    return "predicate is missing `path`"
  end
  if type(pred.op) ~= "string" or pred.op == "" then
    return "predicate on `" .. pred.path .. "` is missing `op`"
  end
  if not KNOWN_OPS[pred.op] then
    return "unknown operator `" .. pred.op .. "` on `" .. pred.path .. "`"
  end
  local scalar = type(pred.value) == "string" or type(pred.value) == "number"
  if NEEDS_VALUE[pred.op] and not scalar then
    return "operator `" .. pred.op .. "` on `" .. pred.path .. "` needs a `value`"
  end
  if (pred.op == "in" or pred.op == "not_in") and not scalar
     and not (type(pred.values) == "table" and #pred.values > 0) then
    return "operator `" .. pred.op .. "` on `" .. pred.path ..
           "` needs `values` or a comma-separated `value`"
  end
  -- A pattern the regex engine will not compile is an unevaluable rule, not a
  -- rule that happens to match nothing. One character missing from
  -- `^(prod|production` would otherwise turn a production deny into a
  -- fall-through, which is the one direction a policy failure must not take.
  if pred.op == "matches" then
    local bad = re_compile_error(tostring(pred.value))
    if bad then
      return "pattern `" .. tostring(pred.value) .. "` on `" .. pred.path ..
             "` does not compile: " .. bad
    end
  end
  return nil
end


-- The top-level keys of the evaluation root. Anything else at the head of a
-- path is sugar for "look under arguments" (see eval_predicate).
local ROOT_KEYS = {
  tool = true, arguments = true, principal = true, meta = true, method = true,
}


-- Evaluate one {path, op, value} predicate against the evaluation root. Array
-- fan-out uses ANY semantics. A path that does not start with a root key is
-- retried under `arguments.`, so `environment` and `arguments.environment` are
-- the same predicate: arguments are what an operator is thinking about.
--
-- Returns hit, path, kind, detail. The last three say why a false is not an
-- ordinary miss, and there are three kinds:
--   "missing"  the path resolved to nothing at all
--   "shape"    it resolved to a JSON object or array under a scalar operator
--   "invalid"  the predicate cannot be evaluated here at all
local function eval_predicate(root, pred)
  if type(pred) ~= "table" or not pred.path or not pred.op then return false end
  local path = tostring(pred.path)
  local vals = resolve_path(root, path)
  if #vals == 0 then
    local head = path:match("^([^%.%[]+)")
    if head and not ROOT_KEYS[head] then
      vals = resolve_path(root, "arguments." .. path)
    end
  end
  if pred.op == "exists" then return #vals > 0 end
  if pred.op == "absent" then return #vals == 0 end
  -- `exists` and `absent` ask about presence, so they never report drift. Any
  -- other operator reading a path the call does not carry says the tool's
  -- schema moved.
  if #vals == 0 then return false, path, "missing" end
  -- `[*]` is documented as ANY over the elements of an array, so an element
  -- that is itself a container is an element the predicate does not hold on,
  -- not a shape the rule failed to anticipate.
  local fanout = path:find("[*]", 1, true) ~= nil
  local shape
  for _, v in ipairs(vals) do
    if type(v) == "table" and not fanout then
      -- The path still resolves, but to an object or an array where the rule
      -- reads a scalar: the argument's shape moved under the ruleset. Reading
      -- that as a plain false is the other way a deny rule stops biting in
      -- silence, and on_missing_path is what stands against exactly that.
      shape = path
    else
      local hit, why = compare(pred.op, v, pred)
      if why then return false, path, "invalid", why end
      if hit then return true end
    end
  end
  if shape then return false, shape, "shape" end
  return false
end


local function tool_matches(pattern, tool)
  if not pattern or pattern == "*" or pattern == tool then return true end
  if pattern:sub(-1) == "*" then
    return tool:sub(1, #pattern - 1) == pattern:sub(1, -2)
  end
  return false
end


-- First-match-wins over the rule list; all `when` predicates must hold (AND).
-- Returns rule, index, info. info.invalid means a predicate is unevaluable
-- (RULE_INVALID); info.missing carries a path absent from the call while nothing
-- matched (SCHEMA_DRIFT). A malformed predicate stops evaluation there: skipping
-- it would let a typo in a deny rule read as an allow.
local function match_rules(rules, tool, root)
  local missing, missing_kind
  for i, r in ipairs(rules or {}) do
    if tool_matches(r.tool, tool) then
      local ok = true
      for _, p in ipairs(r.when or {}) do
        local why = validate_predicate(p)
        if why then
          return nil, nil, { invalid = string.format("rule %d (tool %s): %s",
                                                     i, tostring(r.tool), why) }
        end
        local hit, drift_path, kind, detail = eval_predicate(root, p)
        if kind == "invalid" then
          -- Only reachable for a rule validate_predicate never saw: an
          -- unevaluable predicate is RULE_INVALID wherever it is noticed.
          return nil, nil, { invalid = string.format(
            "rule %d (tool %s): predicate on `%s` cannot be evaluated: %s",
            i, tostring(r.tool), tostring(drift_path), tostring(detail)) }
        end
        if drift_path and not missing then
          missing, missing_kind = drift_path, kind
        end
        if not hit then ok = false break end
      end
      if ok then return r, i end
    end
  end
  if missing then
    return nil, nil, { missing = missing, missing_kind = missing_kind }
  end
  return nil, nil, nil
end


-- Turn a match_rules outcome into a tier and a human-readable reason. Pure, so
-- the offline spec can assert the fail-closed verdicts without a gateway.
local function resolve_verdict(conf, rule, info)
  info = info or {}

  -- RULE_INVALID: a rule for this tool cannot be evaluated. An unevaluable deny
  -- rule that quietly fails to match is an allow, so this is a deny.
  if info.invalid then
    return "deny", "RULE_INVALID: " .. info.invalid ..
                   ". The gateway will not run a call it cannot evaluate."
  end

  -- SCHEMA_DRIFT: nothing matched and a predicate for this tool read a path the
  -- call does not carry. Falling through is how a renamed argument silently
  -- disarms a ruleset, so on_missing_path=hold puts a human in front of it.
  if info.missing and conf.on_missing_path ~= "skip" then
    local what = (info.missing_kind == "shape")
      and (tostring(info.missing) .. " holds a JSON object or array where the rule " ..
           "reads a scalar")
      or  ("the predicate path " .. tostring(info.missing) .. " is absent from this call")
    return "hold", "SCHEMA_DRIFT: no rule matched and " .. what ..
                   ". The ruleset may no longer describe this tool, so the call is " ..
                   "held for a human."
  end

  if rule then
    return rule.tier, rule.reason
        or ("Matched a rule on " .. tostring(rule.tool) .. " with no reason recorded.")
  end
  return conf.default_tier,
         "No rule matched; default_tier=" .. tostring(conf.default_tier) .. "."
end


-- Effective tags for a decision, comma joined. A matched rule's tags win
-- outright; default_tags covers everything else, including the synthetic
-- verdicts. Tags are opaque, so this deliberately validates nothing.
local function effective_tags(conf, rule)
  local t = rule and rule.tags
  if type(t) ~= "table" or #t == 0 then t = conf and conf.default_tags end
  if type(t) ~= "table" or #t == 0 then return "" end
  local out = {}
  for _, v in ipairs(t) do out[#out + 1] = tostring(v) end
  return table.concat(out, ",")
end


-- Verb tables for the reversibility component, keyed on the tool name and on the
-- argument values MCP servers use as a second-level verb (action, operation,
-- resource_type). That second level is what a tool-name ACL cannot see.
local VERBS = {
  -- 1.00 : cannot be undone from the gateway's point of view. `approve` and
  -- `promote` are here because approving a gate releases the deploy.
  { 1.00, { "delete", "destroy", "drop", "purge", "terminate", "remove",
            "revoke", "wipe", "truncate", "rollback", "approve", "promote" } },
  { 0.70, { "execute", "run", "deploy", "apply",
            "release", "restart", "rotate", "scale", "abort" } },
  { 0.45, { "create", "update", "write", "set", "patch", "put", "post",
            "add", "edit", "upsert" } },
  { 0.00, { "get", "list", "read", "describe", "search", "status",
            "diagnose", "schema", "fetch", "show" } },
}

local FANOUT_FLAGS  = { "recursive", "all", "cascade", "force", "bulk" }
local TARGET_KEYS   = { "identifier", "id", "name", "target", "resource_id", "pipeline" }


local function strongest_verb(haystack)
  local best, seen = nil, false
  for _, band in ipairs(VERBS) do
    local weight, words = band[1], band[2]
    for _, w in ipairs(words) do
      if haystack:find(w, 1, true) then
        seen = true
        if best == nil or weight > best then best = weight end
      end
    end
  end
  if not seen then return 0.5 end   -- unknown verb: assume moderately risky
  return best
end


-- Blast-radius score, 0-100: reversibility 40 (the verb bands above),
-- environment 25 (prod, staging, dev or unknown, matched against env_paths),
-- fanout 25 (one target, N targets, or a wildcard), taint 10 (provenance, from
-- opts.taint). opts.overrides is a rule's score_overrides. Pure, and the
-- heuristics are deliberately crude: the rubric is the product, not a model.
local function score_call(score_conf, tool, arguments, opts)
  score_conf = score_conf or {}
  opts = opts or {}
  arguments = type(arguments) == "table" and arguments or {}

  local w = score_conf.weights or {}
  local weights = {
    reversibility = w.reversibility or 40,
    environment   = w.environment   or 25,
    fanout        = w.fanout        or 25,
    taint         = w.taint         or 10,
  }

  -- reversibility -----------------------------------------------------------
  -- The first segment of an MCP tool name is the server namespace (`deploy_`,
  -- `ticket_`), not the action, so it is dropped before the verb bands are
  -- consulted. Without this, `deploy_get` would score as a deploy, not a read.
  local verb_hay = tostring(tool or ""):lower()
  local after_ns = verb_hay:match("^[%a][%w]*_(.+)$")
  if after_ns then verb_hay = after_ns end
  for _, k in ipairs({ "action", "operation", "resource_type", "verb", "command" }) do
    local v = arguments[k]
    if type(v) == "string" then verb_hay = verb_hay .. " " .. v:lower() end
  end
  local f_rev = strongest_verb(verb_hay)

  -- environment -------------------------------------------------------------
  local root = { arguments = arguments }
  local prod_re    = score_conf.prod_pattern    or "^(prod|production|prd)"
  local staging_re = score_conf.staging_pattern or "^(stag|stg|uat|preprod|pre-prod)"
  local dev_re     = score_conf.dev_pattern     or "^(dev|test|qa|local|sandbox|sbx)"
  -- Keep this fallback in step with schema.lua's env_paths default.
  local paths = score_conf.env_paths or {
    "arguments.environment", "arguments.env", "arguments.env_id",
    "arguments.environmentIdentifier", "arguments.identifier", "arguments.target",
  }

  local env_label, saw_any = nil, false
  for _, p in ipairs(paths) do
    for _, v in ipairs(resolve_path(root, p)) do
      if type(v) == "string" or type(v) == "number" then
        saw_any = true
        local sv = tostring(v):lower()
        if re_find(sv, prod_re) then env_label = "prod" break end
        if re_find(sv, staging_re) then env_label = env_label or "staging" end
        if re_find(sv, dev_re) then env_label = env_label or "dev" end
      end
    end
    if env_label == "prod" then break end
  end
  local f_env
  if env_label == "prod" then f_env = 1.0
  elseif env_label == "staging" then f_env = 0.5
  elseif env_label == "dev" then f_env = 0.1
  elseif saw_any then f_env = 0.6         -- a target we could not classify
  else f_env = 0.5 end                    -- no environment expressed at all

  -- fan-out -----------------------------------------------------------------
  local f_fan = 0.3
  local widened, biggest_list, has_target = false, 0, false
  for k, v in pairs(arguments) do
    local lk = tostring(k):lower()
    if type(v) == "string" and (v == "*" or v:find("*", 1, true) or v:lower() == "all") then
      widened = true
    end
    if v == true then
      for _, flag in ipairs(FANOUT_FLAGS) do
        if lk == flag then widened = true end
      end
    end
    if type(v) == "table" and #v > biggest_list then biggest_list = #v end
    for _, tk in ipairs(TARGET_KEYS) do
      if lk == tk and v ~= nil then has_target = true end
    end
  end
  if widened then
    f_fan = 1.0
  elseif biggest_list > 1 then
    f_fan = math.min(1.0, 0.4 + 0.1 * biggest_list)
  elseif has_target then
    f_fan = 0.1
  end

  -- taint -------------------------------------------------------------------
  local f_taint = opts.taint and 1.0 or 0.0

  local fractions = {
    reversibility = f_rev, environment = f_env, fanout = f_fan, taint = f_taint,
  }

  -- per-rule overrides (percent of the component's weight) --------------------
  local ov = opts.overrides
  if type(ov) == "table" then
    for _, k in ipairs({ "reversibility", "environment", "fanout", "taint" }) do
      if type(ov[k]) == "number" then fractions[k] = ov[k] / 100 end
    end
  end

  local total_w, acc = 0, 0
  local components = {}
  for _, k in ipairs({ "reversibility", "environment", "fanout", "taint" }) do
    total_w = total_w + weights[k]
    acc = acc + weights[k] * fractions[k]
    components[k] = math.floor(weights[k] * fractions[k] + 0.5)
  end
  components.environment_label = env_label or (saw_any and "unclassified" or "none")

  local score
  if total_w <= 0 then
    score = 0
  else
    score = math.floor((acc / total_w) * 100 + 0.5)
  end
  if type(ov) == "table" and type(ov.total) == "number" then score = ov.total end
  if score < 0 then score = 0 elseif score > 100 then score = 100 end

  return score, components
end


-- =======================================================================
-- Wire shapes
-- =======================================================================

-- MCP wire shapes. Policy denials are HTTP 200 + result.isError:true text
-- content, not JSON-RPC errors, so the model can read what happened and
-- self-correct. `resultType` is required in 2026-07-28 and ignored by older
-- clients, so it is always emitted.

local function rpc_result(id, body)
  return { jsonrpc = "2.0", id = id, result = body }
end

local function err_result(id, text)
  return rpc_result(id, {
    resultType = "complete",
    isError    = true,
    content    = { { type = "text", text = text } },
  })
end


-- The one refusal that cannot be built from a Lua table: without cjson there is
-- no null sentinel for the id and no encoder to turn the result into bytes, so
-- this body is written out by hand and sent as text. Same three top-level keys
-- and the same isError shape as every other refusal.
local ENGINE_UNAVAILABLE_BODY =
  "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{\"resultType\":\"complete\"," ..
  "\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"The gateway cannot " ..
  "inspect MCP traffic right now, so the call was refused.\"}]}}"


-- A reason is operator prose and can be long, folded across lines, or carry a
-- stray control character. A header value cannot. Flatten and cap it.
local function header_safe(s)
  s = tostring(s or ""):gsub("%c", " "):gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
  if #s > 240 then s = s:sub(1, 237) .. "..." end
  return s
end


-- The x-vard-* response headers. Every governed tools/call carries them,
-- in both modes and for every verdict, so a client (and bench/replay.py) can
-- read the decision without parsing the body or reading the gateway's logs.
local function decision_headers(conf, tier, score, reason, tags, content_type)
  local h = {
    ["x-vard-verdict"] = tostring(tier),
    ["x-vard-score"]   = tostring(math.floor(tonumber(score) or 0)),
    ["x-vard-mode"]    = tostring(conf.mode),
    ["x-vard-reason"]  = header_safe(reason),
    ["x-vard-tags"]    = tags or "",
  }
  if content_type then h["Content-Type"] = content_type end
  return h
end


-- Every header name this plugin sets on a governed answer. The response event
-- carries the ones the call actually went out with, so the drawer can show what
-- the client received without a second endpoint and without a header dump.
local VARD_HEADER_NAMES = {
  "x-vard-verdict", "x-vard-score", "x-vard-mode",
  "x-vard-reason", "x-vard-tags", "x-vard-manifest",
}


-- The x-vard-* entries of a header table the plugin is about to send, and
-- nothing else: a response event is a record of the verdict, not a header dump.
-- nil when there are none, so an event that has nothing to say omits the field
-- rather than carrying an empty object.
local function vard_headers_of(headers)
  if type(headers) ~= "table" then return nil end
  local out, n = {}, 0
  for i = 1, #VARD_HEADER_NAMES do
    local name = VARD_HEADER_NAMES[i]
    local v = headers[name]
    if v ~= nil then
      out[name] = tostring(v)
      n = n + 1
    end
  end
  if n == 0 then return nil end
  return out
end


-- The same six, read back off the response the client is getting. This is the
-- proxied path: the access phase set them with kong.response.set_header and the
-- log phase asks what survived. Best effort by construction, because a header
-- the PDK declines to report is one line missing from a drawer and never a
-- request that fails after it has already been answered.
local function vard_headers_sent()
  local out, n = {}, 0
  for i = 1, #VARD_HEADER_NAMES do
    local name = VARD_HEADER_NAMES[i]
    local ok, v = pcall(kong.response.get_header, name)
    if ok then
      if type(v) == "table" then v = v[1] end
      if v ~= nil then
        out[name] = tostring(v)
        n = n + 1
      end
    end
  end
  if n == 0 then return nil end
  return out
end


-- =======================================================================
-- Shared state
-- =======================================================================

-- Shared state (lua_shared_dict, node-wide, all workers). No timers: the shm
-- TTL is the janitor.

local function shm(conf)
  return ngx.shared[conf.shm_name]
end

local function bump(conf, key)
  local d = shm(conf)
  if d then d:incr("m:" .. key, 1, 0) end
end


-- A mutex over one approval id, or over the queue as a whole under the id
-- "queue". `add` is the shared dict's one atomic write that fails when the key
-- is already there, so the worker that plants `lock:<id>` owns that id until it
-- deletes the key or the expiry does. Everything an authorization decision does
-- here is otherwise a read, a check and a write with nothing between them:
-- burning a single-use token, deciding a pending hold, and counting the queue
-- before adding to it. Returns acquired, then whatever fn returned; the caller
-- answers the request itself when acquired is false, because fn must not exit
-- the request from inside the critical section or the lock outlives it.
--
-- Node-wide, like the store it is built on. Two data planes still decide
-- independently, and nothing here changes that.
local LOCK_SECONDS = 5

local function with_lock(conf, id, fn)
  local d = shm(conf)
  -- No dict at all: there is nothing to serialise against, and refusing here
  -- would fail a request the store could not have served anyway.
  if not d or type(d.add) ~= "function" then return true, fn() end
  local key = "lock:" .. id
  if not d:add(key, 1, LOCK_SECONDS) then return false end
  local ok, a, b = pcall(fn)
  d:delete(key)
  if not ok then error(a, 0) end
  return true, a, b
end


local function approval_put(conf, id, rec, ttl)
  local d = shm(conf)
  if not d then return nil, "shared dict '" .. conf.shm_name .. "' not configured" end
  return d:set("appr:" .. id, cjson.encode(rec), ttl)
end

local function approval_get(conf, id)
  local d = shm(conf)
  if not d then return nil end
  local v = d:get("appr:" .. id)
  return v and cjson.decode(v) or nil
end

-- Only ever used to undo a record that was stored and then could not be
-- queued: a record no index lists is a hold no reviewer can ever see.
local function approval_del(conf, id)
  local d = shm(conf)
  if d and type(d.delete) == "function" then d:delete("appr:" .. id) end
end


-- How long a hold actually waited for its human, in ms. nil when the record
-- predates the field, so the dashboard can tell "not recorded" from "instant".
local function waited_ms(rec)
  local created = tonumber(rec and rec.created)
  if not created then return nil end
  local w = math.floor(ngx.now() * 1000) - math.floor(created * 1000)
  if w < 0 then w = 0 end
  return w
end


-- A hold that reaches its deadline has been decided too, by the clock. Without
-- this the record stays `pending` for the rest of its TTL, so the queue keeps
-- listing it and a late approve or deny is still accepted, which counts the same
-- call twice. Short TTL: nothing waits on it any more.
local function mark_timeout(conf, id)
  local rec = approval_get(conf, id) or {}
  rec.state      = "timeout"
  rec.decided_at = ngx.time()
  approval_put(conf, id, rec, 60)
  return rec
end


-- Events ring buffer, the live dashboard's only data source. `ev:seq` is a
-- monotonic counter, `ev:<n>` is one JSON record with a 1h TTL, and the record
-- 500 places behind the head is deleted on every write: no timers, no key
-- enumeration, bounded footprint. Nothing in here may throw or change a
-- verdict, so every failure path logs at debug and returns nil.

local EV_SEQ_KEY = "ev:seq"
local EV_CAP     = 500
local EV_TTL     = 3600
local EV_PAGE    = 200

-- The gateway role's mode, left in the dict for the UI role to read. Two plugin
-- instances on two routes never see each other's config, so this is the only way
-- /approvals/state can report the mode the gateway is actually running in.
local MODE_KEY = "mode"

local function event_put(conf, record)
  if type(record) ~= "table" then return nil end
  local d = shm(conf)
  if not d or not cjson then
    kong.log.debug("[vard] events: no shared dict; dropped a ",
                   tostring(record.kind), " event")
    return nil
  end
  local ok, seq = pcall(function()
    if type(record.mode) == "string" then d:set(MODE_KEY, record.mode) end
    local n = d:incr(EV_SEQ_KEY, 1, 0)
    if not n then return nil end
    record.seq = n
    record.ts  = math.floor(ngx.now() * 1000)
    d:set("ev:" .. n, cjson.encode(record), EV_TTL)
    if n > EV_CAP and type(d.delete) == "function" then
      d:delete("ev:" .. (n - EV_CAP))
    end
    return n
  end)
  if not ok then
    kong.log.debug("[vard] events: ", tostring(seq))
    return nil
  end
  return seq
end


-- kong.ctx.plugin: per-request scratch space shared by access, body_filter and
-- log. nil outside a PDK context, which is how the offline spec calls in.
local function plugin_ctx()
  local c = kong.ctx
  return c and c.plugin or nil
end


-- One short-circuit response, recorded and then sent, so the drawer can show
-- what the agent actually received. The event is written first because after
-- kong.response.exit there is no "after". `decision_seq` is the decision this
-- response answers, nil when there is none. Recording is best effort: a
-- dashboard row is never worth turning a governed answer into a 500.
local function respond(conf, status, body, headers, decision_seq)
  local c = plugin_ctx()
  -- Tells the log phase that this request was answered here, so it does not also
  -- report an "upstream" response that never happened.
  if c then c.responded = true end

  if decision_seq then
    local encoded, cut = encode_response_body(body)
    event_put(conf, {
      kind = "response", for_seq = decision_seq, status = status,
      body = encoded, body_truncated = cut or nil,
      latency_ms = 0, source = "vard",
      -- What this answer is going out with, which on this path is the table
      -- being handed to kong.response.exit one line below.
      headers = vard_headers_of(headers),
    })
  end
  return kong.response.exit(status, body, headers)
end


-- Latest sequence number; 0 when nothing has been recorded yet.
local function event_seq(conf)
  local d = shm(conf)
  if not d then return 0 end
  return tonumber(d:get(EV_SEQ_KEY)) or 0
end


-- Events with seq > since, ascending, at most min(limit, 200). When more has
-- happened than that, the NEWEST window is returned, so the seq reported
-- alongside is always the last record handed over: a poller can lose old events
-- to the cap, but it can never be told it is caught up when it is not.
local function events_since(conf, since, limit)
  local latest = event_seq(conf)
  local d = shm(conf)
  if not d then return latest, {} end

  since = tonumber(since) or 0
  if since ~= since or since < 0 then since = 0 end   -- NaN or negative
  if since > latest then since = latest end
  since = math.floor(since)

  limit = tonumber(limit) or EV_PAGE
  if limit ~= limit or limit < 0 then limit = 0 end
  if limit > EV_PAGE then limit = EV_PAGE end
  limit = math.floor(limit)

  local out = {}
  if limit == 0 or latest <= since then return latest, out end

  local first = since + 1
  if latest - since > limit then first = latest - limit + 1 end
  for n = first, latest do
    local raw = d:get("ev:" .. n)
    if raw then
      local rec = cjson.decode(raw)
      if type(rec) == "table" then out[#out + 1] = rec end
    end
  end
  return latest, out
end


-- Policy snapshot. Two plugin instances on two routes never see each other's
-- config, so the gateway role leaves the rule list in the dict for the UI role,
-- the way it leaves `mode` there. Rules change at decK speed, so this is
-- rewritten at most every 10 s per worker, always on a worker's first decision,
-- and again whenever the snapshot has fallen out of the dict.

local POLICY_KEY      = "policy"
local POLICY_INTERVAL = 10
local last_policy_write = 0

local function policy_snapshot(conf)
  local rules = {}
  for i, r in ipairs(conf.rules or {}) do
    local when = {}
    for _, p in ipairs(r.when or {}) do
      if type(p) == "table" then
        local value = p.value
        if value == nil and type(p.values) == "table" then
          local vs = {}
          for _, v in ipairs(p.values) do vs[#vs + 1] = tostring(v) end
          value = table.concat(vs, ",")
        end
        when[#when + 1] = {
          path  = tostring(p.path or ""),
          op    = tostring(p.op or ""),
          value = (value ~= nil) and tostring(value) or "",
        }
      end
    end
    rules[#rules + 1] = {
      i      = i,
      tool   = tostring(r.tool or "*"),
      tier   = tostring(r.tier or ""),
      tags   = effective_tags(conf, r),
      reason = tostring(r.reason or ""),
      when   = json_array(when),
    }
  end
  return {
    rules           = json_array(rules),
    default_tier    = conf.default_tier,
    on_missing_path = conf.on_missing_path,
    mode            = conf.mode,
  }
end

-- Never throws and never changes a verdict: a dashboard without its policy panel
-- is a much smaller loss than a tool call that 500s.
local function policy_write(conf)
  local d = shm(conf)
  if not d or not cjson then return end
  local now = ngx.now()
  if last_policy_write > 0 and (now - last_policy_write) < POLICY_INTERVAL
     and d:get(POLICY_KEY) then
    return
  end
  local ok, err = pcall(function()
    return d:set(POLICY_KEY, cjson.encode(policy_snapshot(conf)))
  end)
  if not ok then
    kong.log.debug("[vard] policy snapshot: ", tostring(err))
    return
  end
  last_policy_write = now
end


-- The pending index. A shm has no key enumeration, so one key holds a JSON array
-- of ids. Capped at 200, and pruned on every read: an id whose record expired or
-- was already decided drops out there, which makes the read path self-healing,
-- so a lost decision write cannot leave a permanent ghost in the queue.
local IDX_KEY = "idx"
local IDX_CAP = 200

local function index_read(conf)
  local d = shm(conf)
  if not d then return {} end
  local raw = d:get(IDX_KEY)
  if not raw then return {} end
  local list = cjson.decode(raw)
  if type(list) ~= "table" then return {} end
  return list
end

-- Returns ok, room. `room` is false when the index is full: the cap used to
-- drop the OLDEST id, which silently took the longest-waiting hold off the
-- queue, off the dashboard and out of the reviewer's reach while its client was
-- still blocked on it. A queue that is full refuses the new call instead; see
-- the HOLD_CAPACITY branch in dispatch.
local function index_add(conf, id)
  local d = shm(conf)
  if not d then return nil, true end
  local list = index_read(conf)
  for _, v in ipairs(list) do
    if v == id then return true, true end
  end
  if #list >= IDX_CAP then return nil, false end
  list[#list + 1] = id
  return d:set(IDX_KEY, cjson.encode(list)), true
end

-- Returns the pending records, oldest first, each with its `id` filled in, and
-- writes the pruned index back.
local function index_pending(conf)
  local d = shm(conf)
  local list = index_read(conf)
  local kept, recs = {}, {}
  local now_ms = ngx.now() * 1000
  for _, id in ipairs(list) do
    local rec = approval_get(conf, id)
    -- Past its expiry it is not pending, whatever the record still says: the
    -- held coroutine may have died before it could stamp the record, and a
    -- queue read is the one moment we can heal that.
    local live = type(rec) == "table" and (rec.state == nil or rec.state == "pending")
                 and not (tonumber(rec.expires_at) and tonumber(rec.expires_at) <= now_ms)
    if live then
      kept[#kept + 1] = id
      rec.id = id
      -- Every caller of this function renders or serialises the record. The
      -- CSRF token belongs in one place only, the card's form, so it is dropped
      -- from the copy the queue, the dashboard and the JSON list see.
      rec.csrf = nil
      recs[#recs + 1] = rec
    end
  end
  if d and #kept ~= #list then d:set(IDX_KEY, cjson.encode(kept)) end
  return recs
end


-- The manifest's corner of the dict. Three key shapes, all written by the
-- gateway role and all read by the approval surface, which is a second plugin
-- instance on a second route and therefore cannot see the gateway's config:
--
--   manifest:tool:<name>  the verdict for one tool, as one short string
--                         "ok:<sha>" | "drift:<seen>:<pinned>" | "unpinned:<sha>"
--                         | "missing", and absent when no list has been seen
--   manifest:seen         the last tools/list this gateway read, as JSON
--   manifest:conf         the gateway's own manifest block, so /approvals/manifest
--                         can report the pins that are actually in force
--
-- No TTL on any of them. They are the answer to "what did this node last see",
-- and that answer stays true until the next list or a restart.
local MANIFEST_TOOL_PREFIX = "manifest:tool:"
local MANIFEST_SEEN_KEY    = "manifest:seen"
local MANIFEST_CONF_KEY    = "manifest:conf"

-- The manifest block when this instance has it turned on, nil otherwise. Every
-- branch the notary adds is behind this one call.
local function manifest_conf(conf)
  local m = conf and conf.manifest
  if type(m) ~= "table" or not m.enabled then return nil end
  return m
end

-- The pins as a name -> sha lookup. Config is a list because decK is, and every
-- reader here wants it the other way round.
local function manifest_pins(m)
  local out = {}
  local list = (type(m) == "table" and type(m.pins) == "table") and m.pins or {}
  for _, p in ipairs(list) do
    if type(p) == "table" and type(p.tool) == "string" and type(p.sha256) == "string" then
      out[p.tool] = p.sha256:lower()
    end
  end
  return out
end

-- One manifest:tool:<name> value, unpacked. Returns state, seen_sha, pinned_sha.
-- An absent or unrecognised value is "unverified": the gateway has not read a
-- list carrying this tool, so it knows nothing about it and asserts nothing.
local function manifest_state_of(raw)
  if type(raw) ~= "string" or raw == "" then return "unverified" end
  if raw == "missing" then return "missing" end
  local sha = raw:match("^ok:([0-9a-f]+)$")
  if sha then return "ok", sha, sha end
  local seen, pinned = raw:match("^drift:([0-9a-f]+):([0-9a-f]+)$")
  if seen then return "drift", seen, pinned end
  sha = raw:match("^unpinned:([0-9a-f]+)$")
  if sha then return "unpinned", sha end
  return "unverified"
end

-- The gateway's manifest block, left in the dict for the approval surface the
-- way `mode` and `policy` are. Throttled on the same 10 s interval and by the
-- same reasoning: pins change at decK speed, and a dict write per request buys
-- nothing.
local last_manifest_write = 0

local function manifest_conf_write(conf, m)
  local d = shm(conf)
  if not d or not cjson then return end
  local now = ngx.now()
  if last_manifest_write > 0 and (now - last_manifest_write) < POLICY_INTERVAL
     and d:get(MANIFEST_CONF_KEY) then
    return
  end
  local pins = {}
  for _, p in ipairs(type(m.pins) == "table" and m.pins or {}) do
    if type(p) == "table" and type(p.tool) == "string" and type(p.sha256) == "string" then
      pins[#pins + 1] = { tool = p.tool, sha256 = p.sha256:lower() }
    end
  end
  local ok, err = pcall(function()
    return d:set(MANIFEST_CONF_KEY, cjson.encode({
      enabled = true, on_unpinned = m.on_unpinned or "deny", pins = json_array(pins),
    }))
  end)
  if not ok then
    kong.log.debug("[vard] manifest snapshot: ", tostring(err))
    return
  end
  last_manifest_write = now
end


-- =======================================================================
-- Identity and signing
-- =======================================================================

-- Approval ids are generated without resty.jit-uuid: that module needs seeding,
-- and seeding belongs in init_worker, which Plugin Streaming forbids.
local function new_id()
  return ngx.md5(ngx.now() .. "|" .. ngx.worker.pid() .. "|" .. math.random()):sub(1, 16)
end


-- The CSRF token minted with an approval. Wider than an id because it is a
-- secret rather than a name, and mixed with a table address, which varies per
-- allocation and so does not repeat inside one clock tick the way the id's
-- inputs can.
local function new_token()
  return ngx.md5(table.concat({
    "csrf", ngx.now(), ngx.worker.pid(), math.random(), math.random(),
    tostring({}),
  }, "|"))
end


-- Constant-time string comparison, for the signature check below. A comparison
-- that returns on the first wrong byte tells an attacker who can time it how
-- much of a forged signature was right, one byte at a time. There is no early
-- exit here: the whole of the shorter string is always read, and only the two
-- lengths (which are not secret) change the work done.
local function constant_time_equal(a, b)
  if type(a) ~= "string" or type(b) ~= "string" then return false end
  local la, lb = #a, #b
  local diff = (la == lb) and 0 or 1
  local n = (la < lb) and la or lb
  for i = 1, n do
    diff = diff + ((a:byte(i) == b:byte(i)) and 0 or 1)
  end
  return diff == 0
end


-- The signer. HMAC-SHA256 through resty.openssl.hmac when the sandbox has it,
-- and ngx.hmac_sha1 when it does not: SHA-1 needs no require and is always
-- present in OpenResty, which is why it stays as the fallback rather than the
-- call being refused. The fallback announces itself once per worker so an
-- operator can tell which algorithm signed the tokens they are looking at.
--
-- The module lives in a table so a spec can drive both branches: setting
-- signing.openssl to nil is exactly what a sandbox without the module does.
local openssl_ok, openssl_hmac = pcall(require, "resty.openssl.hmac")
local signing = { openssl = openssl_ok and openssl_hmac or nil, warned = false }

local function hmac_digest(secret, payload)
  local mod = signing.openssl
  if mod then
    local ok, digest = pcall(function()
      local h = assert(mod.new(secret, "sha256"))
      assert(h:update(payload))
      return assert(h:final())
    end)
    if ok and type(digest) == "string" then return digest, "sha256" end
  end
  if not signing.warned then
    signing.warned = true
    kong.log.warn("[vard] resty.openssl.hmac is unavailable here, so MRTR ",
                  "requestState is signed with HMAC-SHA1. Add ",
                  "resty.openssl.hmac to the plugin's sandbox list for SHA-256.")
  end
  return ngx.hmac_sha1(secret, payload), "sha1"
end


-- Argument binding and MRTR requestState signing. The digest is over tool plus
-- canonical(arguments), so an approval minted for a benign call cannot be
-- replayed against a hostile one.

local function binding_digest(tool, arguments)
  local msg = tostring(tool) .. "|" .. canonical(arguments or {})
  local sha_ok, sha256 = pcall(require, "resty.sha256")
  if sha_ok and sha256 then
    local d = sha256:new()
    d:update(msg)
    return (ngx.encode_base64(d:final(), true))
  end
  -- Fallback if resty.sha256 is not on the streaming sandbox whitelist.
  return ngx.md5(msg)
end

local function sign_state(conf, id, binding, expiry)
  local secret = conf.hold and conf.hold.hmac_secret
  if not secret or secret == "" then return nil end
  local payload = table.concat({ "v1", id, binding, tostring(expiry) }, ".")
  local sig = ngx.encode_base64(hmac_digest(secret, payload), true)
  return payload .. "." .. sig
end

local function verify_state(conf, state, binding)
  if type(state) ~= "string" then return nil, "missing requestState" end
  -- The signature itself is re-derived below rather than compared field-by-field.
  local ver, id, bound, expiry = state:match("^(v1)%.([^%.]+)%.([^%.]+)%.([^%.]+)%..+$")
  if not ver then return nil, "malformed requestState" end
  local expected = sign_state(conf, id, bound, expiry)
  if not constant_time_equal(expected, state) then
    return nil, "bad requestState signature"
  end
  if tonumber(expiry) and tonumber(expiry) < ngx.time() then return nil, "requestState expired" end
  -- The whole point: the token is bound to these exact argument values.
  if bound ~= binding then return nil, "requestState does not match this call's arguments" end
  return id
end


-- Identity. Every field here is something the gateway established for itself:
-- the consumer and its groups come from an auth plugin that ran first (every
-- one of them has a higher priority than 825), and the IP from Kong's own
-- forwarded-for handling. Nothing the client merely asserted belongs in here.
local function principal()
  local c = kong.client.get_consumer()
  local groups = kong.client.get_consumer_groups() or {}
  local names = {}
  for _, g in ipairs(groups) do names[#names + 1] = g.name end
  local cred = kong.client.get_credential()
  return {
    consumer   = c and (c.username or c.custom_id or c.id) or "anonymous",
    consumer_id = c and c.id or nil,
    groups     = names,
    credential = cred and cred.id or nil,
    ip         = kong.client.get_forwarded_ip(),
  }
end


-- The client-supplied half of the evaluation root: the JSON-RPC params._meta
-- object plus the two MCP transport headers. session_id and proto live here and
-- not on `principal` because they are request headers, which anyone can set to
-- anything. A rule may read them; it must not treat them as identity. The
-- headers win over a same-named _meta key, so one call has one answer.
local function request_meta(params)
  local out = {}
  local m = (type(params) == "table") and params._meta or nil
  if type(m) == "table" then
    for k, v in pairs(m) do out[k] = v end
  end
  out.session_id = kong.request.get_header("mcp-session-id")   -- <= 2025-11-25 only
  out.proto      = kong.request.get_header("mcp-protocol-version")
  return out
end


-- =======================================================================
-- Access phase
-- =======================================================================

-- Three steps, in this order. guard_request turns an HTTP request into the
-- tools/call the policy can see, or answers it here and now; evaluate turns
-- that call into a decision; dispatch acts on the decision. All three are on
-- Vard._internal, so each can be driven on its own from the spec.
--
-- `ctx` is the scratch the three share: the parsed envelope's id, the tool and
-- its arguments, the identity and the client-supplied meta, the argument
-- binding digest, the raw body the sse relay resends, and kong.ctx.plugin.


-- The synthetic refusals: the verdicts no rule makes. Most of them are reached
-- before any rule has run, and two of them (a full approval queue, a spent
-- approval token) after. One shape for all of them, so a body the gateway
-- cannot inspect leaves exactly the trail a refused rule leaves: a
-- counter, a decision event in BOTH modes, and, in enforce, an answer through
-- respond() carrying the five x-vard headers. Returns the response, which is
-- nil in observe, and the sequence number the event was written under.
local function refuse_synthetic(conf, opts)
  bump(conf, opts.counter)
  local tags = opts.tags or effective_tags(conf, nil)
  local seq = event_put(conf, {
    kind = "decision", tier = "deny", mode = conf.mode, score = 0,
    tool = opts.tool, rule = opts.sentinel, rule_index = 0,
    reason = opts.reason, tags = tags,
  })
  if conf.mode ~= "enforce" then return nil, seq end
  return respond(conf, 200, opts.body or err_result(opts.rpc_id, opts.text),
                 decision_headers(conf, "deny", 0, opts.reason, tags, "application/json"),
                 seq), seq
end


-- Step 1: everything that has to hold before a verdict can exist. Returns
--   rpc, ctx   a tools/call to evaluate
--   nil, res   the request was answered here, and `res` is that answer
--   nil, nil   nothing of ours: let Kong proxy it
local function guard_request(conf)
  -- Publish the mode on every request, not only on decisions, so a decK flip
  -- shows on the dashboard as soon as anything reaches this route.
  do
    local d = shm(conf)
    if d and type(conf.mode) == "string" then pcall(d.set, d, MODE_KEY, conf.mode) end
  end

  -- The only pre-filter is the HTTP method: MCP tool calls are POSTs. Mcp-Method
  -- is client-controlled, so it never decides whether the body is parsed; skipping
  -- the parse on the header's say-so would be a bypass. The
  -- body is the sole authority and the header is only ever evidence of a
  -- lie, handled as METHOD_HEADER_MISMATCH below.
  if kong.request.get_method() ~= "POST" then return nil, nil end
  local hdr_method = kong.request.get_header("mcp-method")

  -- No parser, no inspection, and a route that cannot be inspected is not a
  -- route that can be governed. Fail closed rather than proxy blind.
  if not engine.cjson then
    kong.log.err("[vard] FAIL-CLOSED: cjson.safe unavailable; cannot inspect MCP traffic")
    return nil, (refuse_synthetic(conf, {
      counter = "engine_unavailable", sentinel = SENTINEL.engine_unavailable,
      reason  = "ENGINE_UNAVAILABLE", body = ENGINE_UNAVAILABLE_BODY,
    }))
  end

  -- Fail closed: a body we cannot inspect is a body we cannot govern.
  local raw, body_err = kong.request.get_raw_body()
  if not raw then
    kong.log.warn("[vard] FAIL-CLOSED: request body unreadable (", tostring(body_err),
                  "). Raise KONG_NGINX_HTTP_CLIENT_BODY_BUFFER_SIZE (default 8k is too small ",
                  "for tool arguments).")
    -- Synthetic verdicts get an event too, in both modes: a body the gateway
    -- could not read belongs on the dashboard, not in a log file an hour later.
    return nil, (refuse_synthetic(conf, {
      counter = "unreadable_body", sentinel = SENTINEL.unreadable_body,
      reason  = "UNREADABLE_BODY", rpc_id = cjson.null,
      text    = "The gateway could not inspect this request body, so the call was refused. " ..
                "Retry with smaller arguments.",
    }))
  end

  local rpc = cjson.decode(raw)
  if type(rpc) ~= "table" then
    -- cjson.safe answers nil for every decode failure, so this branch cannot
    -- tell a client that sent a scalar from a document the parser refused:
    -- too deeply nested, compressed, byte-order marked, truncated. A body the
    -- gateway cannot read is a body it cannot govern, exactly like the
    -- unreadable one above, and it gets the same fail-closed answer.
    kong.log.warn("[vard] FAIL-CLOSED: request body is not a JSON object")
    return nil, (refuse_synthetic(conf, {
      counter = "unparseable_body", sentinel = SENTINEL.unparseable_body,
      reason  = "UNPARSEABLE_BODY", rpc_id = cjson.null,
      text    = "The gateway could not parse this request body, so the call was refused.",
    }))
  end

  -- A batch is a body with no top-level `method`, which is the shape that used to
  -- slip past the tools/call filter. One request, one verdict: enforce refuses,
  -- observe logs.
  if rpc[1] ~= nil then
    kong.log.warn("[vard] BATCH_NOT_SUPPORTED: JSON-RPC batch on an MCP route")
    return nil, (refuse_synthetic(conf, {
      counter = "batch_refused", sentinel = SENTINEL.batch,
      reason  = "BATCH_NOT_SUPPORTED", rpc_id = cjson.null,
      text    = "Refused by Kong (vard). BATCH_NOT_SUPPORTED: send one JSON-RPC request " ..
                "per HTTP request so each tool call can be evaluated on its own.",
    }))
  end

  -- cjson omits a nil id, and the denial contract is exactly three top-level
  -- keys. A null id is a legal JSON-RPC id; a missing one would break the shape.
  local rpc_id = (rpc.id == nil) and cjson.null or rpc.id

  -- METHOD_HEADER_MISMATCH: the header disagrees with the body it mirrors. There
  -- is no benign reason for that, and only one of the two can be trusted.
  local method_mismatch
  if hdr_method and type(rpc.method) == "string" and hdr_method ~= rpc.method then
    local text = string.format(
      "Refused by Kong (vard). METHOD_HEADER_MISMATCH: the Mcp-Method header says " ..
      "%s but the JSON-RPC body says %s. The body is the sole authority at this gateway. " ..
      "This is a policy decision, not a transient error. Resend with a header that matches " ..
      "the body.", tostring(hdr_method), tostring(rpc.method))
    kong.log.warn("[vard] METHOD_HEADER_MISMATCH header=", tostring(hdr_method),
                  " body=", tostring(rpc.method))
    if conf.mode == "enforce" then
      if conf.log_fields then
        kong.log.set_serialize_value("vard", {
          tool = (type(rpc.params) == "table") and rpc.params.name or nil,
          tier = "deny", mode = conf.mode, rule = SENTINEL.header_mismatch,
          reason = "METHOD_HEADER_MISMATCH",
          method_header = tostring(hdr_method), method_body = tostring(rpc.method),
        })
      end
      bump(conf, "deny")
      local mm_who = principal()
      local mm_seq = event_put(conf, {
        kind = "decision", tier = "deny", mode = conf.mode, score = 0,
        tool = (type(rpc.params) == "table") and rpc.params.name or nil,
        rule = SENTINEL.header_mismatch, rule_index = 0,
        reason = "METHOD_HEADER_MISMATCH",
        tags = effective_tags(conf, nil),
        consumer = mm_who.consumer, groups = table.concat(mm_who.groups, ","),
        request = {
          jsonrpc = rpc.jsonrpc, id = rpc_id, method = rpc.method,
          params = { name = (type(rpc.params) == "table") and rpc.params.name or nil },
        },
      })
      return nil, respond(conf, 200, err_result(rpc_id, text),
        decision_headers(conf, "deny", 0, "METHOD_HEADER_MISMATCH",
                         effective_tags(conf, nil), "application/json"), mm_seq)
    end
    -- observe mode: logged, then let through. The flag rides along on the
    -- decision below, so the ledger shows which calls a flip to enforce would
    -- have refused on the header alone, without bumping the counters twice.
    method_mismatch = tostring(hdr_method)
  end

  -- The notary's one interest in traffic that is not a tools/call: a tools/list
  -- is where the tool identities the operator pinned are actually asserted, so
  -- it is marked here for body_filter to buffer and for the log phase to verify.
  -- Discovery stays ungoverned. `governed` is left false on purpose, so this
  -- response never reaches the decisions feed as an answer to a verdict.
  local manifest = manifest_conf(conf)
  if manifest then
    manifest_conf_write(conf, manifest)
    if rpc.method == "tools/list" then
      local c = plugin_ctx()
      if c then
        c.manifest_watch = true
        c.governed       = false
        c.manifest_id    = rpc_id
      end
    end
  end

  if rpc.method ~= "tools/call" or type(rpc.params) ~= "table" then
    return nil, nil   -- initialize / tools/list / notifications: not ours to govern
  end

  -- A tools/call whose `name` is a number, an object or absent is a call no
  -- rule can be written against: every `tool:` pattern reads a string. That is
  -- schema drift by another route, and it is answered the same way.
  local tool = rpc.params.name
  if type(tool) ~= "string" then
    kong.log.warn("[vard] SCHEMA_DRIFT: tools/call with no string params.name")
    return nil, (refuse_synthetic(conf, {
      counter = "schema_drift", sentinel = SENTINEL.schema_drift,
      reason  = "SCHEMA_DRIFT", rpc_id = rpc_id,
      text    = "Refused by Kong (vard). SCHEMA_DRIFT: this tools/call carries no tool name " ..
                "the gateway can read, so no rule could be evaluated against it.",
    }))
  end

  local ctx = {
    raw       = raw,
    rpc_id    = rpc_id,
    tool      = tool,
    arguments = type(rpc.params.arguments) == "table" and rpc.params.arguments or {},
    who       = principal(),
    meta      = request_meta(rpc.params),
    method_mismatch = method_mismatch,
  }
  ctx.binding = binding_digest(tool, ctx.arguments)

  -- MRTR retry path: an approved, argument-bound requestState releases the call.
  local state = rpc.params.requestState or rpc.requestState
  if state then
    local id, verr = verify_state(conf, state, ctx.binding)
    local rec = id and approval_get(conf, id)

    local in_flight = false

    if id and rec and rec.state == "approved" then
      -- One approval, one release. The token is burned here, before the call
      -- is let through: without that transition the same approved call can be
      -- re-sent until the signature expires, and every replay takes this
      -- branch, which writes no event, bumps no counter and sets no header.
      -- The record stays in the store, at `consumed`, so a second presentation
      -- is told apart from a forgery and can be answered precisely.
      --
      -- Read, check and write under the id's lock. Apart they are three steps,
      -- and N retries arriving together all read `approved` and all release.
      local locked, burned = with_lock(conf, id, function()
        local fresh = approval_get(conf, id)
        if type(fresh) ~= "table" or fresh.state ~= "approved" then return nil end
        fresh.state       = "consumed"
        fresh.consumed_at = ngx.time()
        approval_put(conf, id, fresh, ((conf.hold or {}).max_wait_seconds or 300) + 60)
        event_put(conf, { kind = "approval", approval_id = id, state = "consumed",
                          tool = fresh.tool, waited_ms = waited_ms(fresh) })
        return true
      end)

      if locked and burned then
        kong.log.notice("[vard] mrtr retry released approval ", id, " tool=", tool)
        if conf.log_fields then
          kong.log.set_serialize_value("vard",
            { tool = tool, tier = "allow", rule = SENTINEL.mrtr_approved, approval_id = id,
              mode = conf.mode, consumer = ctx.who.consumer })
        end
        return nil, nil   -- allow through; ai-mcp-proxy proxies normally
      end

      -- The burn did not happen: either another request holds this id or it
      -- had already spent the token between the read above and the lock. Both
      -- are refusals, through the state-rejected path below, and re-reading
      -- the record is what tells them apart.
      in_flight = not locked
      rec = approval_get(conf, id) or rec
    end

    -- Replayed, denied, expired, forged or minted on another node. In enforce
    -- this is a refusal with the verdict headers on it; in observe it is a
    -- record and nothing else, because observe blocks nothing: the call falls
    -- through to be evaluated on its own merits, exactly as if no token had
    -- been presented.
    local replayed = (rec and rec.state == "consumed")
    kong.log.warn("[vard] rejected requestState: ",
                  replayed and "already used"
                  or verr or ((rec and rec.state) or "unknown"))
    local res = refuse_synthetic(conf, {
      counter = "state_rejected", sentinel = SENTINEL.state_rejected,
      reason  = "STATE_REJECTED", rpc_id = rpc_id, tool = tool,
      text    = in_flight and "This approval is being released by another request " ..
                              "in flight; it is good for one call."
                or replayed and "This approval token was already used."
                or ("This approval token is not valid for this call: " ..
                    (verr or "the approval is still pending or was denied") .. "."),
    })
    if res then return nil, res end
  end

  return rpc, ctx
end


-- Step 2: rules, verdict, blast radius and tags, plus the two records every
-- decision leaves behind. Returns the decision: the verdict itself, the object
-- the log line carries, and the dashboard event with the sequence number it was
-- written under (nil for an enforce-mode hold, whose event waits for its
-- approval id in dispatch).
local function evaluate(conf, rpc, ctx)
  local root = {
    tool      = ctx.tool,
    method    = rpc.method,
    arguments = ctx.arguments,
    principal = ctx.who,
    meta      = ctx.meta,
  }
  local rule, rule_idx, rule_info = match_rules(conf.rules, ctx.tool, root)
  rule_info = rule_info or {}
  local tier, reason = resolve_verdict(conf, rule, rule_info)

  local score_conf = conf.score or {}
  local taint = kong.request.get_header(score_conf.taint_header or "x-vard-taint")
  local score, components = score_call(score_conf, ctx.tool, ctx.arguments, {
    taint     = (taint ~= nil and taint ~= "" and taint ~= "false"),
    overrides = rule and rule.score_overrides or nil,
  })

  local tags = effective_tags(conf, rule)

  -- The rule list the dashboard highlights against. Throttled to once per 10 s
  -- per worker, and written before the event so the first decision lands in it.
  policy_write(conf)

  local args_json, args_cut = encode_args(ctx.arguments)

  local rule_name = rule and rule.tool
      or (rule_info.invalid and SENTINEL.rule_invalid)
      or (rule_info.missing and tier == "hold" and SENTINEL.schema_drift)
      or SENTINEL.default

  local fields = {
    tool = ctx.tool, tier = tier, mode = conf.mode, score = score, tags = tags,
    rule = rule_name,
    -- 1-based position in conf.rules, 0 for the default tier and for every
    -- synthetic verdict. The dashboard highlights the rule this points at.
    rule_index = rule and rule_idx or 0,
    reason = reason,
    method_header_mismatch = ctx.method_mismatch,
    consumer = ctx.who.consumer, groups = table.concat(ctx.who.groups, ","),
    proto = ctx.meta.proto, session = ctx.meta.session_id,
    environment = components.environment_label,
    score_reversibility = components.reversibility,
    score_environment   = components.environment,
    score_fanout        = components.fanout,
    score_taint         = components.taint,
  }
  if conf.log_fields then
    kong.log.set_serialize_value("vard", fields)
  end

  -- The dashboard's record of this call, written in both modes for every verdict.
  -- A hold in enforce mode is the one case that waits: its approval id does not
  -- exist yet, so that event is written by dispatch instead.
  local event = {
    kind = "decision", tool = ctx.tool, tier = tier, mode = conf.mode, score = score,
    tags = tags, consumer = ctx.who.consumer, groups = fields.groups,
    rule = rule_name, rule_index = fields.rule_index, reason = reason,
    method_header_mismatch = ctx.method_mismatch,
    -- What the agent actually asked for, redacted and capped. This is the field
    -- that turns the decisions table from a list of verdicts into evidence.
    args           = args_json,
    args_truncated = args_cut or nil,
    score_components = {
      reversibility = components.reversibility,
      environment   = components.environment,
      fanout        = components.fanout,
      taint         = components.taint,
    },
    environment_label = components.environment_label,
    -- The envelope this verdict was made from, minus the arguments: those are
    -- already in `args`, and the drawer renders the two halves back together.
    request = {
      jsonrpc = rpc.jsonrpc, id = ctx.rpc_id, method = rpc.method,
      params = { name = ctx.tool },
    },
  }
  local deferred = (conf.mode == "enforce" and tier == "hold")
  local seq
  if not deferred then seq = event_put(conf, event) end

  -- The seam body_filter and log read. `governed` stays unset until a branch in
  -- dispatch decides this call actually proxies, which is what keeps tools/list
  -- and the approval route out of the response feed.
  local pctx = plugin_ctx()
  if pctx then
    pctx.decision_seq = seq
    pctx.t0 = ngx.now()
  end
  ctx.pctx = pctx

  kong.log.notice("[vard] ", conf.mode, " ", tier, " score=", score,
                  " tool=", ctx.tool, " consumer=", ctx.who.consumer)

  return {
    tier = tier, score = score, reason = reason, tags = tags,
    rule = rule_name, fields = fields, event = event, seq = seq,
    deferred = deferred,
  }
end


-- Step 2a: the notary, between the call and the rules. It answers a question no
-- rule can ask, because a rule reads arguments and this reads identity: is the
-- tool about to run the tool an operator approved? Returns nil when it has
-- nothing to say, and otherwise exactly the shape evaluate() returns, so
-- dispatch does the rest. That is the point of the shape: a manifest refusal
-- leaves exactly the trail a rule refusal leaves: one counter, one decision
-- event, the verdict headers, and the hold machinery when it holds. No surface
-- downstream needs a special case for it.
--
-- Blast radius is pinned at 90 rather than scored. The number a reviewer reads
-- has to mean "how much damage could these arguments do", and here the argument
-- values are beside the point: the tool itself is not the one that was reviewed.
local MANIFEST_SCORE = 90
local MANIFEST_TAGS  = "ASI04"

local MANIFEST_DRIFT_TEXT =
  "Refused by Kong (vard). Tool %s no longer matches the manifest that was approved: " ..
  "its description or schema changed since it was pinned. This is a policy decision, " ..
  "not a transient error. Do not retry the same call. A human must review the changed " ..
  "tool and re-pin it."

local MANIFEST_UNPINNED_TEXT =
  "Refused by Kong (vard). Tool %s is not in the approved manifest. This is a policy " ..
  "decision, not a transient error. Do not retry the same call. A human must review " ..
  "the tool and pin it."

-- The `reason` a decision carries, and through it the x-vard-reason header, the
-- approval card and the dashboard drawer. Every other decision's reason is
-- operator prose, so these are prose too rather than the bare code the
-- fail-closed refusals use: a drawer that reads "MANIFEST_UNPINNED" next to
-- "Deleting production is never an agent decision" is a drawer with two
-- registers in it.
--
-- The code stays first, so x-vard-reason still contains it, a log grep still
-- finds it, and header_safe's 240-byte cap can only ever eat the tail. Built
-- from the tool name, the two digests and config, and from nothing else: a
-- reason a reviewer acts on has to be the same string every time.
local MANIFEST_DRIFT_REASON =
  "MANIFEST_DRIFT: %s no longer matches the manifest that was approved. Its " ..
  "description or schema changed since it was pinned (seen %s, pinned %s). A human " ..
  "must review the changed tool and re-pin it."

local MANIFEST_MISSING_REASON =
  "MANIFEST_DRIFT: %s was pinned but is no longer offered by the tool server " ..
  "(pinned %s). A human must review why it is gone."

local MANIFEST_UNPINNED_REASON =
  "MANIFEST_UNPINNED: %s is not in the approved manifest (seen %s, no pin). " ..
  "on_unpinned=%s applies. Review the tool and pin it."

-- The first 12 hex of a digest, which is the prefix a human actually compares
-- and the same width the dashboard's hash chips use. "unknown" covers the two
-- cases with no digest to name: a `missing` key carries none of its own, and the
-- pin it was written against can have been taken out of the config since.
local function short_sha(s)
  if type(s) ~= "string" or s == "" then return "unknown" end
  return s:sub(1, 12)
end

local function manifest_check(conf, rpc, ctx)
  local m = manifest_conf(conf)
  if not m then return nil end

  local d = shm(conf)
  local state, seen, pinned =
    manifest_state_of(d and d:get(MANIFEST_TOOL_PREFIX .. ctx.tool))
  -- Set for every call, refusal or not: dispatch puts it on the wire as
  -- x-vard-manifest, and "ok" is as much of an answer as "drift" is.
  ctx.manifest_state = state

  local tier, code, reason, rule_name, deny_text
  if state == "drift" then
    tier, code, rule_name = "deny", "MANIFEST_DRIFT", SENTINEL.manifest_drift
    reason = string.format(MANIFEST_DRIFT_REASON, ctx.tool,
                           short_sha(seen), short_sha(pinned))
    deny_text = string.format(MANIFEST_DRIFT_TEXT, ctx.tool)
  elseif state == "missing" then
    -- A tool that was pinned and is no longer offered. The tool an operator
    -- approved is gone, and a name that resolves to nothing here may well
    -- resolve to something upstream: that is drift by another route, and it is
    -- refused as drift. The `missing` key carries no digest, so the pin the
    -- gateway is running with is where the one in the sentence comes from.
    pinned = pinned or manifest_pins(m)[ctx.tool]
    tier, code, rule_name = "deny", "MANIFEST_DRIFT", SENTINEL.manifest_drift
    reason = string.format(MANIFEST_MISSING_REASON, ctx.tool, short_sha(pinned))
    deny_text = string.format(MANIFEST_DRIFT_TEXT, ctx.tool)
  elseif state == "unpinned" then
    local on = m.on_unpinned or "deny"
    if on == "allow" then return nil end
    tier, code, rule_name = on, "MANIFEST_UNPINNED", SENTINEL.manifest_unpinned
    reason = string.format(MANIFEST_UNPINNED_REASON, ctx.tool, short_sha(seen), on)
    deny_text = string.format(MANIFEST_UNPINNED_TEXT, ctx.tool)
  else
    -- "ok" and "unverified". A tool this gateway has never seen in a list is a
    -- tool it knows nothing about, and knowing nothing is not evidence: the
    -- rules decide, exactly as they did before the notary existed.
    return nil
  end

  local manifest_fields = { state = state, seen = seen, pinned = pinned }

  policy_write(conf)
  local args_json, args_cut = encode_args(ctx.arguments)

  local fields = {
    tool = ctx.tool, tier = tier, mode = conf.mode, score = MANIFEST_SCORE,
    tags = MANIFEST_TAGS, rule = rule_name, rule_index = 0, reason = reason,
    method_header_mismatch = ctx.method_mismatch,
    consumer = ctx.who.consumer, groups = table.concat(ctx.who.groups, ","),
    proto = ctx.meta.proto, session = ctx.meta.session_id,
    -- The bare code alongside the prose, so a structured log sink can filter on
    -- it without matching against a sentence.
    manifest_code = code,
    manifest_state = state, manifest_seen = seen, manifest_pinned = pinned,
  }
  if conf.log_fields then
    kong.log.set_serialize_value("vard", fields)
  end

  local event = {
    kind = "decision", tool = ctx.tool, tier = tier, mode = conf.mode,
    score = MANIFEST_SCORE, tags = MANIFEST_TAGS,
    consumer = ctx.who.consumer, groups = fields.groups,
    rule = rule_name, rule_index = 0, reason = reason,
    method_header_mismatch = ctx.method_mismatch,
    args = args_json, args_truncated = args_cut or nil,
    -- The three fields the dashboard's drawer reads. Nothing else about this
    -- row is special, which is deliberate.
    manifest = manifest_fields,
    request = {
      jsonrpc = rpc.jsonrpc, id = ctx.rpc_id, method = rpc.method,
      params = { name = ctx.tool },
    },
  }
  local deferred = (conf.mode == "enforce" and tier == "hold")
  local seq
  if not deferred then seq = event_put(conf, event) end

  local pctx = plugin_ctx()
  if pctx then
    pctx.decision_seq = seq
    pctx.t0 = ngx.now()
  end
  ctx.pctx = pctx

  -- The code, not the sentence: this line is grepped, and the sentence is one
  -- kong.log.set_serialize_value away for anything that wants it.
  kong.log.notice("[vard] ", conf.mode, " ", tier, " ", code, " manifest=", state,
                  " tool=", ctx.tool, " consumer=", ctx.who.consumer)

  return {
    tier = tier, score = MANIFEST_SCORE, reason = reason, tags = MANIFEST_TAGS,
    rule = rule_name, fields = fields, event = event, seq = seq,
    deferred = deferred, deny_text = deny_text,
  }
end


-- Step 3: the verdict branches. Observe never blocks; allow proxies; deny
-- answers; hold mints an approval and hands the call to a transport.
local function dispatch(conf, decision, ctx)
  local tier, score, reason = decision.tier, decision.score, decision.reason
  local pctx = ctx.pctx

  -- Every governed tools/call answers with the verdict headers. Set here they
  -- ride on the upstream's response for an allow, and they are passed explicitly
  -- to the exits below so a short-circuited response carries them too.
  local exit_headers = decision_headers(conf, tier, score, reason, decision.tags,
                                        "application/json")
  -- The sixth header. `off` when the notary is not configured on this route,
  -- which is a real answer to "was this call's tool identity checked": absent
  -- would leave a reader unable to tell a disabled notary from an old build.
  exit_headers["x-vard-manifest"] = ctx.manifest_state or "off"
  for k, v in pairs(exit_headers) do
    if k ~= "Content-Type" then kong.response.set_header(k, v) end
  end

  -- Observe mode: the "would have" ledger. Never blocks.
  if conf.mode == "observe" then
    bump(conf, "observe")
    bump(conf, tier)
    if pctx then pctx.governed = true end   -- it proxies, so the answer is captured
    return
  end

  bump(conf, tier)

  if tier == "allow" then
    if pctx then pctx.governed = true end
    return
  end

  if tier == "deny" then
    -- `deny_text` is the notary's seam: a manifest refusal is not a decision
    -- made from the call's arguments, so it cannot say that it was. Every other
    -- deny leaves it nil and gets the sentence below.
    return respond(conf, 200, rpc_result(ctx.rpc_id, {
      resultType = "complete",
      isError    = true,
      content    = { { type = "text", text = decision.deny_text or string.format(
        "Refused by Kong (vard). Tool %s, blast radius %d/100. %s " ..
        "This is a policy decision made from the call's arguments, not a transient " ..
        "error. Do not retry the same call. Change the arguments, or ask a human to " ..
        "run it.",
        ctx.tool, score, reason) } },
    }), exit_headers, decision.seq)
  end

  -- tier == "hold"
  local hold_conf = conf.hold or {}

  -- Admission control. A hold costs a record in the dict, a slot in the only
  -- queue there is and, on the block transport, a connection for max_wait
  -- seconds. Without a ceiling an agent can mint them faster than a human can
  -- clear them, and the calls a reviewer is actually looking at are the ones
  -- that pay for it. Refusing the newest call is the only answer that protects
  -- the oldest. Observe never reaches this branch: it mints no records.
  local function refuse_capacity(note)
    kong.log.warn("[vard] HOLD_CAPACITY: ", note, "; refusing to hold another")
    local res, cap_seq = refuse_synthetic(conf, {
      counter = "hold_capacity", sentinel = SENTINEL.hold_capacity,
      reason  = "HOLD_CAPACITY", rpc_id = ctx.rpc_id, tool = ctx.tool,
      tags    = decision.tags,
      text    = "This call requires human approval, but the gateway's approval queue is " ..
                "full, so the call was refused. Retry once a reviewer has worked through " ..
                "the queue.",
    })
    if pctx then pctx.decision_seq = cap_seq end
    return res
  end

  local max_pending = hold_conf.max_pending or 50
  local id = new_id()
  local max_wait = hold_conf.max_wait_seconds or 300
  local created  = ngx.time()
  -- ms, so the page can run a countdown against Date.now() without converting.
  local expires_at = (created + max_wait) * 1000
  -- Nil on the way in: evaluate() defers an enforce-mode hold's event so it can
  -- carry the approval id, and both branches below write it.
  local seq
  -- Redacted and capped, the same way the decisions feed treats them. The
  -- record outlives the request, so an uncapped copy here is both a leak on
  -- every surface that renders it and an unbounded write into a shared dict.
  local stored_args, args_cut = stored_arguments(ctx.arguments,
                                                 hold_conf.max_stored_argument_bytes)

  -- Counting the queue and adding to it are one critical section. Apart, N
  -- calls arriving together all read a count of N-1, all pass the check and
  -- all mint, so max_pending is not a ceiling; and the index is a whole-array
  -- read-modify-write, so the losing writer's id drops out of the only
  -- enumeration of a hold there is and its client waits out max_wait for a
  -- card no reviewer can see.
  local locked, admit = with_lock(conf, "queue", function()
    local pending_now = #index_pending(conf)
    if pending_now >= max_pending then
      return { full = pending_now .. " pending approvals against a limit of " .. max_pending }
    end
    local ok, put_err = approval_put(conf, id, {
      state = "pending", tool = ctx.tool, arguments = stored_args,
      arguments_truncated = args_cut or nil,
      rule = decision.rule, reason = reason, score = score, tags = decision.tags,
      principal = ctx.who, created = created, expires_at = expires_at,
      -- Single-use CSRF token for the approve and deny forms on the card.
      -- Minted with the approval and never leaves the record except into that
      -- form; see csrf_ok() in the approval surface.
      csrf = new_token(),
    }, max_wait + 60)
    if not ok then return { store_failed = true, err = put_err } end
    -- The queue is the only enumeration of a hold there is. If it has no room,
    -- the record just written can never be seen, so it is dropped again and the
    -- call is refused rather than parked invisibly.
    local _, room = index_add(conf, id)
    if not room then
      approval_del(conf, id)
      return { full = IDX_CAP .. " ids in the pending index, which is its cap" }
    end
    return {}
  end)

  if not locked then
    return refuse_capacity("another request holds the approval queue's lock")
  end
  if admit.full then
    return refuse_capacity(admit.full)
  end
  if admit.store_failed then
    kong.log.err("[vard] FAIL-CLOSED: cannot store approval (", tostring(admit.err),
                 "). Set KONG_NGINX_HTTP_LUA_SHARED_DICT=\"", conf.shm_name, " 16m\".")
    seq = event_put(conf, decision.event)   -- no approval id to carry: the store is gone
    if pctx then pctx.decision_seq = seq end
    return respond(conf, 200, err_result(ctx.rpc_id,
      "This call requires human approval but the gateway's approval store is unavailable."),
      exit_headers, seq)
  end

  decision.event.approval_id = id
  decision.event.expires_at  = expires_at
  seq = event_put(conf, decision.event)
  if pctx then pctx.decision_seq = seq end

  local link = (hold_conf.approval_base_url or "http://localhost:8000/approvals") .. "/" .. id
  if conf.log_fields then
    kong.log.set_serialize_value("vard.approval_id", id)
  end
  kong.log.notice("[vard] HOLD ", id, " tool=", ctx.tool, " score=", score, " -> ", link)

  local transport = hold_conf.transport
  if transport == "mrtr" then
    return hold_mrtr(conf, id, ctx.rpc_id, link, ctx.binding, exit_headers, seq)
  end
  if transport == "block" then
    -- A released block hold proxies normally, so the upstream answer is captured
    -- like an allow. hold_block routes its refusals through respond(), which
    -- clears this again.
    if pctx then pctx.governed = true end
    return hold_block(conf, id, ctx.rpc_id, link, exit_headers, seq)
  end
  return hold_sse(conf, id, ctx.rpc_id, link, ctx.raw, exit_headers)
end


function Vard:access(conf)
  if conf.role == "approval_ui" then
    return serve_approval_ui(conf)
  end

  -- The AI Gateway lane governs nothing: it never reads the request body, never
  -- bumps a verdict counter and never writes MODE_KEY. All it wants here is a
  -- clock reading. `governed` stays false, so body_filter stays out.
  if conf.role == "llm_observer" then
    local c = plugin_ctx()
    if c then
      c.t0 = ngx.now()
      c.governed = false
    end
    return
  end

  local rpc, ctx = guard_request(conf)
  if not rpc then return ctx end

  -- Identity before arguments. A tool that is not the one an operator approved
  -- short-circuits the rules: evaluating a changed tool's arguments against a
  -- ruleset written for the tool it used to be is the failure this control is
  -- there to stop. Returns nil when the notary is off or has nothing to say.
  local manifest_decision = manifest_check(conf, rpc, ctx)
  if manifest_decision then
    return dispatch(conf, manifest_decision, ctx)
  end

  return dispatch(conf, evaluate(conf, rpc, ctx), ctx)
end


-- =======================================================================
-- Hold transports
-- =======================================================================

local function sse_write(chunk)
  ngx.print(chunk)
  return ngx.flush(true)
end


-- One SSE event carrying an arbitrary body. `data:` is a per-line field, so a
-- body with a newline in it needs one `data: ` line per line of body: a raw
-- newline inside a single field ends the event there, and a client reading a
-- multi-line answer got the first line and a parse error for the rest. Pure,
-- so the spec can assert on the frame without a socket.
local function sse_frame(body)
  local out = { "event: message" }
  body = tostring(body):gsub("\r\n", "\n"):gsub("\n$", "")
  for line in (body .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = "data: " .. line
  end
  -- A blank line ends the event, and the frame ends with a newline of its own.
  out[#out + 1] = ""
  out[#out + 1] = ""
  return table.concat(out, "\n")
end

local function sse_data(body)
  return sse_write(sse_frame(body))
end

local function sse_json(obj)
  return sse_data(cjson.encode(obj))
end


-- An approved sse hold is relayed by the plugin itself, which means it leaves
-- the gateway without whatever ai-mcp-proxy, key-auth or a request-transformer
-- on this route would have injected. A plugin cannot ask Kong what else is
-- configured on its route, so this cannot be detected: the warning fires
-- whenever the one seam that could carry those headers is empty.
local function warn_missing_relay_headers(conf)
  local extra = (conf.hold or {}).upstream_headers
  if type(extra) == "table" and next(extra) ~= nil then return false end
  kong.log.warn("[vard] hold.transport=sse relays the approved call from the plugin, ",
                "so it bypasses any credential-injecting plugin on this route. ",
                "hold.upstream_headers is empty: set it if the upstream needs an ",
                "Authorization header, an API key or a session header.")
  return true
end


-- Once we have flushed a byte we own the response, so an approved SSE hold must
-- call the upstream itself rather than falling through to ai-mcp-proxy.
local function relay_upstream(conf, raw_body)
  if not http then
    return nil, "resty.http unavailable in this sandbox"
  end
  local url = (conf.hold or {}).upstream_url
  if not url or url == "" then
    local svc = kong.router.get_service()
    if not svc then return nil, "no service bound to this route" end
    -- Known limitation: this reconstruction assumes the route strips no prefix
    -- the upstream still needs re-added. Set hold.upstream_url when it does.
    -- service.path wins when set; otherwise the original request path is used.
    local p = svc.path
    if not p or p == "" or p == "/" then p = kong.request.get_path() end
    url = string.format("%s://%s:%d%s", svc.protocol or "http", svc.host,
                        svc.port or 80, p)
  end
  local headers = {
    ["Content-Type"] = "application/json",
    ["Accept"]       = "application/json, text/event-stream",
    ["MCP-Protocol-Version"] = kong.request.get_header("mcp-protocol-version"),
  }
  -- This request leaves the gateway from the plugin, so it misses whatever
  -- ai-mcp-proxy would have injected. `hold.upstream_headers` is that seam.
  local extra = (conf.hold or {}).upstream_headers
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      if type(k) == "string" and v ~= nil then headers[k] = tostring(v) end
    end
  end

  local c = http.new()
  c:set_timeout(60000)
  return c:request_uri(url, {
    method  = "POST",
    body    = raw_body,
    headers = headers,
  })
end


-- transport = block : no bytes written, so on approval we simply return and
-- Kong (and ai-mcp-proxy) proxy the call normally. Capped by the client's
-- first-byte timer, which is why it is the stage fallback and not the default.
function hold_block(conf, id, rpc_id, link, hdrs, decision_seq)
  -- `conf.hold` is optional in the schema, so every default is repeated here.
  -- Arithmetic on a nil max_wait_seconds would throw inside a held request.
  local h = conf.hold or {}
  local max_wait = h.max_wait_seconds or 300
  local deadline = ngx.now() + max_wait
  repeat
    ngx.sleep(1)
    local rec = approval_get(conf, id)
    if rec and rec.state == "approved" then return end          -- fall through: proxy it
    if rec and rec.state == "denied" then
      return respond(conf, 200,
        err_result(rpc_id, "Denied by a human reviewer at the gateway. Approval " .. id .. "."),
        hdrs or JSON_CT, decision_seq)
    end
  until ngx.now() >= deadline
  bump(conf, "timeout")
  local timed_out = mark_timeout(conf, id)
  event_put(conf, { kind = "approval", approval_id = id, state = "timeout",
                    tool = timed_out.tool, waited_ms = waited_ms(timed_out) })
  return respond(conf, 200,
    err_result(rpc_id, "Held for human approval and timed out after " ..
               max_wait .. "s. Review at " .. link .. "."), hdrs or JSON_CT, decision_seq)
end


-- transport = sse : early first byte (<10ms), notifications/progress keepalives
-- so MCP-level idle timers reset, then relay-and-stream on approval.
function hold_sse(conf, id, rpc_id, link, raw_body, hdrs)
  local h = conf.hold or {}
  local max_wait = h.max_wait_seconds or 300
  local interval = h.progress_interval_seconds or 5
  -- Said at hold time rather than at relay time: the operator reading the log
  -- while a call waits is the one who can still fix the config before it is
  -- released.
  warn_missing_relay_headers(conf)
  ngx.status = 200
  ngx.header["Content-Type"]      = "text/event-stream"
  ngx.header["Cache-Control"]     = "no-cache"
  ngx.header["X-Accel-Buffering"] = "no"
  ngx.header["Mcp-Approval-Id"]   = id
  -- The verdict headers go out with the very first byte, before the hold loop.
  for k, v in pairs(hdrs or {}) do
    if k ~= "Content-Type" then ngx.header[k] = v end
  end
  sse_write((": vard hold %s awaiting human approval at %s\n\n"):format(id, link))

  local deadline = ngx.now() + max_wait
  local elapsed  = 0
  repeat
    ngx.sleep(1)
    elapsed = elapsed + 1
    local rec = approval_get(conf, id)

    if rec and rec.state == "approved" then
      local res, err = relay_upstream(conf, raw_body)
      if not res then
        sse_json(err_result(rpc_id, "Approved, but the gateway could not reach the MCP server: "
                                    .. tostring(err)))
      elseif (res.headers["Content-Type"] or ""):find("event-stream", 1, true) then
        sse_write(res.body)                       -- already SSE-framed upstream
      else
        sse_data(res.body)
      end
      return ngx.exit(ngx.HTTP_OK)
    end

    if rec and rec.state == "denied" then
      sse_json(err_result(rpc_id,
        "Denied by a human reviewer at the gateway. Approval " .. id ..
        ". Do not retry this call; change the arguments or ask a human to run it."))
      return ngx.exit(ngx.HTTP_OK)
    end

    if elapsed % interval == 0 then
      sse_json({ jsonrpc = "2.0", method = "notifications/progress", params = {
        progressToken = id,
        progress      = elapsed,
        total         = max_wait,
        message       = "Awaiting human approval at " .. link,
      } })
    end
  until ngx.now() >= deadline

  bump(conf, "timeout")
  local timed_out = mark_timeout(conf, id)
  event_put(conf, { kind = "approval", approval_id = id, state = "timeout",
                    tool = timed_out.tool, waited_ms = waited_ms(timed_out) })
  sse_json(err_result(rpc_id, "Held for human approval and timed out after " ..
                      max_wait .. "s. Approval id " .. id .. "."))
  return ngx.exit(ngx.HTTP_OK)
end


-- transport = mrtr : the stateless MCP 2026-07-28 answer. No socket held; the
-- client re-issues the ORIGINAL tools/call with the echoed requestState.
-- Nothing here waits, so there is no timeout path to stamp: an unanswered mrtr
-- hold ages out of the queue on the expires_at check in index_pending, and its
-- signed state stops verifying at the same moment.
function hold_mrtr(conf, id, rpc_id, link, binding, hdrs, decision_seq)
  local h = conf.hold or {}
  local expiry = ngx.time() + (h.max_wait_seconds or 300)
  local state  = sign_state(conf, id, binding, expiry)
  if not state then
    kong.log.err("[vard] hold.transport=mrtr requires hold.hmac_secret; refusing call")
    return respond(conf, 200, err_result(rpc_id,
      "Held for human approval, but the gateway is missing its signing key. Call refused."),
      hdrs or JSON_CT, decision_seq)
  end
  return respond(conf, 200, rpc_result(rpc_id, {
    resultType    = "input_required",
    inputRequests = {
      vard_approval = {
        message = "This call is held for human approval. Approve at " .. link ..
                  ", then retry this exact call with the requestState echoed back.",
        schema  = { type = "object",
                    properties = { approval_id = { type = "string" } },
                    required = { "approval_id" } },
      },
    },
    requestState = state,
  }), hdrs or JSON_CT, decision_seq)
end


-- =======================================================================
-- Approval surface
-- =======================================================================

-- role = approval_ui : the approval surface, served by the gateway itself and
-- protected with stock basic-auth. No sidecar, no extra container.


local function html_escape(s)
  return (tostring(s):gsub("[&<>\"']", {
    ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;",
    ["\""] = "&quot;", ["'"] = "&#39;",
  }))
end


-- One stylesheet for the three server-rendered approval pages: the card, the
-- queue and the decision result. They carried three different looks before this
-- and read as three different products; these are the dashboard's own tokens cut
-- down to what a page with a table, a list and two buttons needs. Inlined,
-- because these pages have to render on a node that never received ui.lua.
local PAGE_CSS = table.concat({
  "<style>",
  ":root{color-scheme:light;--g:#f6f7f9;--s:#fff;--b:#dfe3e8;",
  "--t:#131922;--m:#48525f;--code:#f4f6f9}",
  "@media(prefers-color-scheme:dark){:root{color-scheme:dark;--g:#07090d;",
  "--s:#0d1017;--b:#222935;--t:#e7ede5;--m:#9aa5b1;--code:#080b11}}",
  "body{font:15px/1.6 ui-sans-serif,system-ui,sans-serif;max-width:52rem;",
  "margin:3rem auto;padding:0 1rem;background:var(--g);color:var(--t)}",
  "h1{font-size:1.3rem;margin:0 0 .4rem}h2{font-size:1rem;margin:1.6rem 0 .4rem}",
  "a{color:inherit}small,.m{color:var(--m)}",
  "table{border-collapse:collapse;width:100%;margin:1rem 0}",
  "th{text-align:left;width:11rem;padding:.45rem .6rem;background:var(--s);",
  "border-bottom:1px solid var(--b);font-weight:600}",
  "td{padding:.45rem .6rem;border-bottom:1px solid var(--b)}",
  "pre{background:var(--code);border:1px solid var(--b);padding:1rem;",
  "border-radius:.4rem;overflow-x:auto}",
  "ul{list-style:none;padding:0}li{padding:.7rem .8rem;background:var(--s);",
  "border:1px solid var(--b);border-radius:.4rem;margin-bottom:.6rem}",
  "input{font:inherit;padding:.35rem .5rem;background:var(--s);color:var(--t);",
  "border:1px solid var(--b);border-radius:.3rem}",
  "button{font:inherit;padding:.6rem 1.4rem;border:0;border-radius:.3rem;",
  "color:#fff;cursor:pointer;margin-right:.6rem}",
  ".a{background:#15803d}.d{background:#b91c1c}",
  "</style>",
})

local function page_head(title)
  return table.concat({
    "<!doctype html><meta charset=utf-8>",
    "<meta name=viewport content=\"width=device-width,initial-scale=1\">",
    "<title>", html_escape(title), "</title>", PAGE_CSS,
  })
end


-- Every counter bump() writes, as "m:" .. key, grouped by what it means. The
-- keys are unchanged; the grouping is what tells the two Prometheus families
-- apart. `internal` is counted for the dashboard and exported nowhere: an
-- observe-mode pass and the fail-closed refusals are neither a verdict nor a
-- human decision, and the single mixed counter that used to carry them all
-- under one label made "hold" and "approved" look like the same kind of number.
local METRIC_KEYS = {
  verdicts  = { "allow", "deny", "hold" },
  approvals = { "approved", "denied", "timeout" },
  internal  = { "observe", "unreadable_body", "unparseable_body", "engine_unavailable",
                "batch_refused", "schema_drift", "hold_capacity", "state_rejected" },
}

-- The counters the live dashboard paints. A subset of METRIC_KEYS on purpose:
-- these seven are the ones with a place in the request path.
local STATE_KEYS = { "allow", "deny", "hold", "observe", "approved",
                     "denied", "timeout" }

-- The AI Gateway lane's three dials, written by the llm_observer role. They are
-- deliberately NOT in `counters`: a model call is not a verdict, and adding it
-- to the ledger would inflate the numbers the ledger line reports.
local LLM_STATE_KEYS = { calls = "llm_calls",
                         prompt_tokens = "llm_prompt_tokens",
                         completion_tokens = "llm_completion_tokens" }

-- Polled endpoints. `no-store` because a proxy or a browser caching a snapshot
-- of a live view is worse than no live view at all.
local LIVE_JSON_CT = { ["Content-Type"] = "application/json",
                       ["Cache-Control"] = "no-store" }
local LIVE_HTML_CT = { ["Content-Type"] = "text/html; charset=utf-8",
                       ["Cache-Control"] = "no-store" }


-- Does the caller want JSON? The approval surface answers a browser in HTML and
-- everything else in JSON, off this one header.
local function wants_json()
  local accept = kong.request.get_header("accept") or ""
  return accept:find("application/json", 1, true) ~= nil
end


-- One query-string argument as a string. Never throws.
local function query_arg(name)
  local ok, q = pcall(kong.request.get_query)
  if not ok or type(q) ~= "table" then return nil end
  local v = q[name]
  if type(v) == "table" then v = v[1] end
  if type(v) ~= "string" or v == "" then return nil end
  return v
end

-- GET /approvals/metrics : two families, because a verdict and a human's answer
-- to a hold are two different measurements. vard_decisions_total counts what the
-- policy decided; vard_approvals_total counts how the held calls ended.
local function serve_metrics(conf)
  local d = shm(conf)
  local function count(k) return (d and d:get("m:" .. k)) or 0 end

  local out = {
    "# HELP vard_decisions_total Policy decisions by verdict.",
    "# TYPE vard_decisions_total counter",
  }
  for _, k in ipairs(METRIC_KEYS.verdicts) do
    out[#out + 1] = string.format("vard_decisions_total{verdict=\"%s\"} %d", k, count(k))
  end
  out[#out + 1] = "# HELP vard_approvals_total Human decisions on held calls."
  out[#out + 1] = "# TYPE vard_approvals_total counter"
  for _, k in ipairs(METRIC_KEYS.approvals) do
    out[#out + 1] = string.format("vard_approvals_total{decision=\"%s\"} %d", k, count(k))
  end

  return kong.response.exit(200, table.concat(out, "\n") .. "\n",
                            { ["Content-Type"] = "text/plain; version=0.0.4" })
end


-- GET /approvals/events?since=<seq>&limit=<n>, the dashboard's tail. `since`
-- missing means from the beginning of whatever the ring still holds; the answer
-- always carries the latest seq, even when nothing happened.
local function serve_events(conf)
  local latest, evs = events_since(conf, query_arg("since"), query_arg("limit"))
  return kong.response.exit(200, cjson.encode({
    seq = latest, events = json_array(evs),
  }), LIVE_JSON_CT)
end


-- What this node knows about the tool manifest, assembled for both readers.
-- The approval surface is a second plugin instance on a second route, so the
-- gateway's pins reach it the way the gateway's mode and rules do: through the
-- dict. conf.manifest is only the fallback for a node where the two roles share
-- one config, and it is never the authority when the dict has an answer.
--
-- One row per tool seen or pinned, in the order the upstream listed them and
-- then in config order for the pins that list did not carry. A pin with no row
-- would be a tool an operator approved and no surface ever mentions again.
local function manifest_snapshot(conf)
  local d = shm(conf)
  local function decode(key)
    local raw = d and d:get(key)
    local ok, v = pcall(cjson.decode, raw or "")
    return (ok and type(v) == "table") and v or nil
  end

  local block = decode(MANIFEST_CONF_KEY)
  if not block then
    local m = (type(conf) == "table") and conf.manifest or nil
    block = { enabled = type(m) == "table" and m.enabled or false,
              on_unpinned = type(m) == "table" and m.on_unpinned or nil,
              pins = type(m) == "table" and m.pins or nil }
  end
  local on_unpinned = (type(block.on_unpinned) == "string") and block.on_unpinned or "deny"

  local pin_list, pinned_by_name = {}, {}
  for _, p in ipairs(type(block.pins) == "table" and block.pins or {}) do
    if type(p) == "table" and type(p.tool) == "string" and type(p.sha256) == "string" then
      pin_list[#pin_list + 1] = { tool = p.tool, sha256 = p.sha256 }
      pinned_by_name[p.tool] = p.sha256
    end
  end

  local snap = decode(MANIFEST_SEEN_KEY) or {}
  local seen_by_name, seen_order = {}, {}
  for _, t in ipairs(type(snap.tools) == "table" and snap.tools or {}) do
    if type(t) == "table" and type(t.name) == "string" then
      seen_by_name[t.name] = t.sha256
      seen_order[#seen_order + 1] = t.name
    end
  end

  local rows, listed = {}, {}
  local function add(name)
    if listed[name] then return end
    listed[name] = true
    local state, s, p = manifest_state_of(d and d:get(MANIFEST_TOOL_PREFIX .. name))
    rows[#rows + 1] = {
      name          = name,
      sha256        = s or seen_by_name[name] or cjson.null,
      state         = state,
      pinned_sha256 = p or pinned_by_name[name] or cjson.null,
    }
  end
  for _, name in ipairs(seen_order) do add(name) end
  for _, p in ipairs(pin_list) do add(p.tool) end

  return {
    enabled     = block.enabled and true or false,
    on_unpinned = on_unpinned,
    seen_at     = tonumber(snap.at) or cjson.null,
    unreadable  = snap.unreadable and true or false,
    tools       = rows,
    pins        = pin_list,
  }
end


-- The decK block an operator pastes, built from what this node observed rather
-- than from what it is already configured with: `make pin` is "approve the
-- manifest I just looked at". Config is reviewed and committed by a human, so
-- this prints and writes nothing.
local function manifest_deck(snap)
  local pins = {}
  for _, t in ipairs(snap.tools) do
    if type(t.sha256) == "string" then
      pins[#pins + 1] = { tool = t.name, sha256 = t.sha256 }
    end
  end
  -- Nothing observed yet: the pins already in force are the honest answer, and
  -- an operator who has not listed anything gets an empty block rather than a
  -- silently wrong one.
  if #pins == 0 then pins = snap.pins end
  table.sort(pins, function(a, b) return a.tool < b.tool end)

  local out = { "manifest:", "  enabled: true",
                "  on_unpinned: " .. snap.on_unpinned }
  if #pins == 0 then
    out[#out + 1] = "  pins: []"
  else
    out[#out + 1] = "  pins:"
    for _, p in ipairs(pins) do
      -- Quoted only when it has to be: an MCP tool name is a plain identifier
      -- and reads better unquoted in a file a human reviews.
      local name = p.tool
      if not name:match("^[%a_][%w_%.%-]*$") then
        name = "\"" .. name:gsub("[\\\"]", "\\%0") .. "\""
      end
      out[#out + 1] = "    - tool: " .. name
      out[#out + 1] = "      sha256: " .. p.sha256
    end
  end
  return table.concat(out, "\n") .. "\n"
end


-- GET /approvals/manifest : what the gateway last saw, what it was pinned
-- against, and the block that turns the first into the second. A GET, so it
-- needs no CSRF token for the same reason nothing else on this surface does:
-- it changes nothing.
local function serve_manifest(conf)
  local snap = manifest_snapshot(conf)

  local accept = kong.request.get_header("accept") or ""
  if query_arg("format") == "deck" or accept:find("text/yaml", 1, true) then
    return kong.response.exit(200, manifest_deck(snap),
      { ["Content-Type"] = "text/yaml; charset=utf-8", ["Cache-Control"] = "no-store" })
  end

  return kong.response.exit(200, cjson.encode({
    seen_at    = snap.seen_at,
    unreadable = snap.unreadable,
    tools      = json_array(snap.tools),
    pins       = json_array(snap.pins),
  }), LIVE_JSON_CT)
end


-- GET /approvals/state : one snapshot for the dashboard's first paint, so the
-- page has counters, a queue and a seq before its first poll returns.
local function serve_state(conf)
  local d = shm(conf)
  local counters = {}
  for _, k in ipairs(STATE_KEYS) do
    counters[k] = tonumber(d and d:get("m:" .. k)) or 0
  end
  local llm = {}
  for field, key in pairs(LLM_STATE_KEYS) do
    llm[field] = tonumber(d and d:get("m:" .. key)) or 0
  end

  local mode = d and d:get(MODE_KEY)
  if type(mode) ~= "string" or mode == "" then mode = "unknown" end

  -- The policy the gateway role last snapshotted. Absent until the gateway has
  -- made its first decision, and the page has an empty state for exactly that.
  local policy, policy_meta
  local raw  = d and d:get(POLICY_KEY)
  local snap = raw and cjson.decode(raw) or nil
  if type(snap) == "table" then
    policy      = json_array(snap.rules)
    policy_meta = {
      default_tier    = snap.default_tier    or cjson.null,
      on_missing_path = snap.on_missing_path or cjson.null,
    }
  end

  -- The manifest panel's data, on the endpoint the dashboard already polls, so
  -- it stays one request per tick. Same tool objects as /approvals/manifest and
  -- no pins array: the page renders state, not config.
  local man = manifest_snapshot(conf)

  return kong.response.exit(200, cjson.encode({
    mode        = mode,
    counters    = counters,
    llm         = llm,
    pending     = json_array(index_pending(conf)),
    seq         = event_seq(conf),
    policy      = policy or json_array({}),
    policy_meta = policy_meta
               or { default_tier = cjson.null, on_missing_path = cjson.null },
    manifest    = { enabled = man.enabled, seen_at = man.seen_at,
                    unreadable = man.unreadable, tools = json_array(man.tools) },
  }), LIVE_JSON_CT)
end


-- GET /approvals/live : the dashboard. ui.lua is a third module, which Plugin
-- Streaming does not guarantee will travel with the plugin, so it is loaded with
-- pcall: its absence is a signpost, never a 500.
local function serve_live(conf)
  local ok, ui = pcall(require, "kong.plugins.vard.ui")
  if ok and type(ui) == "table" and type(ui.page) == "function" then
    local rendered, html = pcall(ui.page, conf)
    if rendered and type(html) == "string" then
      return kong.response.exit(200, html, LIVE_HTML_CT)
    end
    kong.log.err("[vard] ui.page() failed: ", tostring(html))
  end
  return kong.response.exit(200, table.concat({
    "<!doctype html><meta charset=utf-8><title>Vard live</title>",
    "<style>body{font:15px/1.5 ui-sans-serif,system-ui,sans-serif;max-width:40rem;",
    "margin:4rem auto;padding:0 1rem;color:#111}code{font-size:.9em}",
    "@media(prefers-color-scheme:dark){body{background:#09090b;color:#e4e4e7}}</style>",
    "<h1>The live dashboard module is not installed</h1>",
    "<p>This node has no <code>kong/plugins/vard/ui.lua</code>, so there is ",
    "nothing to render here. The gate itself is unaffected.</p>",
    "<p><a href=\"/approvals\">Go to the approval queue</a></p>",
  }), LIVE_HTML_CT)
end


local function render_approval_page(conf, id, rec)
  -- Arguments too big to store whole are kept as the JSON text they were cut
  -- from, so they render as they stand rather than as a quoted string.
  local args_json = (type(rec.arguments) == "string") and rec.arguments
                    or cjson.encode(rec.arguments or {})
  local rows = {}
  local function row(k, v)
    rows[#rows + 1] = ("<tr><th>%s</th><td>%s</td></tr>"):format(html_escape(k), html_escape(v))
  end
  row("Tool", rec.tool or "?")
  row("Agent", (rec.principal and rec.principal.consumer) or "anonymous")
  row("Consumer groups", table.concat((rec.principal and rec.principal.groups) or {}, ", "))
  row("Verdict", "hold")
  row("Blast radius", tostring(rec.score or 0) .. " / 100")
  row("Rule", rec.rule or SENTINEL.default)
  row("Reason", rec.reason or "No rule reason recorded.")
  row("Tags", (rec.tags and rec.tags ~= "") and (rec.tags:gsub(",", ", ")) or "none")
  row("Approval id", id)
  row("State", rec.state or "pending")

  return table.concat({
    page_head("Vard approval " .. id),
    "<h1>Held tool call: human approval required</h1>",
    "<p><a href=\"/approvals\">&larr; all pending holds</a></p>",
    "<table>", table.concat(rows), "</table>",
    "<h2>Arguments</h2><pre>", html_escape(args_json), "</pre>",
    rec.arguments_truncated
      and "<p><small>Arguments truncated: this call carried more than the gateway stores.</small></p>"
      or "",
    -- One form, two submit buttons, so the note travels with either decision.
    -- POST /approvals/<id> with decision=approve|deny is the same code path.
    -- The hidden token is what makes this form the only page that can post it:
    -- see csrf_ok() below.
    "<form method=POST action=\"/approvals/", html_escape(id), "\">",
    "<input type=hidden name=token value=\"", html_escape(rec.csrf or ""), "\">",
    "<p><label>Note (optional)<br><input name=note size=60></label></p>",
    "<button class=a name=decision value=approve type=submit>Approve</button>",
    "<button class=d name=decision value=deny type=submit>Deny</button></form>",
    "<p><small>Vard ", Vard.VERSION,
    " &middot; approving releases the call that is currently held at the gateway.</small></p>",
  })
end


-- GET /approvals : the queue. HTML for a human, a JSON array for anything that
-- asks. An empty queue is 200 with an empty list, never a 404: "nothing is
-- pending" is a successful answer, and a 404 here would make a health check lie.
local function serve_approval_list(conf)
  local recs = index_pending(conf)

  if wants_json() then
    -- cjson encodes an empty Lua table as {}, and this endpoint promises [].
    local body = (#recs == 0) and "[]" or cjson.encode(recs)
    return kong.response.exit(200, body, JSON_CT)
  end

  local items = {}
  for _, rec in ipairs(recs) do
    items[#items + 1] = table.concat({
      "<li><a href=\"/approvals/", html_escape(rec.id), "\"><code>",
      html_escape(rec.tool or "?"), "</code></a> ",
      "<span class=m>", tostring(rec.score or 0), "/100 &middot; ",
      html_escape((rec.principal and rec.principal.consumer) or "anonymous"),
      "</span><br><small>", html_escape(rec.reason or ""), "</small></li>",
    })
  end

  return kong.response.exit(200, table.concat({
    page_head("Vard approvals"),
    "<h1>Pending holds (", tostring(#recs), ")</h1>",
    #recs == 0 and "<p>Nothing is waiting for a human right now.</p>"
                or ("<ul>" .. table.concat(items) .. "</ul>"),
    "<p><small>Vard ", Vard.VERSION, "</small></p>",
  }), HTML_CT)
end


-- One form field out of an application/x-www-form-urlencoded POST body.
-- Never throws: a body Kong cannot parse simply yields nil.
local function form_field(name)
  local ok, body = pcall(kong.request.get_body, "application/x-www-form-urlencoded")
  if not ok or type(body) ~= "table" then return nil end
  local v = body[name]
  if type(v) == "table" then v = v[1] end
  if type(v) ~= "string" or v == "" then return nil end
  return v
end


-- Cross-site request forgery. Approving is a state change made by a browser
-- that is already holding a basic-auth credential for this route, so without a
-- second proof any page on the internet could post the reviewer's approval for
-- them. Two proofs are accepted, and a POST needs one of them:
--
--   * the token minted with the hold and rendered into the card's form. A page
--     on another origin cannot read it, and the record is decided once, so the
--     token is good for exactly one decision.
--   * an API caller that asks for JSON and sets X-Vard-Request. No form, image
--     or beacon can send a custom header, so a browser has to preflight it, and
--     the same-origin policy stops the preflight from being answered.
--
-- GET never mutates, so nothing else on this surface needs a token. A hold
-- minted by an older version carries no token and can only be decided the
-- second way, which is the safe direction to fail in.
local function csrf_ok(rec)
  local hdr = kong.request.get_header("x-vard-request")
  if wants_json() and type(hdr) == "string" and hdr ~= "" then return true end
  local token = form_field("token")
  if type(token) ~= "string" or type(rec) ~= "table" then return false end
  return constant_time_equal(token, rec.csrf)
end

local CSRF_MESSAGE =
  "403 Forbidden. This approval needs its own token: open the approval page " ..
  "and use the form, or call it as an API with Accept: application/json and " ..
  "X-Vard-Request: 1.\n"


-- Who is deciding. The approval route sits behind stock basic-auth, so Kong has
-- already authenticated a consumer by the time we run.
local function decided_by()
  local c = kong.client.get_consumer()
  if c and (c.username or c.custom_id) then return c.username or c.custom_id end
  local cred = kong.client.get_credential()
  if cred and cred.username then return cred.username end
  return "unknown"
end


-- The machine-readable half of a decision: same fields for 200, 409 and 404, so
-- the dashboard's approve button can render every outcome from one shape.
local function decision_body(id, rec, err)
  return {
    id         = id,
    state      = (rec and rec.state) or "unknown",
    decided_by = rec and rec.decided_by or nil,
    tool       = rec and rec.tool or nil,
    error      = err,
  }
end


-- The check, the write, the counter and the event are one step under the
-- approval's own lock. Apart they are a read-modify-write, so two decisions
-- issued together both read `pending`, both bump a counter and both write an
-- event, with the last write deciding. Nothing in here may exit the request:
-- every answer is composed after the lock has been given back.
local function decide_approval(conf, id, rec, decision)
  local locked, out = with_lock(conf, id, function()
    -- Re-read inside the lock. The copy the caller was handed was read before
    -- the lock existed, and a decision that landed in between is exactly the
    -- race this is here to lose cleanly.
    local fresh = approval_get(conf, id) or rec
    if fresh.state and fresh.state ~= "pending" then
      return { rec = fresh, conflict = true }
    end

    fresh.state      = (decision == "approve") and "approved" or "denied"
    fresh.decided_at = ngx.time()
    fresh.decided_by = decided_by()
    fresh.note       = form_field("note")
    -- TTL is refreshed so the held coroutine and the browser both still see it.
    approval_put(conf, id, fresh, ((conf.hold or {}).max_wait_seconds or 300) + 60)
    bump(conf, fresh.state)
    event_put(conf, {
      kind = "approval", approval_id = id, state = fresh.state,
      decided_by = fresh.decided_by, note = fresh.note, tool = fresh.tool,
      waited_ms = waited_ms(fresh),
    })
    return { rec = fresh }
  end)

  -- Another request is deciding this same approval right now. Answered with
  -- the shape a second decision already gets, so a caller needs no new branch.
  if not locked then
    if wants_json() then
      return kong.response.exit(409, cjson.encode(
        decision_body(id, rec, "a decision on this approval is in progress")), JSON_CT)
    end
    return kong.response.exit(409, table.concat({
      page_head("Decision in progress"),
      "<h1>Decision in progress</h1><p>A decision on approval <code>",
      html_escape(id), "</code> is in progress. Reload the card to see it.</p>",
    }), HTML_CT)
  end

  rec = out.rec
  if out.conflict then
    if wants_json() then
      return kong.response.exit(409,
        cjson.encode(decision_body(id, rec, "already decided")), JSON_CT)
    end
    return kong.response.exit(409, table.concat({
      page_head("Already decided"),
      "<h1>Already decided</h1><p>Approval <code>", html_escape(id),
      "</code> was already <strong>", html_escape(rec.state), "</strong>",
      rec.decided_by and (" by " .. html_escape(rec.decided_by)) or "", ".</p>",
    }), HTML_CT)
  end

  kong.log.notice("[vard] approval ", id, " -> ", rec.state, " by ", rec.decided_by)

  if wants_json() then
    return kong.response.exit(200, cjson.encode(decision_body(id, rec)), JSON_CT)
  end

  return kong.response.exit(200, table.concat({
    page_head(rec.state),
    "<h1>", rec.state == "approved" and "Approved" or "Denied", "</h1>",
    "<p>Call <code>", html_escape(rec.tool or "?"), "</code> (", html_escape(id),
    ") is now <strong>", rec.state, "</strong> by ", html_escape(rec.decided_by),
    ". The held call releases within 1s.</p>",
    "<p><a href=\"/approvals\">Back to the queue</a></p>",
  }), HTML_CT)
end


function serve_approval_ui(conf)
  local path   = kong.request.get_path()
  local method = kong.request.get_method()

  -- `/vard` and `/vard/` are the dashboard, served by the approvals route and
  -- therefore behind the same basic-auth. Everything else under `/vard/` is
  -- folded onto `/approvals/` so the page's absolute links work from either.
  if path:match("^/vard/?$") then
    return serve_live(conf)
  end
  local under_vard = path:match("^/vard/(.+)$")
  if under_vard then
    path = "/approvals/" .. under_vard
  end

  -- Reserved sub-paths first. `live`, `events`, `state`, `metrics` and
  -- `manifest` are routes, not approval ids, and must never reach the id lookup
  -- below.
  local reserved = path:match("/approvals/([%a_]+)/?$")
  if reserved == "metrics"  then return serve_metrics(conf) end
  if reserved == "events"   then return serve_events(conf) end
  if reserved == "state"    then return serve_state(conf) end
  if reserved == "live"     then return serve_live(conf) end
  if reserved == "manifest" then return serve_manifest(conf) end

  -- /approvals and /approvals/ are the queue, with or without the slash.
  if path:match("/approvals/?$") then
    if method ~= "GET" then
      return kong.response.exit(405, "<h1>405</h1><p>The queue is read-only.</p>", HTML_CT)
    end
    return serve_approval_list(conf)
  end

  local id, action = path:match("/approvals/([^/]+)/?(%a*)$")
  if not id then
    return kong.response.exit(404, "<h1>404</h1><p>No approval id in path.</p>", HTML_CT)
  end

  local rec = approval_get(conf, id)
  if not rec then
    if wants_json() then
      return kong.response.exit(404,
        cjson.encode(decision_body(id, nil, "unknown or expired approval")), JSON_CT)
    end
    return kong.response.exit(404,
      "<h1>Unknown or expired approval</h1><p>" .. html_escape(id) .. "</p>", HTML_CT)
  end

  if method == "GET" then
    return kong.response.exit(200, render_approval_page(conf, id, rec), HTML_CT)
  end

  if method == "POST" then
    -- Before anything else: no token, no decision. Checked ahead of the
    -- decision itself so a forged post cannot even learn whether it named a
    -- verdict this gateway understands.
    if not csrf_ok(rec) then
      kong.log.warn("[vard] rejected an approval POST with no valid CSRF token, id ", id)
      return kong.response.exit(403, CSRF_MESSAGE,
                                { ["Content-Type"] = "text/plain; charset=utf-8" })
    end

    -- POST /approvals/<id>/approve|deny, or POST /approvals/<id> with a form
    -- field decision=approve|deny. Same code path, deliberately.
    local decision = action
    if decision == nil or decision == "" then decision = form_field("decision") end
    if decision ~= "approve" and decision ~= "deny" then
      if wants_json() then
        return kong.response.exit(400, cjson.encode(
          decision_body(id, rec, "expected decision=approve or decision=deny")), JSON_CT)
      end
      return kong.response.exit(400,
        "<h1>400</h1><p>Expected decision=approve or decision=deny.</p>", HTML_CT)
    end
    return decide_approval(conf, id, rec, decision)
  end

  return kong.response.exit(405, "<h1>405</h1>", HTML_CT)
end


-- =======================================================================
-- Observer
-- =======================================================================

-- A finite number, or nil. Everything the llm_observer role reads comes out of
-- another plugin's serialized log record, so a missing field, a string and a NaN
-- are all live possibilities and all mean the same thing: there is no number.
local function finite(v)
  v = tonumber(v)
  if v == nil or v ~= v or v == math.huge or v == -math.huge then return nil end
  return v
end

-- Same as bump, by an amount. A nil or non-positive amount leaves the counter
-- alone, so a provider that reports no usage cannot be told apart from one that
-- reported zero by looking at the dial, which is the honest reading.
local function bump_by(conf, key, amount)
  amount = finite(amount)
  if not amount or amount <= 0 then return end
  local d = shm(conf)
  if d then pcall(d.incr, d, "m:" .. key, math.floor(amount), 0) end
end


-- role = llm_observer : the AI Gateway lane. It reads what someone else already
-- counted, writes no verdict, and may never fail a request. Two sources, tried
-- in that order: ai-proxy's serialized statistics on the offline profiles, and
-- the OpenAI-format answer Kong AI Gateway 2.0 returns on the Konnect ones.

-- ai-proxy with logging.log_statistics publishes through
-- kong.log.set_serialize_value, and the PDK reads a dotted key as nested tables,
-- so kong.log.serialize() carries ai.proxy.meta (provider_name, request_model,
-- response_model) and ai.proxy.usage (prompt_tokens, completion_tokens,
-- total_tokens, and cost when a price list is configured).

-- Verified on Kong Gateway 3.15.0.5, where observability.lua sets NAMESPACE
-- "proxy". Older builds namespaced the block by plugin name, hence the
-- ai["ai-proxy"] fallback.

local function llm_stats()
  local ok, s = pcall(kong.log.serialize)
  if not ok or type(s) ~= "table" or type(s.ai) ~= "table" then return nil, nil end
  local blk = s.ai.proxy
  if type(blk) ~= "table" then blk = s.ai["ai-proxy"] end
  if type(blk) ~= "table" then return nil, nil end
  return (type(blk.usage) == "table") and blk.usage or nil,
         (type(blk.meta)  == "table") and blk.meta  or nil
end


-- The second source, and on the Konnect profiles the only one. Kong AI Gateway
-- 2.0 holds the providers and their keys, so this node proxies plain HTTP to it
-- and nothing publishes an ai block at all. What comes back is an
-- OpenAI-format answer, whose `usage` object carries the same three token
-- counts under the same three names, and whose `model` field names what
-- answered. Read out of the buffer body_filter filled.
local function llm_body_stats(c)
  if not c or not c.buf or not cjson_ok then return nil, nil end
  local ok, doc = pcall(cjson.decode, table.concat(c.buf))
  -- A body cut off at the cap does not parse, and that is the right answer:
  -- half a JSON object is not a token count.
  if not ok or type(doc) ~= "table" then return nil, nil end
  local usage = (type(doc.usage) == "table") and doc.usage or nil
  local model = (type(doc.model) == "string" and doc.model ~= "") and doc.model or nil
  return usage, model
end


-- Kong AI Gateway 2.0 stamps `X-Kong-LLM-Model: <provider>/<model>` on every
-- answer when the AI Model has config.model.name_header set, which is where the
-- provider name comes from once ai-proxy's meta block is gone. A value with no
-- slash is taken as a bare model name.
local function llm_header_model()
  local ok, v = pcall(kong.response.get_header, "X-Kong-LLM-Model")
  if not ok or type(v) ~= "string" or v == "" then return nil, nil end
  local provider, model = v:match("^([^/]+)/(.+)$")
  if provider then return provider, model end
  return nil, v
end


-- An explicit JSON null rather than an absent key, so the dashboard can render a
-- dash for "the gateway saw the call but the provider reported no usage".
local function nullable(v)
  if v == nil then return cjson and cjson.null or nil end
  return v
end


local function llm_log(conf)
  local c = plugin_ctx()
  if c then
    if c.llm_logged then return end
    c.llm_logged = true
  end

  pcall(function()
    local usage, meta = llm_stats()
    local provider = meta and meta.provider_name or nil
    -- What answered, falling back to what was asked for: a provider that
    -- resolves an alias reports the real one, and that is the one to show.
    local model    = meta and (meta.response_model or meta.request_model) or nil

    -- Whatever the ai block did not supply, the answer itself might. Each field
    -- is filled independently, so a lane with half a record still reports the
    -- other half rather than nothing.
    if not (usage and provider and model) then
      local hdr_provider, hdr_model = llm_header_model()
      local body_usage, body_model  = llm_body_stats(c)
      usage    = usage    or body_usage
      provider = provider or hdr_provider
      model    = model    or hdr_model or body_model
    end

    local prompt     = finite(usage and usage.prompt_tokens)
    local completion = finite(usage and usage.completion_tokens)
    local total      = finite(usage and usage.total_tokens)
    local cost       = finite(usage and usage.cost)

    local ok_status, status = pcall(kong.response.get_status)

    local t0 = tonumber(c and c.t0)
    local latency = 0
    if t0 then latency = math.floor((ngx.now() - t0) * 1000 + 0.5) end
    if latency < 0 then latency = 0 end

    local route
    local ok_route, r = pcall(kong.router.get_route)
    if ok_route and type(r) == "table" then route = r.name end

    local consumer
    local ok_cons, cons = pcall(kong.client.get_consumer)
    if ok_cons and type(cons) == "table" then
      consumer = cons.username or cons.custom_id or cons.id
    end

    -- No `mode` key on purpose: event_put mirrors that field into MODE_KEY, and
    -- an observer must never overwrite the mode the gateway role is running in.
    event_put(conf, {
      kind              = "llm",
      provider          = nullable(provider),
      model             = nullable(model),
      route             = nullable(route),
      status            = (ok_status and finite(status)) or 0,
      prompt_tokens     = nullable(prompt),
      completion_tokens = nullable(completion),
      total_tokens      = nullable(total),
      cost              = nullable(cost),
      latency_ms        = latency,
      consumer          = nullable(consumer),
    })

    bump(conf, "llm_calls")
    bump_by(conf, "llm_prompt_tokens", prompt)
    bump_by(conf, "llm_completion_tokens", completion)
  end)
end


-- =======================================================================
-- Log and body_filter phases
-- =======================================================================

-- The response body as the dashboard shows it, capped at 2048 bytes. A table is
-- a body this plugin wrote and is encoded as it stands; a string that parses as
-- JSON is decoded, redacted and re-encoded, because an upstream may hand back a
-- token it was asked to mint; anything else is kept as the raw prefix. `over`
-- says the caller already dropped bytes, so the marker goes on regardless.
local BODY_MAX = 2048

-- The notary's cap on a tools/list body. See body_filter for why it is its own
-- number and not this one.
local MANIFEST_BODY_MAX = 65536

function encode_response_body(value, over)
  local s
  if type(value) == "string" then
    s = value
    if cjson then
      local ok, decoded = pcall(cjson.decode, value)
      if ok and type(decoded) == "table" then
        local enc_ok, enc = pcall(json_value, redact(decoded))
        if enc_ok and type(enc) == "string" then s = enc end
      end
    end
  elseif type(value) == "table" then
    local ok, enc = pcall(json_value, value)
    if not ok or type(enc) ~= "string" then return nil, false end
    s = enc
  else
    return nil, false
  end

  if #s > BODY_MAX then
    return s:sub(1, BODY_MAX - 3) .. "...", true
  end
  if over then
    if #s > BODY_MAX - 3 then s = s:sub(1, BODY_MAX - 3) end
    return s .. "...", true
  end
  return s, false
end


-- body_filter phase : accumulate the upstream answer, up to the cap. In this
-- phase the PDK hands back one chunk, not the assembled body, so the chunks are
-- collected by hand. ngx.arg[1] is read and never written, and once the buffer
-- is full copying stops, which keeps a streamed answer out of a 16m dict.

function Vard:body_filter(conf)
  local c = plugin_ctx()
  if not c or c.responded then return end
  -- approval_ui writes its own bodies and has no business reading them back.
  -- The gateway role buffers only what it governed. The observer buffers every
  -- model answer it sees, because with Kong AI Gateway 2.0 in front of the
  -- providers this node runs no ai-proxy, and the token counts live in that
  -- body. Same buffer, same cap: one accumulator for both lanes.
  -- The notary adds one more reason to buffer: a tools/list is not governed and
  -- never will be, but it is the one response whose contents are a control.
  if conf.role == "gateway" then
    if not (c.governed or c.manifest_watch) then return end
  elseif conf.role ~= "llm_observer" then
    return
  end
  -- A tools/list body is not a dashboard field, it is the input to a control,
  -- and 2048 bytes is well under one real MCP server's five tool schemas. So the
  -- notary's own buffer is wider. It is still capped, still per-request, and a
  -- body that reaches this cap is still read as unreadable: nothing is refused
  -- on half a list. The wider cap applies only to a response nothing else reads,
  -- which is why it cannot widen what the decisions feed stores.
  local cap = BODY_MAX
  if c.manifest_watch and not c.governed then cap = MANIFEST_BODY_MAX end
  if (c.buf_len or 0) >= cap then return end

  pcall(function()
    local chunk = ngx.arg[1]
    if type(chunk) ~= "string" or chunk == "" then return end
    local room = cap - (c.buf_len or 0)
    c.buf = c.buf or {}
    if #chunk > room then
      c.buf[#c.buf + 1] = chunk:sub(1, room)
      c.buf_len  = cap
      c.buf_over = true          -- bytes were dropped: the marker goes on
    else
      c.buf[#c.buf + 1] = chunk
      c.buf_len = (c.buf_len or 0) + #chunk
    end
  end)
end


-- The JSON-RPC envelope out of a buffered tools/list response. Two transports
-- reach here: application/json, which is the body as it stands, and
-- text/event-stream, which carries one JSON document per `data:` payload. The
-- content type is not consulted, because a decode that succeeds is a stronger
-- answer than a header claiming it should: what matters is whether an envelope
-- came out, not what the upstream said it was sending.
--
-- An SSE stream may carry notifications before the answer, so the object whose
-- id matches the request wins and the last one is the fallback.
local function manifest_envelope(raw, want_id)
  local doc = cjson.decode(raw)
  if type(doc) == "table" then return doc end

  local matched, last
  for line in (raw .. "\n"):gmatch("([^\n]*)\n") do
    local payload = line:match("^data:%s?(.*)$")
    if payload and payload ~= "" then
      local d = cjson.decode(payload)
      if type(d) == "table" then
        last = d
        if want_id ~= nil and d.id == want_id then matched = d end
      end
    end
  end
  return matched or last
end


-- log phase, when the access phase marked this request a tools/list : hash every
-- tool the upstream offered and write the verdicts the next tools/call reads.
-- This is the only place a manifest key is written, and it is deliberately here
-- rather than in body_filter: the body is not whole until the last chunk, and
-- half a manifest is not a manifest.
--
-- Nothing in here refuses anything. A body that could not be read leaves every
-- per-tool key exactly as it was: drift is asserted from a list that was read,
-- or it is not asserted.
local function manifest_record(conf, c)
  local m = manifest_conf(conf)
  local d = shm(conf)
  if not m or not d or not cjson then return end

  local raw = table.concat(c.buf or {})
  local doc
  if not c.buf_over and raw ~= "" then doc = manifest_envelope(raw, c.manifest_id) end
  local tools = (type(doc) == "table" and type(doc.result) == "table")
                and doc.result.tools or nil
  if type(tools) ~= "table" or type(next(tools)) == "string" then tools = nil end

  if type(tools) ~= "table" then
    kong.log.warn("[vard] manifest: this tools/list body could not be read",
                  c.buf_over and " (it was cut at the buffer cap)" or "",
                  ", so no pin was verified and nothing was refused on that basis")
    d:set(MANIFEST_SEEN_KEY, cjson.encode({ at = ngx.now(), unreadable = true }))
    return
  end

  local pins = manifest_pins(m)
  local seen_list, seen_names = {}, {}

  for _, tool in ipairs(tools) do
    local sha = hash_tool(tool)
    if sha then
      local name = tool.name
      seen_names[name] = true
      seen_list[#seen_list + 1] = { name = name, sha256 = sha }
      local pinned = pins[name]
      if not pinned then
        d:set(MANIFEST_TOOL_PREFIX .. name, "unpinned:" .. sha)
      elseif pinned == sha then
        d:set(MANIFEST_TOOL_PREFIX .. name, "ok:" .. sha)
      else
        -- The one event the notary writes on its own account. It is not a
        -- decision: nothing was refused here, and the refusal, if there is one,
        -- happens on the next call to this tool.
        d:set(MANIFEST_TOOL_PREFIX .. name, "drift:" .. sha .. ":" .. pinned)
        kong.log.warn("[vard] MANIFEST DRIFT tool=", name)
        event_put(conf, { kind = "manifest", tool = name, state = "drift",
                          seen = sha, pinned = pinned })
      end
    end
  end

  -- A tool the operator pinned and this list no longer offers. The approved
  -- tool is gone, and the next call naming it is answered as drift: a name that
  -- resolves to nothing here may well resolve to something upstream.
  for name in pairs(pins) do
    if not seen_names[name] then d:set(MANIFEST_TOOL_PREFIX .. name, "missing") end
  end

  d:set(MANIFEST_SEEN_KEY,
        cjson.encode({ at = ngx.now(), tools = json_array(seen_list) }))
end


-- log phase : one response event for the call the access phase let through. No
-- cosockets here, which is fine: a shm write is not one. The whole body is best
-- effort, because a request that has already been answered must not fail now.

function Vard:log(conf)
  if conf.role == "llm_observer" then return llm_log(conf) end
  if conf.role ~= "gateway" then return end
  local c = plugin_ctx()
  if not c then return end

  -- The tools/list lane. Best effort and pcall'd: a tool schema deep enough to
  -- exhaust the Lua stack is a body the notary declines to read, not a request
  -- that fails after it has already been answered.
  if c.manifest_watch and not c.manifest_logged then
    c.manifest_logged = true
    local ok, err = pcall(manifest_record, conf, c)
    if not ok then kong.log.warn("[vard] manifest: ", tostring(err)) end
  end

  if not c.governed or c.responded or c.response_logged then return end
  c.response_logged = true

  pcall(function()
    local ok, status = pcall(kong.response.get_status)
    local t0 = tonumber(c.t0)
    local latency = 0
    if t0 then latency = math.floor((ngx.now() - t0) * 1000 + 0.5) end
    if latency < 0 then latency = 0 end

    local body, cut = encode_response_body(table.concat(c.buf or {}), c.buf_over)
    event_put(conf, {
      kind = "response", for_seq = c.decision_seq,
      status = (ok and tonumber(status)) or 0,
      body = body, body_truncated = cut or nil,
      latency_ms = latency, source = "upstream",
      headers = vard_headers_sent(),
    })
  end)
end


-- =======================================================================
-- Exports
-- =======================================================================

-- Exported for the specs. The first group is pure: no PDK, no shared state and
-- no I/O, which is what lets spec/vard/01-policy_spec.lua run them on plain Lua.
-- The second group needs a PDK double and is driven by 03-handler_spec.lua.
Vard._internal = {
  resolve_path       = resolve_path,
  eval_predicate     = eval_predicate,
  match_rules        = match_rules,
  resolve_verdict    = resolve_verdict,
  effective_tags     = effective_tags,
  validate_predicate = validate_predicate,
  score_call         = score_call,
  canonical          = canonical,
  canonical_json     = canonical_json,
  tool_matches       = tool_matches,
  redact             = redact,
  encode_args        = encode_args,
  stored_arguments   = stored_arguments,
  policy_snapshot    = policy_snapshot,
  encode_response_body = encode_response_body,
  constant_time_equal  = constant_time_equal,
  sse_frame            = sse_frame,
  SENTINEL             = SENTINEL,

  -- These touch the PDK, the shared dict or both.
  engine         = engine,
  index_add      = index_add,
  hmac_digest    = hmac_digest,
  signing        = signing,
  request_meta   = request_meta,
  csrf_ok        = csrf_ok,
  guard_request  = guard_request,
  evaluate       = evaluate,
  dispatch       = dispatch,

  -- The notary. hash_tool needs resty.sha256, manifest_engine is the seam a
  -- spec takes it away through, and the last three read and write the dict.
  hash_tool         = hash_tool,
  manifest_engine   = manifest_engine,
  manifest_state_of = manifest_state_of,
  manifest_check    = manifest_check,
  manifest_snapshot = manifest_snapshot,
  manifest_deck     = manifest_deck,
  warn_missing_relay_headers = warn_missing_relay_headers,
}


return Vard
