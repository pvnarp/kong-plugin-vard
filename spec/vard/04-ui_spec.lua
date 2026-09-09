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
-- spec/vard/04-ui_spec.lua
--
-- The live dashboard is one constant string, so what can be checked offline is
-- the contract around that string rather than what a browser makes of it:
--
--   * it loads with no requires, no PDK and no filesystem, which is the only
--     reason handler.lua can pcall it on a Plugin Streaming node;
--   * it still speaks to the endpoints handler.lua actually serves;
--   * it renders the shipped ledger line verbatim, middle dot and
--     all, because that string is also the demo's acceptance criterion;
--   * it carries both lanes of the request path, and the AI Gateway lane touches
--     none of the arithmetic the MCP lane owns;
--   * it obeys the project style rule (no em dashes) and it never contains the
--     long-bracket terminator that would truncate the page at load time;
--   * it splices the plugin config into window.__vard, escapes what it
--     splices, and leaves no placeholder behind, which is the one thing about
--     this module that is not a constant and therefore the one thing that can
--     be wrong per request rather than once.
--
-- The visual check belongs in a browser and the transport check belongs in
-- scripts/spike.sh. Neither is attempted here.

local UI = require "kong.plugins.vard.ui"

-- The exact shipped ledger line, U+00B7 between the parts.
local LEDGER = "<b>0</b> calls \194\183 <b>0</b> allowed \194\183 " ..
               "<b>0</b> denied \194\183 <b>0</b> held"

local EM_DASH = "\226\128\148"   -- U+2014
local CLOSE   = "]" .. "==]"     -- split so this file is not its own counterexample
-- The word the project says "mock data" instead of, split for the same reason.
local BANNED  = "fa" .. "ke"

-- The approval_ui instance from declarative/kong.yaml, which is the config the
-- /approvals/live route actually runs: no rules, and the hold block it shares
-- with the gateway role.
local UI_CONF = {
  role            = "approval_ui",
  shm_name        = "vard",
  on_missing_path = "hold",
  default_tier    = "hold",
  hold            = { transport = "block", max_wait_seconds = 300 },
  rules           = {},
}

