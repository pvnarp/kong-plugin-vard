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
-- spec/vard/03-handler_spec.lua
--
-- The half of the plugin that 01-policy_spec.lua cannot reach: the access phase
-- and the approval surface. Those touch the PDK and a lua_shared_dict, so this
-- file stands three doubles in front of them:
--
--   * a shared dict  : a table with get/set/add/delete/incr, which is all the
--                      plugin uses. `add` has ngx.shared.DICT:add semantics --
--                      it fails when the key is already there -- because that
--                      is the primitive with_lock() is built on
--   * a kong PDK     : request/response/client/log/router, with the response
--                      recorded instead of sent (the plugin always `return`s
--                      straight after kong.response.exit, so recording is
--                      enough to follow the control flow)
--   * a cjson        : encode boxes the Lua value and hands back an opaque
--                      token, decode unboxes it. The plugin only ever
--                      round-trips its own values, so a token is as good as a
--                      string of JSON, and the assertions get to look at real
--                      tables instead of parsing text. Note that busted here
--                      runs on plain lua, where cjson.safe is absent, which is
--                      exactly why the double is needed.
--
-- What this file does NOT cover: the sse transport, the release half of the
-- block transport and the resty.http relay. Those need a gateway; see
-- scripts/spike.sh. The block transport's wait loop IS driven here, over a
-- virtual clock that ngx.sleep advances (see below).

-- --------------------------------------------------------------------------
-- ngx double. 01-policy_spec.lua may already have installed a minimal one, so
-- extend whatever is there rather than replacing it.
-- --------------------------------------------------------------------------
_G.ngx = _G.ngx or {}
local ngx = _G.ngx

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

-- Third return value is the compile error, the way ngx.re.find reports one: an
-- unbalanced group, or a pattern Lua's own matcher throws on, stands in for a
-- pattern PCRE refuses to compile.
ngx.re = ngx.re or {
  find = function(subject, re)
    local bad = shim_compile_error(re)
    if bad then return nil, nil, "pcre_compile() failed: " .. bad end
    local pre, alts, post = re:match("^(.-)%((.-)%)(.*)$")
    if not alts then
      local ok, at = pcall(string.find, subject, re)
      if not ok then return nil, nil, "pcre_compile() failed" end
      return at and 1 or nil
    end
    for a in alts:gmatch("[^|]+") do
      local ok, at = pcall(string.find, subject, (pre .. a .. post):gsub("%-", "%%-"))
      if not ok then return nil, nil, "pcre_compile() failed" end
      if at then return 1 end
    end
    return nil
  end,
}
-- Clock. `clock_skew` stays 0 for every test but the ones that drive a hold to
-- its deadline: there ngx.sleep is what moves it, so the block transport's wait
-- loop runs through 300 simulated seconds without sleeping for any of them.
local clock_skew = 0
ngx.time   = ngx.time or function() return os.time() + clock_skew end
ngx.now    = ngx.now or function() return os.time() + clock_skew end
ngx.sleep  = ngx.sleep or function(n) clock_skew = clock_skew + (tonumber(n) or 0) end
ngx.worker = ngx.worker or { pid = function() return 4242 end }
ngx.shared = ngx.shared or {}

-- Four rolling hashes mixed into 32 hex chars. Deterministic, which keeps the
-- argument-binding digest stable, and wide enough that the 205 ids minted in the
-- cap test below do not collide.
ngx.md5 = ngx.md5 or function(s)
  s = tostring(s)
  local h = { 5381, 7919, 104729, 15485863 }
  local mul = { 33, 31, 37, 41 }
  for i = 1, #s do
    local b = s:byte(i)
    for k = 1, 4 do h[k] = (h[k] * mul[k] + b + i) % 4294967296 end
  end
  return string.format("%08x%08x%08x%08x", h[1], h[2], h[3], h[4])
end

ngx.hmac_sha1     = ngx.hmac_sha1 or function(key, msg) return "hmac(" .. key .. "|" .. msg .. ")" end
ngx.encode_base64 = ngx.encode_base64 or function(s) return (tostring(s):gsub("%W", "")) end


-- --------------------------------------------------------------------------
-- cjson double, installed before the handler is loaded.
-- --------------------------------------------------------------------------
local box, box_n = {}, 0
local mock_cjson
mock_cjson = {
  null = setmetatable({}, { __tostring = function() return "null" end }),
  encode = function(v)
    box_n = box_n + 1
    local token = "\1json:" .. box_n
    box[token] = v
    return token
  end,
  decode = function(s)
    if type(s) ~= "string" then return nil end
    return box[s]
  end,
}

package.preload["cjson.safe"] = function() return mock_cjson end
package.loaded["kong.plugins.vard.handler"] = nil
local handler = require "kong.plugins.vard.handler"

-- Encode a table the way a client would put it on the wire, for this double.
local function wire(t) return mock_cjson.encode(t) end
local function unwire(s) return mock_cjson.decode(s) end


-- --------------------------------------------------------------------------
-- lua_shared_dict double
-- --------------------------------------------------------------------------
local function new_dict()
  local store = {}
  local d = { _store = store }
  function d:get(k)
    local e = store[k]
    return e ~= nil and e or nil
  end
  function d:set(k, v)
    store[k] = v
    return true
  end
  -- ngx.shared.DICT:add semantics: it writes only when the key is absent, and
  -- returns false plus "exists" when it is not. The whole point of with_lock.
  function d:add(k, v)
    if store[k] ~= nil then return false, "exists" end
    store[k] = v
    return true
  end
  function d:delete(k)
    store[k] = nil
    return true
  end
  function d:incr(k, by, init)
    local n = (store[k] or init or 0) + by
    store[k] = n
    return n
  end
  return d
end


-- --------------------------------------------------------------------------
-- kong PDK double
-- --------------------------------------------------------------------------
local req, sent, set_headers

-- Response headers the upstream is pretending to have set, read back by the
-- log phase through kong.response.get_header().
local res_headers

-- What kong.log.serialize() hands back in the log phase. Nil unless a test puts
-- an ai-proxy record there, which is the shape a route with no ai-proxy on it
-- (or one whose log_statistics is off) actually produces.
local serialized

local function reset(consumer)
  req = {
    path = "/approvals", method = "GET", headers = {}, body = {}, query = {},
    raw = nil, consumer = consumer or { username = "ops-alice" }, credential = nil,
    status = 200, route = nil,
  }
  sent = nil
  serialized = nil
  set_headers = {}
  res_headers = {}
  -- kong.ctx.plugin is per-request scratch space that access, body_filter and
  -- log share. A fresh table per simulated request, exactly like the real one.
  if _G.kong then _G.kong.ctx = { plugin = {} } end
end

local noop_log = setmetatable({}, { __index = function() return function() end end })

_G.kong = {
  request = {
    get_path     = function() return req.path end,
    get_method   = function() return req.method end,
    get_header   = function(n) return req.headers[tostring(n):lower()] end,
    get_body     = function() return req.body end,
    get_raw_body = function() return req.raw end,
    get_query    = function() return req.query end,
  },
  response = {
    exit = function(status, body, headers)
      sent = { status = status, body = body, headers = headers }
      return sent
    end,
    -- In the access phase this rides on whatever response the request ends up
    -- producing, including an upstream one, which is why it lands in the table
    -- get_header() reads as well: in the gateway a header set here is a header
    -- the log phase can read back off the response.
    set_header = function(name, value)
      set_headers[name] = value
      res_headers[tostring(name):lower()] = value
    end,
    -- The log phase reads this off the response the client is about to get.
    get_status = function() return req.status end,
    -- Response headers the upstream set. Kong AI Gateway 2.0 puts
    -- X-Kong-LLM-Model here; ai-proxy does not, which is the whole point.
    get_header = function(n) return res_headers[tostring(n):lower()] end,
  },
  client = {
    get_consumer        = function() return req.consumer end,
    get_credential      = function() return req.credential end,
    get_consumer_groups = function() return {} end,
    get_forwarded_ip    = function() return "10.0.0.9" end,
  },
  -- Everything but serialize() is a no-op sink; serialize() is the whole point
  -- of the llm_observer tests, so it is a real function over a real table.
  log    = setmetatable({ serialize = function() return serialized end },
                        getmetatable(noop_log)),
  router = {
    get_service = function() return nil end,
    get_route   = function() return req.route end,
  },
  ctx    = { plugin = {} },
}


-- --------------------------------------------------------------------------
-- config fixtures
-- --------------------------------------------------------------------------
local function conf(overrides)
  local c = {
    role         = "gateway",
    mode         = "enforce",
    default_tier = "allow",
    rules        = {},
    on_missing_path = "hold",
    shm_name     = "vard",
    hold = {
      -- mrtr is the one transport that answers without sleeping, so it is the
      -- one this file can drive end to end.
      transport          = "mrtr",
      max_wait_seconds   = 300,
      hmac_secret        = "spec-secret",
      approval_base_url  = "http://localhost:8000/approvals",
    },
    score      = {},
    log_fields = true,
  }
  for k, v in pairs(overrides or {}) do c[k] = v end
  return c
end

local function call_body(tool, arguments, method, id)
  return {
    jsonrpc = "2.0", id = id or 1, method = method or "tools/call",
    params = { name = tool, arguments = arguments or {} },
  }
end

-- Drive one tools/call through the access phase and return what the plugin did.
local function post_call(c, body, headers)
  req.method  = "POST"
  req.path    = "/mcp"
  req.headers = headers or {}
  req.raw     = wire(body)
  kong.ctx    = { plugin = {} }
  return handler:access(c)
end

-- The same POST, with the body handed over as raw bytes rather than as a value
-- the cjson double can unbox. Anything this function is given that is not a
-- token from wire() is a body the parser cannot read, which is exactly the
-- shape of a document lua-cjson refuses.
local function post_raw(c, raw, headers)
  req.method  = "POST"
  req.path    = "/mcp"
  req.headers = headers or {}
  req.raw     = raw
  kong.ctx    = { plugin = {} }
  return handler:access(c)
end

