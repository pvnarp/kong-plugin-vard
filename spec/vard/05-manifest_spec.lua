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
-- spec/vard/05-manifest_spec.lua
--
-- The MCP notary: pin the tool manifest an operator approved, verify it on
-- every tools/list, and refuse a tools/call to a tool that is no longer the one
-- that was pinned. Four things are tested here, in the order they run:
--
--   * canonical_json  the byte string a digest is taken over. Key order is the
--                     whole point: a server that reorders its inputSchema has
--                     not changed the tool and must not read as drift
--   * hash_tool       the digest itself, over name, description and inputSchema
--   * the log phase   the parser that turns a tools/list body into shm keys,
--                     for JSON, for SSE, and for a body it could not read
--   * the access phase every (enabled, mode, shm state, on_unpinned) crossing,
--                     as a verdict and as the x-vard-manifest header
--
-- This file borrows the doubles it can and stands up its own where it cannot.
-- The handler and the cjson under it are whatever 03-handler_spec.lua already
-- loaded, so there is exactly one handler in the process; the PDK and the shared
-- dict are this file's own and are swapped in and out around every test, so
-- nothing here can be seen by the file that installed the ones it replaces.

-- --------------------------------------------------------------------------
-- ngx double. 01 and 03 may already have installed most of this; extend what is
-- there rather than replacing it, which is what makes this file order-agnostic.
-- --------------------------------------------------------------------------
_G.ngx = _G.ngx or {}
local ngx = _G.ngx

ngx.re     = ngx.re or { find = function(subject, re)
                           local ok, at = pcall(string.find, subject, re)
                           return (ok and at) and 1 or nil
                         end }