describe("vard ui module", function()

  it("exports page() and nothing that needs a gateway", function()
    assert.is_table(UI)
    assert.is_function(UI.page)
  end)

  it("returns a non-trivial HTML document", function()
    local page = UI.page({})
    assert.is_string(page)
    assert.is_true(#page > 20000)
    assert.equal("<!doctype html>", page:sub(1, 15):lower())
    assert.is_truthy(page:find("</html>", 1, true))
  end)

  it("tolerates any conf, including none", function()
    assert.equal(UI.page({}), UI.page())
    for _, conf in ipairs({ UI_CONF, { hold = "not a table" }, { rules = 7 },
                            { role = 12, shm_name = false } }) do
      local page = UI.page(conf)
      assert.is_string(page)
      assert.is_true(#page > 20000)
      assert.is_nil(page:find("__VARD_CONF__", 1, true))
    end
  end)

  it("splices the plugin config into window.__vard", function()
    local page = UI.page(UI_CONF)
    assert.is_truthy(page:find("window.__vard = {", 1, true))
    assert.is_nil(page:find("__VARD_CONF__", 1, true))
    assert.is_truthy(page:find('"transport":"block"', 1, true))
    assert.is_truthy(page:find('"max_wait_seconds":300', 1, true))
    assert.is_truthy(page:find('"on_missing_path":"hold"', 1, true))
    assert.is_truthy(page:find('"default_tier":"hold"', 1, true))
    assert.is_truthy(page:find('"shm_name":"vard"', 1, true))
    assert.is_truthy(page:find('"control_plane":"vard"', 1, true))
    -- The approval_ui role carries none of the gateway's rules, so the count
    -- is null and the hover panel says "n/a" rather than a confident zero.
    assert.is_truthy(page:find('"rule_count":null', 1, true))
    assert.is_truthy(page:find('"n/a"', 1, true))
  end)

  it("counts the gateway's rules and leaves nothing unset as a number", function()
    local page = UI.page({
      role = "gateway", shm_name = "vard",
      rules = { {}, {}, {}, {}, {}, {}, {}, {}, {}, {} },
      hold = { transport = "sse", max_wait_seconds = 45 },
    })
    assert.is_truthy(page:find('"rule_count":10', 1, true))
    assert.is_truthy(page:find('"transport":"sse"', 1, true))
    assert.is_truthy(page:find('"max_wait_seconds":45', 1, true))
    -- an absent string is null, never the literal word nil
    local empty = UI.page({})
    assert.is_truthy(empty:find('"transport":null', 1, true))
    assert.is_truthy(empty:find('"shm_name":null', 1, true))
  end)

  it("escapes what it splices", function()
    local page = UI.page({ shm_name = 'p"q\\r', default_tier = "a\nb" })
    assert.is_truthy(page:find('"shm_name":"p\\"q\\\\r"', 1, true))
    assert.is_truthy(page:find('"default_tier":"a\\nb"', 1, true))
    -- and the raw value never reaches the document
    assert.is_nil(page:find('"p"q', 1, true))

    -- The one escape that is not about JSON: a config value must not be able
    -- to close the script element it is written into.
    local hostile = UI.page({ shm_name = "</script><img src=x onerror=alert(1)>" })
    assert.is_nil(hostile:find("</script><img", 1, true))
    assert.is_truthy(hostile:find("\\u003C", 1, true))
    -- exactly two script elements, both the page's own: the theme bootstrap
    -- in the head and the dashboard. A config value cannot add a third.
    local n = 0
    for _ in hostile:gmatch("</script>") do n = n + 1 end
    assert.equal(2, n)
  end)

  it("polls the endpoints handler.lua serves", function()
    local page = UI.page({})
    assert.is_truthy(page:find("/approvals/state", 1, true))
    assert.is_truthy(page:find("/approvals/events", 1, true))
    assert.is_truthy(page:find("since=", 1, true))
    assert.is_truthy(page:find("limit=", 1, true))
    -- Approve and deny are posted to the JSON endpoints, not to the HTML form.
    assert.is_truthy(page:find("/approvals/${encodeURIComponent(id)}/${act}", 1, true))
    assert.is_truthy(page:find("application/json", 1, true))
    assert.is_truthy(page:find("same-origin", 1, true))
  end)

  it("renders the pinned ledger line with a middle dot", function()
    local page = UI.page({})
    assert.is_truthy(page:find(LEDGER, 1, true))
    -- and the template the counters rewrite it with
    assert.is_truthy(page:find("</b> calls \194\183 ", 1, true))
    assert.is_truthy(page:find("</b> allowed \194\183 ", 1, true))
    assert.is_truthy(page:find("</b> denied \194\183 ", 1, true))
    assert.is_truthy(page:find("</b> held", 1, true))
  end)

  it("carries no em dash anywhere", function()
    assert.is_nil(UI.page({}):find(EM_DASH, 1, true))
  end)

  it("never contains the long-bracket terminator that would truncate it", function()
    assert.is_nil(UI.page({}):find(CLOSE, 1, true))
  end)

  it("reads the fields the gateway actually writes", function()
    local page = UI.page({})
    -- tier is the verdict; there is no field called verdict on the wire
    assert.is_truthy(page:find("ev.tier", 1, true))
    -- tags and groups arrive comma joined
    assert.is_truthy(page:find("splitList", 1, true))
    -- the three verdicts, the three hold resolutions and the unknown mode
    for _, word in ipairs({ "allow", "deny", "hold", "approved", "denied", "timeout", "unknown" }) do
      assert.is_truthy(page:find('"' .. word .. '"', 1, true),
                       "page should mention the " .. word .. " state")
    end
  end)

  it("ships the dashboard's own chrome and no simulator", function()
    local page = UI.page({})
    assert.is_truthy(page:find('id="modePill"', 1, true))
    assert.is_truthy(page:find('id="conn"', 1, true))
    assert.is_truthy(page:find('id="map"', 1, true))
    assert.is_truthy(page:find('id="stream"', 1, true))
    assert.is_truthy(page:find('id="approvals"', 1, true))
    assert.is_truthy(page:find('id="tagRollup"', 1, true))
    assert.is_truthy(page:find("prefers-reduced-motion", 1, true))
    -- the prototype's mock data strip must not have travelled with the port
    assert.is_nil(page:find("Auto play 24 calls", 1, true))
    assert.is_nil(page:find("no gateway attached", 1, true))
    assert.is_nil(page:find('class="sim"', 1, true))
  end)

  it("ships the depth, hover and edge layer", function()
    local page = UI.page(UI_CONF)

    -- depth tokens and the single blur filter every halo shares
    assert.is_truthy(page:find("--pc-halo-rest:.13", 1, true))
    assert.is_truthy(page:find("--pc-halo-active:.85", 1, true))
    assert.is_truthy(page:find("--pc-halo-decay:900ms", 1, true))
    assert.is_truthy(page:find("--pc-edge-idle:#3b4656", 1, true))
    assert.is_truthy(page:find('<filter id="pc-halo"', 1, true))
    assert.is_truthy(page:find('feGaussianBlur stdDeviation="5"', 1, true))

    -- one halo and one hover target on every chip and every node. The AI lane took
    -- that from eight to twelve: three chips and one node on the AI lane.
    local halos, hits = 0, 0
    for _ in page:gmatch('rect class="halo"') do halos = halos + 1 end
    for _ in page:gmatch('rect class="hit"') do hits = hits + 1 end
    assert.equal(12, halos)
    assert.equal(12, hits)

    -- edge semantics: two control paths, the return pulse and four rate labels
    assert.is_truthy(page:find('id="route-human"   class="edge human control"', 1, true))
    assert.is_truthy(page:find('id="route-konnect" class="edge control"', 1, true))
    assert.is_truthy(page:find('id="pulse-back"', 1, true))
    for _, id in ipairs({ "rate-in", "rate-out", "rate-human", "rate-konnect",
                          "rate-llm-in", "rate-llm-out" }) do
      assert.is_truthy(page:find('id="' .. id .. '" ', 1, true),
                       "the map should carry a rate label " .. id)
    end
    assert.is_truthy(page:find(".edge.control{stroke-dasharray:5 7}", 1, true))

    -- the hover panel and the legend strip under the map
    assert.is_truthy(page:find('id="hoverPanel"', 1, true))
    assert.is_truthy(page:find('class="hoverpanel', 1, true))
    assert.is_truthy(page:find('<div class="legend" id="legend">', 1, true))
    for _, label in ipairs({ "Idle", "Allowed traffic", "Model traffic",
                             "Denied by Vard", "Awaiting human",
                             "Config from Konnect" }) do
      assert.is_truthy(page:find(">" .. label .. "</span>", 1, true),
                       "the legend should name " .. label)
    end
    -- colour is never the only signal: the dashed swatches carry it too
    assert.is_truthy(page:find('stroke="var(--pc-hold)" stroke-width="2.5" stroke-dasharray="5 4"', 1, true))
    assert.is_truthy(page:find("solid data path \194\183 dashed control path", 1, true))

    -- the legend belongs to the request path panel, under the map itself
    local map = page:find('id="map"', 1, true)
    local legend = page:find('id="legend"', 1, true)
    local strip = page:find('class="ledgerstrip"', 1, true)
    assert.is_true(map < legend and legend < strip)

    -- the six hooks that drive the layer from the real event flow
    for _, hook in ipairs({ "noteDecision(row, ev, seed)", "noteApproval(ev, seed)",
                            "watchMode()", "edgeTick(\"in\")", "edgeTick(\"out\")",
                            "haloPulse(", "denyReturnPulse()", "startDepthLayer()" }) do
      assert.is_truthy(page:find(hook, 1, true), "the layer should call " .. hook)
    end

    -- reduced motion keeps the meaning and drops the travel
    assert.is_truthy(page:find(".konnectpulse{animation:none}", 1, true))
    assert.is_truthy(page:find(".node.lift,.chip.lift{transform:none}", 1, true))
  end)

  it("ships the request path legibility layer", function()
    local page = UI.page(UI_CONF)

    -- 1. one sentence under the Request path title that says what the picture
    --    is. The panel was renamed from Flow map; the id and the class stay.
    assert.is_truthy(page:find("<h2>Request path</h2>", 1, true))
    assert.is_nil(page:find("Flow map", 1, true))
    assert.is_truthy(page:find('<p class="mapcap">', 1, true))
    -- The AI Gateway lane appended one clause; the original sentence is the head
    assert.is_truthy(page:find(
      "An agent's MCP tool call enters from the left, passes Kong's plugin " ..
      "pipeline, and only allowed calls reach the tool server. Held calls " ..
      "wait for a human. Konnect configures the gateway and receives telemetry.",
      1, true))

    -- 2. numbered step badges. There are eight and the count is asserted in the
    --    AI Gateway lane block below.
    for _, sub in ipairs({ "calls tools and models", "authenticates", "decides",
                           "executes allowed calls", "decides holds",
                           "config and telemetry" }) do
      assert.is_truthy(page:find(sub, 1, true), "the map should carry the subtitle " .. sub)
    end
    -- the Kong box caption names what the numbered chips do
    assert.is_truthy(page:find(
      "plugin pipeline, by priority \194\183 2 authenticates \194\183 3 decides " ..
      "\194\183 5 meters the tokens", 1, true))

    -- 3. one arrowhead marker per edge colour, plus the leftward return head
    for _, id in ipairs({ "arw-idle", "arw-allow", "arw-deny", "arw-hold",
                          "arw-observe", "arw-back" }) do
      assert.is_truthy(page:find('<marker id="' .. id .. '"', 1, true),
                       "the map should define the marker " .. id)
    end
    assert.is_truthy(page:find('markerUnits="userSpaceOnUse"', 1, true))
    assert.is_truthy(page:find('marker-end="url(#arw-idle)"', 1, true))
    assert.is_truthy(page:find('marker-start="url(#arw-back)"', 1, true))
    assert.is_truthy(page:find("arrowUrl(akey)", 1, true))

    -- and the four edge labels, in mono, above their line
    for _, pair in ipairs({ { "lbl-in", "tools/call" },
                            { "lbl-out", "allowed only" },
                            { "lbl-human", "hold \194\183 release" },
                            { "lbl-konnect", "config \194\183 telemetry" } }) do
      assert.is_truthy(page:find('id="' .. pair[1] .. '"', 1, true),
                       "the map should carry the edge label " .. pair[1])
      assert.is_truthy(page:find(">" .. pair[2] .. "</text>", 1, true),
                       "the edge label should read " .. pair[2])
    end

    -- 5. the Konnect edge hanging off the Kong box bottom centre and the
    --    Human edge rising from the Vard chip. The second lane grew the viewBox
    --    and the headroom went in at the top, so the human
    --    edge now stops at 70 rather than 90 and its label has a 40 unit gap
    --    to sit in instead of a 20 unit one.
    assert.is_truthy(page:find('viewBox="0 -20 1200 580"', 1, true))
    assert.is_nil(page:find('viewBox="0 0 1200 560"', 1, true))
    assert.is_truthy(page:find('id="route-konnect" class="edge control" d="M525,430 V466"', 1, true))
    assert.is_truthy(page:find('d="M578,200 V70"', 1, true))
    assert.is_nil(page:find('d="M578,200 V90"', 1, true))
    -- the Human approver node and the two labels that live under it
    assert.is_truthy(page:find('<rect x="483" y="-6" width="190" height="76" rx="10"/>', 1, true))
    assert.is_truthy(page:find('<circle cx="483" cy="-6" r="10"/>', 1, true))
    assert.is_truthy(page:find(
      '<text id="lbl-human"   class="edgelbl" x="570" y="94" text-anchor="end">' ..
      "hold \194\183 release</text>", 1, true))
    assert.is_truthy(page:find(
      '<text id="rate-human"   class="ratelbl" x="586" y="94" text-anchor="start">', 1, true))
    assert.is_truthy(page:find('d="M210,228 H578"', 1, true))
    assert.is_truthy(page:find('d="M578,228 H920"', 1, true))

    -- 4. idle edges read as wires, and the Kong box labels are text, not black
    assert.is_truthy(page:find(".kongbox .t{fill:var(--pc-text-muted)", 1, true))
    assert.is_truthy(page:find(".kongbox .cap{fill:var(--pc-text-muted)", 1, true))
    assert.is_nil(page:find("#2a3342", 1, true))

    -- 6. no idle tour. The map moves for real traffic and for nothing else,
    -- so a quiet gateway looks quiet rather than looking precanned.
    assert.is_nil(page:find("ghost", 1, true))
    assert.is_nil(page:find("GHOST", 1, true))

    -- 7. the labelled last-decision readout and the hover hint beside it
    assert.is_truthy(page:find('<span class="k">Last decision</span>', 1, true))
    assert.is_truthy(page:find('<span class="v" id="mapHint">none yet</span>', 1, true))
    -- counters can outlive the events that produced them, and the readout says so
    assert.is_truthy(page:find(
      'hint.textContent = (calls + c.observe) > 0 ? "none since load" : "none yet";', 1, true))
    -- The hover hint left the header and the score left the readout text:
    -- both are checked in the hierarchy block below.
    assert.is_nil(page:find(">hover a node to inspect</span>", 1, true))
    assert.is_nil(page:find('class="maphint"', 1, true))
    assert.is_truthy(page:find(
      "${row.tool} \194\183 ${shadow ? \"would \" + tier : tier}", 1, true))
  end)

  it("ships the evidence layer: arguments, scores, policy and pending detail", function()
    local page = UI.page(UI_CONF)

    -- 1. every panel carries its one sentence subtitle, verbatim
    for _, sub in ipairs({
      "OWASP Agentic and LLM Top 10 categories touched, click to filter",
      "newest first, click a row to open the call",
      "held at the gateway until a human decides",
      "first match wins, highlighted on every decision",
    }) do
      assert.is_truthy(page:find(sub, 1, true), "the page should carry the subtitle: " .. sub)
    end
    -- The subtitles are trimmed to the four panels that still are panels: the
    -- ledger is an unboxed strip and the blast radius is a readout in the map
    -- header, and neither needs a sentence explaining that it is a number.
    local subs = 0
    for _ in page:gmatch('class="subh"') do subs = subs + 1 end
    assert.equal(4, subs)
    assert.is_nil(page:find('<p class="subh">every governed call', 1, true))
    assert.is_nil(page:find("score of the last decision, 0 to 100", 1, true))

    -- 2. the static OWASP table: seven ids, each with a title and a sentence,
    --    plus the clickable chips and the "all" chip that clears the filter
    for id, title in pairs({
      ASI01 = "Agent Goal Hijack",
      ASI02 = "Tool Misuse and Exploitation",
      ASI03 = "Identity and Privilege Abuse",
      ASI09 = "Human-Agent Trust Exploitation",
      ASI10 = "Rogue Agents",
      LLM01 = "Prompt Injection",
      LLM06 = "Excessive Agency",
    }) do
      assert.is_truthy(page:find(id .. ": [\"" .. title .. "\"", 1, true),
                       "the OWASP table should carry " .. id .. " " .. title)
    end
    assert.is_truthy(page:find("const OWASP = {", 1, true))
    assert.is_truthy(page:find("function setTagFilter(", 1, true))
    assert.is_truthy(page:find("function renderOwaspLine()", 1, true))
    assert.is_truthy(page:find('data-tag=""', 1, true))    -- the all chip
    assert.is_truthy(page:find('>All<span class="n">', 1, true))
    assert.is_truthy(page:find(".tag.on{background:var(--pc-accent);", 1, true))

    -- 3. the policy panel, its header meta and the three second match flash
    assert.is_truthy(page:find('id="policy"', 1, true))
    assert.is_truthy(page:find('id="policyMeta"', 1, true))
    assert.is_truthy(page:find("function renderPolicy()", 1, true))
    assert.is_truthy(page:find("function highlightRule(ev)", 1, true))
    assert.is_truthy(page:find("snap.policy_meta", 1, true))
    assert.is_truthy(page:find("Number(ev.rule_index)", 1, true))
    assert.is_truthy(page:find('classList.remove("hit"), 3000)', 1, true))
    assert.is_truthy(page:find("tr.prule.hit td{background:var(--pc-accent-soft)", 1, true))
    assert.is_truthy(page:find("@keyframes ruleFlash", 1, true))
    assert.is_truthy(page:find("default_tier", 1, true))
    assert.is_truthy(page:find("on_missing_path", 1, true))

    -- 4. a row leads somewhere, and it has an affordance of its own. The drawer
    --    replaced the inline expansion and is checked in its own block below;
    --    what stays here is the evidence itself.
    assert.is_truthy(page:find("tbody tr.row{cursor:pointer}", 1, true))
    assert.is_truthy(page:find('class="opn"', 1, true))
    assert.is_truthy(page:find("ev.score_components", 1, true))
    assert.is_truthy(page:find("ev.args_truncated", 1, true))
    assert.is_truthy(page:find("ev.environment_label", 1, true))
    assert.is_truthy(page:find("function componentBars(c)", 1, true))
    for _, k in ipairs({ "reversibility", "environment", "fanout", "taint" }) do
      assert.is_truthy(page:find('"' .. k .. '"', 1, true),
                       "the score breakdown should name the " .. k .. " component")
    end

    -- 5. the pending card countdown, the amber header pulse and the two
    --    second outcome before the card leaves
    assert.is_truthy(page:find("function fmtLeft(ms)", 1, true))
    assert.is_truthy(page:find('"expires in "', 1, true))
    assert.is_truthy(page:find("rec.expires_at", 1, true))
    assert.is_truthy(page:find("const RETIRE_MS = 2000", 1, true))
    assert.is_truthy(page:find("function markOutcome(el, outcome)", 1, true))
    assert.is_truthy(page:find('classList.toggle("pulse", state.pending.length > 0)', 1, true))
    assert.is_truthy(page:find("@keyframes amberHead", 1, true))
    assert.is_truthy(page:find("@keyframes cardIn", 1, true))

    -- 6. the mode toast and the header pill flash
    assert.is_truthy(page:find('id="toast"', 1, true))
    assert.is_truthy(page:find("function showToast(label, html)", 1, true))
    assert.is_truthy(page:find("function flashPill()", 1, true))
    assert.is_truthy(page:find("(Konnect sync)", 1, true))
    assert.is_truthy(page:find("@keyframes pillFlash", 1, true))

    -- 7. the 60 s stacked sparkline under the ledger
    assert.is_truthy(page:find('id="spark"', 1, true))
    assert.is_truthy(page:find('id="sparkCap"', 1, true))
    assert.is_truthy(page:find("const SPARK_S = 60", 1, true))
    assert.is_truthy(page:find("function renderSpark()", 1, true))
    assert.is_truthy(page:find('const SPARK_STACK = ["allow", "hold", "deny", "observe"]', 1, true))
    -- The blast readout is in the map header, so it comes first, then the
    -- ledger strip, then the sparkline at the right end of that strip.
    local ledger = page:find('id="c-calls"', 1, true)
    local spark  = page:find('id="spark"', 1, true)
    local blast  = page:find('id="blastRow"', 1, true)
    assert.is_true(blast < ledger and ledger < spark)

    -- 8. the three empty states, verbatim
    assert.is_truthy(page:find("Waiting for the first call.", 1, true))
    assert.is_truthy(page:find("No calls are waiting.", 1, true))
    assert.is_truthy(page:find(
      "No policy snapshot yet (the gateway writes one on its first decision).", 1, true))
    assert.is_nil(page:find("No pending approvals.", 1, true))

    -- 9. the blast radius hover breakdown
    assert.is_truthy(page:find('id="blastBd"', 1, true))
    assert.is_truthy(page:find("function renderBlastBreakdown()", 1, true))
    assert.is_truthy(page:find("Score components", 1, true))

    -- 10. the layout: map full width and still capped in height, one 2fr/1fr
    --     grid under it, then full width bands. The decisions table lost its
    --     inner scroll, which is asserted in its own block.
    assert.is_truthy(page:find(".hero{display:grid;grid-template-columns:1fr", 1, true))
    assert.is_truthy(page:find("@media(min-width:1281px){.hero{grid-template-columns:3fr 1fr}}", 1, true))
    assert.is_truthy(page:find('<section class="panel full">', 1, true))
    -- The viewBox grew from 460 to 560 units for the second lane, and then
    -- to 580, so the cap grew with it twice: at 38vh the map's 10 unit labels
    -- would have rendered at about 7 px on a 1600x1000 recording.
    assert.is_truthy(page:find("max-height:48vh", 1, true))
    assert.is_nil(page:find("max-height:46vh", 1, true))
    assert.is_nil(page:find("max-height:34vh", 1, true))
    local grid = page:find('class="hero"', 1, true)
    local pend = page:find('id="approvals"', 1, true)
    local pol  = page:find('id="policy"', 1, true)
    local dec  = page:find('id="stream"', 1, true)
    assert.is_true(grid < pend and pend < pol and pol < dec)

    -- 11. the word is banned. `undefined` still appears in the source, as the
    --     guard that keeps it off the screen, so the rendered check for it is
    --     the headless browser run rather than this one.
    assert.is_nil(page:lower():find(BANNED, 1, true))
  end)

  it("ships the detail drawer and the full width layout", function()
    local page = UI.page(UI_CONF)

    -- 1. no height cap on the two panels the owner could not read, and the
    --    map keeps its own. The page scrolls instead.
    assert.is_truthy(page:find(".tablewrap{overflow-x:auto}", 1, true))
    assert.is_nil(page:find("max-height:156px", 1, true))
    assert.is_nil(page:find("max-height:168px", 1, true))
    assert.is_truthy(page:find("max-height:48vh", 1, true))
    -- and the row buffer is sixty, because every row is on the page now
    assert.is_truthy(page:find("const ROW_CAP   = 60", 1, true))

    -- 2. the layout: ledger and pending in the one grid row, tag rollup,
    --    policy and decisions each full width under it
    local grid   = page:find('class="hero"', 1, true)
    local ledger = page:find('id="c-calls"', 1, true)
    local pend   = page:find('id="approvals"', 1, true)
    local tags   = page:find('id="tagRollup"', 1, true)
    local pol    = page:find('id="policy"', 1, true)
    local dec    = page:find('id="stream"', 1, true)
    assert.is_true(grid < ledger and ledger < pend and pend < tags
                   and tags < pol and pol < dec)
    -- the tag rollup, the policy and the decisions are full width bands, and
    -- made the first two collapsible, so two of the three carry `sect` too.
    local bands = 0
    for _ in page:gmatch('<section class="panel full') do bands = bands + 1 end
    assert.equal(3, bands)

    -- 3. the policy is a table now, one row per rule, and the matched row
    --    still flashes
    assert.is_truthy(page:find('<table class="ptable">', 1, true))
    assert.is_truthy(page:find('class="policywrap"', 1, true))
    assert.is_truthy(page:find('<tr class="prule" data-i=', 1, true))
    assert.is_truthy(page:find("tr.prule.hit td{background:var(--pc-accent-soft)", 1, true))
    for _, head in ipairs({ ">Tool</th>", ">When</th>", ">Tier</th>",
                            ">Tags</th>", ">Reason</th>" }) do
      assert.is_truthy(page:find(head, 1, true), "the policy table should have a " .. head)
    end
    -- the rule list no longer scrolls inside itself, so nothing scrolls it
    assert.is_nil(page:find("function scrollRuleIntoView", 1, true))

    -- 4. the drawer, and the inline expansion it replaced is gone
    for _, id in ipairs({ "drawer", "scrim", "drawerBody", "drawerTool",
                          "drawerMeta", "drawerClose" }) do
      assert.is_truthy(page:find('id="' .. id .. '"', 1, true),
                       "the page should carry the drawer element " .. id)
    end
    assert.is_truthy(page:find('<aside class="drawer"', 1, true))
    assert.is_truthy(page:find('role="dialog" aria-modal="true"', 1, true))
    assert.is_truthy(page:find("min-width:560px", 1, true))
    assert.is_truthy(page:find("height:100vh", 1, true))
    assert.is_truthy(page:find("function openDrawer(tr)", 1, true))
    assert.is_truthy(page:find("function closeDrawer()", 1, true))
    assert.is_truthy(page:find("function moveDrawer(delta)", 1, true))
    assert.is_truthy(page:find("function renderDrawer()", 1, true))
    assert.is_truthy(page:find('e.key === "Escape"', 1, true))
    assert.is_truthy(page:find('e.key === "ArrowDown"', 1, true))
    assert.is_truthy(page:find('e.key === "ArrowUp"', 1, true))
    -- the row the drawer is showing stays highlighted
    assert.is_truthy(page:find("tbody tr.row.sel{background:var(--pc-surface-raised);", 1, true))
    -- the five sections
    for _, s in ipairs({ 'sec("Request"', 'sec("Response"',
                         'sec("Decision"', 'sec("Approval"' }) do
      assert.is_truthy(page:find(s, 1, true), "the drawer should render " .. s)
    end
    -- inline expansion markers are absent
    for _, gone in ipairs({ "function toggleRow", "function detailHtml",
                            'class="caret"', 'class="detail"', "tr.detail>td",
                            ".det{display:grid" }) do
      assert.is_nil(page:find(gone, 1, true), "the inline expansion should be gone: " .. gone)
    end

    -- 5. response events fill the drawer and the row indicator, and nothing
    --    else. They are never counted and never animated.
    assert.is_truthy(page:find('ev.kind === "response"', 1, true))
    assert.is_truthy(page:find("function applyResponse(ev)", 1, true))
    assert.is_truthy(page:find("state.responses.set(key, ev)", 1, true))
    assert.is_truthy(page:find("Number(ev.for_seq)", 1, true))
    assert.is_truthy(page:find("function paintResponseCell(tr)", 1, true))
    assert.is_truthy(page:find("r.body_truncated === true", 1, true))
    assert.is_truthy(page:find("r.latency_ms", 1, true))
    assert.is_truthy(page:find("written by Vard", 1, true))
    assert.is_truthy(page:find("from the tool server", 1, true))
    assert.is_truthy(page:find("Not captured yet.", 1, true))
    -- an sse hold never writes a response event, so the empty state settles
    -- into a statement after thirty seconds rather than waiting forever
    assert.is_truthy(page:find("const RESP_GRACE_MS = 30000", 1, true))
    assert.is_truthy(page:find("function respWaitText(row)", 1, true))
    assert.is_truthy(page:find("function tickResponseWait()", 1, true))
    assert.is_truthy(page:find('id="respNone"', 1, true))
    assert.is_truthy(page:find("Not captured. Nothing wrote a response event", 1, true))
    -- a released block hold's latency contains the human wait, and says so
    assert.is_truthy(page:find("state.waits.set(ev.approval_id", 1, true))
    assert.is_truthy(page:find(" s waiting for approval)", 1, true))
    -- the request envelope, with the arguments merged back under params
    assert.is_truthy(page:find("function requestView(row)", 1, true))
    assert.is_truthy(page:find("p.arguments = parsed", 1, true))
    assert.is_truthy(page:find("JSON-RPC in", 1, true))
    -- and the response body is escaped like everything else off the wire
    assert.is_truthy(page:find("`<pre>${esc(text)}</pre>`", 1, true))
    -- the x-vard headers the call answered with, under the body, guarded so an
    -- event without the field renders no block rather than an empty one
    assert.is_truthy(page:find("function headersBlock(r)", 1, true))
    assert.is_truthy(page:find('<div class="dsub">Headers</div>', 1, true))
    assert.is_truthy(page:find(
      'if (!h || typeof h !== "object" || Array.isArray(h)) return "";', 1, true))
    assert.is_truthy(page:find('String(k).indexOf("x-vard-") === 0', 1, true))
    assert.is_truthy(page:find("if (!names.length) return \"\";", 1, true))
    assert.is_truthy(page:find("head + body + headersBlock(r)", 1, true))
    -- and they are escaped and laid out like the status and latency above them
    assert.is_truthy(page:find("function dl(rows, cls)", 1, true))
    assert.is_truthy(page:find(".dsec dl.hdrs dt{font-family:var(--pc-mono)}", 1, true))

    -- 6. the verified OWASP links, on the chips, the rows, the drawer and the
    --    policy table. These three URLs were checked with a fetch.
    assert.is_truthy(page:find(
      "https://genai.owasp.org/llmrisk/llm01-prompt-injection/", 1, true))
    assert.is_truthy(page:find(
      "https://genai.owasp.org/llmrisk/llm062025-excessive-agency/", 1, true))
    assert.is_truthy(page:find(
      "https://genai.owasp.org/resource/owasp-top-10-for-agentic-applications-for-2026/",
      1, true))
    assert.is_truthy(page:find("function owaspUrl(id)", 1, true))
    assert.is_truthy(page:find("function owaspTitle(id)", 1, true))
    assert.is_truthy(page:find("function tagLink(id, cls)", 1, true))
    assert.is_truthy(page:find('target="_blank" ', 1, true))
    assert.is_truthy(page:find('rel="noopener"', 1, true))
    -- the four places a tag appears all go through the link builders
    assert.is_truthy(page:find('class="tref"', 1, true))          -- the chip
    assert.is_truthy(page:find('<td class="rowtag">${tagLinks(row.tags)}', 1, true))
    assert.is_truthy(page:find('["Tags", tagLinks(row.tags), true]', 1, true))
    assert.is_truthy(page:find('<td class="ptags">${tagLinks(splitList(r.tags))}', 1, true))
    -- the chip is still a button, so clicking it still filters
    assert.is_truthy(page:find('button.tsel', 1, true))
    assert.is_truthy(page:find('data-tag=""', 1, true))
  end)

  it("degrades when the gateway has not written the optional event fields", function()
    local page = UI.page(UI_CONF)
    -- Every new field is read behind a guard, so a gateway that has not been
    -- that does not write them renders one line less rather than the
    -- word undefined.
    assert.is_truthy(page:find("function hasComponents(c)", 1, true))
    assert.is_truthy(page:find("This gateway has not reported a score breakdown yet.", 1, true))
    assert.is_truthy(page:find("This gateway has not reported the call arguments yet.", 1, true))
    assert.is_truthy(page:find("waiting for the gateway", 1, true))
    assert.is_truthy(page:find("Array.isArray(snap.policy)", 1, true))
    assert.is_truthy(page:find("function msTime(v)", 1, true))
  end)

  it("ships the hierarchy, restraint and light theme", function()
    local page = UI.page(UI_CONF)

    -- 1. the ground is flat: no hairline grid, no glow orb, no lime rule under
    --    the header. One border under the header is the only rule left.
    assert.is_nil(page:find("body::before", 1, true))
    assert.is_nil(page:find("body::after", 1, true))
    assert.is_nil(page:find("header.top::after", 1, true))
    assert.is_nil(page:find("background-size:40px 40px", 1, true))
    assert.is_nil(page:find("radial-gradient(50% 50% at 50% 50%", 1, true))
    assert.is_truthy(page:find("border-bottom:1px solid var(--pc-border);\n}", 1, true))

    -- 2. hierarchy. The map and the queue share one hero grid, the ledger is
    --    an unboxed strip under the map, and the blast radius is a readout in
    --    the map header rather than a panel of its own.
    assert.is_truthy(page:find('<div class="hero">', 1, true))
    assert.is_truthy(page:find('<div class="hero-l">', 1, true))
    assert.is_truthy(page:find('<div class="hero-r">', 1, true))
    assert.is_truthy(page:find('<div class="ledgerstrip"', 1, true))
    assert.is_nil(page:find('<div class="counters">', 1, true))
    assert.is_nil(page:find('<div class="blast">', 1, true))
    assert.is_nil(page:find('id="blastWhat"', 1, true))
    -- the ledger strip is inside the map column, before the queue
    local strip = page:find('class="ledgerstrip"', 1, true)
    local herol = page:find('<div class="hero-l">', 1, true)
    local heror = page:find('<div class="hero-r">', 1, true)
    assert.is_true(herol < strip and strip < heror)
    -- Present mode keeps the four headline numbers and gives the map the
    -- height.
    assert.is_truthy(page:find(":root.present .sect{display:none}", 1, true))
    assert.is_truthy(page:find(":root.present .ctr.extra{display:none}", 1, true))
    assert.is_truthy(page:find(":root.present .spark{display:none}", 1, true))
    assert.is_truthy(page:find(":root.present #map{max-height:none;min-height:580px}", 1, true))
    assert.is_nil(page:find(":root.stage ", 1, true))
    local extras = 0
    for _ in page:gmatch('class="ctr [a-z]+ extra"') do extras = extras + 1 end
    assert.equal(3, extras)

    -- 3. type. One display face for the product name, the section titles and
    --    the counters; mono only for identifiers and payloads.
    assert.is_truthy(page:find("family=Space+Grotesk:wght@400;500;600", 1, true))
    assert.is_truthy(page:find("display=swap", 1, true))
    assert.is_truthy(page:find('--pc-display:"Space Grotesk",ui-sans-serif,system-ui', 1, true))
    assert.is_truthy(page:find(".panel-h h2{font-family:var(--pc-display);font-size:15px;font-weight:500", 1, true))
    assert.is_truthy(page:find(".ctr .v{font-family:var(--pc-display)", 1, true))
    assert.is_truthy(page:find(".mark h1{font-family:var(--pc-display)", 1, true))
    -- no all caps anywhere, and no small caps tracking
    assert.is_nil(page:find("text-transform:uppercase", 1, true))
    assert.is_nil(page:find("letter-spacing:.06em", 1, true))
    assert.is_nil(page:find("letter-spacing:.08em", 1, true))
    -- verdicts are read, not shouted
    assert.is_truthy(page:find("function cap(s)", 1, true))
    assert.is_truthy(page:find('"Would deny" : "Would hold"', 1, true))
    assert.is_nil(page:find("tier.toUpperCase()", 1, true))

    -- 4. colour. The counters lost their coloured left borders for a dot, and
    --    the lime brand spark is on the logo mark and nowhere else.
    assert.is_nil(page:find("border-left:2px solid", 1, true))
    assert.is_truthy(page:find(".ctr .k i{flex:none;width:6px;height:6px;border-radius:50%", 1, true))
    assert.is_truthy(page:find(".ctr.allow .k i{background:var(--pc-allow)}", 1, true))
    local limes = 0
    for _ in page:gmatch("var%(%-%-pc%-brand%-lime%)") do limes = limes + 1 end
    assert.equal(1, limes)
    assert.is_nil(page:find("limerule", 1, true))

    -- 5 and 6. Two header toggles, both plain buttons with aria-pressed, both
    --    persisted, and a theme chosen before the first paint.
    assert.is_truthy(page:find('id="presentBtn" aria-pressed="false"', 1, true))
    assert.is_truthy(page:find(">Present</button>", 1, true))
    -- the tooltip says what the button does and when to reach for it
    assert.is_truthy(page:find(
      'title="Presentation layout: hides the evidence panels and enlarges ' ..
      'the request path. Use it when someone else is watching."', 1, true))
    assert.is_nil(page:find("stageBtn", 1, true))
    assert.is_truthy(page:find('id="themeBtn" aria-pressed="false"', 1, true))
    assert.is_truthy(page:find('<svg class="sun"', 1, true))
    assert.is_truthy(page:find('<svg class="moon"', 1, true))
    assert.is_truthy(page:find("function applyTheme(t)", 1, true))
    assert.is_truthy(page:find("function applyPresent(on)", 1, true))
    assert.is_truthy(page:find("function initChrome()", 1, true))
    assert.is_truthy(page:find('lsSet("pc.theme", next)', 1, true))
    assert.is_truthy(page:find('lsSet("pc.present", on ? "1" : "0")', 1, true))
    -- The old key is still read when the new one has never been written,
    -- so a viewer who had Stage on keeps Present on.
    assert.is_truthy(page:find("function presentPref()", 1, true))
    assert.is_truthy(page:find('const now = lsGet("pc.present");', 1, true))
    assert.is_truthy(page:find('return (now === null ? lsGet("pc.stage") : now) === "1";', 1, true))
    assert.is_truthy(page:find('var p = window.localStorage.getItem("pc.present");', 1, true))
    assert.is_truthy(page:find(
      'if (p === null) p = window.localStorage.getItem("pc.stage");', 1, true))
    assert.is_truthy(page:find('lsSet("pc.sect." + name', 1, true))
    assert.is_truthy(page:find('(prefers-color-scheme: light)', 1, true))
    assert.is_truthy(page:find('d.setAttribute("data-theme", t)', 1, true))

    -- both token sets, complete, and neither of them inside a media query
    assert.is_truthy(page:find(':root,:root[data-theme="dark"]{', 1, true))
    assert.is_truthy(page:find(':root[data-theme="light"]{', 1, true))
    for _, token in ipairs({ "--pc-ground", "--pc-surface", "--pc-border", "--pc-text",
                             "--pc-accent", "--pc-allow", "--pc-deny", "--pc-hold",
                             "--pc-observe", "--pc-brand-lime", "--pc-node-fill",
                             "--pc-chip-fill", "--pc-chip-core-fill", "--pc-kongbox-fill",
                             "--pc-edge-idle", "--pc-konnect-dim", "--pc-code-bg",
                             "--pc-track", "--pc-scrim", "--pc-hairline", "--pc-hover",
                             "--pc-halo-rest", "--pc-halo-active" }) do
      local n = 0
      for _ in page:gmatch(token:gsub("%-", "%%-") .. ":") do n = n + 1 end
      assert.is_true(n >= 2, "both themes should define " .. token .. ", found " .. n)
    end
    -- the light verdicts, darkened until they clear 4.5:1 on white
    assert.is_truthy(page:find("--pc-allow:#0d7d44; --pc-deny:#c8102e; --pc-hold:#9a5a00", 1, true))
    assert.is_truthy(page:find("--pc-accent:#1155cb", 1, true))
    assert.is_truthy(page:find("--pc-ground:#f6f7f9; --pc-surface:#ffffff", 1, true))
    assert.is_truthy(page:find("--pc-border:#dfe3e8", 1, true))
    -- halos are quieter on white
    assert.is_truthy(page:find("--pc-halo-rest:.09; --pc-halo-active:.42", 1, true))
    -- the map reads in both themes: every fill and stroke is a token
    assert.is_truthy(page:find(".node rect{fill:var(--pc-node-fill);stroke:var(--pc-node-stroke)", 1, true))
    assert.is_truthy(page:find(".chip rect{fill:var(--pc-chip-fill);stroke:var(--pc-chip-stroke)", 1, true))
    assert.is_truthy(page:find(".kongbox rect{fill:var(--pc-kongbox-fill)", 1, true))
    assert.is_truthy(page:find('fill="var(--pc-allow)"/></marker>', 1, true))
    assert.is_truthy(page:find('fill="var(--pc-edge-idle)"/></marker>', 1, true))
    assert.is_truthy(page:find('fill="var(--pc-border)"/>`', 1, true))     -- the spark baseline
    assert.is_truthy(page:find('allow: "var(--pc-allow)"', 1, true))       -- packets and halos
    -- no colour is left hard coded in the script
    for _, hex in ipairs({ '"#34e08a"', '"#ff5c5c"', '"#ffb020"', '"#8b98a6"',
                           '"#3d8bff"', '"#6aa8ff"', '"#ccff00"', '"#2f5488"',
                           '"#3b4656"', '"#222935"', '"#161c26"' }) do
      assert.is_nil(page:find(hex, 1, true), "the script should paint in tokens, not " .. hex)
    end

    -- 2 again. Tag rollup and Policy are collapsible, and say one line about
    --    themselves while folded.
    for _, id in ipairs({ "sec-tags", "sec-policy", "tagsSum", "policySum", "tagsBody" }) do
      assert.is_truthy(page:find('id="' .. id .. '"', 1, true),
                       "the page should carry the element " .. id)
    end
    assert.is_truthy(page:find('<button type="button" class="disc" aria-expanded="true"', 1, true))
    assert.is_truthy(page:find(".sect.closed .sect-b{display:none}", 1, true))
    assert.is_truthy(page:find(".sect.closed .csum{display:block}", 1, true))
    assert.is_truthy(page:find("function tagSummary()", 1, true))
    assert.is_truthy(page:find("function policySummary()", 1, true))
    assert.is_truthy(page:find('" categories") +', 1, true))
    assert.is_truthy(page:find('", first match wins"', 1, true))

    -- 7. the hover hint is the hover panel's own empty state, once
    assert.is_truthy(page:find('<div class="hoverpanel hint" id="hoverPanel"', 1, true))
    assert.is_truthy(page:find("Hover a node to inspect it.", 1, true))
    assert.is_truthy(page:find('HOVER_PANEL.classList.remove("hint")', 1, true))
    assert.is_nil(page:find("maphint", 1, true))
    -- and the caption sentence stays
    assert.is_truthy(page:find('<p class="mapcap">', 1, true))
  end)

  it("ships the AI Gateway lane", function()
    local page = UI.page(UI_CONF)

    -- 1. two named lanes inside the Kong box, on their own rows of chips
    assert.is_truthy(page:find('<text x="310" y="186" class="lane">Agent Gateway (MCP)</text>', 1, true))
    assert.is_truthy(page:find('<text x="310" y="286" class="lane">AI Gateway (LLM)</text>', 1, true))
    assert.is_truthy(page:find('<rect x="290" y="110" width="470" height="320" rx="10"/>', 1, true))
    assert.is_truthy(page:find(".kongbox .lane{fill:var(--pc-text-muted)", 1, true))

    -- the top lane keeps its four chips, the bottom lane gets three
    for _, id in ipairs({ "chip-keyauth", "chip-acl", "chip-vard", "chip-proxy",
                          "chip-llm-keyauth", "chip-llm-acl", "chip-aiproxy" }) do
      assert.is_truthy(page:find('id="' .. id .. '"', 1, true),
                       "the map should carry the chip " .. id)
    end
    -- the AI lane's own chip is a core chip, and it is the same plugin in its
    -- observer role: the vard name, the vard priority, and a subtitle that says
    -- it watches rather than decides. ai-proxy is not named on the map any more;
    -- it still runs on the offline profiles, and REFERENCE.md says so.
    assert.is_truthy(page:find('<g class="chip core" id="chip-aiproxy">', 1, true))
    assert.is_truthy(page:find('<text x="578" y="320" text-anchor="middle">vard</text>', 1, true))
    assert.is_truthy(page:find('<text x="578" y="333" text-anchor="middle" class="pri">825</text>', 1, true))
    assert.is_truthy(page:find(">observes</text>", 1, true))
    assert.is_nil(page:find(">ai-proxy</text>", 1, true))
    assert.is_nil(page:find('class="pri">770</text>', 1, true))

    -- 2. the Model provider node, under the tool server, on the right
    assert.is_truthy(page:find('<g class="node" id="node-model">', 1, true))
    assert.is_truthy(page:find('<rect x="920" y="290" width="210" height="76" rx="10"/>', 1, true))
    assert.is_truthy(page:find(">Model provider</text>", 1, true))
    assert.is_truthy(page:find(">Claude \194\183 Gemini \194\183 GPT</text>", 1, true))
    -- the mono line names where the keys live now. It is one line inside a
    -- 210 unit box: the longer "via Kong AI Gateway 2.0 + keys held by Kong"
    -- measured 258 units and spilled 24 units past the node on both sides.
    assert.is_truthy(page:find(">keys held by Kong AI Gateway 2.0</text>", 1, true))
    -- and its halo and hit rect, so it hovers like every other node
    assert.is_truthy(page:find(
          '<rect class="halo" x="920" y="290" width="210" height="76" rx="10" filter="url(#pc-halo)"/>', 1, true))
    assert.is_truthy(page:find('<rect class="hit" x="914" y="284" width="222" height="88"/>', 1, true))

    -- 3. the agent feeds both lanes
    assert.is_truthy(page:find(
          '<path id="route-llm-in"  class="edge"           d="M125,266 V318 Q125,328 135,328 H578"/>', 1, true))
    assert.is_truthy(page:find(
          '<path id="route-llm-out" class="edge"           d="M578,328 H920" marker-end="url(#arw-idle)"/>', 1, true))
    assert.is_truthy(page:find('id="arrow-llm-in"', 1, true))
    assert.is_truthy(page:find('id="flash-llm-in"', 1, true))
    assert.is_truthy(page:find('id="flash-llm-out"', 1, true))
    assert.is_truthy(page:find('>chat completions</text>', 1, true))
    assert.is_truthy(page:find('id="lbl-llm-in"', 1, true))

    -- 4. eight badges, numbered in reading order
    local badges = 0
    for _ in page:gmatch('<g class="badge">') do badges = badges + 1 end
    assert.equal(8, badges)
    for n = 1, 8 do
      assert.is_truthy(page:find('text-anchor="middle">' .. n .. "</text>", 1, true),
                       "the map should carry a step badge " .. n)
    end
    -- 5 is the vard observer, 6 the model provider, 7 the human, 8 Konnect
    assert.is_truthy(page:find(
          '<circle cx="532" cy="300" r="8.5"/><text x="532" y="303.5" text-anchor="middle">5</text>', 1, true))
    assert.is_truthy(page:find(
          '<circle cx="920" cy="290" r="10"/><text x="920" y="293.5" text-anchor="middle">6</text>', 1, true))
    assert.is_truthy(page:find(
          '<circle cx="483" cy="-6" r="10"/><text x="483" y="-2.5" text-anchor="middle">7</text>', 1, true))
    assert.is_truthy(page:find(
          '<circle cx="425" cy="466" r="10"/><text x="425" y="469.5" text-anchor="middle">8</text>', 1, true))

    -- 5. the caption's new clause
    assert.is_truthy(page:find(
      "The same agent reaches its model through the AI Gateway lane, where " ..
      "the vard observer meters the tokens and Kong AI Gateway 2.0 holds the " ..
      "models and the provider keys.", 1, true))

    -- 6. the --pc-model token, in both theme blocks, and nothing hard coded
    local dark = page:match(':root,:root%[data%-theme="dark"%]{(.-)}')
    local light = page:match(':root%[data%-theme="light"%]{(.-)}')
    assert.is_truthy(dark and dark:find("--pc-model:#a78bfa;", 1, true),
                     "the dark theme should define --pc-model")
    assert.is_truthy(light and light:find("--pc-model:#6b46c1;", 1, true),
                     "the light theme should define --pc-model")
    assert.is_nil(page:find('"#a78bfa"', 1, true))
    assert.is_nil(page:find('"#6b46c1"', 1, true))
    assert.is_truthy(page:find('model: "var(--pc-model)"', 1, true))
    assert.is_truthy(page:find('fill="var(--pc-model)"/></marker>', 1, true))
    assert.is_truthy(page:find('<marker id="arw-model"', 1, true))
    assert.is_truthy(page:find(".node.flash-model rect,.chip.flash-model rect{stroke:var(--pc-model)}", 1, true))

    -- 7. edge weight and rate for both legs of the model edge
    assert.is_truthy(page:find('id="rate-llm-in"', 1, true))
    assert.is_truthy(page:find('id="rate-llm-out"', 1, true))
    assert.is_truthy(page:find('llmin:   { path: $("route-llm-in")', 1, true))
    assert.is_truthy(page:find('llmout:  { path: $("route-llm-out")', 1, true))
    assert.is_truthy(page:find("const llmIn = edgeRate(EDGE.llmin);", 1, true))
    assert.is_truthy(page:find("const llmOut = edgeRate(EDGE.llmout);", 1, true))
    assert.is_truthy(page:find('model: "arw-model"', 1, true))

    -- 8. hover panels on the vard observer and on the Model provider
    assert.is_truthy(page:find('case "aiproxy": return {', 1, true))
    assert.is_truthy(page:find('case "model": return {', 1, true))
    assert.is_truthy(page:find('case "llmkeyauth": return {', 1, true))
    assert.is_truthy(page:find('case "llmacl": return {', 1, true))
    assert.is_truthy(page:find("function providerRows()", 1, true))
    -- the observer panel carries the plugin's own priority, and both AI-lane
    -- panels say where the provider keys actually live now
    assert.is_truthy(page:find('title: "vard", role: "kong plugin, observer role"', 1, true))
    assert.is_truthy(page:find('["Provider key", "held by Kong AI Gateway 2.0"]', 1, true))
    assert.is_truthy(page:find('["Keys", "held by Kong AI Gateway 2.0"]', 1, true))
    assert.is_truthy(page:find(
      'role: "via Kong AI Gateway 2.0, one route per provider"', 1, true))
    for _, label in ipairs({ '["Last model"', '["Tokens in"', '["Tokens out"',
                             '["Last latency"', '["Last status"' }) do
      assert.is_truthy(page:find(label, 1, true),
                       "the AI lane panels should carry the row " .. label)
    end
    assert.is_truthy(page:find('aiproxy:    { el: "chip-aiproxy",     color: RAW_COLOR.model }', 1, true))
    assert.is_truthy(page:find('model:      { el: "node-model",       color: RAW_COLOR.model }', 1, true))

    -- 9. the Model calls readout in the ledger strip, and Present keeps it
    for _, id in ipairs({ "llmRead", "llm-calls", "llm-in", "llm-out", "llm-model" }) do
      assert.is_truthy(page:find('id="' .. id .. '"', 1, true),
                       "the ledger strip should carry the element " .. id)
    end
    assert.is_truthy(page:find(">Model calls</div>", 1, true))
    assert.is_truthy(page:find('<div class="llmsub" id="llm-model">no model call yet</div>', 1, true))
    assert.is_truthy(page:find('m.textContent = "seen before this page loaded";', 1, true))
    -- the sparkline takes the line under eight numbers rather than a sliver of one
    assert.is_truthy(page:find(".spark{flex:1 0 100%;display:flex", 1, true))
    assert.is_truthy(page:find(".ctr.llm .k i{background:var(--pc-model)}", 1, true))
    assert.is_truthy(page:find("function renderLlm()", 1, true))
    assert.is_truthy(page:find("function group(v)", 1, true))
    -- Present mode hides the same three things it always did, and the
    -- readout is not one of them: it carries no "extra" class.
    assert.is_nil(page:find('<div class="ctr llm extra"', 1, true))
    local extras = 0
    for _ in page:gmatch('class="ctr [a-z]+ extra"') do extras = extras + 1 end
    assert.equal(3, extras)

    -- 10. the legend gains one entry and keeps the rest
    assert.is_truthy(page:find(
      '<line x1="1" y1="4" x2="25" y2="4" stroke="var(--pc-model)" stroke-width="2.5"/></svg>' ..
      "Model traffic</span>", 1, true))

    -- 11. the llm branch in applyEvent, and what it must never touch
    assert.is_truthy(page:find('if (ev.kind === "llm") {', 1, true))
    assert.is_truthy(page:find("function applyLlm(ev, seed)", 1, true))
    assert.is_truthy(page:find("applyLlm(ev, seed);", 1, true))
    local body = page:match("function applyLlm%(ev, seed%) {(.-)\n}")
    assert.is_truthy(body, "applyLlm should be one function")
    for _, forbidden in ipairs({ "state.counters", "bumpTag", "prependRow",
                                 "highlightRule", "renderDrawer", "state.tags" }) do
      assert.is_nil(body:find(forbidden, 1, true),
                    "an llm event must not touch " .. forbidden)
    end
    assert.is_truthy(body:find("state.llm.calls += 1", 1, true))
    assert.is_truthy(body:find('edgeTick("llmin")', 1, true))
    assert.is_truthy(body:find("animateModel(model)", 1, true))
    assert.is_truthy(page:find("function animateModel(model)", 1, true))
    -- the snapshot's own counters, and the graceful absence when they are gone
    assert.is_truthy(page:find("if (snap.llm && typeof snap.llm === \"object\") {", 1, true))
    assert.is_truthy(page:find("l.prompt_tokens", 1, true))
    assert.is_truthy(page:find("l.completion_tokens", 1, true))
    assert.is_truthy(page:find("llm: { calls: 0, prompt: 0, completion: 0 }", 1, true))

    -- 12. reduced motion and the reset path cover the new lane too
    assert.is_truthy(page:find("function llmPipelinePulse()", 1, true))
    assert.is_truthy(page:find("tele.llm.providers = {};", 1, true))
    assert.is_truthy(page:find("state.llm.calls = 0; state.llm.prompt = 0;", 1, true))
    assert.is_truthy(page:find("renderLlm();         /* zero model calls until the lane reports one */",
                               1, true))
  end)

  it("loads no script and no stylesheet from anywhere but Google Fonts", function()
    local page = UI.page({})
    for url in page:gmatch('src="(https?://[^"]+)"') do
      assert.is_nil(url, "the page must not load an external script: " .. url)
    end
    for url in page:gmatch('href="(https?://[^"]+)"') do
      assert.is_truthy(url:find("^https://fonts%.g"),
                       "only the optional Google Fonts link may be external: " .. url)
    end
  end)

end)
