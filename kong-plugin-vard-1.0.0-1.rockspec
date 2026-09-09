-- Copyright 2026 the Vard authors. Licensed under the Apache License 2.0.
-- http://www.apache.org/licenses/LICENSE-2.0

local plugin_name = "vard"
local package_name = "kong-plugin-" .. plugin_name
local package_version = "1.0.0"
local rockspec_revision = "1"

local github_account_name = "pvnarp"
local github_repo_name = "kong-plugin-vard"


package = package_name
version = package_version .. "-" .. rockspec_revision

source = {
  url = "git+https://github.com/" .. github_account_name .. "/" .. github_repo_name .. ".git",
  branch = "main",
}

description = {
  summary = "Argument-level risk policy for MCP tool calls at the Kong gateway: allow / deny / hold.",
  detailed = [[
    Kong knows who your agent is. Vard reads what it is about to do, and
    holds the irreversible ones until a human says yes.

    vard inspects the JSON-RPC body of MCP `tools/call` requests before
    ai-mcp-proxy sees them (PRIORITY 825 vs 820), evaluates first-match-wins
    rules over the call's *arguments* (not just its tool name), computes a
    transparent 0-100 blast-radius score, and returns one of three verdicts:

      allow  proxy normally
      deny   MCP-correct refusal (HTTP 200 + result.isError:true) so the agent
             can read the reason and self-correct
      hold   suspend the call, ask a named human on a second Kong route, and
             release it -- over SSE, a blocking poll, or a stateless MRTR retry

    `mode: observe` evaluates, scores and logs everything while blocking nothing,
    so the control can be rolled out without an outage.

    Written to the Kong Gateway 3.15 Plugin Streaming constraints: no init_worker,
    no timers, no filesystem. handler.lua and schema.lua are the two modules the
    control plane streams; ui.lua is the dashboard, loaded from disk.
  ]],
  homepage = "https://github.com/" .. github_account_name .. "/" .. github_repo_name,
  license = "Apache-2.0",
}

dependencies = {
  "lua >= 5.1",
  -- All runtime dependencies (lua-cjson, lua-resty-http) already ship with
  -- Kong Gateway; none are declared here so the rock stays installable on a
  -- stock Kong image and the streamed modules stay Plugin-Streaming compatible.
}

build = {
  type = "builtin",
  modules = {
    ["kong.plugins." .. plugin_name .. ".handler"] = "kong/plugins/" .. plugin_name .. "/handler.lua",
    ["kong.plugins." .. plugin_name .. ".schema"]  = "kong/plugins/" .. plugin_name .. "/schema.lua",
    ["kong.plugins." .. plugin_name .. ".ui"]      = "kong/plugins/" .. plugin_name .. "/ui.lua",
  },
}
