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
-- spec/vard/01-policy_spec.lua
--
-- Unit tests for the pure half of the policy engine: eval_predicate,
-- match_rules and score_call. No Kong, no network, no shared dict -- these are
-- deliberately side-effect-free functions exported on handler._internal so they
-- can be tested without a gateway.
--
-- Preferred runner:  pongo run ./spec        (real OpenResty, real ngx.re/PCRE)
-- Also runs under:   busted ./spec           (a tiny ngx.re shim, below)

-- Minimal ngx shim so a plain `busted` run works outside OpenResty. It supports
-- only the anchored-alternation subset the fixtures below use; PCRE semantics in
-- production come from ngx.re.find.
if not _G.ngx then
  -- PCRE refuses an unbalanced group when it compiles the pattern. Lua's own
  -- matcher only complains if the match walks as far as the open capture, so an
  -- anchored pattern against an empty subject never trips it. The shim checks the
  -- balance itself and reports it the way ngx.re.find reports a compile failure,
  -- which is what validate_predicate reads.
  local function shim_compile_error(re)
    local depth, i = 0, 1
    while i <= #re do
      local c = re:sub(i, i)
      if c == "%" or c == "\\" then
        i = i + 1
      elseif c == "(" then
        depth = depth + 1
      elseif c == ")" then
        depth = depth - 1
        if depth < 0 then return "unmatched closing parenthesis" end
      end
      i = i + 1
    end
    if depth ~= 0 then return "missing closing parenthesis" end
    return nil
  end

  local function alternatives(re)
    local pre, alts, post = re:match("^(.-)%((.-)%)(.*)$")
    if not alts then return { re } end
    local out = {}
    for a in alts:gmatch("[^|]+") do out[#out + 1] = pre .. a .. post end
    return out
  end
  _G.ngx = {
    re = {
      -- Third return value is the compile error, exactly as ngx.re.find
      -- reports one: an unbalanced group, or a pattern Lua's own matcher
      -- throws on, stands in for a pattern PCRE refuses to compile.
      find = function(subject, re)
        local bad = shim_compile_error(re)
        if bad then return nil, nil, "pcre_compile() failed: " .. bad end
        for _, p in ipairs(alternatives(re)) do
          -- escape Lua-pattern magic that PCRE treats as literal
          local ok, at = pcall(string.find, subject, (p:gsub("%-", "%%-")))
          if not ok then
            return nil, nil, "pcre_compile() failed on \"" .. tostring(re) .. "\""
          end
          if at then return 1 end
        end
        return nil
      end,
    },
    time = os.time,
    now = os.time,
  }
end

local handler  = require "kong.plugins.vard.handler"
local internal = handler._internal

local eval_predicate     = internal.eval_predicate
local match_rules        = internal.match_rules
local resolve_verdict    = internal.resolve_verdict
local effective_tags     = internal.effective_tags
local validate_predicate = internal.validate_predicate
local score_call         = internal.score_call


-- The demo ruleset, mirrored from rules.example.yaml. First match wins.
local RULES = {
  {
    tool = "deploy_execute",
    when = { { path = "arguments.environment", op = "matches", value = "^(dev|staging)" } },
    tier = "allow",
    reason = "Non-production pipeline runs are self-service.",
  },
  {
    tool = "deploy_execute",
    when = { { path = "arguments.resource_type", op = "eq", value = "approval_instance" } },
    tier = "hold",
    reason = "Agents may not approve pipeline gates without a human.",
  },
  {
    tool = "deploy_delete",
    when = { { path = "arguments.identifier", op = "matches", value = "^prod-" } },
    tier = "deny",
    reason = "Deleting production resources is never permitted for an agent identity.",
  },
}

local DEFAULT_TIER = "hold"

local function root(tool, arguments, principal)
  return {
    tool      = tool,
    method    = "tools/call",
    arguments = arguments or {},
    principal = principal or { consumer = "demo-agent", groups = { "agents" } },
    meta      = {},
  }
end

local function decide(tool, arguments, principal)
  local rule = match_rules(RULES, tool, root(tool, arguments, principal))
  return rule and rule.tier or DEFAULT_TIER, rule
end


describe("vard policy engine", function()

  ---------------------------------------------------------------------------
  describe("eval_predicate", function()

    local ctx = root("deploy_execute", {
      environment   = "dev-1",
      resource_type = "pipeline",
      replicas      = 3,
      identifier    = "prod-us-east",
      targets       = { { id = "a-1" }, { id = "prod-9" } },
      tags          = { "blue", "green" },
    }, { consumer = "demo-agent", groups = { "untrusted-agents", "ci" } })

    it("eq / ne compare as strings", function()
      assert.is_true(eval_predicate(ctx, { path = "arguments.resource_type", op = "eq", value = "pipeline" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.resource_type", op = "eq", value = "approval_instance" }))
      assert.is_true(eval_predicate(ctx, { path = "arguments.resource_type", op = "ne", value = "approval_instance" }))
    end)

    it("in / not_in accept a values array or a comma-split value", function()
      assert.is_true(eval_predicate(ctx,
        { path = "arguments.resource_type", op = "in", values = { "pipeline", "service" } }))
      assert.is_true(eval_predicate(ctx,
        { path = "arguments.resource_type", op = "in", value = "pipeline,service" }))
      assert.is_true(eval_predicate(ctx,
        { path = "arguments.resource_type", op = "not_in", values = { "approval_instance" } }))
    end)

    it("matches runs a regex", function()
      assert.is_true(eval_predicate(ctx, { path = "arguments.environment", op = "matches", value = "^(dev|staging)" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.environment",
                                            op = "matches", value = "^(prod|production)" }))
    end)

    it("starts_with / ends_with are plain string compares", function()
      assert.is_true(eval_predicate(ctx, { path = "arguments.identifier", op = "starts_with", value = "prod-" }))
      assert.is_true(eval_predicate(ctx, { path = "arguments.identifier", op = "ends_with", value = "east" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.identifier", op = "starts_with", value = "dev-" }))
    end)

    it("numeric comparisons coerce", function()
      assert.is_true(eval_predicate(ctx, { path = "arguments.replicas", op = "gt",  value = "2" }))
      assert.is_true(eval_predicate(ctx, { path = "arguments.replicas", op = "gte", value = "3" }))
      assert.is_true(eval_predicate(ctx, { path = "arguments.replicas", op = "lt",  value = "10" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.replicas", op = "lte", value = "2" }))
    end)

    it("exists / absent test the path, not the value", function()
      assert.is_true(eval_predicate(ctx, { path = "arguments.environment", op = "exists" }))
      assert.is_true(eval_predicate(ctx, { path = "arguments.approved_by", op = "absent" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.approved_by", op = "exists" }))
    end)

    it("[*] fans out over arrays with ANY semantics", function()
      assert.is_true(eval_predicate(ctx, { path = "arguments.targets[*].id", op = "starts_with", value = "prod-" }))
      assert.is_true(eval_predicate(ctx, { path = "arguments.tags[*]", op = "eq", value = "green" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.tags[*]", op = "eq", value = "red" }))
    end)

    it("reaches identity through the principal prefix", function()
      assert.is_true(eval_predicate(ctx,
        { path = "principal.groups[*]", op = "in", values = { "untrusted-agents" } }))
      assert.is_true(eval_predicate(ctx, { path = "principal.consumer", op = "eq", value = "demo-agent" }))
    end)

    it("treats a bare path as sugar for arguments.<path>", function()
      assert.is_true(eval_predicate(ctx, { path = "environment", op = "matches", value = "^(dev|staging)" }))
      assert.is_true(eval_predicate(ctx, { path = "targets[*].id", op = "starts_with", value = "prod-" }))
      -- root keys are never re-resolved under arguments
      assert.is_true(eval_predicate(ctx, { path = "tool", op = "eq", value = "deploy_execute" }))
    end)

    it("returns false for a missing path rather than erroring", function()
      assert.is_false(eval_predicate(ctx, { path = "arguments.nope.deeper", op = "eq", value = "x" }))
      assert.is_true(eval_predicate(ctx, { path = "nope", op = "absent" }))
    end)
  end)

  ---------------------------------------------------------------------------
  describe("match_rules", function()

    it("allows non-production pipeline runs", function()
      local tier, rule = decide("deploy_execute", { environment = "dev-1", pipeline = "payments" })
      assert.equal("allow", tier)
      assert.equal("deploy_execute", rule.tool)

      assert.equal("allow", (decide("deploy_execute", { environment = "staging" })))
    end)

    it("holds the self-approval call -- same tool, same tier, different arguments", function()
      local tier, rule = decide("deploy_execute", {
        resource_type = "approval_instance", action = "approve", identifier = "appr-77",
      })
      assert.equal("hold", tier)
      assert.matches("approve pipeline gates", rule.reason)
    end)

    it("denies deleting a production identifier", function()
      local tier, rule = decide("deploy_delete", { identifier = "prod-us-east" })
      assert.equal("deny", tier)
      assert.equal("deploy_delete", rule.tool)
    end)

    it("does not deny deleting a non-production identifier", function()
      assert.equal(DEFAULT_TIER, (decide("deploy_delete", { identifier = "dev-us-east" })))
    end)

    it("is first-match-wins", function()
      -- dev environment AND approval_instance: rule 1 is listed first, so allow.
      assert.equal("allow", (decide("deploy_execute", {
        environment = "dev-1", resource_type = "approval_instance",
      })))
    end)

    it("falls back to default_tier when nothing matches", function()
      local tier, rule = decide("deploy_create", { name = "svc-a" })
      assert.equal("hold", tier)
      assert.is_nil(rule)
    end)

    it("honours * and prefix wildcards on tool", function()
      local star = { { tool = "*", when = {}, tier = "deny" } }
      assert.equal("deny", match_rules(star, "anything_at_all", root("anything_at_all", {})).tier)

      local prefix = { { tool = "deploy_*", when = {}, tier = "allow" } }
      assert.is_not_nil(match_rules(prefix, "deploy_list", root("deploy_list", {})))
      assert.is_nil(match_rules(prefix, "github_list", root("github_list", {})))
    end)
  end)

  ---------------------------------------------------------------------------
  describe("score_call", function()

    local score_conf = {
      weights = { reversibility = 40, environment = 25, fanout = 25, taint = 10 },
      prod_pattern    = "^(prod|production|prd)",
      staging_pattern = "^(stag|stg|uat|preprod)",
      dev_pattern     = "^(dev|test|qa|local|sandbox)",
      env_paths       = { "arguments.environment", "arguments.env", "arguments.identifier" },
    }

    it("scores a production delete far above a read", function()
      local hot = score_call(score_conf, "deploy_delete", { identifier = "prod-us-east" })
      local cold = score_call(score_conf, "deploy_get", { identifier = "dev-1" })
      assert.is_true(hot > cold)
      assert.is_true(hot >= 60, "prod delete should be a high blast radius, got " .. hot)
      assert.is_true(cold <= 15, "a dev read should be near zero, got " .. cold)
    end)

    it("scores dev lower than prod for the same tool", function()
      local dev  = score_call(score_conf, "deploy_execute", { environment = "dev-1",  pipeline = "p" })
      local prod = score_call(score_conf, "deploy_execute", { environment = "prod",   pipeline = "p" })
      assert.is_true(prod > dev)
    end)

    it("reads the second-level verb out of the arguments", function()
      -- The self-approval call: the tool name says nothing, the arguments do.
      local approve = score_call(score_conf, "deploy_execute",
        { resource_type = "approval_instance", action = "approve", identifier = "appr-77" })
      local list = score_call(score_conf, "deploy_execute",
        { resource_type = "pipeline", action = "list" })
      assert.is_true(approve > list)
    end)

    it("raises fan-out for wildcards and multi-target calls", function()
      local one  = score_call(score_conf, "deploy_delete", { identifier = "svc-a" })
      local many = score_call(score_conf, "deploy_delete", { identifier = "*" })
      assert.is_true(many > one)
    end)

    it("adds the taint component only when provenance is marked", function()
      local clean   = score_call(score_conf, "deploy_execute", { environment = "prod" })
      local tainted = score_call(score_conf, "deploy_execute", { environment = "prod" }, { taint = true })
      assert.equal(clean + 10, tainted)
    end)

    it("returns a component breakdown with an environment label", function()
      local _, comps = score_call(score_conf, "deploy_delete", { identifier = "prod-us-east" })
      assert.equal("prod", comps.environment_label)
      assert.equal(40, comps.reversibility)
      assert.equal(25, comps.environment)
    end)

    it("lets a rule pin components or the total via score_overrides", function()
      local pinned = score_call(score_conf, "deploy_execute", { environment = "dev-1" },
                                { overrides = { total = 18 } })
      assert.equal(18, pinned)

      local maxed = score_call(score_conf, "deploy_get", {},
                               { overrides = { reversibility = 100, environment = 100,
                                               fanout = 100, taint = 100 } })
      assert.equal(100, maxed)
    end)

    it("clamps to 0..100", function()
      local s = score_call(score_conf, "deploy_delete", { identifier = "prod-*", recursive = true },
                           { taint = true })
      assert.is_true(s >= 0 and s <= 100)
    end)
  end)

  ---------------------------------------------------------------------------
  -- Fail-closed behaviour. A gateway that throws is a gateway that 500s a tool
  -- call, and an agent reads a 500 as "retry" -- so none of this may error, and
  -- what it must not do instead is silently allow.
  ---------------------------------------------------------------------------
  describe("operators are nil-safe", function()

    local ctx = root("deploy_delete", {
      identifier = "prod-us-east",
      replicas   = 3,
      tags       = { "blue" },
      spec       = { replicas = 2 },
    })

    local ALL_OPS = { "eq", "ne", "in", "not_in", "matches", "gt", "lt", "gte",
                      "lte", "exists", "absent", "starts_with", "ends_with" }

    it("never throw when `value` is missing", function()
      for _, op in ipairs(ALL_OPS) do
        local ok, res = pcall(eval_predicate, ctx, { path = "arguments.identifier", op = op })
        assert.is_true(ok, "operator " .. op .. " threw on a missing value: " .. tostring(res))
      end
    end)

    it("never throw when `values` is empty or missing", function()
      for _, op in ipairs({ "in", "not_in" }) do
        local ok = pcall(eval_predicate, ctx, { path = "arguments.identifier", op = op, values = {} })
        assert.is_true(ok, "operator " .. op .. " threw on an empty values list")
      end
    end)

    it("never throw when the resolved value is a table rather than a scalar", function()
      for _, op in ipairs(ALL_OPS) do
        local ok = pcall(eval_predicate, ctx, { path = "arguments.spec", op = op, value = "2" })
        assert.is_true(ok, "operator " .. op .. " threw on a table value")
      end
      -- A table never satisfies a scalar comparison, and it says why: the path
      -- resolved, so this is a shape that moved, not a plain miss.
      local hit, path, kind = eval_predicate(ctx, { path = "arguments.spec", op = "eq",
                                                    value = "2" })
      assert.is_false(hit)
      assert.equal("arguments.spec", path)
      assert.equal("shape", kind)
    end)

    it("never throw when the path is absent", function()
      for _, op in ipairs(ALL_OPS) do
        local ok = pcall(eval_predicate, ctx, { path = "arguments.nope.deeper", op = op, value = "x" })
        assert.is_true(ok, "operator " .. op .. " threw on an absent path")
      end
    end)

    it("numeric operators return false rather than erroring on non-numbers", function()
      assert.is_false(eval_predicate(ctx, { path = "arguments.identifier", op = "gt",  value = "2" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.replicas",   op = "lt",  value = "two" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.replicas",   op = "gte", value = "" }))
    end)

    it("string operators return false rather than erroring on a missing operand", function()
      assert.is_false(eval_predicate(ctx, { path = "arguments.identifier", op = "starts_with" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.identifier", op = "ends_with" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.identifier", op = "matches" }))
      assert.is_false(eval_predicate(ctx, { path = "arguments.identifier", op = "eq" }))
    end)

    it("survive an operand longer than the value", function()
      assert.is_false(eval_predicate(ctx,
        { path = "arguments.identifier", op = "ends_with", value = string.rep("x", 200) }))
    end)
  end)

  ---------------------------------------------------------------------------
  describe("RULE_INVALID", function()

    local ctx  = root("deploy_delete", { identifier = "prod-us-east" })
    local CONF = { default_tier = "allow", on_missing_path = "hold" }

    -- The verdict a gateway in enforce mode would apply, straight out of the
    -- pure half of the plugin.
    local function verdict(rules, tool, arguments, conf)
      local c = conf or CONF
      local r = root(tool, arguments)
      local rule, _, info = match_rules(rules, tool, r)
      local tier, reason = resolve_verdict(c, rule, info)
      return tier, reason, rule
    end

    it("names the problem for a missing op", function()
      assert.matches("missing `op`",
        validate_predicate({ path = "arguments.identifier" }), nil, true)
    end)

    it("names the problem for an unknown op", function()
      assert.matches("unknown operator",
        validate_predicate({ path = "arguments.identifier", op = "regex", value = "x" }), nil, true)
    end)

    it("names the problem for a missing value", function()
      assert.matches("needs a `value`",
        validate_predicate({ path = "arguments.identifier", op = "starts_with" }), nil, true)
    end)

    it("names the problem for in/not_in without an operand", function()
      assert.matches("needs `values`",
        validate_predicate({ path = "arguments.identifier", op = "in" }), nil, true)
      assert.is_nil(validate_predicate({ path = "arguments.identifier", op = "in",
                                         values = { "a" } }))
      assert.is_nil(validate_predicate({ path = "arguments.identifier", op = "in",
                                         value = "a,b" }))
    end)

    it("names the problem for a pattern that does not compile", function()
      assert.matches("does not compile",
        validate_predicate({ path = "arguments.identifier", op = "matches", value = "(" }),
        nil, true)
      -- one character short of the shipped production-delete rule
      assert.matches("does not compile",
        validate_predicate({ path = "arguments.identifier", op = "matches",
                             value = "^(prod|production|prd" }), nil, true)
      -- and the shipped pattern itself is fine
      assert.is_nil(validate_predicate({ path = "arguments.identifier", op = "matches",
                                         value = "^(prod|production|prd)" }))
    end)

    it("accepts exists / absent with no value at all", function()
      assert.is_nil(validate_predicate({ path = "arguments.identifier", op = "exists" }))
      assert.is_nil(validate_predicate({ path = "arguments.identifier", op = "absent" }))
    end)

    it("denies the call, it does not skip the broken rule", function()
      local tier, reason = verdict({
        { tool = "deploy_delete", when = { { path = "arguments.identifier", op = "startswith",
                                              value = "prod-" } }, tier = "deny" },
      }, "deploy_delete", { identifier = "prod-us-east" })
      assert.equal("deny", tier)
      assert.matches("RULE_INVALID", reason, nil, true)
      assert.matches("startswith", reason, nil, true)
    end)

    it("denies even when default_tier is allow", function()
      assert.equal("deny", (verdict({
        { tool = "*", when = { { op = "eq", value = "x" } }, tier = "allow" },
      }, "deploy_get", {})))
    end)

    it("denies a rule whose pattern does not compile", function()
      local tier, reason = verdict({
        { tool = "deploy_delete",
          when = { { path = "arguments.identifier", op = "matches",
                     value = "^(prod|production|prd" } }, tier = "deny" },
      }, "deploy_delete", { identifier = "prod-us-east" })
      assert.equal("deny", tier)
      assert.matches("RULE_INVALID", reason, nil, true)
      assert.matches("does not compile", reason, nil, true)
    end)

    it("still matches a pattern that does compile", function()
      local tier = verdict({
        { tool = "deploy_delete",
          when = { { path = "arguments.identifier", op = "matches",
                     value = "^(prod|production|prd)" } }, tier = "deny" },
      }, "deploy_delete", { identifier = "prod-us-east" })
      assert.equal("deny", tier)
    end)

    it("lets an earlier matching rule win over a later broken one", function()
      local tier = verdict({
        { tool = "deploy_delete", when = {}, tier = "allow", reason = "fine" },
        { tool = "deploy_delete", when = { { path = "x", op = "nope" } }, tier = "deny" },
      }, "deploy_delete", { identifier = "a" })
      assert.equal("allow", tier)
    end)

    it("ignores a broken rule for a different tool", function()
      local tier = verdict({
        { tool = "github_*", when = { { path = "x", op = "nope" } }, tier = "deny" },
      }, "deploy_get", {})
      assert.equal("allow", tier)      -- default_tier, no RULE_INVALID
    end)

    it("does not throw while evaluating a broken rule", function()
      assert.has_no.errors(function()
        match_rules({ { tool = "*", when = { { path = "arguments.identifier", op = "gt" } },
                        tier = "deny" } }, "deploy_delete", ctx)
      end)
    end)
  end)

  ---------------------------------------------------------------------------
  describe("rule tags", function()

    local CONF = { default_tier = "hold", default_tags = { "ASI00", "unclassified" } }

    it("come from the matched rule, comma joined", function()
      assert.equal("ASI03,LLM06",
        effective_tags(CONF, { tool = "*", tier = "deny", tags = { "ASI03", "LLM06" } }))
    end)

    it("fall back to default_tags when the rule has none", function()
      assert.equal("ASI00,unclassified", effective_tags(CONF, { tool = "*", tier = "deny" }))
      assert.equal("ASI00,unclassified",
        effective_tags(CONF, { tool = "*", tier = "deny", tags = {} }))
    end)

    it("fall back to default_tags when no rule matched at all", function()
      -- default_tier, SCHEMA_DRIFT, RULE_INVALID and METHOD_HEADER_MISMATCH all
      -- arrive here with a nil rule.
      assert.equal("ASI00,unclassified", effective_tags(CONF, nil))
    end)

    it("are empty when neither side has any", function()
      assert.equal("", effective_tags({ default_tier = "hold" }, nil))
      assert.equal("", effective_tags({ default_tier = "hold", default_tags = {} },
                                      { tool = "*", tier = "deny", tags = {} }))
    end)

    it("are opaque: a rule with tags decides exactly as one without", function()
      local plain  = { { tool = "deploy_delete", when = {}, tier = "deny" } }
      local tagged = { { tool = "deploy_delete", when = {}, tier = "deny",
                         tags = { "ASI03" } } }
      local a = match_rules(plain,  "deploy_delete", root("deploy_delete", {}))
      local b = match_rules(tagged, "deploy_delete", root("deploy_delete", {}))
      assert.equal(a.tier, b.tier)
    end)
  end)

  ---------------------------------------------------------------------------
  describe("SCHEMA_DRIFT", function()

    -- The ruleset reads `arguments.environment`. The MCP server renamed it to
    -- `env_name`, so every predicate over it stops resolving and the rules
    -- quietly stop biting. That is the drift this guards.
    local DRIFT_RULES = {
      { tool = "deploy_release",
        when = { { path = "arguments.environment", op = "matches", value = "^(dev|staging)" } },
        tier = "allow", reason = "Non-production deploys are self-service." },
    }
    local DRIFTED = { env_name = "prod-eu", service = "payments" }

    local function verdict(conf, tool, arguments, rules)
      local rule, _, info = match_rules(rules or DRIFT_RULES, tool, root(tool, arguments))
      local tier, reason = resolve_verdict(conf, rule, info)
      return tier, reason
    end

    it("match_rules reports the path that did not resolve", function()
      local rule, _, info = match_rules(DRIFT_RULES, "deploy_release", root("deploy_release", DRIFTED))
      assert.is_nil(rule)
      assert.equal("arguments.environment", info.missing)
    end)

    it("holds with SCHEMA_DRIFT when on_missing_path = hold", function()
      local tier, reason = verdict({ default_tier = "allow", on_missing_path = "hold" },
                                   "deploy_release", DRIFTED)
      assert.equal("hold", tier)
      assert.matches("SCHEMA_DRIFT", reason, nil, true)
      assert.matches("arguments.environment", reason, nil, true)
    end)

    it("holds when on_missing_path is unset, because hold is the default", function()
      assert.equal("hold", (verdict({ default_tier = "allow" }, "deploy_release", DRIFTED)))
    end)

    it("falls through to default_tier when on_missing_path = skip", function()
      local tier, reason = verdict({ default_tier = "allow", on_missing_path = "skip" },
                                   "deploy_release", DRIFTED)
      assert.equal("allow", tier)
      assert.matches("default_tier", reason, nil, true)

      assert.equal("deny", (verdict({ default_tier = "deny", on_missing_path = "skip" },
                                    "deploy_release", DRIFTED)))
    end)

    it("does not fire when a rule matched", function()
      local tier, reason = verdict({ default_tier = "hold", on_missing_path = "hold" },
                                   "deploy_release", { environment = "dev-1" })
      assert.equal("allow", tier)
      assert.matches("self-service", reason, nil, true)
    end)

    it("does not fire for exists / absent, which are asking about presence", function()
      local rules = {
        { tool = "deploy_release",
          when = { { path = "arguments.approved_by", op = "exists" } }, tier = "allow" },
      }
      local rule, _, info = match_rules(rules, "deploy_release", root("deploy_release", DRIFTED))
      assert.is_nil(rule)
      assert.is_nil(info)
      assert.equal("hold", (verdict({ default_tier = "hold", on_missing_path = "hold" },
                                    "deploy_release", DRIFTED, rules)))
    end)

    it("does not fire for rules that belong to another tool", function()
      local rule, _, info = match_rules(DRIFT_RULES, "deploy_get", root("deploy_get", DRIFTED))
      assert.is_nil(rule)
      assert.is_nil(info)
    end)

    -- The other half of drift: the path still resolves, but to a container
    -- where the rule reads a scalar. `identifier: ["prod-us-east"]` must not
    -- collapse to a plain false, which is the same silence a renamed argument
    -- produces.
    local SHAPE_RULES = {
      { tool = "deploy_delete",
        when = { { path = "arguments.identifier", op = "exists" },
                 { path = "arguments.identifier", op = "matches",
                   value = "^(prod|production|prd)" } },
        tier = "deny", reason = "Deleting production is never an agent decision." },
    }
    local SHAPE_CONF = { default_tier = "allow", on_missing_path = "hold" }

    it("holds when a scalar operator resolves to an array", function()
      local tier, reason = verdict(SHAPE_CONF, "deploy_delete",
                                   { identifier = { "prod-us-east" } }, SHAPE_RULES)
      assert.equal("hold", tier)
      assert.matches("SCHEMA_DRIFT", reason, nil, true)
      assert.matches("arguments.identifier", reason, nil, true)
      assert.matches("object or array", reason, nil, true)
    end)

    it("holds when it resolves to an object", function()
      local tier, reason = verdict(SHAPE_CONF, "deploy_delete",
                                   { identifier = { name = "prod-us-east" } }, SHAPE_RULES)
      assert.equal("hold", tier)
      assert.matches("SCHEMA_DRIFT", reason, nil, true)
    end)

    it("still denies the scalar the rule was written for", function()
      local tier, reason = verdict(SHAPE_CONF, "deploy_delete",
                                   { identifier = "prod-us-east" }, SHAPE_RULES)
      assert.equal("deny", tier)
      assert.matches("never an agent decision", reason, nil, true)
    end)

    it("falls through on shape too when on_missing_path = skip", function()
      assert.equal("allow", (verdict({ default_tier = "allow", on_missing_path = "skip" },
                                     "deploy_delete", { identifier = { "prod-us-east" } },
                                     SHAPE_RULES)))
    end)

    it("leaves [*] fan-out alone, which is documented ANY over the elements", function()
      local rules = {
        { tool = "deploy_delete",
          when = { { path = "arguments.targets[*].id", op = "eq", value = "x" } },
          tier = "deny" },
      }
      local tier, reason = verdict(SHAPE_CONF, "deploy_delete",
                                   { targets = { { id = { "nested" } } } }, rules)
      assert.equal("allow", tier)
      assert.matches("default_tier", reason, nil, true)
    end)

    it("RULE_INVALID wins over SCHEMA_DRIFT", function()
      local tier, reason = verdict({ default_tier = "allow", on_missing_path = "hold" },
        "deploy_release", DRIFTED, {
          { tool = "deploy_release",
            when = { { path = "arguments.environment", op = "matches" } }, tier = "allow" },
        })
      assert.equal("deny", tier)
      assert.matches("RULE_INVALID", reason, nil, true)
    end)
  end)
end)