-- The two phases that run after the gate let a call through, driven the way
-- OpenResty drives them: one body_filter per chunk with ngx.arg[1] set to the
-- chunk and ngx.arg[2] to the eof flag, then one log. The plugin only ever reads
-- ngx.arg, so a plain table is a faithful stand-in.
local function upstream(c, chunks, status)
  req.status = status or 200
  for i, chunk in ipairs(chunks or {}) do
    ngx.arg = { chunk, i == #chunks }
    handler:body_filter(c)
  end
  ngx.arg = nil
  return handler:log(c)
end

-- --------------------------------------------------------------------------
-- ai-proxy double
--
-- The record Kong Gateway 3.15.0.5's ai-proxy leaves in kong.log.serialize()
-- when config.logging.log_statistics is true. Verified in the image:
-- kong/llm/plugin/shared-filters/serialize-analytics.lua writes
-- `ai.<NAMESPACE>.meta` and `ai.<NAMESPACE>.usage` through
-- kong.log.set_serialize_value, kong/llm/plugin/observability.lua sets
-- NAMESPACE = "proxy", and the PDK reads dots in a key as table accesses.
-- --------------------------------------------------------------------------
local function ai_proxy(overrides)
  local rec = {
    meta = {
      plugin_id          = "9f2c1f0e-0000-4000-8000-000000000001",
      provider_name      = "anthropic",
      otel_provider_name = "anthropic",
      request_model      = "claude-sonnet-5",
      response_model     = "claude-sonnet-5-20260514",
      request_mode       = "oneshot",
      operation_name     = "chat",
      llm_latency        = 1180,
    },
    usage = {
      prompt_tokens       = 412,
      completion_tokens   = 37,
      total_tokens        = 449,
      cost                = 0.0021,
      time_per_token      = 31,
      time_to_first_token = 420,
    },
  }
  for k, v in pairs(overrides or {}) do
    if v == false then rec[k] = nil else rec[k] = v end
  end
  return rec
end

-- The minimal config an llm_observer instance actually gets from decK: a role
-- and a dict name. If the handler ever starts reading a gateway-only field in
-- this role, these tests are where it breaks.
local LLM_CONF = { role = "llm_observer", shm_name = "vard" }

-- One model call along the AI Gateway lane: access stamps the clock, ai-proxy
-- would answer here, and the log phase reads what ai-proxy published. `ai` nil
-- means no ai block at all, which is what a route without ai-proxy produces.
local function llm_call(ai, opts)
  opts = opts or {}
  req.method  = "POST"
  req.path    = opts.path or "/llm/claude"
  req.headers = {}
  req.raw     = nil
  req.status  = opts.status or 200
  -- Not `opts.no_route and nil or {...}`: in Lua that always yields the table.
  req.route = nil
  if not opts.no_route then req.route = { name = opts.route or "llm-claude-route" } end
  -- Same key-auth consumer as /mcp: one credential for the tools and the brain.
  req.consumer = opts.consumer or { username = "demo-agent" }
  kong.ctx    = { plugin = {} }
  serialized  = ai and { ai = { proxy = ai } } or {}
  -- The AI Gateway 2.0 lane: an X-Kong-LLM-Model header on the answer and an
  -- OpenAI-format body for the observer's body_filter to accumulate.
  if opts.llm_header then res_headers["x-kong-llm-model"] = opts.llm_header end
  local c = opts.conf or LLM_CONF
  handler:access(c)
  if opts.chunks then
    for i, chunk in ipairs(opts.chunks) do
      ngx.arg = { chunk, i == #opts.chunks }
      handler:body_filter(c)
    end
    ngx.arg = nil
  end
  return handler:log(c)
end


-- One OpenAI-format chat completion, the shape Kong AI Gateway 2.0 returns for
-- every provider it fronts. Verified against the live 2.0.3 data plane.
local function chat_body(over)
  over = over or {}
  local doc = {
    id      = "chatcmpl-b531b35c-b4f2-423d-a1bd-7742a1409525",
    object  = "chat.completion",
    created = 1788401114,
    model   = over.model or "claude-sonnet-5",
    choices = { { index = 0, finish_reason = "stop",
                  message = { role = "assistant", content = "ok" } } },
  }
  if over.usage ~= false then
    doc.usage = over.usage or
      { prompt_tokens = 16, completion_tokens = 4, total_tokens = 20 }
  end
  if over.model == false then doc.model = nil end
  return wire(doc)
end

-- What the body_filter phase accumulated for the request just driven.
local function buffered()
  local c = kong.ctx.plugin
  return table.concat(c.buf or {}), c.buf_len, c.buf_over
end

-- Mint one hold and return its approval id.
local function make_hold(c, tool)
  post_call(c, call_body(tool or "deploy_delete", { identifier = "prod-1" }))
  local idx = unwire(ngx.shared.vard:get("idx"))
  return idx[#idx]
end

local function get(path, headers, query)
  req.method, req.path, req.headers = "GET", path, headers or {}
  req.query = query or {}
  return handler:access(conf({ role = "approval_ui" }))
end

local function post(path, form, headers)
  req.method, req.path, req.body, req.headers = "POST", path, form or {}, headers or {}
  return handler:access(conf({ role = "approval_ui" }))
end

-- The same POST a fetch() from the live dashboard makes: JSON, plus the custom
-- header that no cross-origin form can send.
local function post_json(path, form)
  return post(path, form, { accept = "application/json", ["x-vard-request"] = "1" })
end

-- The CSRF token minted with a hold. render_approval_page puts it in the form's
-- hidden field; a test that submits that form reads it the same way.
local function csrf(id)
  local rec = unwire(ngx.shared.vard:get("appr:" .. id))
  return rec and rec.csrf
end

-- A POST from the card's own form, token and all.
local function post_form(path, id, form)
  form = form or {}
  form.token = csrf(id)
  return post(path, form)
end

-- Every event currently in the ring, oldest first.
local function events()
  local d = ngx.shared.vard
  local out = {}
  for n = 1, tonumber(d:get("ev:seq")) or 0 do
    local raw = d:get("ev:" .. n)
    if raw then out[#out + 1] = unwire(raw) end
  end
  return out
end


describe("vard handler", function()

  before_each(function()
    ngx.shared.vard = new_dict()
    clock_skew = 0
    reset()
  end)

  -------------------------------------------------------------------------
  describe("header trust", function()

    local DENY = conf({
      rules = { { tool = "deploy_delete", when = {}, tier = "deny",
                  reason = "Deleting production is never an agent decision." } },
    })

    it("denies METHOD_HEADER_MISMATCH instead of skipping the body", function()
      -- The old bypass: a header that says anything but tools/call used to skip
      -- the body parse entirely, so this call would have sailed through.
      local res = post_call(DENY, call_body("deploy_delete"), { ["mcp-method"] = "tools/list" })
      assert.equal(200, res.status)
      local rpc = res.body
      assert.is_true(rpc.result.isError)
      assert.matches("METHOD_HEADER_MISMATCH", rpc.result.content[1].text, nil, true)
    end)

    it("keeps the denial body to exactly id, jsonrpc and result", function()
      local res = post_call(DENY, call_body("deploy_delete"), { ["mcp-method"] = "tools/list" })
      local keys = {}
      for k in pairs(res.body) do keys[#keys + 1] = k end
      table.sort(keys)
      assert.same({ "id", "jsonrpc", "result" }, keys)
      assert.equal(1, res.body.id)
      assert.equal("2.0", res.body.jsonrpc)
    end)

    it("logs and continues in observe mode", function()
      local res = post_call(conf({ mode = "observe" }), call_body("deploy_delete"),
                            { ["mcp-method"] = "tools/list" })
      assert.is_nil(res)
      assert.is_nil(sent)
    end)

    it("evaluates the call normally when the header agrees with the body", function()
      local res = post_call(DENY, call_body("deploy_delete"), { ["mcp-method"] = "tools/call" })
      assert.equal(200, res.status)
      assert.matches("Refused by Kong", res.body.result.content[1].text, nil, true)
    end)

    it("evaluates the call when no header is present at all", function()
      local res = post_call(DENY, call_body("deploy_delete"))
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
    end)

    it("ignores a mismatch on traffic it does not govern", function()
      -- tools/list is not ours, and observe mode must never answer for it.
      local res = post_call(conf({ mode = "observe" }),
                            { jsonrpc = "2.0", id = 2, method = "tools/list" },
                            { ["mcp-method"] = "tools/call" })
      assert.is_nil(res)
    end)

    it("carries a null id rather than dropping the key", function()
      local body = call_body("deploy_delete")
      body.id = nil
      local res = post_call(DENY, body)
      assert.equal(mock_cjson.null, res.body.id)
    end)
  end)

  -------------------------------------------------------------------------
  describe("approval store index", function()

    it("adds a held call to idx", function()
      local c  = conf({ default_tier = "hold" })
      local id = make_hold(c)
      assert.equal(16, #id)
      assert.matches("^[0-9a-f]+$", id)
      local rec = unwire(ngx.shared.vard:get("appr:" .. id))
      assert.equal("pending", rec.state)
      assert.equal("deploy_delete", rec.tool)
    end)

    it("answers a held call with an mrtr requestState", function()
      local res = post_call(conf({ default_tier = "hold" }), call_body("deploy_delete"))
      assert.equal(200, res.status)
      assert.equal("input_required", res.body.result.resultType)
      assert.is_string(res.body.result.requestState)
    end)

    it("caps idx at 200 ids", function()
      -- max_pending is raised to the index's own cap so this test is about the
      -- index and not about admission control, which has its own block below.
      local c = conf({ default_tier = "hold",
                       hold = { transport = "mrtr", max_wait_seconds = 300,
                                hmac_secret = "spec-secret", max_pending = 200 } })
      local first
      for i = 1, 205 do
        post_call(c, call_body("deploy_delete", { identifier = "svc-" .. i }))
        if i == 1 then first = unwire(ngx.shared.vard:get("idx"))[1] end
      end
      local idx = unwire(ngx.shared.vard:get("idx"))
      assert.equal(200, #idx)
      -- The calls over the cap are refused; they do not push the oldest hold,
      -- which is the one a reviewer has been looking at longest, off the queue.
      assert.equal(first, idx[1])
    end)
  end)

  -------------------------------------------------------------------------
  -- The refusals that exist before any rule has run. Each one is fail-closed
  -- in enforce, a ledger row in observe, and never a silent proxy: a body the
  -- gateway cannot inspect is the case the whole control is there for.
  describe("fail-closed refusals", function()

    local function counter(k) return tonumber(ngx.shared.vard:get("m:" .. k)) end

    -- The decision rows only. In enforce every refusal is followed by the
    -- response event respond() writes, which is not what these assert on.
    local function decisions()
      local out = {}
      for _, e in ipairs(events()) do
        if e.kind == "decision" then out[#out + 1] = e end
      end
      return out
    end

    it("refuses a body it cannot parse, in enforce", function()
      local res = post_raw(conf({}), "{\"jsonrpc\":\"2.0\",\"params\":{")
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
      assert.equal("The gateway could not parse this request body, so the call was refused.",
                   res.body.result.content[1].text)
      assert.equal(mock_cjson.null, res.body.id)
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("UNPARSEABLE_BODY", res.headers["x-vard-reason"])
      assert.equal(1, counter("unparseable_body"))

      local e = decisions()[1]
      assert.equal("deny", e.tier)
      assert.equal("enforce", e.mode)
      assert.equal(0, e.score)
      assert.equal(0, e.rule_index)
      assert.equal("<synthetic:unparseable-body>", e.rule)
      assert.equal("UNPARSEABLE_BODY", e.reason)
    end)

    it("records a body it cannot parse and proxies it, in observe", function()
      assert.is_nil(post_raw(conf({ mode = "observe" }), "not json at all"))
      assert.is_nil(sent)
      local e = decisions()[1]
      assert.equal("observe", e.mode)
      assert.equal("deny", e.tier)
      assert.equal("UNPARSEABLE_BODY", e.reason)
      assert.equal(1, counter("unparseable_body"))
    end)

    it("carries the default tags on an unparseable body", function()
      post_raw(conf({ default_tags = { "ASI00" } }), "}{")
      assert.equal("ASI00", decisions()[1].tags)
      assert.equal("ASI00", sent.headers["x-vard-tags"])
    end)

    it("refuses every call while the JSON engine is unavailable", function()
      local engine = handler._internal.engine
      local saved  = engine.cjson
      engine.cjson = nil
      local ok, res = pcall(post_call, conf({}), call_body("deploy_get"))
      engine.cjson = saved
      assert.is_true(ok)

      assert.equal(200, res.status)
      -- Written out as text: without a JSON engine there is nothing to encode
      -- a table with, and no null sentinel for the id either.
      assert.is_string(res.body)
      assert.matches("\"isError\":true", res.body, nil, true)
      assert.matches("\"id\":null", res.body, nil, true)
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("ENGINE_UNAVAILABLE", res.headers["x-vard-reason"])
      assert.equal(1, counter("engine_unavailable"))
      assert.equal("<synthetic:engine-unavailable>", decisions()[1].rule)
    end)

    it("refuses a tools/call whose tool name is not a string", function()
      local body = call_body("deploy_delete")
      body.params.name = 42
      local res = post_call(conf({}), body)
      assert.equal(200, res.status)
      assert.matches("SCHEMA_DRIFT", res.body.result.content[1].text, nil, true)
      assert.equal("SCHEMA_DRIFT", res.headers["x-vard-reason"])
      assert.equal(1, counter("schema_drift"))
      assert.equal("<schema-drift>", decisions()[1].rule)
    end)

    it("records the same refusal and proxies when the tool name is not a string, in observe", function()
      local body = call_body("deploy_delete")
      body.params.name = { "deploy_delete" }
      assert.is_nil(post_call(conf({ mode = "observe" }), body))
      assert.is_nil(sent)
      assert.equal("SCHEMA_DRIFT", decisions()[1].reason)
      assert.equal("observe", decisions()[1].mode)
    end)

    it("denies a rule whose pattern does not compile, and records it in observe", function()
      -- One character short of the shipped production-delete rule. Two
      -- documents promise RULE_INVALID for this; until the pattern was
      -- compiled at validation, the predicate was just a quiet false.
      local rules = { { tool = "deploy_delete", tier = "deny", when = {
        { path = "arguments.identifier", op = "matches", value = "^(prod|production|prd" },
      } } }
      local body = call_body("deploy_delete", { identifier = "prod-us-east" })

      local res = post_call(conf({ default_tier = "allow", rules = rules }), body)
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
      assert.matches("RULE_INVALID", res.body.result.content[1].text, nil, true)
      assert.matches("does not compile", res.body.result.content[1].text, nil, true)
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("<rule-invalid>", decisions()[1].rule)

      ngx.shared.vard = new_dict()
      reset()
      assert.is_nil(post_call(conf({ mode = "observe", default_tier = "allow",
                                     rules = rules }), body))
      assert.is_nil(sent)               -- observe blocks nothing
      assert.equal("deny", decisions()[1].tier)
      assert.equal("observe", decisions()[1].mode)
      assert.equal("<rule-invalid>", decisions()[1].rule)
    end)

    it("still evaluates a pattern that does compile", function()
      local res = post_call(conf({ default_tier = "allow", rules = {
        { tool = "deploy_delete", tier = "deny", reason = "Never.", when = {
          { path = "arguments.identifier", op = "matches", value = "^(prod|production|prd)" },
        } },
      } }), call_body("deploy_delete", { identifier = "prod-us-east" }))
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("deploy_delete", decisions()[1].rule)
    end)

    it("holds SCHEMA_DRIFT when an argument the rules read is a table", function()
      -- The path resolves; its shape moved. Scalar operator, JSON array.
      local rules = { { tool = "deploy_delete", tier = "deny", when = {
        { path = "arguments.identifier", op = "exists" },
        { path = "arguments.identifier", op = "matches", value = "^(prod|production|prd)" },
      } } }
      local c = conf({ default_tier = "allow", on_missing_path = "hold", rules = rules })

      local res = post_call(c, call_body("deploy_delete",
                                         { identifier = { "prod-us-east" } }))
      assert.equal(200, res.status)
      assert.equal("hold", res.headers["x-vard-verdict"])
      assert.matches("SCHEMA_DRIFT", res.headers["x-vard-reason"], nil, true)
      assert.equal("<schema-drift>", decisions()[1].rule)

      -- an object reads the same way
      ngx.shared.vard = new_dict()
      reset()
      post_call(c, call_body("deploy_delete", { identifier = { name = "prod-us-east" } }))
      assert.equal("<schema-drift>", decisions()[1].rule)

      -- and the scalar the rule was written for still denies
      ngx.shared.vard = new_dict()
      reset()
      local hit = post_call(c, call_body("deploy_delete", { identifier = "prod-us-east" }))
      assert.equal("deny", hit.headers["x-vard-verdict"])
    end)

    -- The promise the reference makes is unconditional, so this is a sweep and
    -- not a sample: every path that answers a governed call itself is here.
    it("carries the five verdict headers on every refusal path", function()
      local FIVE = { "x-vard-verdict", "x-vard-score", "x-vard-mode",
                     "x-vard-reason", "x-vard-tags" }

      local paths = {
        { "unreadable body", function()
            return post_raw(conf({}), nil)
          end },
        { "unparseable body", function()
            return post_raw(conf({}), "{oops")
          end },
        { "engine unavailable", function()
            local engine = handler._internal.engine
            engine.cjson = nil
            local ok, res = pcall(post_call, conf({}), call_body("deploy_get"))
            engine.cjson = mock_cjson
            assert.is_true(ok)
            return res
          end },
        { "batch", function()
            return post_call(conf({}), { call_body("deploy_get"), call_body("deploy_get") })
          end },
        { "header mismatch", function()
            return post_call(conf({}), call_body("deploy_delete"),
                             { ["mcp-method"] = "tools/list" })
          end },
        { "schema drift", function()
            local b = call_body("deploy_delete")
            b.params.name = 42
            return post_call(conf({}), b)
          end },
        { "state rejected", function()
            local b = call_body("deploy_get")
            b.params.requestState = "v1.0123456789abcdef.binding.9999999999.sig"
            return post_call(conf({}), b)
          end },
        { "rule invalid", function()
            return post_call(conf({ rules = {
              { tool = "*", tier = "deny", when = { { path = "arguments.x", op = "nope" } } },
            } }), call_body("deploy_delete"))
          end },
        { "hold capacity", function()
            local c = conf({ default_tier = "hold",
                             hold = { transport = "mrtr", max_wait_seconds = 300,
                                      hmac_secret = "spec-secret", max_pending = 1 } })
            post_call(c, call_body("deploy_delete", { identifier = "one" }))
            return post_call(c, call_body("deploy_delete", { identifier = "two" }))
          end },
        { "approval store unavailable", function()
            local d = ngx.shared.vard
            local real_set = d.set
            d.set = function(self, k, v, ttl)
              if k:sub(1, 5) == "appr:" then return nil, "no memory" end
              return real_set(self, k, v, ttl)
            end
            local ok, res = pcall(post_call, conf({ default_tier = "hold" }),
                                  call_body("deploy_delete"))
            d.set = real_set
            assert.is_true(ok)
            return res
          end },
      }

      for _, case in ipairs(paths) do
        ngx.shared.vard = new_dict()
        reset()
        local res = case[2]()
        assert.equal(200, res.status, case[1] .. ": expected a refusal")
        for _, h in ipairs(FIVE) do
          assert.is_string(res.headers[h], case[1] .. ": missing " .. h)
        end
        assert.equal("application/json", res.headers["Content-Type"], case[1])
      end
    end)
  end)

  -------------------------------------------------------------------------
  -- A hold costs a record, a queue slot and, on the block transport, a
  -- connection. These are the ceilings that keep an agent from minting them
  -- faster than a human can clear them.
  describe("hold admission control", function()

    local function held(over)
      local h = { transport = "mrtr", max_wait_seconds = 300, hmac_secret = "spec-secret" }
      for k, v in pairs(over or {}) do h[k] = v end
      return conf({ default_tier = "hold", hold = h })
    end

    local function idx()
      return unwire(ngx.shared.vard:get("idx")) or {}
    end

    it("refuses the call past hold.max_pending instead of minting another", function()
      local c = held({ max_pending = 3 })
      for i = 1, 3 do
        post_call(c, call_body("deploy_delete", { identifier = "svc-" .. i }))
      end
      assert.equal(3, #idx())
      local oldest = idx()[1]

      local res = post_call(c, call_body("deploy_delete", { identifier = "svc-4" }))
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
      assert.matches("approval queue is full", res.body.result.content[1].text, nil, true)
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("HOLD_CAPACITY", res.headers["x-vard-reason"])
      assert.equal(1, tonumber(ngx.shared.vard:get("m:hold_capacity")))

      -- Nothing was minted, and nothing that was already waiting was evicted.
      assert.equal(3, #idx())
      assert.equal(oldest, idx()[1])
    end)

    it("writes the refusal as a decision event under its own sentinel", function()
      local c = held({ max_pending = 1 })
      post_call(c, call_body("deploy_delete", { identifier = "one" }))
      post_call(c, call_body("deploy_delete", { identifier = "two" }))

      local last
      for _, e in ipairs(events()) do
        if e.kind == "decision" then last = e end
      end
      assert.equal("deny", last.tier)
      assert.equal(0, last.rule_index)
      assert.equal("<synthetic:hold-capacity>", last.rule)
      assert.equal("HOLD_CAPACITY", last.reason)
      assert.equal("deploy_delete", last.tool)
    end)

    it("counts only the holds still waiting for a human", function()
      local c = held({ max_pending = 1 })
      post_call(c, call_body("deploy_delete", { identifier = "one" }))
      local id = idx()[1]
      post_form("/approvals/" .. id, id, { decision = "approve" })

      -- The decided hold is out of the queue, so the slot is free again.
      reset()
      local res = post_call(c, call_body("deploy_delete", { identifier = "two" }))
      assert.equal("input_required", res.body.result.resultType)
      assert.equal(1, #idx())
    end)

    it("refuses with HOLD_CAPACITY when another request holds the queue lock", function()
      -- The count and the insert are one critical section now, so a request
      -- that cannot enter it refuses rather than minting on a stale count.
      local c = held({ max_pending = 50 })
      ngx.shared.vard:set("lock:queue", 1)

      local res = post_call(c, call_body("deploy_delete", { identifier = "prod-1" }))
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
      assert.equal("HOLD_CAPACITY", res.headers["x-vard-reason"])
      assert.equal(0, #idx())

      -- and the lock is the only thing in the way: released, the hold mints
      ngx.shared.vard:delete("lock:queue")
      reset()
      post_call(c, call_body("deploy_delete", { identifier = "prod-1" }))
      assert.equal(1, #idx())
      assert.is_nil(ngx.shared.vard:get("lock:queue"))
    end)

    it("never evicts a live id when the index itself is at its cap", function()
      local c = held()
      local add = handler._internal.index_add
      for i = 1, 200 do
        local ok, room = add(c, string.format("id%03d", i))
        assert.is_true(room)
        assert.is_true(ok ~= nil)
      end

      local ok, room = add(c, "id201")
      assert.is_nil(ok)
      assert.is_false(room)

      local list = idx()
      assert.equal(200, #list)
      assert.equal("id001", list[1])       -- the oldest is still there
      assert.equal("id200", list[200])
    end)
  end)

  -------------------------------------------------------------------------
  -- What the approval record keeps of the call. The decisions feed redacts and
  -- caps; the record a reviewer opens has to do the same, or one surface prints
  -- what the other hides.
  describe("stored approval arguments", function()

    local function held(over)
      local h = { transport = "mrtr", max_wait_seconds = 300, hmac_secret = "spec-secret" }
      for k, v in pairs(over or {}) do h[k] = v end
      return conf({ default_tier = "hold", hold = h })
    end

    local function record()
      local list = unwire(ngx.shared.vard:get("idx"))
      return unwire(ngx.shared.vard:get("appr:" .. list[#list])), list[#list]
    end

    it("redacts secret-like values in the record, not only in the feed", function()
      post_call(held(), call_body("deploy_execute",
                { identifier = "prod-1", registry_password = "hunter2" }))
      local rec = record()
      assert.equal("***", rec.arguments.registry_password)
      assert.equal("prod-1", rec.arguments.identifier)
      assert.is_nil(rec.arguments_truncated)
    end)

    it("truncates arguments past hold.max_stored_argument_bytes and flags it", function()
      post_call(held({ max_stored_argument_bytes = 512 }),
                call_body("deploy_delete", { blob = string.rep("x", 2000) }))
      local rec, id = record()
      assert.is_string(rec.arguments)
      assert.equal(512, #rec.arguments)
      assert.matches("%.%.%.$", rec.arguments)
      assert.is_true(rec.arguments_truncated)

      -- and the card a reviewer opens says so rather than quietly showing less
      local res = get("/approvals/" .. id)
      assert.equal(200, res.status)
      assert.matches("Arguments truncated", res.body, nil, true)
    end)

    it("leaves arguments that fit as they are", function()
      post_call(held({ max_stored_argument_bytes = 4096 }),
                call_body("deploy_delete", { identifier = "prod-1" }))
      local rec, id = record()
      assert.same({ identifier = "prod-1" }, rec.arguments)
      assert.is_nil(rec.arguments_truncated)
      assert.is_nil(get("/approvals/" .. id).body:find("Arguments truncated", 1, true))
    end)

    it("redacts and caps in one pass", function()
      local stored = handler._internal.stored_arguments
      local kept, cut = stored({ token = "abc", note = "fine" }, 4096)
      assert.equal("***", kept.token)
      assert.is_false(cut)

      -- Keys are written in sorted order, so `atoken` survives the cut and the
      -- redaction is visible in what is kept.
      local text, over = stored({ atoken = "abc", blob = string.rep("y", 900) }, 512)
      assert.is_string(text)
      assert.is_true(over)
      assert.equal(512, #text)
      assert.matches("\"atoken\":\"%*%*%*\"", text)
    end)
  end)

  -------------------------------------------------------------------------
  -- One approval, one release. Everything else a requestState can be.
  describe("MRTR single use", function()

    local function mint_and_approve()
      local c    = conf({ default_tier = "hold" })
      local args = { identifier = "prod-1" }
      post_call(c, call_body("deploy_delete", args))
      local state = sent.body.result.requestState
      local list  = unwire(ngx.shared.vard:get("idx"))
      local id    = list[#list]
      post_form("/approvals/" .. id, id, { decision = "approve" })
      reset()
      local body = call_body("deploy_delete", args)
      body.params.requestState = state
      return c, id, body
    end

    it("burns the token on release and records the consumption", function()
      local c, id, body = mint_and_approve()
      assert.is_nil(post_call(c, body))       -- released: Kong proxies the retry

      local rec = unwire(ngx.shared.vard:get("appr:" .. id))
      assert.equal("consumed", rec.state)
      assert.is_number(rec.consumed_at)

      local evs = events()
      local last = evs[#evs]
      assert.equal("approval", last.kind)
      assert.equal("consumed", last.state)
      assert.equal(id, last.approval_id)
      assert.equal("deploy_delete", last.tool)
    end)

    it("refuses the second presentation of the same token", function()
      local c, _, body = mint_and_approve()
      post_call(c, body)
      reset()

      local res = post_call(c, body)
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
      assert.equal("This approval token was already used.", res.body.result.content[1].text)
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("STATE_REJECTED", res.headers["x-vard-reason"])
      assert.equal(1, tonumber(ngx.shared.vard:get("m:state_rejected")))

      local last
      for _, e in ipairs(events()) do
        if e.kind == "decision" then last = e end
      end
      assert.equal("<synthetic:state-rejected>", last.rule)
      assert.equal("STATE_REJECTED", last.reason)
      assert.equal("deploy_delete", last.tool)
    end)

    it("refuses a release while another request holds the id's lock", function()
      local c, id, body = mint_and_approve()
      ngx.shared.vard:set("lock:" .. id, 1)

      local res = post_call(c, body)
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
      assert.matches("another request in flight", res.body.result.content[1].text, nil, true)
      assert.equal("STATE_REJECTED", res.headers["x-vard-reason"])
      -- The token is not burned by a release that did not happen.
      assert.equal("approved", unwire(ngx.shared.vard:get("appr:" .. id)).state)

      -- Released, the same retry takes the branch it was refused from.
      ngx.shared.vard:delete("lock:" .. id)
      reset()
      assert.is_nil(post_call(c, body))
      assert.equal("consumed", unwire(ngx.shared.vard:get("appr:" .. id)).state)
      assert.is_nil(ngx.shared.vard:get("lock:" .. id))
    end)

    it("refuses a token that does not verify, in enforce", function()
      local c = conf({ default_tier = "allow" })
      local body = call_body("deploy_get")
      body.params.requestState = "v1.0123456789abcdef.binding.9999999999.sig"

      local res = post_call(c, body)
      assert.equal(200, res.status)
      assert.matches("not valid for this call", res.body.result.content[1].text, nil, true)
      assert.equal("STATE_REJECTED", res.headers["x-vard-reason"])
      assert.equal(1, tonumber(ngx.shared.vard:get("m:state_rejected")))
    end)

    it("blocks nothing in observe, and evaluates the call anyway", function()
      local c = conf({ mode = "observe", default_tier = "allow" })
      local body = call_body("deploy_get")
      body.params.requestState = "v1.0123456789abcdef.binding.9999999999.sig"

      assert.is_nil(post_call(c, body))
      assert.is_nil(sent)

      local evs = events()
      assert.equal("STATE_REJECTED", evs[1].reason)
      assert.equal("observe", evs[1].mode)
      -- The call fell through to normal evaluation rather than stopping there.
      assert.equal("allow", evs[2].tier)
      assert.equal("deploy_get", evs[2].tool)
      assert.equal(1, tonumber(ngx.shared.vard:get("m:state_rejected")))
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals", function()

    it("is 200 with an empty list, never 404", function()
      local res = get("/approvals")
      assert.equal(200, res.status)
      assert.matches("Pending holds (0)", res.body, nil, true)
      assert.matches("text/html", res.headers["Content-Type"], nil, true)
    end)

    it("returns [] for an empty queue when JSON is asked for", function()
      local res = get("/approvals", { accept = "application/json" })
      assert.equal(200, res.status)
      assert.equal("[]", res.body)
      assert.equal("application/json", res.headers["Content-Type"])
    end)

    it("lists pending holds as HTML, each linking to its card", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      local res = get("/approvals")
      assert.equal(200, res.status)
      assert.matches("Pending holds (1)", res.body, nil, true)
      assert.matches('href="/approvals/' .. id .. '"', res.body, nil, true)
      assert.matches("deploy_delete", res.body, nil, true)
    end)

    it("returns the records themselves as JSON", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      local res = get("/approvals", { accept = "application/json" })
      local recs = unwire(res.body)
      assert.equal(1, #recs)
      assert.equal(id, recs[1].id)
      assert.equal("deploy_delete", recs[1].tool)
      assert.is_number(recs[1].score)
    end)

    it("also answers on the trailing-slash form", function()
      assert.equal(200, get("/approvals/").status)
    end)

    it("prunes ids whose record is gone", function()
      local c   = conf({ default_tier = "hold" })
      local one = make_hold(c)
      local two = make_hold(c)
      ngx.shared.vard._store["appr:" .. one] = nil   -- expired by TTL

      local recs = unwire(get("/approvals", { accept = "application/json" }).body)
      assert.equal(1, #recs)
      assert.equal(two, recs[1].id)
      assert.same({ two }, unwire(ngx.shared.vard:get("idx")))
    end)

    it("prunes ids that have already been decided", function()
      local c  = conf({ default_tier = "hold" })
      local id = make_hold(c)
      post_form("/approvals/" .. id, id, { decision = "approve" })

      local res = get("/approvals", { accept = "application/json" })
      assert.equal("[]", res.body)
      assert.same({}, unwire(ngx.shared.vard:get("idx")))
    end)

    it("refuses to be written to", function()
      assert.equal(405, post("/approvals", { decision = "approve" }).status)
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals/<id>", function()

    it("renders the card", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local res = get("/approvals/" .. id)
      assert.equal(200, res.status)
      assert.matches("deploy_delete", res.body, nil, true)
      assert.matches(id, res.body, nil, true)
      assert.matches("name=decision value=approve", res.body, nil, true)
    end)

    it("is 404 for an unknown id", function()
      assert.equal(404, get("/approvals/deadbeefdeadbeef").status)
    end)
  end)

  -------------------------------------------------------------------------
  describe("POST /approvals/<id>", function()

    local function record(id)
      return unwire(ngx.shared.vard:get("appr:" .. id))
    end

    it("decides on a form field, the same code path as /approve", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local res = post_form("/approvals/" .. id, id,
                            { decision = "approve", note = "ticket OPS-31" })
      assert.equal(200, res.status)

      local rec = record(id)
      assert.equal("approved", rec.state)
      assert.equal("ops-alice", rec.decided_by)
      assert.equal("ticket OPS-31", rec.note)
      assert.is_number(rec.decided_at)
    end)

    it("decides on the /approve and /deny paths", function()
      local c = conf({ default_tier = "hold" })
      local a = make_hold(c)
      assert.equal(200, post_form("/approvals/" .. a .. "/approve", a).status)
      assert.equal("approved", record(a).state)

      local d = make_hold(c)
      assert.equal(200, post_form("/approvals/" .. d .. "/deny", d).status)
      assert.equal("denied", record(d).state)
    end)

    it("falls back to the credential username, then to unknown", function()
      local c = conf({ default_tier = "hold" })

      local a = make_hold(c)
      req.consumer, req.credential = nil, { username = "basic-bob" }
      post_form("/approvals/" .. a, a, { decision = "deny" })
      assert.equal("basic-bob", record(a).decided_by)

      reset()
      local b = make_hold(c)
      req.consumer, req.credential = nil, nil
      post_form("/approvals/" .. b, b, { decision = "deny" })
      assert.equal("unknown", record(b).decided_by)
    end)

    it("is 409 once the call has been decided", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      local token = csrf(id)
      assert.equal(200, post("/approvals/" .. id,
                             { decision = "approve", token = token }).status)

      -- The record is decided, so the same token cannot decide it a second time.
      local res = post("/approvals/" .. id, { decision = "deny", token = token })
      assert.equal(409, res.status)
      assert.matches("Already decided", res.body, nil, true)
      assert.equal("approved", record(id).state)   -- unchanged
    end)

    it("is 409 while another request is deciding the same approval", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      ngx.shared.vard:set("lock:" .. id, 1)

      local res = post_form("/approvals/" .. id, id, { decision = "approve" })
      assert.equal(409, res.status)
      assert.matches("Decision in progress", res.body, nil, true)
      -- Nothing moved: not the record, not the counters, not the ledger.
      assert.equal("pending", record(id).state)
      assert.is_nil(ngx.shared.vard:get("m:approved"))
      for _, e in ipairs(events()) do assert.is_true(e.kind ~= "approval") end
    end)

    it("says so in JSON too, in the shape a second decision gets", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      ngx.shared.vard:set("lock:" .. id, 1)

      local res = post_json("/approvals/" .. id .. "/approve")
      assert.equal(409, res.status)
      local body = unwire(res.body)
      assert.equal(id, body.id)
      assert.equal("pending", body.state)
      assert.matches("in progress", body.error, nil, true)
    end)

    it("gives the lock back, so the next decision goes through", function()
      local c  = conf({ default_tier = "hold" })
      local id = make_hold(c)
      assert.equal(200, post_form("/approvals/" .. id, id, { decision = "approve" }).status)
      assert.is_nil(ngx.shared.vard:get("lock:" .. id))

      reset()
      local other = make_hold(c)
      assert.equal(200, post_form("/approvals/" .. other, other, { decision = "deny" }).status)
      assert.equal("denied", record(other).state)
      assert.is_nil(ngx.shared.vard:get("lock:" .. other))
    end)

    it("is 404 for an unknown id", function()
      assert.equal(404, post("/approvals/deadbeefdeadbeef", { decision = "approve" }).status)
    end)

    it("is 400 without a usable decision", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      assert.equal(400, post_form("/approvals/" .. id, id, {}).status)
      assert.equal(400, post_form("/approvals/" .. id, id, { decision = "maybe" }).status)
      assert.equal("pending", record(id).state)
    end)
  end)

  -------------------------------------------------------------------------
  describe("verdict headers", function()

    local RULES = {
      { tool = "deploy_delete", when = {}, tier = "deny", tags = { "ASI03", "LLM06" },
        reason = "Deleting production is never an agent decision." },
      { tool = "deploy_get", when = {}, tier = "allow", reason = "Reads are free." },
    }
    local TAGGED = conf({ rules = RULES, default_tags = { "ASI00" } })

    it("rides on a deny exit", function()
      local res = post_call(TAGGED, call_body("deploy_delete"))
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("enforce", res.headers["x-vard-mode"])
      assert.equal("ASI03,LLM06", res.headers["x-vard-tags"])
      assert.equal("application/json", res.headers["Content-Type"])
      assert.matches("never an agent decision", res.headers["x-vard-reason"], nil, true)
      assert.equal(tostring(math.floor(tonumber(res.headers["x-vard-score"]))),
                   res.headers["x-vard-score"])
    end)

    it("rides on an allowed call that proxies normally", function()
      local res = post_call(TAGGED, call_body("deploy_get"))
      assert.is_nil(res)                                   -- no short circuit
      assert.equal("allow", set_headers["x-vard-verdict"])
      assert.equal("ASI00", set_headers["x-vard-tags"])
      assert.matches("Reads are free", set_headers["x-vard-reason"], nil, true)
      assert.is_nil(set_headers["Content-Type"])
    end)

    it("rides on every call in observe mode", function()
      local c = conf({ rules = RULES, default_tags = { "ASI00" }, mode = "observe" })
      assert.is_nil(post_call(c, call_body("deploy_delete")))
      assert.equal("deny", set_headers["x-vard-verdict"])
      assert.equal("observe", set_headers["x-vard-mode"])
    end)

    it("rides on a hold", function()
      local res = post_call(conf({ default_tier = "hold", default_tags = { "ASI00" } }),
                            call_body("deploy_delete"))
      assert.equal("hold", res.headers["x-vard-verdict"])
      assert.equal("ASI00", res.headers["x-vard-tags"])
    end)

    it("rides on a METHOD_HEADER_MISMATCH deny", function()
      local res = post_call(TAGGED, call_body("deploy_delete"), { ["mcp-method"] = "tools/list" })
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("METHOD_HEADER_MISMATCH", res.headers["x-vard-reason"])
      assert.equal("ASI00", res.headers["x-vard-tags"])
    end)

    it("is absent on traffic the plugin does not govern", function()
      post_call(TAGGED, { jsonrpc = "2.0", id = 3, method = "tools/list" })
      assert.same({}, set_headers)

      reset()
      req.method, req.path = "GET", "/mcp"
      handler:access(TAGGED)
      assert.same({}, set_headers)
    end)

    it("flattens a folded reason into one header line", function()
      local c = conf({ rules = { { tool = "*", when = {}, tier = "deny",
                                   reason = "line one\nline two   and\tthree" } } })
      local res = post_call(c, call_body("deploy_delete"))
      assert.equal("line one line two and three", res.headers["x-vard-reason"])
    end)
  end)

  -------------------------------------------------------------------------
  describe("tags", function()

    it("reach the approval card", function()
      local id = make_hold(conf({ default_tier = "hold", default_tags = { "ASI03", "LLM06" } }))
      local res = get("/approvals/" .. id)
      assert.matches("Tags", res.body, nil, true)
      assert.matches("ASI03, LLM06", res.body, nil, true)
    end)

    it("read `none` on the card when there are none", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      assert.matches("none", get("/approvals/" .. id).body, nil, true)
    end)

    it("never change a verdict", function()
      local rules = { { tool = "deploy_delete", when = {}, tier = "allow",
                        tags = { "whatever" } } }
      assert.is_nil(post_call(conf({ rules = rules }), call_body("deploy_delete")))
      assert.equal("allow", set_headers["x-vard-verdict"])
    end)
  end)

  -------------------------------------------------------------------------
  describe("metrics", function()
    it("counts decisions in the prometheus text format", function()
      post_call(conf({ default_tier = "hold" }), call_body("deploy_delete"))
      local res = get("/approvals/metrics")
      assert.equal(200, res.status)
      assert.matches('vard_decisions_total{verdict="hold"} 1', res.body, nil, true)
    end)
  end)

  -------------------------------------------------------------------------
  describe("events ring buffer", function()

    local ALLOW = conf({ rules = { { tool = "deploy_get", when = {}, tier = "allow",
                                     tags = { "ASI00" }, reason = "Reads are free." } } })

    it("records one decision event per governed call, in sequence", function()
      post_call(ALLOW, call_body("deploy_get", { identifier = "svc-1" }))
      post_call(ALLOW, call_body("deploy_get", { identifier = "svc-2" }))

      local evs = events()
      assert.equal(2, #evs)
      assert.equal(1, evs[1].seq)
      assert.equal(2, evs[2].seq)
      assert.equal(2, ngx.shared.vard:get("ev:seq"))

      local e = evs[1]
      assert.equal("decision", e.kind)
      assert.equal("deploy_get", e.tool)
      assert.equal("allow", e.tier)
      assert.equal("enforce", e.mode)
      assert.equal("ASI00", e.tags)
      assert.equal("deploy_get", e.rule)
      assert.equal("ops-alice", e.consumer)
      assert.equal("", e.groups)
      assert.is_number(e.score)
      assert.is_number(e.ts)
      assert.matches("Reads are free", e.reason, nil, true)
    end)

    it("records decisions in observe mode too", function()
      post_call(conf({ mode = "observe", default_tier = "deny" }), call_body("deploy_delete"))
      local evs = events()
      assert.equal(1, #evs)
      assert.equal("deny", evs[1].tier)
      assert.equal("observe", evs[1].mode)
    end)

    it("carries the approval id on a hold", function()
      local c  = conf({ default_tier = "hold" })
      local id = make_hold(c)
      local evs = events()
      -- The decision, then the input_required body the plugin wrote for it.
      assert.equal(2, #evs)
      assert.equal("hold", evs[1].tier)
      assert.equal(id, evs[1].approval_id)
      assert.equal("response", evs[2].kind)
      assert.equal(evs[1].seq, evs[2].for_seq)
    end)

    it("caps the ring at 500 records", function()
      for i = 1, 505 do
        post_call(ALLOW, call_body("deploy_get", { identifier = "svc-" .. i }))
      end
      local d = ngx.shared.vard
      assert.equal(505, d:get("ev:seq"))
      assert.is_nil(d:get("ev:1"))
      assert.is_nil(d:get("ev:5"))
      assert.is_not_nil(d:get("ev:6"))
      assert.is_not_nil(d:get("ev:505"))
      assert.equal(500, #events())
    end)

    it("leaves the gateway's mode in the dict for the UI role to read", function()
      post_call(ALLOW, call_body("deploy_get"))
      assert.equal("enforce", ngx.shared.vard:get("mode"))
      post_call(conf({ mode = "observe" }), call_body("deploy_get"))
      assert.equal("observe", ngx.shared.vard:get("mode"))
    end)

    it("never throws when the shared dict is missing", function()
      ngx.shared.vard = nil
      assert.has_no.errors(function()
        post_call(ALLOW, call_body("deploy_get"))
      end)
    end)

    it("records the synthetic verdicts", function()
      post_call(conf({ rules = {} }), call_body("deploy_delete"),
                { ["mcp-method"] = "tools/list" })
      local e = events()[1]
      assert.equal("decision", e.kind)
      assert.equal("deny", e.tier)
      assert.equal("<synthetic:header-mismatch>", e.rule)
      assert.equal("METHOD_HEADER_MISMATCH", e.reason)
      assert.equal("deploy_delete", e.tool)

      -- a JSON-RPC batch
      reset()
      post_call(conf({}), { call_body("deploy_get"), call_body("deploy_get") })
      assert.equal("BATCH_NOT_SUPPORTED", events()[3].reason)
      assert.equal("<synthetic:batch>", events()[3].rule)

      -- and a body the gateway could not read at all
      reset()
      req.method, req.path, req.headers, req.raw = "POST", "/mcp", {}, nil
      handler:access(conf({}))
      assert.equal("UNREADABLE_BODY", events()[5].reason)
      assert.equal("<synthetic:unreadable-body>", events()[5].rule)
    end)

    it("records an approval event when a hold is decided", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      post_form("/approvals/" .. id, id, { decision = "approve", note = "ticket OPS-31" })

      local e = events()[3]
      assert.equal("approval", e.kind)
      assert.equal(id, e.approval_id)
      assert.equal("approved", e.state)
      assert.equal("ops-alice", e.decided_by)
      assert.equal("ticket OPS-31", e.note)
      assert.equal("deploy_delete", e.tool)
    end)

    it("records a denial the same way", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      post_form("/approvals/" .. id .. "/deny", id)
      assert.equal("denied", events()[3].state)
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals/events", function()

    local ALLOW = conf({ default_tier = "allow" })

    local function feed(n)
      for i = 1, n or 1 do
        post_call(ALLOW, call_body("deploy_get", { identifier = "svc-" .. i }))
      end
    end

    it("is 200 with an empty list and seq 0 before anything happens", function()
      local res = get("/approvals/events")
      assert.equal(200, res.status)
      local body = unwire(res.body)
      assert.equal(0, body.seq)
      assert.equal(0, #body.events)
      assert.equal("application/json", res.headers["Content-Type"])
      assert.equal("no-store", res.headers["Cache-Control"])
    end)

    it("returns everything when since is missing", function()
      feed(3)
      local body = unwire(get("/approvals/events").body)
      assert.equal(3, body.seq)
      assert.equal(3, #body.events)
      assert.equal(1, body.events[1].seq)
      assert.equal(3, body.events[3].seq)
    end)

    it("returns only what is newer than since, ascending", function()
      feed(3)
      local body = unwire(get("/approvals/events", nil, { since = "1" }).body)
      assert.equal(3, body.seq)
      assert.equal(2, #body.events)
      assert.equal(2, body.events[1].seq)
      assert.equal(3, body.events[2].seq)
    end)

    it("is empty when the caller is already caught up", function()
      feed(2)
      local body = unwire(get("/approvals/events", nil, { since = "2" }).body)
      assert.equal(2, body.seq)
      assert.equal(0, #body.events)
    end)

    it("honours limit, keeping the newest window", function()
      feed(5)
      local body = unwire(get("/approvals/events", nil, { limit = "2" }).body)
      assert.equal(5, body.seq)
      assert.equal(2, #body.events)
      assert.equal(4, body.events[1].seq)
      assert.equal(5, body.events[2].seq)
    end)

    it("never returns more than 200 whatever limit says", function()
      feed(205)
      local body = unwire(get("/approvals/events", nil, { limit = "5000" }).body)
      assert.equal(205, body.seq)
      assert.equal(200, #body.events)
      assert.equal(205, body.events[200].seq)
    end)

    it("treats a junk since or limit as the default", function()
      feed(2)
      local body = unwire(get("/approvals/events", nil,
                              { since = "abc", limit = "nope" }).body)
      assert.equal(2, #body.events)

      body = unwire(get("/approvals/events", nil, { since = "-9" }).body)
      assert.equal(2, #body.events)

      body = unwire(get("/approvals/events", nil, { since = "99999" }).body)
      assert.equal(0, #body.events)
    end)

    it("is not mistaken for an approval id", function()
      assert.equal(200, get("/approvals/events").status)
      assert.equal(200, get("/approvals/events/").status)
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals/state", function()

    it("reports unknown mode and zeroed counters on a cold node", function()
      local res = get("/approvals/state")
      assert.equal(200, res.status)
      assert.equal("application/json", res.headers["Content-Type"])
      assert.equal("no-store", res.headers["Cache-Control"])

      local body = unwire(res.body)
      assert.equal("unknown", body.mode)
      assert.equal(0, body.seq)
      assert.equal(0, #body.pending)
      for _, k in ipairs({ "allow", "deny", "hold", "observe",
                           "approved", "denied", "timeout" }) do
        assert.equal(0, body.counters[k])
      end
    end)

    it("reports the gateway's mode, the counters and the queue", function()
      local c  = conf({ default_tier = "hold" })
      local id = make_hold(c)
      post_call(conf({ default_tier = "allow" }), call_body("deploy_get"))

      local body = unwire(get("/approvals/state").body)
      assert.equal("enforce", body.mode)
      assert.equal(1, body.counters.hold)
      assert.equal(1, body.counters.allow)
      assert.equal(0, body.counters.approved)
      -- hold decision, the input_required body written for it, then the allow.
      assert.equal(3, body.seq)
      assert.equal(1, #body.pending)
      assert.equal(id, body.pending[1].id)
      assert.equal("deploy_delete", body.pending[1].tool)
    end)

    it("follows the gateway into observe mode", function()
      post_call(conf({ mode = "observe" }), call_body("deploy_get"))
      assert.equal("observe", unwire(get("/approvals/state").body).mode)
    end)

    it("drops a decided hold out of pending and counts it", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      post_form("/approvals/" .. id, id, { decision = "approve" })

      local body = unwire(get("/approvals/state").body)
      assert.equal(0, #body.pending)
      assert.equal(1, body.counters.approved)
    end)
  end)

  -------------------------------------------------------------------------
  describe("JSON decisions", function()

    it("answers an approve with JSON when JSON is asked for", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local res = post_json("/approvals/" .. id .. "/approve")
      assert.equal(200, res.status)
      assert.equal("application/json", res.headers["Content-Type"])

      local body = unwire(res.body)
      assert.equal(id, body.id)
      assert.equal("approved", body.state)
      assert.equal("ops-alice", body.decided_by)
      assert.equal("deploy_delete", body.tool)
    end)

    it("answers a deny, and the form path, the same way", function()
      local c = conf({ default_tier = "hold" })
      assert.equal("denied", unwire(post_json("/approvals/" .. make_hold(c) .. "/deny").body).state)
      assert.equal("approved",
        unwire(post_json("/approvals/" .. make_hold(c), { decision = "approve" }).body).state)
    end)

    it("is 409 in JSON once the call has been decided", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      post_json("/approvals/" .. id .. "/approve")

      local res = post_json("/approvals/" .. id .. "/deny")
      assert.equal(409, res.status)
      local body = unwire(res.body)
      assert.equal("approved", body.state)
      assert.equal("ops-alice", body.decided_by)
      assert.matches("already decided", body.error, nil, true)
    end)

    it("is 404 in JSON for an unknown id", function()
      local res = post_json("/approvals/deadbeefdeadbeef/approve")
      assert.equal(404, res.status)
      local body = unwire(res.body)
      assert.equal("deadbeefdeadbeef", body.id)
      assert.equal("unknown", body.state)
    end)

    it("is 400 in JSON without a usable decision", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local res = post_json("/approvals/" .. id, {})
      assert.equal(400, res.status)
      assert.equal("pending", unwire(res.body).state)
    end)

    it("still answers a browser in HTML", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local res = post_form("/approvals/" .. id .. "/approve", id)
      assert.equal(200, res.status)
      assert.matches("text/html", res.headers["Content-Type"], nil, true)
      assert.matches("Approved", res.body, nil, true)
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals/live", function()

    it("falls back to a signpost when ui.lua is not installed", function()
      -- ui.lua ships with the plugin now, so its absence has to be staged:
      -- drop it from the module cache and take it off the search path for the
      -- length of one request. This is the Plugin Streaming case, where only
      -- handler.lua and schema.lua are guaranteed to travel.
      local cached = package.loaded["kong.plugins.vard.ui"]
      local path   = package.path
      package.loaded["kong.plugins.vard.ui"] = nil
      package.path = "./spec/no-such-tree/?.lua"
      local ok, res = pcall(get, "/approvals/live")
      package.path = path
      package.loaded["kong.plugins.vard.ui"] = cached

      assert.is_true(ok)
      assert.equal(200, res.status)
      assert.matches("text/html", res.headers["Content-Type"], nil, true)
      assert.equal("no-store", res.headers["Cache-Control"])
      assert.matches("live dashboard module is not installed", res.body, nil, true)
      assert.matches("/approvals", res.body, nil, true)
    end)

    it("serves the module's page when it is", function()
      package.loaded["kong.plugins.vard.ui"] = {
        page = function(c) return "<h1>live " .. tostring(c.role) .. "</h1>" end,
      }
      local res = get("/approvals/live")
      package.loaded["kong.plugins.vard.ui"] = nil

      assert.equal(200, res.status)
      assert.equal("<h1>live approval_ui</h1>", res.body)
    end)

    it("falls back rather than 500ing when the module throws", function()
      package.loaded["kong.plugins.vard.ui"] = {
        page = function() error("boom") end,
      }
      local res = get("/approvals/live")
      package.loaded["kong.plugins.vard.ui"] = nil

      assert.equal(200, res.status)
      assert.matches("not installed", res.body, nil, true)
    end)

    it("is not mistaken for an approval id", function()
      make_hold(conf({ default_tier = "hold" }))
      assert.equal(200, get("/approvals/live").status)
      assert.equal(200, get("/approvals/live/").status)
    end)
  end)

  -------------------------------------------------------------------------
  -- The fields the live dashboard reads off an event.
  -------------------------------------------------------------------------
  describe("argument redaction", function()

    local redact      = handler._internal.redact
    local encode_args = handler._internal.encode_args

    it("replaces secret-like values wherever the key sits", function()
      local out = redact({
        identifier = "svc-1",
        password   = "hunter2",
        passwd     = "hunter2",
        api_token  = "t",
        secret     = "s",
        apikey     = "k",
        api_key    = "k",
        authorization = "Bearer x",
        cookie     = "session=1",
      })
      assert.equal("svc-1", out.identifier)
      for _, k in ipairs({ "password", "passwd", "api_token", "secret", "apikey",
                           "api_key", "authorization", "cookie" }) do
        assert.equal("***", out[k])
      end
    end)

    it("matches the key name case-insensitively and as a substring", function()
      local out = redact({ X_APIKEY = "k", authToken = "t",
                           HTTP_COOKIE = "c", PASSWORD = "p" })
      assert.equal("***", out.X_APIKEY)
      assert.equal("***", out.authToken)
      assert.equal("***", out.HTTP_COOKIE)
      assert.equal("***", out.PASSWORD)
    end)

    it("descends into nested objects and arrays", function()
      local out = redact({
        env = { name = "prod", secret = "s" },
        targets = {
          { id = "a", token = "t1" },
          { id = "b", token = "t2" },
        },
      })
      assert.equal("prod", out.env.name)
      assert.equal("***", out.env.secret)
      assert.equal("a", out.targets[1].id)
      assert.equal("***", out.targets[1].token)
      assert.equal("***", out.targets[2].token)
    end)

    it("never mutates the arguments it was handed", function()
      -- The binding digest and the approval record both read the original.
      local args = { token = "t", nested = { password = "p" } }
      local out  = redact(args)
      assert.equal("t", args.token)
      assert.equal("p", args.nested.password)
      assert.equal("***", out.token)
      assert.equal("***", out.nested.password)
      assert.is_false(args.nested == out.nested)
    end)

    it("encodes with sorted keys and redacts on the way out", function()
      local s, cut = encode_args({ zeta = 1, alpha = "a", token = "t" })
      assert.equal('{"alpha":"a","token":"***","zeta":1}', s)
      assert.is_false(cut)
    end)

    it("encodes arrays, booleans and nested objects as JSON", function()
      local s = encode_args({ all = true, ids = { "a", "b" }, env = { n = 2 } })
      assert.equal('{"all":true,"env":{"n":2},"ids":["a","b"]}', s)
    end)

    it("escapes control characters and quotes", function()
      assert.equal('{"a":"x\\ny \\"z\\""}', encode_args({ a = "x\ny \"z\"" }))
    end)

    it("caps at 600 bytes with a trailing marker", function()
      local s, cut = encode_args({ blob = string.rep("x", 900) })
      assert.is_true(cut)
      assert.equal(600, #s)
      assert.equal("...", s:sub(-3))
    end)

    it("returns nil for anything that is not a table", function()
      assert.is_nil(encode_args("nope"))
      assert.is_nil(encode_args(nil))
    end)
  end)

  -------------------------------------------------------------------------
  describe("decision event payload", function()

    local RULES = {
      { tool = "deploy_get", when = {}, tier = "allow", reason = "Reads are free." },
      { tool = "deploy_delete", when = {}, tier = "deny", tags = { "ASI03" },
        reason = "Deleting production is never an agent decision." },
    }

    it("carries the arguments, redacted", function()
      post_call(conf({ rules = RULES }),
                call_body("deploy_get", { identifier = "svc-1", token = "hunter2" }))
      local e = events()[1]
      assert.equal('{"identifier":"svc-1","token":"***"}', e.args)
      assert.is_nil(e.args_truncated)
    end)

    it("marks truncated arguments", function()
      post_call(conf({ rules = RULES }),
                call_body("deploy_get", { blob = string.rep("x", 900) }))
      local e = events()[1]
      assert.is_true(e.args_truncated)
      assert.equal(600, #e.args)
      assert.equal("...", e.args:sub(-3))
    end)

    it("carries the four score components and the environment label", function()
      post_call(conf({ rules = RULES }),
                call_body("deploy_delete", { identifier = "prod-us-east" }))
      local e = events()[1]
      assert.is_table(e.score_components)
      for _, k in ipairs({ "reversibility", "environment", "fanout", "taint" }) do
        assert.is_number(e.score_components[k])
      end
      assert.equal("prod", e.environment_label)
    end)

    it("carries the 1-based index of the matched rule", function()
      post_call(conf({ rules = RULES }), call_body("deploy_delete"))
      assert.equal(2, events()[1].rule_index)

      reset()
      post_call(conf({ rules = RULES }), call_body("deploy_get"))
      assert.equal(1, events()[3].rule_index)
    end)

    it("carries rule_index 0 when the default tier decided", function()
      post_call(conf({ rules = RULES }), call_body("deploy_unknown"))
      local e = events()[1]
      assert.equal("<default>", e.rule)
      assert.equal(0, e.rule_index)
    end)

    it("carries rule_index 0 on the synthetic verdicts", function()
      post_call(conf({ rules = RULES }), call_body("deploy_delete"),
                { ["mcp-method"] = "tools/list" })
      assert.equal(0, events()[1].rule_index)

      reset()
      post_call(conf({ rules = RULES }), { call_body("deploy_get"),
                                          call_body("deploy_get") })
      assert.equal(0, events()[3].rule_index)

      reset()
      req.method, req.path, req.headers, req.raw = "POST", "/mcp", {}, nil
      handler:access(conf({ rules = RULES }))
      assert.equal(0, events()[5].rule_index)
    end)
  end)

  -------------------------------------------------------------------------
  -- The response half of the exchange.
  -------------------------------------------------------------------------
  describe("response events", function()

    local DENY = conf({
      rules = { { tool = "deploy_delete", when = {}, tier = "deny", tags = { "ASI03" },
                  reason = "Deleting production is never an agent decision." } },
    })
    local ALLOW = conf({
      rules = { { tool = "deploy_get", when = {}, tier = "allow",
                  reason = "Reads are free." } },
    })

    describe("written by the plugin itself", function()

      it("follows a deny immediately, bound to the decision it answers", function()
        post_call(DENY, call_body("deploy_delete", { identifier = "prod-us-east" }))

        local evs = events()
        assert.equal(2, #evs)
        assert.equal("decision", evs[1].kind)

        local r = evs[2]
        assert.equal("response", r.kind)
        assert.equal(evs[1].seq, r.for_seq)
        assert.equal("vard", r.source)
        assert.equal(200, r.status)
        assert.equal(0, r.latency_ms)
        assert.is_number(r.ts)
        assert.matches('"isError":true', r.body, nil, true)
        assert.matches("Refused by Kong", r.body, nil, true)
        assert.is_nil(r.body_truncated)
      end)

      it("carries the x-vard headers the refusal went out with, and only those", function()
        post_call(DENY, call_body("deploy_delete", { identifier = "prod-us-east" }))

        local r = events()[2]
        assert.is_table(r.headers)
        assert.equal("deny", r.headers["x-vard-verdict"])
        assert.matches("^%d+$", r.headers["x-vard-score"])
        assert.equal("enforce", r.headers["x-vard-mode"])
        assert.equal("Deleting production is never an agent decision.",
                     r.headers["x-vard-reason"])
        assert.equal("ASI03", r.headers["x-vard-tags"])
        assert.equal("off", r.headers["x-vard-manifest"])
        -- The event records the verdict headers, not the response headers. The
        -- content type is on the wire and stays off the ledger.
        assert.is_nil(r.headers["Content-Type"])
        assert.is_nil(r.headers["content-type"])
        -- and the header table is the response event's alone
        assert.is_nil(events()[1].headers)
      end)

      it("records what the client was actually sent, not a summary of it", function()
        post_call(DENY, call_body("deploy_delete"))
        -- The wire body and the recorded body are the same object, seen twice.
        assert.matches('"jsonrpc":"2.0"', events()[2].body, nil, true)
        assert.is_true(sent.body.result.isError)
      end)

      it("truncates a long body at 2048 bytes and marks it", function()
        local c = conf({ rules = { { tool = "deploy_delete", when = {}, tier = "deny",
                                     reason = string.rep("x", 3000) } } })
        post_call(c, call_body("deploy_delete"))

        local r = events()[2]
        assert.is_true(r.body_truncated)
        assert.equal(2048, #r.body)
        assert.equal("...", r.body:sub(-3))
      end)

      it("follows an mrtr hold refusal", function()
        post_call(conf({ default_tier = "hold" }), call_body("deploy_delete"))
        local r = events()[2]
        assert.equal("response", r.kind)
        assert.equal("vard", r.source)
        assert.matches("input_required", r.body, nil, true)
      end)

      it("follows a hold the approval store could not accept", function()
        -- A dict with no room for the approval record: the gate fails closed and
        -- the refusal it writes is still recorded against its decision.
        local d = ngx.shared.vard
        local real_set = d.set
        d.set = function(self, k, v, ttl)
          if k:sub(1, 5) == "appr:" then return nil, "no memory" end
          return real_set(self, k, v, ttl)
        end
        post_call(conf({ default_tier = "hold" }), call_body("deploy_delete"))
        d.set = real_set

        local evs = events()
        assert.equal(2, #evs)
        assert.equal("hold", evs[1].tier)
        assert.equal("response", evs[2].kind)
        assert.equal(evs[1].seq, evs[2].for_seq)
        assert.matches("approval store is unavailable", evs[2].body, nil, true)
      end)

      it("follows every synthetic deny", function()
        post_call(conf({}), call_body("deploy_delete"), { ["mcp-method"] = "tools/list" })
        assert.equal("METHOD_HEADER_MISMATCH", events()[1].reason)
        assert.equal("response", events()[2].kind)
        assert.matches("METHOD_HEADER_MISMATCH", events()[2].body, nil, true)

        reset()
        post_call(conf({}), { call_body("deploy_get"), call_body("deploy_get") })
        assert.equal("BATCH_NOT_SUPPORTED", events()[3].reason)
        assert.equal("response", events()[4].kind)
        assert.equal(events()[3].seq, events()[4].for_seq)

        reset()
        req.method, req.path, req.headers, req.raw = "POST", "/mcp", {}, nil
        handler:access(conf({}))
        assert.equal("UNREADABLE_BODY", events()[5].reason)
        assert.equal("response", events()[6].kind)
        assert.equal(events()[5].seq, events()[6].for_seq)
      end)

      it("writes nothing extra in observe mode, where nothing is short-circuited", function()
        post_call(conf({ mode = "observe", default_tier = "deny" }),
                  call_body("deploy_delete"))
        local evs = events()
        assert.equal(1, #evs)
        assert.equal("decision", evs[1].kind)
      end)
    end)

    describe("captured from the upstream", function()

      it("emits one event in the log phase, with the upstream status and a latency", function()
        post_call(ALLOW, call_body("deploy_get", { identifier = "svc-1" }))
        assert.is_true(kong.ctx.plugin.governed)

        -- A fixed clock, so the assertion is on the arithmetic rather than on
        -- how long busted took to get here.
        local real_now = ngx.now
        kong.ctx.plugin.t0 = 1000.25
        ngx.now = function() return 1000.5 end      -- 250 ms upstream
        upstream(ALLOW, { '{"ok":' , 'true}' }, 201)
        ngx.now = real_now

        local evs = events()
        assert.equal(2, #evs)
        local r = evs[2]
        assert.equal("response", r.kind)
        assert.equal("upstream", r.source)
        assert.equal(evs[1].seq, r.for_seq)
        assert.equal(201, r.status)
        assert.equal(250, r.latency_ms)
        assert.equal('{"ok":true}', r.body)
        assert.is_nil(r.body_truncated)
      end)

      it("carries the x-vard headers the access phase put on the answer", function()
        post_call(ALLOW, call_body("deploy_get", { identifier = "svc-1" }))
        upstream(ALLOW, { '{"ok":true}' }, 200)

        local r = events()[2]
        assert.is_table(r.headers)
        assert.equal("allow", r.headers["x-vard-verdict"])
        assert.equal("enforce", r.headers["x-vard-mode"])
        assert.matches("^%d+$", r.headers["x-vard-score"])
        assert.equal("off", r.headers["x-vard-manifest"])
      end)

      it("emits once even when the log phase runs again", function()
        post_call(ALLOW, call_body("deploy_get"))
        upstream(ALLOW, { "hello" })
        handler:log(ALLOW)
        handler:log(ALLOW)
        assert.equal(2, #events())
      end)

      it("captures an observe-mode call that was let through", function()
        local c = conf({ mode = "observe", default_tier = "deny" })
        post_call(c, call_body("deploy_delete"))
        upstream(c, { "upstream said yes" })

        local evs = events()
        assert.equal(2, #evs)
        assert.equal("deny", evs[1].tier)
        assert.equal("upstream", evs[2].source)
        assert.equal("upstream said yes", evs[2].body)
      end)

      it("stops accumulating at 2048 bytes and never touches the chunks", function()
        post_call(ALLOW, call_body("deploy_get"))
        local chunks = { string.rep("a", 1000), string.rep("b", 1000),
                         string.rep("c", 1000), string.rep("d", 1000) }
        req.status = 200
        for i, chunk in ipairs(chunks) do
          ngx.arg = { chunk, i == #chunks }
          handler:body_filter(ALLOW)
          -- the plugin is a reader here: the bytes on their way to the client
          -- are the bytes the upstream sent
          assert.equal(chunk, ngx.arg[1])
        end
        ngx.arg = nil

        local buf, len, over = buffered()
        assert.equal(2048, len)
        assert.equal(2048, #buf)
        assert.is_true(over)
        assert.equal(string.rep("a", 1000) .. string.rep("b", 1000) .. string.rep("c", 48), buf)

        handler:log(ALLOW)
        local r = events()[2]
        assert.is_true(r.body_truncated)
        assert.equal(2048, #r.body)
        assert.equal("...", r.body:sub(-3))
      end)

      it("redacts secrets when the body parses as JSON", function()
        post_call(ALLOW, call_body("deploy_get"))
        -- wire() is this file's stand-in for JSON on the wire: the plugin decodes
        -- it, redacts the decoded table and re-encodes it.
        upstream(ALLOW, { wire({ result = { id = "svc-1", token = "hunter2",
                                            nested = { password = "p" } } }) })

        local r = events()[2]
        assert.equal("upstream", r.source)
        assert.equal('{"result":{"id":"svc-1","nested":{"password":"***"},"token":"***"}}',
                     r.body)
      end)

      it("keeps a body that is not JSON as the raw prefix", function()
        post_call(ALLOW, call_body("deploy_get"))
        upstream(ALLOW, { "event: message\ndata: not json\n\n" })
        assert.equal("event: message\ndata: not json\n\n", events()[2].body)
      end)

      it("emits nothing for a request the gate did not govern", function()
        post_call(ALLOW, { jsonrpc = "2.0", id = 7, method = "tools/list" })
        upstream(ALLOW, { '{"tools":[]}' })
        assert.equal(0, #events())
      end)

      it("emits nothing for a call the plugin answered itself", function()
        post_call(DENY, call_body("deploy_delete"))
        upstream(DENY, { "this never came from an upstream" })
        local evs = events()
        assert.equal(2, #evs)
        assert.equal("vard", evs[2].source)
      end)

      it("does nothing at all in the approval_ui role", function()
        local ui = conf({ role = "approval_ui" })
        kong.ctx = { plugin = { governed = true, decision_seq = 1, t0 = ngx.now() } }
        upstream(ui, { "not mine" })
        assert.equal(0, #events())
      end)

      it("never throws when the shared dict is missing", function()
        post_call(ALLOW, call_body("deploy_get"))
        ngx.shared.vard = nil
        assert.has_no.errors(function() upstream(ALLOW, { "body" }) end)
      end)
    end)

    describe("the request envelope on a decision", function()

      it("carries the JSON-RPC envelope without the arguments", function()
        post_call(ALLOW, call_body("deploy_get", { identifier = "svc-1" }, nil, 42))
        local e = events()[1]
        assert.is_table(e.request)
        assert.equal("2.0", e.request.jsonrpc)
        assert.equal(42, e.request.id)
        assert.equal("tools/call", e.request.method)
        assert.equal("deploy_get", e.request.params.name)
        assert.is_nil(e.request.params.arguments)
        -- the arguments live in `args`, redacted and capped, and only there
        assert.equal('{"identifier":"svc-1"}', e.args)
      end)

      it("carries a null id rather than dropping the key", function()
        local body = call_body("deploy_get")
        body.id = nil
        post_call(ALLOW, body)
        assert.equal(mock_cjson.null, events()[1].request.id)
      end)

      it("carries it on a synthetic deny too", function()
        post_call(conf({}), call_body("deploy_delete"), { ["mcp-method"] = "tools/list" })
        local e = events()[1]
        assert.equal("METHOD_HEADER_MISMATCH", e.reason)
        assert.equal("tools/call", e.request.method)
        assert.equal("deploy_delete", e.request.params.name)
      end)
    end)
  end)

  -------------------------------------------------------------------------
  describe("policy snapshot", function()

    local RULES = {
      { tool = "deploy_delete",
        when = { { path = "arguments.environment", op = "eq", value = "prod" } },
        tier = "deny", tags = { "ASI03", "LLM06" },
        reason = "Deleting production is never an agent decision." },
      { tool = "deploy_*", when = {}, tier = "allow", reason = "Everything else." },
    }
    local POLICY = conf({ rules = RULES })

    local function snapshot()
      return unwire(ngx.shared.vard:get("policy"))
    end

    it("is written on the first decision a worker makes", function()
      assert.is_nil(ngx.shared.vard:get("policy"))
      post_call(POLICY, call_body("deploy_delete", { environment = "prod" }))

      local snap = snapshot()
      assert.equal(2, #snap.rules)
      assert.equal("allow", snap.default_tier)
      assert.equal("hold", snap.on_missing_path)
      assert.equal("enforce", snap.mode)

      local r = snap.rules[1]
      assert.equal(1, r.i)
      assert.equal("deploy_delete", r.tool)
      assert.equal("deny", r.tier)
      assert.equal("ASI03,LLM06", r.tags)
      assert.matches("never an agent decision", r.reason, nil, true)
      assert.equal(1, #r.when)
      assert.equal("arguments.environment", r.when[1].path)
      assert.equal("eq", r.when[1].op)
      assert.equal("prod", r.when[1].value)
      assert.equal(2, snap.rules[2].i)
      assert.equal(0, #snap.rules[2].when)
    end)

    it("is not rewritten on every decision", function()
      post_call(POLICY, call_body("deploy_get"))
      -- A sentinel in place of the snapshot: still there means no rewrite.
      ngx.shared.vard:set("policy", "sentinel")
      post_call(POLICY, call_body("deploy_get"))
      post_call(POLICY, call_body("deploy_get"))
      assert.equal("sentinel", ngx.shared.vard:get("policy"))
    end)

    it("is rewritten when it has fallen out of the dict", function()
      post_call(POLICY, call_body("deploy_get"))
      ngx.shared.vard:delete("policy")
      post_call(POLICY, call_body("deploy_get"))
      assert.equal(2, #snapshot().rules)
    end)

    it("never throws when the shared dict is missing", function()
      ngx.shared.vard = nil
      assert.has_no.errors(function()
        post_call(POLICY, call_body("deploy_get"))
      end)
    end)

    it("reaches /approvals/state as policy and policy_meta", function()
      post_call(POLICY, call_body("deploy_delete", { environment = "prod" }))

      local body = unwire(get("/approvals/state").body)
      assert.equal(2, #body.policy)
      assert.equal("deploy_delete", body.policy[1].tool)
      assert.equal("deny", body.policy[1].tier)
      assert.equal("allow", body.policy_meta.default_tier)
      assert.equal("hold", body.policy_meta.on_missing_path)
    end)

    it("is an empty array with null meta before the gateway has decided", function()
      local body = unwire(get("/approvals/state").body)
      assert.equal(0, #body.policy)
      assert.equal(mock_cjson.null, body.policy_meta.default_tier)
      assert.equal(mock_cjson.null, body.policy_meta.on_missing_path)
    end)
  end)

  -------------------------------------------------------------------------
  describe("hold timing", function()

    it("stamps expires_at on the pending record", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local rec = unwire(ngx.shared.vard:get("appr:" .. id))
      assert.is_number(rec.created)
      assert.equal((rec.created + 300) * 1000, rec.expires_at)
    end)

    it("honours hold.max_wait_seconds", function()
      local c = conf({ default_tier = "hold" })
      c.hold.max_wait_seconds = 45
      local id  = make_hold(c)
      local rec = unwire(ngx.shared.vard:get("appr:" .. id))
      assert.equal((rec.created + 45) * 1000, rec.expires_at)
    end)

    it("reports expires_at in /approvals/state", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local rec = unwire(ngx.shared.vard:get("appr:" .. id))

      local body = unwire(get("/approvals/state").body)
      assert.equal(1, #body.pending)
      assert.equal(rec.expires_at, body.pending[1].expires_at)
    end)

    it("carries expires_at on the hold decision event", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local rec = unwire(ngx.shared.vard:get("appr:" .. id))

      local e = events()[1]
      assert.equal("hold", e.tier)
      assert.equal(id, e.approval_id)
      assert.equal(rec.expires_at, e.expires_at)
    end)

    it("carries waited_ms on the approval event", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      post_form("/approvals/" .. id, id, { decision = "approve" })

      local e = events()[3]
      assert.equal("approval", e.kind)
      assert.is_number(e.waited_ms)
      assert.is_true(e.waited_ms >= 0)
    end)

    it("carries waited_ms on a denial too", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      post_form("/approvals/" .. id .. "/deny", id)
      local e = events()[3]
      assert.equal("denied", e.state)
      assert.is_number(e.waited_ms)
    end)
  end)

  -------------------------------------------------------------------------
  -- A hold that runs out of time has been decided, by the clock. The record has
  -- to say so, or the queue keeps offering a card whose call is already gone and
  -- a late approve or deny counts the same call a second time.
  -------------------------------------------------------------------------
  describe("hold expiry", function()

    local function record(id)
      return unwire(ngx.shared.vard:get("appr:" .. id))
    end

    local function store(id, rec)
      ngx.shared.vard:set("appr:" .. id, wire(rec))
    end

    it("leaves a timed-out record out of the pending list", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local rec = record(id)
      rec.state = "timeout"
      store(id, rec)

      assert.equal(0, #unwire(get("/approvals/state").body).pending)
    end)

    it("drops a record past its expires_at even while it still says pending", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local rec = record(id)
      rec.expires_at = (rec.created - 1) * 1000
      store(id, rec)

      assert.equal(0, #unwire(get("/approvals/state").body).pending)
      -- The record itself is untouched; only the queue read healed.
      assert.equal("pending", record(id).state)
    end)

    it("keeps a hold whose expires_at is still ahead", function()
      make_hold(conf({ default_tier = "hold" }))
      assert.equal(1, #unwire(get("/approvals/state").body).pending)
    end)

    it("answers a decision on a timed-out hold with 409", function()
      local id  = make_hold(conf({ default_tier = "hold" }))
      local rec = record(id)
      rec.state = "timeout"
      store(id, rec)

      local res = post_json("/approvals/" .. id .. "/deny")
      assert.equal(409, res.status)
      local body = unwire(res.body)
      assert.equal("timeout", body.state)
      assert.matches("already decided", body.error, nil, true)
      -- The whole point: a timeout must not also be counted as a denial.
      assert.equal(0, unwire(get("/approvals/state").body).counters.denied)
    end)

    it("marks the record timeout when the block transport's wait runs out", function()
      local c = conf({ default_tier = "hold" })
      c.hold.transport = "block"
      local res = post_call(c, call_body("deploy_delete", { identifier = "prod-1" }))
      local idx = unwire(ngx.shared.vard:get("idx"))
      local id  = idx[#idx]

      assert.equal("timeout", record(id).state)
      assert.is_number(record(id).decided_at)
      assert.equal(1, unwire(get("/approvals/state").body).counters.timeout)
      assert.equal(0, #unwire(get("/approvals/state").body).pending)
      -- The answer the agent gets is unchanged.
      assert.matches("timed out after 300s", res.body.result.content[1].text, nil, true)

      -- And a late reviewer cannot turn it into a denial as well.
      assert.equal(409, post_json("/approvals/" .. id .. "/deny").status)
      assert.equal(0, unwire(get("/approvals/state").body).counters.denied)
    end)
  end)

  -------------------------------------------------------------------------
  -- role = llm_observer : the AI Gateway lane
  --
  -- The model calls traverse ai-proxy on /llm/*, not the MCP route, so before
  -- this role the dashboard never saw them at all. The observer governs
  -- nothing: it copies what ai-proxy already counted into the same events ring
  -- the dashboard polls, and it must not be able to move a verdict counter, the
  -- gateway's mode, or a single byte of a response.
  -------------------------------------------------------------------------
  describe("role llm_observer", function()

    local function counter(k)
      return ngx.shared.vard:get("m:" .. k)
    end

    it("emits one llm event with the ai-proxy usage and meta", function()
      llm_call(ai_proxy())

      local evs = events()
      assert.equal(1, #evs)
      local e = evs[1]
      assert.equal("llm", e.kind)
      assert.equal("anthropic", e.provider)
      -- response_model wins over request_model: an alias resolves to a dated
      -- snapshot at the provider, and that is the one worth showing.
      assert.equal("claude-sonnet-5-20260514", e.model)
      assert.equal("llm-claude-route", e.route)
      assert.equal(200, e.status)
      assert.equal(412, e.prompt_tokens)
      assert.equal(37, e.completion_tokens)
      assert.equal(449, e.total_tokens)
      assert.equal(0.0021, e.cost)
      assert.equal("demo-agent", e.consumer)
      assert.is_number(e.latency_ms)
      assert.is_true(e.latency_ms >= 0)
      assert.is_number(e.seq)
      assert.is_number(e.ts)
    end)

    it("falls back to request_model when there is no response model", function()
      llm_call(ai_proxy({ meta = {
        provider_name = "openai", request_model = "gpt-5.4-mini" } }))
      assert.equal("gpt-5.4-mini", events()[1].model)
      assert.equal("openai", events()[1].provider)
    end)

    it("reports the upstream status, not a fixed 200", function()
      llm_call(ai_proxy(), { status = 429 })
      assert.equal(429, events()[1].status)
    end)

    it("reads the ai block under the plugin-name namespace too", function()
      req.method, req.path, req.headers, req.raw = "POST", "/llm/claude", {}, nil
      req.route = { name = "llm-claude-route" }
      kong.ctx  = { plugin = {} }
      serialized = { ai = { ["ai-proxy"] = ai_proxy() } }
      handler:access(LLM_CONF)
      handler:log(LLM_CONF)
      assert.equal(412, events()[1].prompt_tokens)
    end)

    it("counts the call and adds the tokens to the three llm counters", function()
      llm_call(ai_proxy())
      assert.equal(1, counter("llm_calls"))
      assert.equal(412, counter("llm_prompt_tokens"))
      assert.equal(37, counter("llm_completion_tokens"))
    end)

    it("accumulates across calls, by amount and not by one", function()
      llm_call(ai_proxy())
      llm_call(ai_proxy({ usage = { prompt_tokens = 100, completion_tokens = 8,
                                    total_tokens = 108 } }),
               { route = "llm-gemini-route" })

      assert.equal(2, counter("llm_calls"))
      assert.equal(512, counter("llm_prompt_tokens"))
      assert.equal(45, counter("llm_completion_tokens"))

      local evs = events()
      assert.equal(2, #evs)
      assert.equal("llm-gemini-route", evs[2].route)
      assert.equal(100, evs[2].prompt_tokens)
    end)

    it("nulls the tokens and leaves their counters alone when usage is missing", function()
      -- log_statistics off, or a provider that reported nothing. The call still
      -- happened, so llm_calls still counts it; the token dials must not move,
      -- because a missing count is not a count of zero.
      llm_call(ai_proxy({ usage = false }))

      local e = events()[1]
      assert.equal("llm", e.kind)
      assert.equal("anthropic", e.provider)
      assert.equal(mock_cjson.null, e.prompt_tokens)
      assert.equal(mock_cjson.null, e.completion_tokens)
      assert.equal(mock_cjson.null, e.total_tokens)
      assert.equal(mock_cjson.null, e.cost)

      assert.equal(1, counter("llm_calls"))
      assert.is_nil(counter("llm_prompt_tokens"))
      assert.is_nil(counter("llm_completion_tokens"))
    end)

    it("still emits an event when there is no ai block at all", function()
      llm_call(nil)
      local e = events()[1]
      assert.equal("llm", e.kind)
      assert.equal(mock_cjson.null, e.provider)
      assert.equal(mock_cjson.null, e.model)
      assert.equal(mock_cjson.null, e.prompt_tokens)
      assert.equal(1, counter("llm_calls"))
    end)

    it("nulls the cost when no price list is configured", function()
      llm_call(ai_proxy({ usage = { prompt_tokens = 10, completion_tokens = 2,
                                    total_tokens = 12 } }))
      assert.equal(mock_cjson.null, events()[1].cost)
      assert.equal(10, events()[1].prompt_tokens)
    end)

    it("survives a route the router cannot name", function()
      llm_call(ai_proxy(), { no_route = true })
      assert.equal(mock_cjson.null, events()[1].route)
      assert.equal(1, counter("llm_calls"))
    end)

    it("reads no request body in the access phase", function()
      -- A chat completion carries the whole conversation. get_raw_body() would
      -- buffer it for nothing, so the double refuses to be asked.
      local called = false
      local real = kong.request.get_raw_body
      kong.request.get_raw_body = function() called = true; return real() end
      llm_call(ai_proxy())
      kong.request.get_raw_body = real
      assert.is_false(called)
    end)

    it("buffers the answer, in the governed call's buffer and under its cap", function()
      req.method, req.path, req.headers, req.raw = "POST", "/llm/claude", {}, nil
      kong.ctx = { plugin = {} }
      handler:access(LLM_CONF)
      ngx.arg = { string.rep("x", 3000), true }
      handler:body_filter(LLM_CONF)
      ngx.arg = nil
      -- One accumulator shared with the gateway role, so a streamed answer
      -- cannot grow past BODY_MAX here either.
      assert.equal(2048, kong.ctx.plugin.buf_len)
      assert.is_true(kong.ctx.plugin.buf_over)
    end)

    it("logs once even if the log phase runs twice", function()
      req.method, req.path, req.headers, req.raw = "POST", "/llm/claude", {}, nil
      req.route = { name = "llm-claude-route" }
      kong.ctx  = { plugin = {} }
      serialized = { ai = { proxy = ai_proxy() } }
      handler:access(LLM_CONF)
      handler:log(LLM_CONF)
      handler:log(LLM_CONF)
      assert.equal(1, #events())
      assert.equal(1, counter("llm_calls"))
    end)

    it("touches no verdict counter and never publishes a mode", function()
      llm_call(ai_proxy())

      for _, k in ipairs({ "allow", "deny", "hold", "observe" }) do
        assert.is_nil(counter(k))
      end
      -- MODE_KEY untouched: the /llm routes must not be able to tell the
      -- dashboard what mode the gateway role on /mcp is running in.
      assert.equal("unknown", unwire(get("/approvals/state").body).mode)
    end)

    -----------------------------------------------------------------------
    -- The Kong AI Gateway 2.0 fallback
    --
    -- On the Konnect profiles the /llm routes carry no ai-proxy: they proxy to
    -- the AI Gateway 2.0 data plane, which holds the providers and their keys.
    -- Nothing publishes an ai block, so the observer reads the numbers out of
    -- the OpenAI-format answer and the names out of X-Kong-LLM-Model.
    -----------------------------------------------------------------------
    describe("AI Gateway 2.0 fallback", function()

      it("reads usage from the answer and the names from the model header", function()
        llm_call(nil, { chunks = { chat_body() },
                        llm_header = "anthropic/claude-sonnet-5" })

        local e = events()[1]
        assert.equal("llm", e.kind)
        assert.equal("anthropic", e.provider)
        assert.equal("claude-sonnet-5", e.model)
        assert.equal(16, e.prompt_tokens)
        assert.equal(4, e.completion_tokens)
        assert.equal(20, e.total_tokens)
        -- No price list on the AI Gateway, so no cost, and a dash on the dial.
        assert.equal(mock_cjson.null, e.cost)
        assert.equal(200, e.status)
        assert.equal("llm-claude-route", e.route)

        assert.equal(1, counter("llm_calls"))
        assert.equal(16, counter("llm_prompt_tokens"))
        assert.equal(4, counter("llm_completion_tokens"))
      end)

      it("splits the header on the first slash only", function()
        llm_call(nil, { chunks = { chat_body({ model = "gpt-5.4-mini" }) },
                        llm_header = "openai/gpt-5.4-mini/2026-01" })
        assert.equal("openai", events()[1].provider)
        assert.equal("gpt-5.4-mini/2026-01", events()[1].model)
      end)

      it("takes a header with no slash as a bare model name", function()
        llm_call(nil, { chunks = { chat_body() }, llm_header = "claude-sonnet-5" })
        assert.equal(mock_cjson.null, events()[1].provider)
        assert.equal("claude-sonnet-5", events()[1].model)
      end)

      it("falls back to the answer's model field when the header is absent", function()
        llm_call(nil, { chunks = { chat_body({ model = "gemini-3.5-flash" }) } })

        local e = events()[1]
        assert.equal(mock_cjson.null, e.provider)
        assert.equal("gemini-3.5-flash", e.model)
        assert.equal(16, e.prompt_tokens)
      end)

      it("nulls provider and model when neither the header nor the body names one", function()
        llm_call(nil, { chunks = { chat_body({ model = false }) } })
        assert.equal(mock_cjson.null, events()[1].provider)
        assert.equal(mock_cjson.null, events()[1].model)
        assert.equal(16, events()[1].prompt_tokens)
      end)

      it("nulls the tokens when the answer carries no usage at all", function()
        llm_call(nil, { chunks = { chat_body({ usage = false }) },
                        llm_header = "openai/gpt-5.4-mini" })

        local e = events()[1]
        assert.equal("openai", e.provider)
        assert.equal("gpt-5.4-mini", e.model)
        assert.equal(mock_cjson.null, e.prompt_tokens)
        assert.equal(mock_cjson.null, e.completion_tokens)
        assert.equal(mock_cjson.null, e.total_tokens)
        -- The call still happened; the token dials did not move.
        assert.equal(1, counter("llm_calls"))
        assert.is_nil(counter("llm_prompt_tokens"))
      end)

      it("reports the header's names when the body is cut off at the cap", function()
        llm_call(nil, { chunks = { string.rep("x", 3000) },
                        llm_header = "anthropic/claude-sonnet-5" })

        local e = events()[1]
        assert.equal("anthropic", e.provider)
        assert.equal("claude-sonnet-5", e.model)
        -- Half a JSON object is not a token count.
        assert.equal(mock_cjson.null, e.prompt_tokens)
        assert.equal(1, counter("llm_calls"))
      end)

      it("reports an upstream error with no body and no header", function()
        llm_call(nil, { status = 502 })
        local e = events()[1]
        assert.equal(502, e.status)
        assert.equal(mock_cjson.null, e.provider)
        assert.equal(mock_cjson.null, e.prompt_tokens)
        assert.equal(1, counter("llm_calls"))
      end)

      it("prefers the ai-proxy record when both sources are present", function()
        -- The offline profiles still run ai-proxy. If a future image ever set
        -- the header too, the plugin's own telemetry still wins.
        llm_call(ai_proxy(), { chunks = { chat_body() },
                               llm_header = "openai/gpt-5.4-mini" })
        local e = events()[1]
        assert.equal("anthropic", e.provider)
        assert.equal("claude-sonnet-5-20260514", e.model)
        assert.equal(412, e.prompt_tokens)
      end)
    end)

    it("leaves the gateway role's own events and counters alone", function()
      local c = conf({ default_tier = "allow" })
      post_call(c, call_body("deploy_get"))
      upstream(c, { "{\"ok\":true}" })
      llm_call(ai_proxy())

      local evs = events()
      assert.equal(3, #evs)
      assert.equal("decision", evs[1].kind)
      assert.equal("response", evs[2].kind)
      assert.equal("llm", evs[3].kind)
      assert.equal(1, counter("allow"))
      assert.equal(1, counter("llm_calls"))
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals/state llm block", function()

    it("is zeroed on a cold node", function()
      local body = unwire(get("/approvals/state").body)
      assert.same({ calls = 0, prompt_tokens = 0, completion_tokens = 0 }, body.llm)
    end)

    it("reports what the observer metered", function()
      llm_call(ai_proxy())
      llm_call(ai_proxy({ usage = { prompt_tokens = 100, completion_tokens = 8,
                                    total_tokens = 108 } }))

      local body = unwire(get("/approvals/state").body)
      assert.same({ calls = 2, prompt_tokens = 512, completion_tokens = 45 }, body.llm)
      -- and it stays out of the verdict ledger the demo is counted on
      assert.equal(0, body.counters.allow)
      assert.equal(0, body.counters.deny)
    end)
  end)
  -------------------------------------------------------------------------
  -- CSRF on the approval surface
  --
  -- Approving is a state change made by a browser that already holds a
  -- basic-auth credential for this route, so a POST has to prove it was not
  -- forged from another origin. Two proofs are accepted and one is required.
  -------------------------------------------------------------------------
  describe("CSRF", function()

    local HELD = conf({ default_tier = "hold" })

    local function record(id)
      return unwire(ngx.shared.vard:get("appr:" .. id))
    end

    it("mints a token with the hold and renders it into the form", function()
      local id  = make_hold(HELD)
      local tok = record(id).csrf
      assert.is_string(tok)
      assert.is_true(#tok >= 16)

      local page = get("/approvals/" .. id).body
      assert.matches('<input type=hidden name=token value="' .. tok .. '"', page, nil, true)
    end)

    it("refuses a form POST that carries no token", function()
      local id  = make_hold(HELD)
      local res = post("/approvals/" .. id, { decision = "approve" })
      assert.equal(403, res.status)
      assert.matches("text/plain", res.headers["Content-Type"], nil, true)
      assert.matches("token", res.body, nil, true)
      assert.equal("pending", record(id).state)
    end)

    it("refuses a form POST whose token belongs to another approval", function()
      local mine   = make_hold(HELD)
      local theirs = make_hold(HELD)
      local res = post("/approvals/" .. mine,
                       { decision = "approve", token = record(theirs).csrf })
      assert.equal(403, res.status)
      assert.equal("pending", record(mine).state)
    end)

    it("refuses the /approve and /deny paths without a token too", function()
      local id = make_hold(HELD)
      assert.equal(403, post("/approvals/" .. id .. "/approve").status)
      assert.equal(403, post("/approvals/" .. id .. "/deny").status)
      assert.equal("pending", record(id).state)
    end)

    it("accepts the form POST that carries the right token", function()
      local id  = make_hold(HELD)
      local res = post("/approvals/" .. id, { decision = "approve", token = record(id).csrf })
      assert.equal(200, res.status)
      assert.equal("approved", record(id).state)
    end)

    it("accepts a JSON caller that sends X-Vard-Request instead", function()
      local id  = make_hold(HELD)
      local res = post("/approvals/" .. id .. "/approve", {},
                       { accept = "application/json", ["x-vard-request"] = "1" })
      assert.equal(200, res.status)
      assert.equal("approved", record(id).state)
    end)

    it("refuses a JSON caller that omits the header", function()
      local id  = make_hold(HELD)
      local res = post("/approvals/" .. id .. "/approve", {},
                       { accept = "application/json" })
      assert.equal(403, res.status)
      assert.equal("pending", record(id).state)
    end)

    it("refuses the header without the JSON Accept, which a form could send", function()
      local id  = make_hold(HELD)
      local res = post("/approvals/" .. id .. "/approve", {}, { ["x-vard-request"] = "1" })
      assert.equal(403, res.status)
      assert.equal("pending", record(id).state)
    end)

    it("checks the token before it looks at the decision", function()
      -- A forged post must not be able to learn whether it named a verdict this
      -- gateway understands, so 403 comes before the 400.
      local id = make_hold(HELD)
      assert.equal(403, post("/approvals/" .. id, { decision = "maybe" }).status)
    end)

    it("never leaks the token into the queue, the JSON list or the dashboard state", function()
      local id = make_hold(HELD)
      assert.is_string(record(id).csrf)

      local list = unwire(get("/approvals", { accept = "application/json" }).body)
      assert.equal(id, list[1].id)
      assert.is_nil(list[1].csrf)

      local state = unwire(get("/approvals/state").body)
      assert.is_nil(state.pending[1].csrf)
    end)

    it("never mutates on a GET, whatever the query string says", function()
      local id = make_hold(HELD)
      local res = get("/approvals/" .. id, {}, { decision = "approve" })
      assert.equal(200, res.status)
      assert.equal("pending", record(id).state)
    end)

    it("cannot decide a hold minted before the token existed, except as JSON", function()
      -- The safe direction to fail in: an old record has no token to match, so
      -- the form path is closed and only the API path is left.
      local id  = make_hold(HELD)
      local rec = record(id)
      rec.csrf  = nil
      ngx.shared.vard:set("appr:" .. id, wire(rec))

      assert.equal(403, post("/approvals/" .. id, { decision = "approve" }).status)
      assert.equal(200, post("/approvals/" .. id .. "/approve", {},
                             { accept = "application/json",
                               ["x-vard-request"] = "1" }).status)
    end)
  end)

  -------------------------------------------------------------------------
  -- Signing: the algorithm, the fallback and the comparison
  -------------------------------------------------------------------------
  describe("MRTR signing", function()

    local internal = handler._internal
    local signing  = internal.signing

    -- A stand-in for resty.openssl.hmac: same three-call shape, and a digest
    -- that is obviously not the SHA-1 double's, so the two paths tell apart.
    local function fake_openssl()
      return {
        new = function(secret, algo)
          local buf = {}
          return {
            update = function(_, s) buf[#buf + 1] = s; return true end,
            final  = function() return "sha256:" .. algo .. ":" .. secret ..
                                        ":" .. table.concat(buf) end,
          }
        end,
      }
    end

    local warnings
    before_each(function()
      warnings = {}
      kong.log.warn = function(...)
        local parts = {}
        for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
        warnings[#warnings + 1] = table.concat(parts)
      end
      signing.warned = false
    end)

    after_each(function()
      kong.log.warn   = nil       -- back to the no-op sink
      signing.openssl = nil
      signing.warned  = false
    end)

    describe("constant_time_equal", function()
      local eq = internal.constant_time_equal

      it("is true only for identical strings", function()
        assert.is_true(eq("abcdef", "abcdef"))
        assert.is_true(eq("", ""))
        assert.is_false(eq("abcdef", "abcdeg"))
        assert.is_false(eq("gbcdef", "abcdef"))   -- differs at the first byte
      end)

      it("is false for different lengths, without reading past the shorter one", function()
        assert.is_false(eq("abc", "abcd"))
        assert.is_false(eq("abcd", "abc"))
      end)

      it("is false rather than throwing for anything that is not a string", function()
        assert.is_false(eq(nil, "abc"))
        assert.is_false(eq("abc", nil))
        assert.is_false(eq(42, 42))
      end)
    end)

    it("signs with SHA-256 when resty.openssl.hmac is available", function()
      signing.openssl = fake_openssl()
      local digest, algo = internal.hmac_digest("k", "payload")
      assert.equal("sha256", algo)
      assert.matches("sha256:sha256:k:payload", digest, nil, true)
      assert.equal(0, #warnings)
    end)

    it("falls back to SHA-1 and says so once per worker", function()
      signing.openssl = nil
      local digest, algo = internal.hmac_digest("k", "payload")
      assert.equal("sha1", algo)
      assert.equal(ngx.hmac_sha1("k", "payload"), digest)
      assert.equal(1, #warnings)
      assert.matches("HMAC-SHA1", warnings[1], nil, true)

      internal.hmac_digest("k", "payload2")
      internal.hmac_digest("k", "payload3")
      assert.equal(1, #warnings)   -- still once
    end)

    it("falls back when the module is present but throws", function()
      signing.openssl = { new = function() error("no such digest") end }
      local _, algo = internal.hmac_digest("k", "payload")
      assert.equal("sha1", algo)
      assert.equal(1, #warnings)
    end)

    it("round-trips a requestState under either algorithm", function()
      local function mint_and_retry(mod)
        reset()
        ngx.shared.vard = new_dict()
        signing.openssl = mod
        signing.warned  = false

        local c    = conf({ default_tier = "hold" })
        local args = { identifier = "prod-1" }
        post_call(c, call_body("deploy_delete", args))
        local state = sent.body.result.requestState
        assert.is_string(state)

        local idx = unwire(ngx.shared.vard:get("idx"))
        local id  = idx[#idx]
        local rec = unwire(ngx.shared.vard:get("appr:" .. id))
        rec.state = "approved"
        ngx.shared.vard:set("appr:" .. id, wire(rec))

        local body = call_body("deploy_delete", args)
        body.params.requestState = state
        -- Released: the plugin returns without answering, and Kong proxies on.
        assert.is_nil(post_call(c, body))
        return state
      end

      local with_sha256 = mint_and_retry(fake_openssl())
      local with_sha1   = mint_and_retry(nil)
      assert.are_not.equal(with_sha256, with_sha1)
    end)

    it("rejects a requestState whose signature was tampered with", function()
      local c  = conf({ default_tier = "hold" })
      local id = make_hold(c)
      local state = sent.body.result.requestState

      -- Approve it, so only the signature check can refuse the retry.
      local rec = unwire(ngx.shared.vard:get("appr:" .. id))
      rec.state = "approved"
      ngx.shared.vard:set("appr:" .. id, wire(rec))

      local body = call_body("deploy_delete", { identifier = "prod-1" })
      body.params.requestState = state
      assert.is_nil(post_call(c, body))          -- the untouched token releases it

      reset()
      body.params.requestState = state:sub(1, #state - 1) .. "X"
      local res = post_call(c, body)
      assert.equal(200, res.status)
      assert.matches("not valid for this call", res.body.result.content[1].text, nil, true)
    end)
  end)

  -------------------------------------------------------------------------
  -- meta.session_id and meta.proto: client-supplied, and under `meta`
  -------------------------------------------------------------------------
  describe("meta fields", function()

    local internal = handler._internal

    it("carries the two MCP headers on meta, not on principal", function()
      req.headers = { ["mcp-session-id"] = "sess-9", ["mcp-protocol-version"] = "2025-06-18" }
      local m = internal.request_meta({ _meta = { trace = "t-1" } })
      assert.equal("sess-9", m.session_id)
      assert.equal("2025-06-18", m.proto)
      assert.equal("t-1", m.trace)         -- and the client's own _meta survives
    end)

    it("lets the headers win over a same-named _meta key", function()
      req.headers = { ["mcp-session-id"] = "from-header" }
      local m = internal.request_meta({ _meta = { session_id = "from-body" } })
      assert.equal("from-header", m.session_id)
    end)

    it("is an empty table when there is no _meta and no headers", function()
      req.headers = {}
      assert.same({}, internal.request_meta(nil))
    end)

    it("matches a rule written against meta.session_id", function()
      local c = conf({ rules = {
        { tool = "*", tier = "deny", reason = "Quarantined session.",
          when = { { path = "meta.session_id", op = "eq", value = "sess-bad" } } },
      } })
      local res = post_call(c, call_body("deploy_get"),
                            { ["mcp-session-id"] = "sess-bad" })
      assert.equal("deny", res.headers["x-vard-verdict"])
    end)

    it("matches a rule written against meta.proto", function()
      local c = conf({ rules = {
        { tool = "*", tier = "deny", reason = "Old protocol.",
          when = { { path = "meta.proto", op = "eq", value = "2024-11-05" } } },
      } })
      assert.equal("deny", post_call(c, call_body("deploy_get"),
                          { ["mcp-protocol-version"] = "2024-11-05" })
                          .headers["x-vard-verdict"])
    end)

    it("no longer resolves principal.session_id", function()
      -- on_missing_path=skip, so an absent path is a rule that does not match
      -- rather than SCHEMA_DRIFT: what is being tested is that the path is gone.
      local c = conf({ default_tier = "allow", on_missing_path = "skip", rules = {
        { tool = "*", tier = "deny", reason = "Would have matched before principal.session_id was removed.",
          when = { { path = "principal.session_id", op = "exists" } } },
      } })
      post_call(c, call_body("deploy_get"), { ["mcp-session-id"] = "sess-9" })
      assert.equal("allow", set_headers["x-vard-verdict"])
    end)

    it("puts session and proto on the decision's log object", function()
      local captured
      kong.log.set_serialize_value = function(key, value)
        if key == "vard" then captured = value end
      end
      finally(function() kong.log.set_serialize_value = nil end)

      post_call(conf({ default_tier = "allow" }), call_body("deploy_get"),
                { ["mcp-session-id"] = "sess-9", ["mcp-protocol-version"] = "2026-07-28" })
      assert.equal("sess-9", captured.session)
      assert.equal("2026-07-28", captured.proto)
    end)
  end)

  -------------------------------------------------------------------------
  -- SSE framing and the relay warning
  -------------------------------------------------------------------------
  describe("sse transport", function()

    local frame = handler._internal.sse_frame

    it("frames a one-line body as one data field", function()
      assert.equal("event: message\ndata: {\"ok\":true}\n\n", frame('{"ok":true}'))
    end)

    it("gives every line of a multi-line body its own data field", function()
      assert.equal("event: message\ndata: one\ndata: two\ndata: three\n\n",
                   frame("one\ntwo\nthree"))
    end)

    it("does not add an empty data field for a trailing newline", function()
      assert.equal("event: message\ndata: one\ndata: two\n\n", frame("one\ntwo\n"))
    end)

    it("normalises CRLF, which would otherwise ride into the field", function()
      assert.equal("event: message\ndata: one\ndata: two\n\n", frame("one\r\ntwo"))
    end)

    it("frames an empty body as one empty data field", function()
      assert.equal("event: message\ndata: \n\n", frame(""))
    end)

    it("keeps a blank line inside the body as its own empty data field", function()
      assert.equal("event: message\ndata: one\ndata: \ndata: two\n\n",
                   frame("one\n\ntwo"))
    end)

    describe("relay headers", function()
      local warn = handler._internal.warn_missing_relay_headers
      local warnings

      before_each(function()
        warnings = {}
        kong.log.warn = function(...) warnings[#warnings + 1] = select(1, ...) end
      end)
      after_each(function() kong.log.warn = nil end)

      it("warns when hold.upstream_headers is empty", function()
        assert.is_true(warn(conf({ hold = { upstream_headers = {} } })))
        assert.equal(1, #warnings)
      end)

      it("warns when hold is absent altogether", function()
        assert.is_true(warn({ role = "gateway" }))
        assert.equal(1, #warnings)
      end)

      it("stays quiet once the seam is filled", function()
        assert.is_false(warn(conf({ hold = {
          upstream_headers = { Authorization = "Bearer x" },
        } })))
        assert.equal(0, #warnings)
      end)
    end)
  end)

  -------------------------------------------------------------------------
  -- The two metric families
  -------------------------------------------------------------------------
  describe("metric families", function()

    it("counts verdicts and human decisions under separate names", function()
      local c  = conf({ default_tier = "hold" })
      local id = make_hold(c)
      post_form("/approvals/" .. id, id, { decision = "approve" })

      local body = get("/approvals/metrics").body
      assert.matches('vard_decisions_total{verdict="hold"} 1', body, nil, true)
      assert.matches('vard_decisions_total{verdict="allow"} 0', body, nil, true)
      assert.matches('vard_decisions_total{verdict="deny"} 0', body, nil, true)
      assert.matches('vard_approvals_total{decision="approved"} 1', body, nil, true)
      assert.matches('vard_approvals_total{decision="denied"} 0', body, nil, true)
      assert.matches('vard_approvals_total{decision="timeout"} 0', body, nil, true)
    end)

    it("has one HELP and one TYPE line per family", function()
      local body = get("/approvals/metrics").body
      assert.matches("# TYPE vard_decisions_total counter", body, nil, true)
      assert.matches("# TYPE vard_approvals_total counter", body, nil, true)
    end)

    it("no longer emits the mixed counter", function()
      local body = get("/approvals/metrics").body
      assert.is_nil(body:find("outcome=", 1, true))
      -- and the dashboard-only keys stay out of both families
      assert.is_nil(body:find("observe", 1, true))
      assert.is_nil(body:find("unreadable_body", 1, true))
    end)
  end)

  -------------------------------------------------------------------------
  -- Sentinels: one string per case, everywhere
  -------------------------------------------------------------------------
  describe("rule sentinels", function()

    it("names the default tier the same way on the event and the card", function()
      local id = make_hold(conf({ default_tier = "hold" }))
      assert.equal("<default>", events()[1].rule)
      -- html_escape() runs over the card, so the same string arrives escaped
      assert.matches("&lt;default&gt;", get("/approvals/" .. id).body, nil, true)
    end)

    it("names an unevaluable rule <rule-invalid>", function()
      local c = conf({ rules = { { tool = "*", tier = "deny", when = {
        { path = "arguments.x", op = "matches" },   -- no operand: unevaluable
      } } } })
      post_call(c, call_body("deploy_get"))
      assert.equal("<rule-invalid>", events()[1].rule)
    end)

    it("names a path the call does not carry <schema-drift>", function()
      local c = conf({ on_missing_path = "hold", default_tier = "allow", rules = {
        { tool = "*", tier = "deny",
          when = { { path = "arguments.gone", op = "eq", value = "x" } } },
      } })
      post_call(c, call_body("deploy_get"))
      assert.equal("<schema-drift>", events()[1].rule)
    end)
  end)

  -------------------------------------------------------------------------
  -- The three steps of the access phase, driven on their own
  -------------------------------------------------------------------------
  describe("access phase steps", function()

    local internal = handler._internal

    it("guard_request hands back the call plus its context", function()
      req.method, req.path = "POST", "/mcp"
      req.headers = { ["mcp-session-id"] = "sess-1" }
      req.raw = wire(call_body("deploy_delete", { identifier = "prod-1" }))
      local rpc, ctx = internal.guard_request(conf({}))

      assert.equal("tools/call", rpc.method)
      assert.equal("deploy_delete", ctx.tool)
      assert.same({ identifier = "prod-1" }, ctx.arguments)
      assert.equal("ops-alice", ctx.who.consumer)
      assert.equal("sess-1", ctx.meta.session_id)
      assert.is_string(ctx.binding)
      assert.equal(req.raw, ctx.raw)
    end)

    it("guard_request returns no call for traffic the plugin does not govern", function()
      req.method, req.path, req.headers = "POST", "/mcp", {}
      req.raw = wire({ jsonrpc = "2.0", id = 1, method = "tools/list" })
      local rpc, res = internal.guard_request(conf({}))
      assert.is_nil(rpc)
      assert.is_nil(res)
    end)

    it("guard_request answers the request itself when it fails closed", function()
      req.method, req.path, req.headers, req.raw = "POST", "/mcp", {}, nil
      local rpc, res = internal.guard_request(conf({}))
      assert.is_nil(rpc)
      assert.equal(200, res.status)
      assert.matches("could not inspect this request body",
                     res.body.result.content[1].text, nil, true)
    end)

    it("evaluate returns the verdict, the log fields and the event", function()
      req.method, req.path, req.headers = "POST", "/mcp", {}
      req.raw = wire(call_body("deploy_delete", { environment = "prod" }))
      local c = conf({ rules = {
        { tool = "deploy_delete", tier = "deny", reason = "Never.", tags = { "ASI03" } },
      } })
      local rpc, ctx = internal.guard_request(c)
      local decision = internal.evaluate(c, rpc, ctx)

      assert.equal("deny", decision.tier)
      assert.equal("Never.", decision.reason)
      assert.equal("ASI03", decision.tags)
      assert.equal("deploy_delete", decision.rule)
      assert.equal("deny", decision.fields.tier)
      assert.equal("decision", decision.event.kind)
      assert.is_number(decision.seq)
      assert.is_false(decision.deferred)
    end)

    it("evaluate defers the event of an enforce-mode hold", function()
      req.method, req.path, req.headers = "POST", "/mcp", {}
      req.raw = wire(call_body("deploy_delete"))
      local c = conf({ default_tier = "hold" })
      local rpc, ctx = internal.guard_request(c)
      local decision = internal.evaluate(c, rpc, ctx)

      assert.equal("hold", decision.tier)
      assert.is_true(decision.deferred)
      assert.is_nil(decision.seq)
      assert.equal(0, #events())     -- nothing written until dispatch has an id
    end)

    it("dispatch acts on the decision and sets the verdict headers", function()
      req.method, req.path, req.headers = "POST", "/mcp", {}
      req.raw = wire(call_body("deploy_delete"))
      local c = conf({ rules = {
        { tool = "deploy_delete", tier = "deny", reason = "Never." },
      } })
      local rpc, ctx = internal.guard_request(c)
      local res = internal.dispatch(c, internal.evaluate(c, rpc, ctx), ctx)

      assert.equal(200, res.status)
      assert.equal("deny", res.headers["x-vard-verdict"])
      assert.equal("deny", set_headers["x-vard-verdict"])
      assert.equal(1, tonumber(ngx.shared.vard:get("m:deny")))
    end)

    it("the three steps together are what Vard:access does", function()
      local c = conf({ rules = {
        { tool = "deploy_delete", tier = "deny", reason = "Never." },
      } })
      local direct = post_call(c, call_body("deploy_delete"))

      reset()
      ngx.shared.vard = new_dict()
      req.method, req.path, req.headers = "POST", "/mcp", {}
      req.raw = wire(call_body("deploy_delete"))
      local rpc, ctx = internal.guard_request(c)
      local stepwise = internal.dispatch(c, internal.evaluate(c, rpc, ctx), ctx)

      assert.equal(direct.status, stepwise.status)
      assert.same(direct.headers, stepwise.headers)
    end)
  end)

  -------------------------------------------------------------------------
  -- schema.lua carries the two ceilings the handler reads, and a default that
  -- drifts from the one hard-coded in dispatch is a silent config change.
  describe("schema", function()

    -- The only thing schema.lua needs from Kong is typedefs.protocols_http, so
    -- a stub is enough to read the field table on plain Lua.
    package.preload["kong.db.schema.typedefs"] =
      package.preload["kong.db.schema.typedefs"]
      or function() return { protocols_http = { type = "set" } } end
    package.loaded["kong.plugins.vard.schema"] = nil
    local schema = require "kong.plugins.vard.schema"

    -- Kong's field lists are arrays of single-key tables, in declaration order.
    local function field(record, name)
      for _, entry in ipairs(record.fields or {}) do
        local k, v = next(entry)
        if k == name then return v end
      end
    end

    local hold = field(field(schema, "config"), "hold")

    it("bounds the pending approval queue", function()
      local f = field(hold, "max_pending")
      assert.is_table(f)
      assert.equal("integer", f.type)
      assert.equal(50, f.default)
      assert.same({ 1, 200 }, f.between)
    end)

    it("bounds what a held call's arguments may cost the shared dict", function()
      local f = field(hold, "max_stored_argument_bytes")
      assert.is_table(f)
      assert.equal("integer", f.type)
      assert.equal(4096, f.default)
      assert.same({ 512, 65536 }, f.between)
    end)

    it("agrees with the defaults the handler falls back to", function()
      -- conf.hold is optional, so dispatch repeats both defaults inline.
      local c = conf({ default_tier = "hold", hold = { transport = "mrtr",
                                                       hmac_secret = "spec-secret" } })
      for i = 1, field(hold, "max_pending").default do
        post_call(c, call_body("deploy_delete", { identifier = "svc-" .. i }))
      end
      local res = post_call(c, call_body("deploy_delete", { identifier = "over" }))
      assert.equal("HOLD_CAPACITY", res.headers["x-vard-reason"])

      local stored = handler._internal.stored_arguments
      local _, cut = stored({ blob = string.rep("z",
                              field(hold, "max_stored_argument_bytes").default) })
      assert.is_true(cut)
    end)
  end)
end)
