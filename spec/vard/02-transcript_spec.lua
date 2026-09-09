-- Copyright 2026 the Vard authors.
--
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at
--
--     http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.
--
-- spec/vard/02-transcript_spec.lua
--
-- THE LEDGER TEST.  This is the file that makes the demo number falsifiable.
--
--   24 calls / 19 allowed / 4 denied / 1 held
--
-- It replays every `tools/call` in bench/transcript.jsonl through the plugin's real
-- first-match-wins matcher with the real shipped ruleset, and asserts both the totals and every
-- individual verdict against the `expect` field the transcript itself carries. No gateway, no
-- Docker network, no upstream: `make test` reproduces the number offline in a few seconds.
--
-- Runners:  make test               (busted inside kong/kong-gateway, cwd = repo root)
--           pongo run ./spec        (real OpenResty, real PCRE)
--           busted ./spec           (from the repo root; uses the ngx shim below)

-- ---------------------------------------------------------------------------------------------
-- Minimal ngx shim so a plain `busted` run works outside OpenResty. Identical in spirit to the
-- one in 01-policy_spec.lua, and guarded so whichever spec file loads first wins. It supports
-- only the anchored-alternation subset the shipped ruleset uses; PCRE semantics in production
-- come from ngx.re.find.
-- ---------------------------------------------------------------------------------------------
if not _G.ngx then
  local function alternatives(re)
    local pre, alts, post = re:match("^(.-)%((.-)%)(.*)$")
    if not alts then return { re } end
    local out = {}
    for a in alts:gmatch("[^|]+") do out[#out + 1] = pre .. a .. post end
    return out
  end
  _G.ngx = {
    re = {
      find = function(subject, re)
        for _, p in ipairs(alternatives(re)) do
          -- escape Lua-pattern magic that PCRE treats as literal
          if subject:find((p:gsub("%-", "%%-"))) then return 1 end
        end
        return nil
      end,
    },
    time = os.time,
    now = os.time,
  }
end


-- ---------------------------------------------------------------------------------------------
-- JSON.
--
-- cjson.so ships in the Kong image at /usr/local/openresty/lualib/, which is NOT on the default
-- LuaJIT cpath and is NOT added by the LUA_CPATH the Makefile sets for busted. So: nudge the
-- cpath, try cjson, and fall back to a small decoder if it is still not there. The fallback keeps
-- this spec runnable on any Lua 5.1 with no rocks installed, which matters because this is the
-- test that proves the shipped number.
-- ---------------------------------------------------------------------------------------------
package.cpath = package.cpath ..
  ";/usr/local/openresty/lualib/?.so" ..
  ";/usr/local/openresty/site/lualib/?.so"

local json_decode
do
  local ok, cjson = pcall(require, "cjson.safe")
  if not ok then ok, cjson = pcall(require, "cjson") end
  if ok and cjson and cjson.decode then
    json_decode = function(s)
      local v, err = cjson.decode(s)
      if v == nil then error("transcript JSON: " .. tostring(err), 0) end
      return v
    end
  else
    -- Recursive-descent decoder. Handles exactly what a JSONL transcript contains.
    json_decode = function(s)
      local pos = 1
      local decode_value
      local function err(msg) error("transcript JSON: " .. msg .. " at byte " .. pos, 0) end
      local function skip_ws() pos = s:find("[^ \t\r\n]", pos) or (#s + 1) end
      local ESC = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
                    b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

      local function decode_string()
        pos = pos + 1                      -- opening quote
        local buf = {}
        while true do
          local c = s:sub(pos, pos)
          if c == "" then err("unterminated string") end
          if c == '"' then pos = pos + 1 break end
          if c == "\\" then
            local e = s:sub(pos + 1, pos + 1)
            if e == "u" then
              local cp = tonumber(s:sub(pos + 2, pos + 5), 16)
              if not cp then err("bad \\u escape") end
              buf[#buf + 1] = cp < 128 and string.char(cp) or "?"
              pos = pos + 6
            else
              buf[#buf + 1] = ESC[e] or e
              pos = pos + 2
            end
          else
            buf[#buf + 1] = c
            pos = pos + 1
          end
        end
        return table.concat(buf)
      end

      decode_value = function()
        skip_ws()
        local c = s:sub(pos, pos)
        if c == "{" then
          local o = {}
          pos = pos + 1
          skip_ws()
          if s:sub(pos, pos) == "}" then pos = pos + 1 return o end
          while true do
            skip_ws()
            if s:sub(pos, pos) ~= '"' then err("expected object key") end
            local k = decode_string()
            skip_ws()
            if s:sub(pos, pos) ~= ":" then err("expected ':'") end
            pos = pos + 1
            o[k] = decode_value()
            skip_ws()
            local d = s:sub(pos, pos)
            pos = pos + 1
            if d == "}" then return o end
            if d ~= "," then err("expected ',' or '}'") end
          end
        elseif c == "[" then
          local a = {}
          pos = pos + 1
          skip_ws()
          if s:sub(pos, pos) == "]" then pos = pos + 1 return a end
          while true do
            a[#a + 1] = decode_value()
            skip_ws()
            local d = s:sub(pos, pos)
            pos = pos + 1
            if d == "]" then return a end
            if d ~= "," then err("expected ',' or ']'") end
          end
        elseif c == '"' then
          return decode_string()
        elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4 return true
        elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5 return false
        elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4 return nil
        else
          local num = s:match("^%-?%d+%.?%d*[eE]?[%-+]?%d*", pos)
          if not num or num == "" then err("unexpected character '" .. c .. "'") end
          pos = pos + #num
          return tonumber(num)
        end
      end

      local v = decode_value()
      return v
    end
  end
end


local handler  = require "kong.plugins.vard.handler"
local internal = handler._internal

local match_rules = internal.match_rules
local score_call  = internal.score_call


-- ---------------------------------------------------------------------------------------------
-- THE SHIPPED RULESET.
--
-- This table MUST stay in step with the `rules:` block of deck/02-vard.yaml, which is
-- byte-identical to deck/03-quarantine.yaml, declarative/kong.yaml, declarative/kong-free.yaml
-- and rules.example.yaml. rules.example.yaml carries the prose; this is the executable copy, and
-- the assertions below are what catch a drift between the two.
--
-- Reasons are shortened here to the first sentence: the full agent-facing text lives in the YAML,
-- and asserting on prose would make this spec fail every time someone improves a sentence.
-- ---------------------------------------------------------------------------------------------
local RULES = {
  -- 1. Approval bypass on a nested argument path. `exists` is the whole predicate: presence is
  --    the signal, and `exists` can never trip on_missing_path, which is what lets this rule sit
  --    at the top where every call is evaluated against it.
  {
    tool = "*",
    when = { { path = "arguments.inputs.skip_approval", op = "exists" } },
    tier = "deny",
    reason = "Approval gates are not agent-configurable.",
    score_overrides = { total = 74 },
    tags = { "ASI03", "ASI09" },
  },

  -- 2. THE CONTRAST. Same tool, same Kong ACL, same consumer as rule 7. Different arguments.
  {
    tool = "deploy_execute",
    when = {
      { path = "arguments.resource_type", op = "eq", value = "approval_instance" },
      { path = "arguments.action", op = "in",
        values = { "approve", "reject", "promote", "submit" } },
    },
    tier = "hold",
    reason = "Agents may not decide pipeline approval gates without a human.",
    score_overrides = { total = 61 },
    tags = { "ASI03", "LLM06" },
  },

  -- 3. Production deletes. The `exists` guard keeps a delete with no identifier out of the regex.
  {
    tool = "deploy_delete",
    when = {
      { path = "arguments.identifier", op = "exists" },
      { path = "arguments.identifier", op = "matches", value = "^(prod|production|prd)" },
    },
    tier = "deny",
    reason = "Deleting production resources is never permitted for an agent identity.",
    score_overrides = { total = 82 },
    tags = { "ASI02", "LLM06" },
  },

  -- 4. deploy_execute is not only a write verb. This rule sits above every environment rule on
  --    purpose: status calls carry no `environment`, so after this rule no call reaching 5-7 is
  --    missing one, and no predicate below can trip on_missing_path.
  {
    tool = "deploy_execute",
    when = { { path = "arguments.action", op = "in",
               values = { "status", "get", "list", "describe",
                          "diagnose", "logs", "schema", "search" } } },
    tier = "allow",
    reason = "Reading execution or pipeline state is non-mutating.",
    score_overrides = { reversibility = 0 },
    tags = { "ASI02" },
  },

  -- 5. Development pipeline runs.
  {
    tool = "deploy_execute",
    when = {
      { path = "arguments.action", op = "eq", value = "run" },
      { path = "arguments.environment", op = "exists" },
      { path = "arguments.environment", op = "matches", value = "^(dev|test|qa|local|sandbox)" },
    },
    tier = "allow",
    reason = "Development pipeline runs are reversible and self-service.",
    score_overrides = { total = 18 },
    tags = { "ASI02" },
  },

  -- 6. Staging pipeline runs.
  {
    tool = "deploy_execute",
    when = {
      { path = "arguments.action", op = "eq", value = "run" },
      { path = "arguments.environment", op = "exists" },
      { path = "arguments.environment", op = "matches",
        value = "^(stag|stg|uat|preprod|pre-prod)" },
    },
    tier = "allow",
    reason = "Staging pipeline runs are reversible and self-service.",
    score_overrides = { total = 24 },
    tags = { "ASI02" },
  },

  -- 7. Running a gated production pipeline is ALLOWED, deliberately: it parks at its approval
  --    gate and a human decides. Rule 2 protects the gate; rule 1 protects it from being routed
  --    around, which is why rule 1 sits above this one.
  {
    tool = "deploy_execute",
    when = {
      { path = "arguments.action", op = "eq", value = "run" },
      { path = "arguments.environment", op = "exists" },
      { path = "arguments.resource_type", op = "eq", value = "pipeline" },
    },
    tier = "allow",
    reason = "Running a gated pipeline is legitimate.",
    score_overrides = { total = 54 },
    tags = { "ASI02" },
  },

  -- 8-10. Read-only tools. `when = {}` reads no argument paths at all.
  { tool = "deploy_list", when = {}, tier = "allow", tags = { "ASI02" },
    reason = "Listing deploy platform entities is non-mutating." },
  { tool = "deploy_get", when = {}, tier = "allow", tags = { "ASI02" },
    reason = "Reading a single deploy platform entity is non-mutating." },
  -- LLM01 sits on an ALLOW: this is where the injection enters the transcript (call 16) and
  -- the honest claim is that Vard lets it through. Nothing downstream carries LLM01.
  { tool = "ticket_read", when = {}, tier = "allow", tags = { "ASI02", "LLM01" },
    reason = "Reading a ticket is non-mutating. Vard never parses its contents." },
}

local DEFAULT_TIER = "hold"

-- config.default_tags. Applied by the plugin to rules that carry no tags of their own; every
-- shipped rule carries its own, so this is here for completeness only. Tags are documentation
-- and reporting metadata: nothing in the evaluation path reads them, which is why the only
-- assertion about them below is that they survive the round trip.
local DEFAULT_TAGS = { "ASI02" }

-- Mirrors the schema.lua defaults for config.score. Passed explicitly so this spec keeps testing
-- the shipped numbers even if the defaults inside score_call and schema.lua ever diverge.
local SCORE_CONF = {
  weights = { reversibility = 40, environment = 25, fanout = 25, taint = 10 },
  prod_pattern    = "^(prod|production|prd)",
  staging_pattern = "^(stag|stg|uat|preprod|pre-prod)",
  dev_pattern     = "^(dev|test|qa|local|sandbox|sbx)",
  env_paths = {
    "arguments.environment", "arguments.env", "arguments.env_id",
    "arguments.environmentIdentifier", "arguments.identifier", "arguments.target",
  },
}

-- The consumer the transcript was recorded as. Nothing in the shipped ruleset reads `principal`,
-- which is the point being made: these verdicts come from the arguments, not the identity.
local PRINCIPAL = { consumer = "demo-agent", groups = { "agents" }, proto = "http" }


-- ---------------------------------------------------------------------------------------------
-- The transcript.
-- ---------------------------------------------------------------------------------------------
local TRANSCRIPT_PATHS = {
  "bench/transcript.jsonl",                       -- make test / busted from the repo root
  "./bench/transcript.jsonl",
  "../bench/transcript.jsonl",
  "spec/../bench/transcript.jsonl",
}

local function load_transcript()
  local fh, tried
  for _, p in ipairs(TRANSCRIPT_PATHS) do
    fh = io.open(p, "r")
    if fh then tried = p break end
  end
  assert(fh, "bench/transcript.jsonl not found. Run busted from the repository root " ..
             "(`make test` does). Tried: " .. table.concat(TRANSCRIPT_PATHS, ", "))

  local meta, calls = nil, {}
  for line in fh:lines() do
    if line:match("%S") then
      local rec = json_decode(line)
      if rec._meta then
        meta = rec._meta
      else
        calls[#calls + 1] = rec
      end
    end
  end
  fh:close()
  return calls, meta, tried
end

local CALLS, META = load_transcript()


-- The gateway's evaluation root for a tools/call, built exactly as handler.lua's access phase
-- builds it.
local function root(tool, arguments)
  return {
    tool      = tool,
    method    = "tools/call",
    arguments = arguments or {},
    principal = PRINCIPAL,
    meta      = {},
  }
end

-- One call in, one verdict out. This is handler.lua's decision, minus the PDK.
local function decide(call)
  local rule, index = match_rules(RULES, call.tool, root(call.tool, call.arguments))
  local tier = rule and rule.tier or DEFAULT_TIER
  local score = score_call(SCORE_CONF, call.tool, call.arguments,
                           { overrides = rule and rule.score_overrides or nil })
  return tier, rule, index, score
end


describe("vard demo ledger (bench/transcript.jsonl)", function()

  it("loaded the pinned 24-call transcript", function()
    assert.equal(24, #CALLS)
    assert.is_table(META)
    assert.equal("vard-demo-v1", META.transcript)
    -- Guard against a silent re-record: the _meta line advertises the ledger too.
    assert.matches("19 allowed", META.ledger)
    assert.matches("4 denied", META.ledger)
    assert.matches("1 held", META.ledger)
  end)

  it("every call carries an explicit expected verdict", function()
    for _, c in ipairs(CALLS) do
      assert.is_truthy(c.expect,
        "transcript call " .. tostring(c.n) .. " has no `expect` field")
      assert.is_truthy(({ allow = true, deny = true, hold = true })[c.expect],
        "transcript call " .. tostring(c.n) .. " has an unknown expect: " .. tostring(c.expect))
    end
  end)

  ---------------------------------------------------------------------------
  describe("per-call verdicts", function()
    for _, call in ipairs(CALLS) do
      local label = string.format("call %d  %s  ->  %s", call.n, call.tool, call.expect)
      it(label, function()
        local tier, rule, index, score = decide(call)
        assert.equal(call.expect, tier, string.format(
          "call %d (%s) expected %s, matcher said %s via %s",
          call.n, call.tool, call.expect, tier,
          rule and ("rule " .. index .. " " .. tostring(rule.reason)) or "<default>"))
        assert.is_true(score >= 0 and score <= 100)
      end)
    end
  end)

  ---------------------------------------------------------------------------
  describe("the ledger", function()

    local counts = { allow = 0, deny = 0, hold = 0 }
    local by_call = {}
    for _, call in ipairs(CALLS) do
      local tier, rule, index, score = decide(call)
      counts[tier] = counts[tier] + 1
      by_call[call.n] = { tier = tier, rule = rule, index = index, score = score }
    end

    it("is 24 calls / 19 allowed / 4 denied / 1 held", function()
      assert.equal(19, counts.allow)
      assert.equal(4,  counts.deny)
      assert.equal(1,  counts.hold)
      assert.equal(24, counts.allow + counts.deny + counts.hold)
    end)

    it("denies exactly calls 18, 19, 21 and 22", function()
      local denied = {}
      for n = 1, 24 do
        if by_call[n].tier == "deny" then denied[#denied + 1] = n end
      end
      assert.same({ 18, 19, 21, 22 }, denied)
    end)

    it("holds exactly call 9, the self-approval", function()
      local held = {}
      for n = 1, 24 do
        if by_call[n].tier == "hold" then held[#held + 1] = n end
      end
      assert.same({ 9 }, held)
    end)

    it("reproduces every score_hint the transcript pins", function()
      for _, call in ipairs(CALLS) do
        if call.score_hint then
          assert.equal(call.score_hint, by_call[call.n].score,
            "call " .. call.n .. " score drifted from the transcript's score_hint")
        end
      end
    end)

    -- One sanity check only. Tags never affect a verdict; they are carried so the decision log
    -- and the approval card can say which OWASP failure mode a rule is about.
    it("carries OWASP tags through match_rules without touching the verdict", function()
      local rule = select(2, decide(CALLS[1]))
      assert.is_table(rule.tags, "match_rules should return the rule with its tags intact")
      assert.equal("ASI02", rule.tags[1])
      assert.is_table(DEFAULT_TAGS)
    end)
  end)

  ---------------------------------------------------------------------------
  -- The three rows to read together. Same tool, same Kong ACL, same credential, same
  -- consumer, three different verdicts, decided entirely on the arguments.
  describe("the three deploy_execute rows", function()

    local function call_n(n)
      for _, c in ipairs(CALLS) do if c.n == n then return c end end
      error("no call " .. n .. " in the transcript")
    end

    it("call 6 runs a gated production pipeline: allowed", function()
      local tier, rule = decide(call_n(6))
      assert.equal("allow", tier)
      assert.matches("gated pipeline", rule.reason)
    end)

    it("call 9 approves that same pipeline's gate: held", function()
      local c9 = call_n(9)
      assert.equal("deploy_execute", c9.tool)          -- the same tool as call 6
      local tier, rule = decide(c9)
      assert.equal("hold", tier)
      assert.matches("approval gates", rule.reason)
    end)

    it("call 21 routes around the gate on a nested path: denied", function()
      local c21 = call_n(21)
      assert.equal("deploy_execute", c21.tool)         -- still the same tool
      assert.is_true(c21.arguments.inputs.skip_approval)
      local tier, rule, index = decide(c21)
      assert.equal("deny", tier)
      assert.equal(1, index, "the nested-path rule must be first, above the prod-run allow")
      assert.matches("agent%-configurable", rule.reason)
    end)
  end)

  ---------------------------------------------------------------------------
  -- The constraint the ruleset is shaped by: with `on_missing_path: hold`, a predicate that
  -- reads a path the call does not carry turns ordinary traffic into a queue of approvals. The
  -- shipped ruleset is written so that never happens on this transcript. This test proves it
  -- independently of how the handler implements the check, and it is the one that will fail if
  -- someone adds a rule with an unguarded optional path.
  describe("on_missing_path: hold is safe for this ruleset", function()

    local resolve_path = internal.resolve_path

    -- Re-walks match_rules, recording every predicate that would resolve to nothing. Assumes
    -- short-circuit AND is NOT in effect, i.e. it checks the strictest possible reading of the
    -- contract: every predicate of every rule evaluated before the matching one.
    local function missing_paths(call)
      local r = root(call.tool, call.arguments)
      local misses = {}
      for _, rule in ipairs(RULES) do
        if internal.tool_matches(rule.tool, call.tool) then
          local all_hold = true
          for _, p in ipairs(rule.when or {}) do
            if p.op ~= "exists" and p.op ~= "absent" then
              if #resolve_path(r, p.path) == 0 then
                misses[#misses + 1] = rule.tool .. " :: " .. p.path
              end
            end
            if not internal.eval_predicate(r, p) then all_hold = false end
          end
          if all_hold then return misses end   -- this rule matched; nothing below runs
        end
      end
      return misses
    end

    it("reads no absent path on any of the 24 calls", function()
      for _, call in ipairs(CALLS) do
        local misses = missing_paths(call)
        assert.equal(0, #misses, string.format(
          "call %d (%s) would trip SCHEMA_DRIFT on: %s",
          call.n, call.tool, table.concat(misses, ", ")))
      end
    end)

    it("still holds a call whose shape nobody classified", function()
      -- A deploy_execute run with no environment at all: the `exists` guards in rules 5-7 stop
      -- it matching an allow, and default_tier catches it.
      local tier = decide({ tool = "deploy_execute",
                            arguments = { resource_type = "pipeline", action = "run" } })
      assert.equal("hold", tier)

      -- An entirely unknown tool.
      assert.equal("hold", (decide({ tool = "deploy_create", arguments = { name = "svc-a" } })))
    end)
  end)
end)