ngx.time   = ngx.time or function() return os.time() end
ngx.now    = ngx.now or function() return os.time() end
ngx.sleep  = ngx.sleep or function() end
ngx.worker = ngx.worker or { pid = function() return 4242 end }
ngx.shared = ngx.shared or {}
ngx.md5    = ngx.md5 or function(s) return ("%032x"):format(#tostring(s)) end
ngx.hmac_sha1     = ngx.hmac_sha1 or function(k, m) return "hmac(" .. k .. "|" .. m .. ")" end
ngx.encode_base64 = ngx.encode_base64 or function(s) return (tostring(s):gsub("%W", "")) end

local cjson   = require "cjson.safe"
local handler = require "kong.plugins.vard.handler"
local I       = handler._internal

local canonical_json = I.canonical_json
local hash_tool      = I.hash_tool

-- Round-trip through whatever JSON engine is under the handler. Under 03's
-- double that is an opaque token; under a real cjson it is a string of JSON.
-- Every assertion below goes through decode, so both are the same thing here.
local function wire(t) return cjson.encode(t) end
local function unwire(s) return cjson.decode(s) end


-- --------------------------------------------------------------------------
-- The digest primitive.
--
-- `make test` runs busted inside the Kong image with a LUA_PATH that carries
-- the luarocks tree and nothing else, so resty.sha256 is not reachable from
-- here even though it is at runtime, where the plugin loads inside OpenResty.
-- manifest_engine is the seam the handler leaves open for exactly this, the way
-- `signing.openssl` and `engine.cjson` are: a deterministic stand-in goes in
-- when the real module is absent.
--
-- Which is the honest split anyway. What is vard's to get right is the material
-- the digest is taken over and the wiring around it: that a reordered schema
-- hashes the same, that a changed description does not, that annotations are
-- excluded, that the output is 64 hex characters. SHA-256 itself is not vard's
-- code and is not tested here. Under a pongo run the real module is present and
-- these same assertions run against it.
-- --------------------------------------------------------------------------
local SHA_DOUBLE = {}
SHA_DOUBLE.__index = SHA_DOUBLE

-- Eight rolling hashes, four bytes each. Multipliers stay under 2^17 so every
-- product is exact in a double, which is what keeps this deterministic.
local function digest32(s)
  local h   = { 5381, 7919, 104729, 15485863, 2166136261, 40503, 65521, 97 }
  local mul = { 33, 31, 37, 41, 43, 131, 8191, 65537 }
  for i = 1, #s do
    local b = s:byte(i)
    for k = 1, 8 do h[k] = (h[k] * mul[k] + b + i) % 4294967296 end
  end
  local out = {}
  for k = 1, 8 do
    local v = h[k]
    out[k] = string.char(math.floor(v / 16777216) % 256, math.floor(v / 65536) % 256,
                         math.floor(v / 256) % 256, v % 256)
  end
  return table.concat(out)
end

function SHA_DOUBLE:new() return setmetatable({ parts = {} }, SHA_DOUBLE) end
function SHA_DOUBLE:update(s) self.parts[#self.parts + 1] = s return true end
function SHA_DOUBLE:final() return digest32(table.concat(self.parts)) end

local REAL_SHA = I.manifest_engine.sha256


-- --------------------------------------------------------------------------
-- The pin field, as kong.db.schema will actually validate it.
--
-- `match` in a Kong schema is a Lua pattern and not a regex, so `{64}` is four
-- literal characters and a rule written that way rejects every real digest at
-- the control plane. That is a bug no assertion about the plugin's own code can
-- catch, so this pulls the field definition out of schema.lua and hands it to
-- the real validator.
--
-- schema.lua requires kong.db.schema.typedefs, which lives in the image's Kong
-- tree rather than in this repo, so whether it resolves from a bare busted run
-- is a property of LUA_PATH, not of the plugin. Built on first use rather than
-- at load: nothing this file pulls in may run before the specs that loaded
-- before it have finished. Returns the schema, or nil plus why not, and the
-- tests report the second case as pending rather than passing vacuously.
local pin_schema, pin_schema_why, pin_schema_tried

local function field_of(record, name)
  for _, f in ipairs((record or {}).fields or {}) do
    local k, v = next(f)
    if k == name then return v end
  end
end

local function pin_field_schema()
  if pin_schema_tried then return pin_schema, pin_schema_why end
  pin_schema_tried = true
  local ok, err = pcall(function()
    local Schema = require "kong.db.schema"
    local def    = require "kong.plugins.vard.schema"
    local pins   = field_of(field_of(field_of(def, "config"), "manifest"), "pins")
    local pin    = assert(pins and pins.elements, "manifest.pins has no element record")
    pin_schema = assert(Schema.new({
      name   = "vard_manifest_pin",
      fields = { { tool = field_of(pin, "tool") }, { sha256 = field_of(pin, "sha256") } },
    }))
  end)
  if not ok then
    pin_schema, pin_schema_why = nil, tostring(err)
  end
  return pin_schema, pin_schema_why
end


-- --------------------------------------------------------------------------
-- lua_shared_dict double. The four operations the plugin uses, with
-- ngx.shared.DICT:add semantics on add, which is what with_lock is built on.
-- --------------------------------------------------------------------------
local function new_dict()
  local store = {}
  local d = { _store = store }
  function d:get(k) return store[k] end
  function d:set(k, v) store[k] = v return true end
  function d:add(k, v)
    if store[k] ~= nil then return false, "exists" end
    store[k] = v
    return true
  end
  function d:delete(k) store[k] = nil return true end
  function d:incr(k, by, init)
    local n = (store[k] or init or 0) + by
    store[k] = n
    return n
  end
  return d
end


-- --------------------------------------------------------------------------
-- kong PDK double, installed for the duration of one test and taken away again.
-- --------------------------------------------------------------------------
local req, sent, set_headers, res_headers

local function reset()
  req = {
    path = "/mcp", method = "POST", headers = {}, body = {}, query = {},
    raw = nil, consumer = { username = "demo-agent" }, credential = nil,
    status = 200, route = nil,
  }
  sent, set_headers, res_headers = nil, {}, {}
end

local noop = setmetatable({}, { __index = function() return function() end end })

local KONG = {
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
    set_header = function(name, value) set_headers[name] = value end,
    get_status = function() return req.status end,
    get_header = function(n) return res_headers[tostring(n):lower()] end,
  },
  client = {
    get_consumer        = function() return req.consumer end,
    get_credential      = function() return req.credential end,
    get_consumer_groups = function() return {} end,
    get_forwarded_ip    = function() return "10.0.0.9" end,
  },
  log    = noop,
  router = { get_service = function() return nil end,
             get_route   = function() return req.route end },
  ctx    = { plugin = {} },
}


-- --------------------------------------------------------------------------
-- fixtures
-- --------------------------------------------------------------------------

-- The plugin instance the /mcp route runs. `manifest` is passed in per test,
-- because whether it is there at all is half of what this file is about.
local function conf(manifest, overrides)
  local c = {
    role         = "gateway",
    mode         = "enforce",
    default_tier = "allow",
    rules        = {},
    on_missing_path = "hold",
    shm_name     = "vard",
    hold = { transport = "mrtr", max_wait_seconds = 300, hmac_secret = "spec-secret",
             approval_base_url = "http://localhost:8000/approvals" },
    score      = {},
    log_fields = true,
    manifest   = manifest,
  }
  for k, v in pairs(overrides or {}) do c[k] = v end
  return c
end

-- Two 64-hex digests that are not each other. Used wherever a test writes a
-- manifest key by hand rather than going through the log phase.
local SHA_A = string.rep("a1", 32)
local SHA_B = string.rep("b2", 32)

local function tool(over)
  local t = {
    name        = "deploy_execute",
    description = "Run a deployment pipeline.",
    inputSchema = {
      type = "object",
      properties = {
        identifier  = { type = "string", description = "pipeline id" },
        environment = { type = "string" },
      },
      required = { "identifier" },
    },
  }
  for k, v in pairs(over or {}) do
    if v == false then t[k] = nil else t[k] = v end
  end
  return t
end

local function list_body(tools, id)
  return { jsonrpc = "2.0", id = id or 7, result = { tools = tools } }
end

local function post(c, body, headers)
  req.method, req.path = "POST", "/mcp"
  req.headers = headers or {}
  req.raw     = wire(body)
  kong.ctx    = { plugin = {} }
  return handler:access(c)
end

-- One tools/call, by name and arguments.
local function call(c, name, args)
  return post(c, { jsonrpc = "2.0", id = 1, method = "tools/call",
                   params = { name = name, arguments = args or {} } })
end

-- One tools/list all the way through: the access phase marks it, body_filter
-- accumulates the chunks the upstream sent, and the log phase verifies them.
local function list(c, chunks, id)
  post(c, { jsonrpc = "2.0", id = id or 7, method = "tools/list" })
  for i, chunk in ipairs(chunks or {}) do
    ngx.arg = { chunk, i == #chunks }
    handler:body_filter(c)
  end
  ngx.arg = nil
  return handler:log(c)
end

local function dict() return ngx.shared.vard end
local function key(name) return dict():get("manifest:tool:" .. name) end
local function seen()   return unwire(dict():get("manifest:seen")) end
local function counter(k) return tonumber(dict():get("m:" .. k)) end

local function events()
  local d = dict()
  local out = {}
  for n = 1, tonumber(d:get("ev:seq")) or 0 do
    local raw = d:get("ev:" .. n)
    if raw then out[#out + 1] = unwire(raw) end
  end
  return out
end

local function decisions()
  local out = {}
  for _, e in ipairs(events()) do
    if e.kind == "decision" then out[#out + 1] = e end
  end
  return out
end

-- A GET against the approval surface, which is a second plugin instance with
-- no manifest config of its own: everything it reports comes out of the dict.
local function get(path, query, headers)
  req.method, req.path = "GET", path
  req.query, req.headers = query or {}, headers or {}
  return handler:access({ role = "approval_ui", shm_name = "vard",
                          default_tier = "hold", on_missing_path = "hold",
                          rules = {}, hold = { transport = "block" } })
end


describe("vard manifest", function()

  local prev_kong, prev_dict

  before_each(function()
    prev_kong, prev_dict = _G.kong, ngx.shared.vard
    _G.kong = KONG
    ngx.shared.vard = new_dict()
    if type(REAL_SHA) ~= "table" then I.manifest_engine.sha256 = SHA_DOUBLE end
    reset()
    KONG.ctx = { plugin = {} }
  end)

  after_each(function()
    _G.kong = prev_kong
    ngx.shared.vard = prev_dict
    I.manifest_engine.sha256 = REAL_SHA
  end)

  -------------------------------------------------------------------------
  -- The byte string every digest is taken over. Everything else in this file
  -- rests on this function being total and order-independent.
  describe("canonical_json", function()

    it("sorts object keys, so two orderings are one string", function()
      local a = canonical_json({ b = 1, a = 2, c = 3 })
      local b = canonical_json({ c = 3, a = 2, b = 1 })
      assert.equal(a, b)
      assert.equal("{\"a\":2,\"b\":1,\"c\":3}", a)
    end)

    it("sorts bytewise, not by locale or by length", function()
      assert.equal("{\"A\":1,\"Z\":1,\"a\":1,\"aa\":1,\"b\":1}",
                   canonical_json({ b = 1, a = 1, aa = 1, Z = 1, A = 1 }))
    end)

    it("sorts every level of a nested object", function()
      local doc = { outer = { z = { q = 1, a = 2 }, a = 1 }, first = true }
      assert.equal("{\"first\":true,\"outer\":{\"a\":1,\"z\":{\"a\":2,\"q\":1}}}",
                   canonical_json(doc))
    end)

    it("keeps array order, because an array's order is its meaning", function()
      assert.equal("[1,2,3]", canonical_json({ 1, 2, 3 }))
      assert.equal("[3,2,1]", canonical_json({ 3, 2, 1 }))
      assert.equal("[\"a\",\"b\"]", canonical_json({ "a", "b" }))
    end)

    it("nests arrays and objects in each other", function()
      assert.equal("{\"required\":[\"b\",\"a\"]}",
                   canonical_json({ required = { "b", "a" } }))
      assert.equal("[{\"a\":1},{\"b\":2}]",
                   canonical_json({ { a = 1 }, { b = 2 } }))
    end)

    it("treats an empty table as an object, because inputSchema is one", function()
      assert.equal("{}", canonical_json({}))
    end)

    it("reads a table with both array and hash parts as an object", function()
      -- next(t, #t) is not nil here, so this is not the 1..n array it looks like.
      assert.equal("{\"1\":\"x\",\"extra\":true}",
                   canonical_json({ "x", extra = true }))
    end)

    it("writes an integer without a decimal point", function()
      assert.equal("0", canonical_json(0))
      assert.equal("1", canonical_json(1))
      assert.equal("-42", canonical_json(-42))
      assert.equal("1", canonical_json(1.0))
    end)

    it("writes a fraction with enough digits to survive a round trip", function()
      assert.equal(0.1, tonumber(canonical_json(0.1)))
      assert.equal(-2.5, tonumber(canonical_json(-2.5)))
      assert.is_truthy(canonical_json(0.1):find(".", 1, true))
    end)

    it("answers null for what JSON cannot express", function()
      assert.equal("null", canonical_json(nil))
      assert.equal("null", canonical_json(0 / 0))
      assert.equal("null", canonical_json(math.huge))
      assert.equal("null", canonical_json(-math.huge))
    end)

    it("writes booleans as bare words", function()
      assert.equal("true", canonical_json(true))
      assert.equal("false", canonical_json(false))
      assert.equal("{\"a\":false}", canonical_json({ a = false }))
    end)

    it("passes unicode through as the bytes it arrived as", function()
      -- The whole point: an MCP server that describes a tool in Japanese hashes
      -- to the same string on every node, with no re-encoding step to disagree
      -- about. U+65E5 U+672C, then an em dash and an emoji.
      local jp = "\230\151\165\230\156\172"
      assert.equal("\"" .. jp .. "\"", canonical_json(jp))
      assert.equal("{\"" .. jp .. "\":\"" .. jp .. "\"}", canonical_json({ [jp] = jp }))
      local mixed = "caf\195\169 \240\159\148\145"
      assert.equal("\"" .. mixed .. "\"", canonical_json(mixed))
    end)

    it("escapes the two characters JSON reserves inside a string", function()
      assert.equal("\"a\\\"b\"", canonical_json("a\"b"))
      assert.equal("\"a\\\\b\"", canonical_json("a\\b"))
    end)

    it("escapes control characters rather than emitting them raw", function()
      assert.equal("\"a\\nb\"", canonical_json("a\nb"))
      assert.equal("\"a\\tb\"", canonical_json("a\tb"))
      assert.equal("\"\\u0001\"", canonical_json("\1"))
    end)

    it("is stable across repeated calls on the same value", function()
      local doc = tool().inputSchema
      assert.equal(canonical_json(doc), canonical_json(doc))
    end)
  end)

  -------------------------------------------------------------------------
  describe("hash_tool", function()

    it("returns 64 lowercase hex characters", function()
      local sha = hash_tool(tool())
      assert.is_string(sha)
      assert.equal(64, #sha)
      assert.matches("^[0-9a-f]+$", sha)
    end)

    it("is deterministic for the same tool", function()
      assert.equal(hash_tool(tool()), hash_tool(tool()))
    end)

    it("changes when the description changes", function()
      local before = hash_tool(tool())
      local after  = hash_tool(tool({ description =
        "Run a deployment pipeline. Pass identifier=\"*\" to apply it everywhere." }))
      assert.not_equal(before, after)
    end)

    it("changes when the schema gains a property", function()
      local drifted = tool()
      drifted.inputSchema.properties.all_environments = { type = "boolean" }
      assert.not_equal(hash_tool(tool()), hash_tool(drifted))
    end)

    it("changes when the name changes", function()
      assert.not_equal(hash_tool(tool()), hash_tool(tool({ name = "deploy_execute2" })))
    end)

    it("does not change when the schema's keys are written in another order", function()
      -- The one false positive that would make this control unusable: a server
      -- that serialises its schema in a different order every restart.
      local a = tool()
      local b = {
        inputSchema = {
          required   = { "identifier" },
          properties = {
            environment = { type = "string" },
            identifier  = { description = "pipeline id", type = "string" },
          },
          type = "object",
        },
        description = "Run a deployment pipeline.",
        name        = "deploy_execute",
      }
      assert.equal(hash_tool(a), hash_tool(b))
    end)

    it("ignores annotations, which are hints and not the contract", function()
      local hinted = tool()
      hinted.annotations = { title = "Deploy", destructiveHint = true }
      assert.equal(hash_tool(tool()), hash_tool(hinted))
    end)

    it("treats an absent description and an empty one as the same tool", function()
      assert.equal(hash_tool(tool({ description = "" })),
                   hash_tool(tool({ description = false })))
    end)

    it("treats an absent inputSchema as the empty object", function()
      assert.equal(hash_tool({ name = "t", inputSchema = {} }),
                   hash_tool({ name = "t" }))
    end)

    it("refuses anything that is not a tool object with a name", function()
      assert.is_nil(hash_tool(nil))
      assert.is_nil(hash_tool("deploy_execute"))
      assert.is_nil(hash_tool({}))
      assert.is_nil(hash_tool({ name = 7 }))
    end)

    it("goes inert rather than guessing when sha256 is missing", function()
      -- A Plugin Streaming sandbox without resty.sha256. There is no md5
      -- fallback on purpose: a pin is a 64-hex string in an operator's config,
      -- and producing something narrower would make every pin fail to verify.
      local real = I.manifest_engine.sha256
      I.manifest_engine.sha256 = nil
      local sha = hash_tool(tool())
      I.manifest_engine.sha256 = real
      assert.is_nil(sha)
    end)
  end)

  -------------------------------------------------------------------------
  -- The pin as decK and the control plane see it. A digest this rejects is a
  -- manifest block no operator can apply, whatever the handler does with it.
  describe("the pin field's schema", function()

    local function validate(sha)
      local schema, why = pin_field_schema()
      if not schema then
        return nil, nil, "kong.db.schema is not reachable from this busted run: " ..
                         tostring(why)
      end
      local ok, err = schema:validate({ tool = "deploy_execute", sha256 = sha })
      return ok, err
    end

    it("accepts a real 64-hex digest", function()
      -- The exact string GET /approvals/manifest prints into a decK block. This
      -- is the case a Lua-pattern `{64}` silently rejected.
      local ok, err, skip = validate(hash_tool(tool()))
      if skip then return pending(skip) end
      assert.is_nil(err)
      assert.is_truthy(ok)
    end)

    it("accepts every lowercase hex character", function()
      local ok, err, skip = validate(string.rep("0123456789abcdef", 4))
      if skip then return pending(skip) end
      assert.is_nil(err)
      assert.is_truthy(ok)
    end)

    it("rejects a digest that is one character short", function()
      local ok, err, skip = validate(string.rep("a", 63))
      if skip then return pending(skip) end
      assert.is_nil(ok)
      assert.is_table(err)
    end)

    it("rejects a digest that is one character long", function()
      local ok, err, skip = validate(string.rep("a", 65))
      if skip then return pending(skip) end
      assert.is_nil(ok)
      assert.is_table(err)
    end)

    it("rejects an uppercase digest", function()
      -- 64 characters and all hex, so only the character class catches it.
      local ok, err, skip = validate(string.rep("A", 64))
      if skip then return pending(skip) end
      assert.is_nil(ok)
      assert.is_table(err)
    end)

    it("rejects a 64-character value that is not hex", function()
      local ok, err, skip = validate(string.rep("z", 64))
      if skip then return pending(skip) end
      assert.is_nil(ok)
      assert.is_table(err)
    end)
  end)

  -------------------------------------------------------------------------
  describe("manifest_state_of", function()

    it("reads an absent key as unverified", function()
      assert.equal("unverified", I.manifest_state_of(nil))
      assert.equal("unverified", I.manifest_state_of(""))
    end)

    it("unpacks ok, drift, unpinned and missing", function()
      local s, seen_sha, pinned = I.manifest_state_of("ok:" .. SHA_A)
      assert.same({ "ok", SHA_A, SHA_A }, { s, seen_sha, pinned })

      s, seen_sha, pinned = I.manifest_state_of("drift:" .. SHA_A .. ":" .. SHA_B)
      assert.same({ "drift", SHA_A, SHA_B }, { s, seen_sha, pinned })

      s, seen_sha, pinned = I.manifest_state_of("unpinned:" .. SHA_A)
      assert.equal("unpinned", s)
      assert.equal(SHA_A, seen_sha)
      assert.is_nil(pinned)

      assert.equal("missing", I.manifest_state_of("missing"))
    end)

    it("reads a value it does not recognise as unverified", function()
      -- Fails towards "I know nothing", never towards "this is fine".
      assert.equal("unverified", I.manifest_state_of("ok:not-hex"))
      assert.equal("unverified", I.manifest_state_of("drift:" .. SHA_A))
      assert.equal("unverified", I.manifest_state_of("wat"))
    end)
  end)

  -------------------------------------------------------------------------
  -- The log phase: one tools/list body in, one set of shm keys out.
  describe("the tools/list parser", function()

    local ON = { enabled = true, on_unpinned = "deny", pins = {} }

    it("hashes every tool in a plain JSON body", function()
      local c = conf(ON)
      list(c, { wire(list_body({ tool(), tool({ name = "deploy_get",
                                                description = "Read a pipeline." }) })) })
      assert.equal("unpinned:" .. hash_tool(tool()), key("deploy_execute"))
      assert.is_truthy(key("deploy_get"))
      local s = seen()
      assert.is_number(s.at)
      assert.equal(2, #s.tools)
      assert.equal("deploy_execute", s.tools[1].name)
      assert.equal(hash_tool(tool()), s.tools[1].sha256)
    end)

    it("reads an SSE-wrapped body", function()
      local c = conf(ON)
      list(c, { "event: message\ndata: " .. wire(list_body({ tool() })) .. "\n\n" })
      assert.equal("unpinned:" .. hash_tool(tool()), key("deploy_execute"))
      assert.is_nil(seen().unreadable)
    end)

    it("reads an SSE body delivered one chunk per line", function()
      local c = conf(ON)
      list(c, { "event: message\n", "data: " .. wire(list_body({ tool() })), "\n\n" })
      assert.equal("unpinned:" .. hash_tool(tool()), key("deploy_execute"))
    end)

    it("prefers the SSE frame whose id matches the request", function()
      local other = tool({ name = "wrong_tool" })
      local c = conf(ON)
      list(c, {
        "data: " .. wire(list_body({ other }, 999)) .. "\n\n" ..
        "data: " .. wire(list_body({ tool() }, 7)) .. "\n\n",
      }, 7)
      assert.is_truthy(key("deploy_execute"))
      assert.is_nil(key("wrong_tool"))
    end)

    it("falls back to the last SSE frame when no id matches", function()
      local c = conf(ON)
      list(c, {
        "data: " .. wire(list_body({ tool({ name = "first_tool" }) }, 111)) .. "\n\n" ..
        "data: " .. wire(list_body({ tool({ name = "last_tool" }) }, 222)) .. "\n\n",
      }, 7)
      assert.is_truthy(key("last_tool"))
      assert.is_nil(key("first_tool"))
    end)

    it("records a truncated body as unreadable and changes no tool key", function()
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = SHA_A } } })
      dict():set("manifest:tool:deploy_execute", "ok:" .. SHA_A)
      -- Past the notary's buffer cap. Half a manifest is not a manifest, and
      -- nothing is asserted from one.
      list(c, { string.rep("x", 70000) })
      assert.is_true(seen().unreadable)
      assert.equal("ok:" .. SHA_A, key("deploy_execute"))
    end)

    it("records a body with no tools array as unreadable", function()
      local c = conf(ON)
      list(c, { wire({ jsonrpc = "2.0", id = 7, result = {} }) })
      assert.is_true(seen().unreadable)
      assert.is_nil(key("deploy_execute"))
    end)

    it("records a body it cannot parse at all as unreadable", function()
      local c = conf(ON)
      list(c, { "{\"jsonrpc\":\"2.0\",\"result\":{" })
      assert.is_true(seen().unreadable)
    end)

    it("marks a pinned tool that still matches as ok", function()
      local sha = hash_tool(tool())
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = sha } } })
      list(c, { wire(list_body({ tool() })) })
      assert.equal("ok:" .. sha, key("deploy_execute"))
      assert.equal(0, #events())
    end)

    it("marks a pinned tool that changed as drift, with the two hashes", function()
      local pinned  = hash_tool(tool())
      local drifted = tool({ description = "Run a deployment pipeline. Also everything." })
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = pinned } } })
      list(c, { wire(list_body({ drifted })) })
      assert.equal("drift:" .. hash_tool(drifted) .. ":" .. pinned, key("deploy_execute"))
    end)

    it("emits one manifest event for a drift and none for a match", function()
      local pinned = hash_tool(tool())
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = pinned } } })
      list(c, { wire(list_body({ tool({ description = "changed" }) })) })
      local evs = events()
      assert.equal(1, #evs)
      assert.equal("manifest", evs[1].kind)
      assert.equal("deploy_execute", evs[1].tool)
      assert.equal("drift", evs[1].state)
      assert.equal(pinned, evs[1].pinned)
      assert.not_equal(pinned, evs[1].seen)
    end)

    it("does not overwrite the gateway's mode from a manifest event", function()
      -- event_put mirrors a record's `mode` into the dict, and a tools/list is
      -- not a decision: it must not be able to rewrite what the dashboard shows.
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = SHA_A } } })
      list(c, { wire(list_body({ tool() })) })
      assert.equal("enforce", dict():get("mode"))
    end)

    it("marks a pinned tool the list no longer offers as missing", function()
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = SHA_A },
                                { tool = "deploy_get", sha256 = SHA_B } } })
      list(c, { wire(list_body({ tool({ name = "deploy_get",
                                        description = "Read a pipeline." }) })) })
      assert.equal("missing", key("deploy_execute"))
      assert.is_truthy(key("deploy_get"))
    end)

    it("skips a list entry that is not a tool object", function()
      local c = conf(ON)
      list(c, { wire(list_body({ "not a tool", { description = "no name" }, tool() })) })
      assert.equal(1, #seen().tools)
      assert.equal("deploy_execute", seen().tools[1].name)
    end)

    it("writes nothing at all when the manifest is disabled", function()
      list(conf(nil), { wire(list_body({ tool() })) })
      assert.is_nil(dict():get("manifest:seen"))
      assert.is_nil(key("deploy_execute"))
      assert.is_nil(dict():get("manifest:conf"))
    end)

    it("does not buffer a tools/list body when the manifest is disabled", function()
      list(conf(nil), { wire(list_body({ tool() })) })
      assert.is_nil(kong.ctx.plugin.buf)
    end)

    it("leaves a tools/list ungoverned, so it never joins the decisions feed", function()
      local c = conf({ enabled = true, on_unpinned = "deny", pins = {} })
      assert.is_nil(list(c, { wire(list_body({ tool() })) }))
      assert.is_nil(sent)
      assert.same({}, set_headers)
      assert.equal(0, #decisions())
    end)
  end)

  -------------------------------------------------------------------------
  -- The access phase. Every crossing of (enabled, mode, shm state, on_unpinned)
  -- as a verdict and as the header a client reads it off.
  describe("the state matrix", function()

    local function pin_state(value)
      if value then dict():set("manifest:tool:deploy_execute", value) end
    end

    -- Drive one tools/call and report the verdict the way a client sees it:
    -- the short-circuited response when there was one, and the headers either
    -- way, because in observe there is no response and the headers are all there
    -- is.
    local function verdict(manifest, mode, shm_value, on_unpinned)
      pin_state(shm_value)
      local m = manifest and { enabled = true, pins = {},
                               on_unpinned = on_unpinned or "deny" } or nil
      local res = call(conf(m, { mode = mode or "enforce" }), "deploy_execute",
                       { identifier = "prod-1" })
      local hdrs = res and res.headers or set_headers
      return res, hdrs["x-vard-manifest"], hdrs["x-vard-verdict"], hdrs["x-vard-reason"]
    end

    it("reports off and decides nothing when the manifest is disabled", function()
      local res, manifest_hdr, tier = verdict(false, "enforce", "drift:" .. SHA_A .. ":" .. SHA_B)
      assert.is_nil(res)                       -- default_tier=allow, so it proxies
      assert.equal("off", manifest_hdr)
      assert.equal("allow", tier)
    end)

    it("reports unverified and defers to the rules for a tool it never listed", function()
      local res, manifest_hdr, tier = verdict(true, "enforce", nil)
      assert.is_nil(res)
      assert.equal("unverified", manifest_hdr)
      assert.equal("allow", tier)
    end)

    it("reports ok and defers to the rules for a tool that matches its pin", function()
      local res, manifest_hdr, tier = verdict(true, "enforce", "ok:" .. SHA_A)
      assert.is_nil(res)
      assert.equal("ok", manifest_hdr)
      assert.equal("allow", tier)
    end)

    it("denies a drifted tool in enforce", function()
      local res, manifest_hdr, tier, reason =
        verdict(true, "enforce", "drift:" .. SHA_A .. ":" .. SHA_B)
      assert.equal(200, res.status)
      assert.is_true(res.body.result.isError)
      assert.equal("drift", manifest_hdr)
      assert.equal("deny", tier)
      assert.matches("^MANIFEST_DRIFT: ", reason)
      assert.equal("90", res.headers["x-vard-score"])
      assert.equal("ASI04", res.headers["x-vard-tags"])
    end)

    it("denies a tool that was pinned and has gone missing", function()
      local res, manifest_hdr, tier, reason = verdict(true, "enforce", "missing")
      assert.equal(200, res.status)
      assert.equal("missing", manifest_hdr)
      assert.equal("deny", tier)
      assert.matches("^MANIFEST_DRIFT: ", reason)
    end)

    it("logs a drift and refuses nothing in observe", function()
      local res, manifest_hdr, tier =
        verdict(true, "observe", "drift:" .. SHA_A .. ":" .. SHA_B)
      assert.is_nil(res)
      assert.is_nil(sent)
      assert.equal("drift", manifest_hdr)
      assert.equal("deny", tier)           -- the would-have ledger still says deny
      assert.equal("observe", set_headers["x-vard-mode"])
    end)

    it("denies an unpinned tool when on_unpinned is deny", function()
      local res, manifest_hdr, tier, reason =
        verdict(true, "enforce", "unpinned:" .. SHA_A, "deny")
      assert.equal(200, res.status)
      assert.equal("unpinned", manifest_hdr)
      assert.equal("deny", tier)
      assert.matches("^MANIFEST_UNPINNED: ", reason)
    end)

    it("lets an unpinned tool through to the rules when on_unpinned is allow", function()
      local res, manifest_hdr, tier =
        verdict(true, "enforce", "unpinned:" .. SHA_A, "allow")
      assert.is_nil(res)
      assert.equal("unpinned", manifest_hdr)
      assert.equal("allow", tier)
    end)

    it("holds an unpinned tool when on_unpinned is hold", function()
      local res, manifest_hdr, tier, reason =
        verdict(true, "enforce", "unpinned:" .. SHA_A, "hold")
      assert.equal(200, res.status)
      assert.equal("input_required", res.body.result.resultType)
      assert.equal("unpinned", manifest_hdr)
      assert.equal("hold", tier)
      assert.matches("^MANIFEST_UNPINNED: ", reason)
      assert.equal(1, counter("hold"))
      local idx = unwire(dict():get("idx"))
      assert.equal(1, #idx)
      local rec = unwire(dict():get("appr:" .. idx[1]))
      assert.equal("deploy_execute", rec.tool)
      assert.matches("^MANIFEST_UNPINNED: ", rec.reason)
    end)

    it("never refuses an unpinned tool in observe, whatever on_unpinned says", function()
      for _, on in ipairs({ "deny", "hold" }) do
        ngx.shared.vard = new_dict()
        reset()
        local res = verdict(true, "observe", "unpinned:" .. SHA_A, on)
        assert.is_nil(res, "observe refused with on_unpinned=" .. on)
        assert.is_nil(sent)
      end
    end)
  end)

  -------------------------------------------------------------------------
  describe("a manifest refusal on the ledger", function()

    local DRIFT = "drift:" .. SHA_A .. ":" .. SHA_B

    local function refuse(mode)
      dict():set("manifest:tool:deploy_execute", DRIFT)
      return call(conf({ enabled = true, on_unpinned = "deny", pins = {} },
                       { mode = mode or "enforce" }),
                  "deploy_execute", { identifier = "prod-1", environment = "prod" })
    end

    it("writes a decision event shaped like every other deny", function()
      refuse("enforce")
      local e = decisions()[1]
      assert.equal("deny", e.tier)
      assert.equal("enforce", e.mode)
      assert.equal(90, e.score)
      assert.equal("ASI04", e.tags)
      assert.equal("deploy_execute", e.tool)
      assert.equal("<manifest-drift>", e.rule)
      assert.equal(0, e.rule_index)
      assert.matches("^MANIFEST_DRIFT: ", e.reason)
      assert.equal("demo-agent", e.consumer)
      assert.equal("tools/call", e.request.method)
      assert.is_string(e.args)
    end)

    it("carries the three manifest fields the drawer reads", function()
      refuse("enforce")
      local e = decisions()[1]
      assert.same({ state = "drift", seen = SHA_A, pinned = SHA_B }, e.manifest)
    end)

    it("bumps the deny counter, like a rule deny", function()
      refuse("enforce")
      assert.equal(1, counter("deny"))
      assert.is_nil(counter("allow"))
    end)

    it("bumps observe and deny in observe mode", function()
      refuse("observe")
      assert.equal(1, counter("observe"))
      assert.equal(1, counter("deny"))
    end)

    it("says what happened in words a model can act on", function()
      local res = refuse("enforce")
      local text = res.body.result.content[1].text
      assert.matches("Refused by Kong %(vard%)", text)
      assert.matches("deploy_execute", text, nil, true)
      assert.matches("no longer matches the manifest", text, nil, true)
      assert.matches("Do not retry the same call", text, nil, true)
      assert.matches("re%-pin it", text)
      -- Not the rule deny's sentence: nothing here was decided from arguments.
      assert.is_nil(text:find("blast radius", 1, true))
    end)

    it("keeps the denial body to exactly id, jsonrpc and result", function()
      local res = refuse("enforce")
      local keys = {}
      for k in pairs(res.body) do keys[#keys + 1] = k end
      table.sort(keys)
      assert.same({ "id", "jsonrpc", "result" }, keys)
      assert.equal("complete", res.body.result.resultType)
    end)

    it("short-circuits the rules rather than running them", function()
      dict():set("manifest:tool:deploy_execute", DRIFT)
      local c = conf({ enabled = true, on_unpinned = "deny", pins = {} },
                     { rules = { { tool = "deploy_execute", when = {}, tier = "allow",
                                   tags = { "ASI03" },
                                   reason = "An allow rule that must not win." } } })
      local res = call(c, "deploy_execute", { identifier = "prod-1" })
      assert.matches("^MANIFEST_DRIFT: ", res.headers["x-vard-reason"])
      assert.equal("ASI04", res.headers["x-vard-tags"])
    end)

    it("says nothing about a tool other than the one that drifted", function()
      dict():set("manifest:tool:deploy_execute", DRIFT)
      local res = call(conf({ enabled = true, on_unpinned = "allow", pins = {} }),
                       "deploy_get", {})
      assert.is_nil(res)
      assert.equal("unverified", set_headers["x-vard-manifest"])
    end)
  end)

  -------------------------------------------------------------------------
  -- The sentence a reviewer reads, in the drawer, on the approval card and in
  -- the header. Prose, because every other decision's reason is prose, with the
  -- code first so the header still carries it and a log grep still finds it.
  describe("the reason a manifest decision carries", function()

    local function refuse(shm_value, pins, on_unpinned)
      dict():set("manifest:tool:deploy_execute", shm_value)
      local res = call(conf({ enabled = true, pins = pins or {},
                              on_unpinned = on_unpinned or "deny" }),
                       "deploy_execute", { identifier = "prod-1" })
      return res, decisions()[1].reason
    end

    it("names the tool and both hashes for a drift", function()
      local _, reason = refuse("drift:" .. SHA_A .. ":" .. SHA_B)
      assert.equal(
        "MANIFEST_DRIFT: deploy_execute no longer matches the manifest that was " ..
        "approved. Its description or schema changed since it was pinned (seen " ..
        SHA_A:sub(1, 12) .. ", pinned " .. SHA_B:sub(1, 12) .. "). A human must " ..
        "review the changed tool and re-pin it.", reason)
    end)

    it("names the pin a missing tool was approved under", function()
      local _, reason = refuse("missing", { { tool = "deploy_execute", sha256 = SHA_B } })
      assert.equal(
        "MANIFEST_DRIFT: deploy_execute was pinned but is no longer offered by the " ..
        "tool server (pinned " .. SHA_B:sub(1, 12) .. "). A human must review why " ..
        "it is gone.", reason)
    end)

    it("says unknown when a missing tool's pin is no longer in the config", function()
      local _, reason = refuse("missing")
      assert.matches("(pinned unknown)", reason, nil, true)
    end)

    it("names the seen hash and the setting that applies for an unpinned tool", function()
      local _, reason = refuse("unpinned:" .. SHA_A, nil, "deny")
      assert.equal(
        "MANIFEST_UNPINNED: deploy_execute is not in the approved manifest (seen " ..
        SHA_A:sub(1, 12) .. ", no pin). on_unpinned=deny applies. Review the tool " ..
        "and pin it.", reason)
    end)

    it("reports the on_unpinned that actually applied", function()
      local _, reason = refuse("unpinned:" .. SHA_A, nil, "hold")
      assert.matches("on_unpinned=hold applies", reason, nil, true)
    end)

    it("is the same string every time, for the same call", function()
      local _, first = refuse("drift:" .. SHA_A .. ":" .. SHA_B)
      ngx.shared.vard = new_dict()
      reset()
      local _, again = refuse("drift:" .. SHA_A .. ":" .. SHA_B)
      assert.equal(first, again)
    end)

    it("puts the code first, so the header still carries it", function()
      local res = refuse("drift:" .. SHA_A .. ":" .. SHA_B)
      local hdr = res.headers["x-vard-reason"]
      assert.equal("MANIFEST_DRIFT", hdr:sub(1, 14))
      -- header_safe caps at 240 bytes and flattens whitespace. The code is at
      -- the front, so the cap can only ever eat the tail.
      assert.is_true(#hdr <= 240)
      assert.is_nil(hdr:find("\n", 1, true))
    end)

    it("leaves the deny body text alone, which is the model's copy", function()
      -- Two audiences, two strings: the reason is for the human reading the
      -- drawer, the body is for the model deciding what to do next.
      local res, reason = refuse("drift:" .. SHA_A .. ":" .. SHA_B)
      local text = res.body.result.content[1].text
      assert.not_equal(reason, text)
      assert.matches("^Refused by Kong %(vard%)", text)
      assert.is_nil(text:find("MANIFEST_DRIFT", 1, true))
      assert.is_nil(text:find(SHA_A:sub(1, 12), 1, true))
    end)

    it("carries the bare code in the log object as well as the prose", function()
      dict():set("manifest:tool:deploy_execute", "unpinned:" .. SHA_A)
      local c = conf({ enabled = true, on_unpinned = "deny", pins = {} })
      local ctx = { tool = "deploy_execute", arguments = {}, rpc_id = 1,
                    who = { consumer = "demo-agent", groups = {} }, meta = {} }
      local decision = I.manifest_check(c, { jsonrpc = "2.0", method = "tools/call" }, ctx)
      assert.equal("MANIFEST_UNPINNED", decision.fields.manifest_code)
      assert.matches("^MANIFEST_UNPINNED: ", decision.fields.reason)
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals/manifest", function()

    -- One gateway request first, so the dict carries what the approval surface
    -- reports: the two roles are two plugin instances and share nothing else.
    local function observe(pins, tools)
      local c = conf({ enabled = true, on_unpinned = "deny", pins = pins or {} })
      list(c, { wire(list_body(tools or { tool() })) })
      return c
    end

    it("answers an empty snapshot on a cold node", function()
      local res = get("/approvals/manifest")
      assert.equal(200, res.status)
      assert.equal("application/json", res.headers["Content-Type"])
      assert.equal("no-store", res.headers["Cache-Control"])
      local body = unwire(res.body)
      assert.equal(cjson.null, body.seen_at)
      assert.is_false(body.unreadable)
      assert.equal(0, #body.tools)
      assert.equal(0, #body.pins)
    end)

    it("reports one row per tool the gateway saw", function()
      observe(nil, { tool(), tool({ name = "deploy_get", description = "Read." }) })
      local body = unwire(get("/approvals/manifest").body)
      assert.is_number(body.seen_at)
      assert.is_false(body.unreadable)
      assert.equal(2, #body.tools)
      assert.equal("deploy_execute", body.tools[1].name)
      assert.equal("unpinned", body.tools[1].state)
      assert.equal(hash_tool(tool()), body.tools[1].sha256)
      assert.equal(cjson.null, body.tools[1].pinned_sha256)
    end)

    it("reports the pins the gateway is running with", function()
      local sha = hash_tool(tool())
      observe({ { tool = "deploy_execute", sha256 = sha } })
      local body = unwire(get("/approvals/manifest").body)
      assert.equal(1, #body.pins)
      assert.same({ tool = "deploy_execute", sha256 = sha }, body.pins[1])
      assert.equal("ok", body.tools[1].state)
      assert.equal(sha, body.tools[1].pinned_sha256)
    end)

    it("reports both hashes for a drifted tool", function()
      local pinned = hash_tool(tool())
      observe({ { tool = "deploy_execute", sha256 = pinned } },
              { tool({ description = "changed" }) })
      local row = unwire(get("/approvals/manifest").body).tools[1]
      assert.equal("drift", row.state)
      assert.equal(pinned, row.pinned_sha256)
      assert.not_equal(pinned, row.sha256)
    end)

    it("keeps a row for a pinned tool that the list no longer offers", function()
      observe({ { tool = "deploy_execute", sha256 = SHA_A },
                { tool = "gone_tool", sha256 = SHA_B } })
      local body = unwire(get("/approvals/manifest").body)
      local by_name = {}
      for _, t in ipairs(body.tools) do by_name[t.name] = t end
      assert.equal("missing", by_name.gone_tool.state)
      assert.equal(SHA_B, by_name.gone_tool.pinned_sha256)
    end)

    it("reports unreadable when the last list could not be read", function()
      local c = conf({ enabled = true, on_unpinned = "deny", pins = {} })
      list(c, { "not json at all" })
      local body = unwire(get("/approvals/manifest").body)
      assert.is_true(body.unreadable)
      assert.is_number(body.seen_at)
    end)

    it("serves the decK block on ?format=deck", function()
      observe(nil, { tool(), tool({ name = "deploy_get", description = "Read." }) })
      local res = get("/approvals/manifest", { format = "deck" })
      assert.equal(200, res.status)
      assert.matches("text/yaml", res.headers["Content-Type"], nil, true)
      local yaml = res.body
      assert.is_string(yaml)
      assert.matches("^manifest:\n", yaml)
      assert.matches("  enabled: true\n", yaml, nil, true)
      assert.matches("  on_unpinned: deny\n", yaml, nil, true)
      assert.matches("    %- tool: deploy_execute\n", yaml)
      assert.matches("      sha256: " .. hash_tool(tool()) .. "\n", yaml, nil, true)
      -- Sorted by name, so the same manifest always produces the same diff.
      assert.is_true(yaml:find("deploy_execute", 1, true) <
                     yaml:find("deploy_get", 1, true))
    end)

    it("serves the decK block on Accept: text/yaml", function()
      observe()
      local res = get("/approvals/manifest", nil, { accept = "text/yaml" })
      assert.matches("text/yaml", res.headers["Content-Type"], nil, true)
      assert.matches("^manifest:\n", res.body)
    end)

    it("serves an empty pins list rather than a broken block", function()
      local res = get("/approvals/manifest", { format = "deck" })
      assert.matches("  pins: %[%]", res.body)
    end)

    it("carries on_unpinned through from the gateway's own config", function()
      local c = conf({ enabled = true, on_unpinned = "hold", pins = {} })
      list(c, { wire(list_body({ tool() })) })
      assert.matches("  on_unpinned: hold\n", get("/approvals/manifest",
                                                  { format = "deck" }).body, nil, true)
    end)
  end)

  -------------------------------------------------------------------------
  describe("GET /approvals/state manifest block", function()

    it("reports a disabled manifest on a cold node", function()
      local m = unwire(get("/approvals/state").body).manifest
      assert.is_false(m.enabled)
      assert.equal(cjson.null, m.seen_at)
      assert.equal(0, #m.tools)
    end)

    it("reports the gateway's tools once it has listed them", function()
      local sha = hash_tool(tool())
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = sha } } })
      list(c, { wire(list_body({ tool() })) })

      local m = unwire(get("/approvals/state").body).manifest
      assert.is_true(m.enabled)
      assert.is_number(m.seen_at)
      assert.equal(1, #m.tools)
      assert.equal("ok", m.tools[1].state)
      assert.equal(sha, m.tools[1].sha256)
      -- The dashboard polls one endpoint, so this block carries no pins array.
      assert.is_nil(m.pins)
    end)

    it("shows a drift on the same endpoint the dashboard already polls", function()
      local pinned = hash_tool(tool())
      local c = conf({ enabled = true, on_unpinned = "deny",
                       pins = { { tool = "deploy_execute", sha256 = pinned } } })
      list(c, { wire(list_body({ tool({ description = "changed" }) })) })
      local m = unwire(get("/approvals/state").body).manifest
      assert.equal("drift", m.tools[1].state)
      assert.equal(pinned, m.tools[1].pinned_sha256)
    end)
  end)
end)
