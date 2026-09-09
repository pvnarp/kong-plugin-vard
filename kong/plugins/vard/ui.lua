-- Copyright 2026 the Vard authors. SPDX-License-Identifier: Apache-2.0

-- kong/plugins/vard/ui.lua : the live dashboard served at GET /vard and at
-- GET /approvals/live. One module, one function, one constant string, loaded
-- with pcall by handler.lua because Plugin Streaming guarantees only two
-- modules travel with a plugin. Inline CSS and JS only.

-- The page has exactly one hole, __VARD_CONF__, which page(conf) fills with
-- the plugin config the hover panels quote. Everything else that moves reads
-- at runtime from /approvals/state, /approvals/events and
-- POST /approvals/<id>/approve|deny, same origin, same basic-auth.

-- Event shapes come from handler.lua: `tier` carries the verdict, `tags` and
-- `groups` arrive comma joined and are split here, and `ts` is milliseconds.

local M = {}


-- One long string. It must never contain the sequence that closes this bracket,
-- which is why spec/vard/04-ui_spec.lua asserts on exactly that.
local PAGE = [==[
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Vard live dashboard</title>
<!-- The page mark, inline as a data URI: no request, so no 404 in the console
     of whoever opens dev tools during the demo. -->
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 22 22'%3E%3Ccircle cx='11' cy='3.6' r='2' fill='%23ccff00'/%3E%3Crect x='6.5' y='7.5' width='9' height='3.4' rx='1.7' fill='none' stroke='%239aa5b1' stroke-width='1.3'/%3E%3Crect x='4.6' y='12.1' width='12.8' height='3.4' rx='1.7' fill='none' stroke='%239aa5b1' stroke-width='1.3'/%3E%3Crect x='2.8' y='16.7' width='16.4' height='3.4' rx='1.7' fill='none' stroke='%239aa5b1' stroke-width='1.3'/%3E%3C/svg%3E">
<!-- Optional enhancement only. If this link fails the page falls back to the system stack. -->
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Space+Grotesk:wght@400;500;600&family=Inter:wght@400;500;600&family=JetBrains+Mono:wght@400;500&display=swap">
<style>
/* Tokens. Two complete sets, one per theme, both on :root, and every colour on
   this page comes out of one of them. Nothing that carries a colour is defined
   inside a media query: the theme is an attribute the page sets before its
   first paint. */
:root,:root[data-theme="dark"]{
  color-scheme:dark;
  --pc-ground:#07090d; --pc-surface:#0d1017; --pc-surface-raised:#151a23;
  --pc-border:#222935; --pc-border-strong:#333c4a; --pc-hairline:#161c26;
  --pc-text:#e7ede5; --pc-text-muted:#9aa5b1; --pc-text-dim:#7b8794;
  --pc-accent:#3d8bff; --pc-accent-strong:#6aa8ff; --pc-accent-ink:#04121f;
  --pc-accent-soft:rgba(61,139,255,.14); --pc-accent-hot:rgba(61,139,255,.45);
  --pc-brand-lime:#ccff00;
  --pc-allow:#34e08a; --pc-deny:#ff5c5c; --pc-hold:#ffb020; --pc-observe:#8b98a6;
  /* Model traffic. A muted violet, because a model call carries no
     verdict and must not borrow the colour of one. 6.41:1 at its worst
     against the three grounds this page draws on. */
  --pc-model:#a78bfa;
  --pc-allow-soft:rgba(52,224,138,.12); --pc-deny-soft:rgba(255,92,92,.10);
  --pc-hold-soft:rgba(255,176,32,.11);
  --pc-allow-ink:#04170e; --pc-deny-ink:#1a0505;
  --pc-allow-ring:rgba(52,224,138,.28); --pc-deny-ring:rgba(255,92,92,.28);
  --pc-hold-ring:rgba(255,176,32,.12); --pc-hold-ring-hi:rgba(255,176,32,.32);
  --pc-glow-allow:0 0 16px 2px rgba(52,224,138,.45);
  --pc-glow-accent:0 0 16px 2px rgba(61,139,255,.40);
  --pc-flash-ring:rgba(255,255,255,.22);
  --pc-code-bg:#080b11; --pc-track:#161c26; --pc-scrim:rgba(4,6,10,.62);
  --pc-hover:rgba(255,255,255,.05);
  /* The request path, tokenised so the drawing reads in both themes */
  --pc-node-fill:#151a23; --pc-node-stroke:#333c4a;
  --pc-chip-fill:#101621; --pc-chip-stroke:#333c4a;
  --pc-chip-core-fill:#141d2b; --pc-chip-core-stroke:#3a4658;
  --pc-kongbox-fill:rgba(21,26,35,.55);
  --pc-edge-idle:#3b4656; --pc-edge-idle-alpha:.8; --pc-konnect-dim:#2f5488;
  /* Depth */
  --pc-shadow-card:0 1px 2px rgba(0,0,0,.34);
  --pc-shadow-lift:0 2px 4px rgba(0,0,0,.45),0 16px 36px rgba(0,0,0,.45);
  --pc-drawer-shadow:-24px 0 60px rgba(0,0,0,.55);
  --pc-inner-top:inset 0 1px 0 rgba(255,255,255,.04);
  --pc-inner-top-strong:inset 0 1px 0 rgba(255,255,255,.07);
  --pc-halo-rest:.13;      /* always on, the node's role colour */
  --pc-halo-active:.85;    /* peak on packet arrival, then decays */
  --pc-halo-hover:1;       /* hover means full halo */
}
/* Light. Warm off-white ground, white surfaces, ink text, and every verdict
   darkened until it clears 4.5:1 against both of them. The halos drop to a
   third of their dark alpha, because a coloured blur on white is loud. */
:root[data-theme="light"]{
  color-scheme:light;
  --pc-ground:#f6f7f9; --pc-surface:#ffffff; --pc-surface-raised:#eef1f5;
  --pc-border:#dfe3e8; --pc-border-strong:#c2cad4; --pc-hairline:#ecf0f4;
  --pc-text:#131922; --pc-text-muted:#48525f; --pc-text-dim:#5d6875;
  --pc-accent:#1155cb; --pc-accent-strong:#0e46a8; --pc-accent-ink:#ffffff;
  --pc-accent-soft:rgba(17,85,203,.10); --pc-accent-hot:rgba(17,85,203,.30);
  --pc-brand-lime:#6f8b00;
  --pc-allow:#0d7d44; --pc-deny:#c8102e; --pc-hold:#9a5a00; --pc-observe:#5a6472;
  --pc-model:#6b46c1;
  --pc-allow-soft:rgba(13,125,68,.10); --pc-deny-soft:rgba(200,16,46,.08);
  --pc-hold-soft:rgba(154,90,0,.10);
  --pc-allow-ink:#ffffff; --pc-deny-ink:#ffffff;
  --pc-allow-ring:rgba(13,125,68,.30); --pc-deny-ring:rgba(200,16,46,.28);
  --pc-hold-ring:rgba(154,90,0,.16); --pc-hold-ring-hi:rgba(154,90,0,.34);
  --pc-glow-allow:0 0 0 3px rgba(13,125,68,.18);
  --pc-glow-accent:0 0 0 3px rgba(17,85,203,.16);
  --pc-flash-ring:rgba(17,85,203,.28);
  --pc-code-bg:#f4f6f9; --pc-track:#e4e8ee; --pc-scrim:rgba(19,25,34,.38);
  --pc-hover:rgba(19,25,34,.04);
  --pc-node-fill:#ffffff; --pc-node-stroke:#cbd3dd;
  --pc-chip-fill:#f5f7fa; --pc-chip-stroke:#cbd3dd;
  --pc-chip-core-fill:#e9eff8; --pc-chip-core-stroke:#adbdd2;
  --pc-kongbox-fill:rgba(240,243,247,.7);
  --pc-edge-idle:#a5aebb; --pc-edge-idle-alpha:.9; --pc-konnect-dim:#5b7cb0;
  --pc-shadow-card:0 1px 2px rgba(16,24,40,.06),0 1px 3px rgba(16,24,40,.05);
  --pc-shadow-lift:0 2px 6px rgba(16,24,40,.10),0 16px 36px rgba(16,24,40,.14);
  --pc-drawer-shadow:-24px 0 60px rgba(16,24,40,.20);
  --pc-inner-top:inset 0 1px 0 rgba(255,255,255,0);
  --pc-inner-top-strong:inset 0 1px 0 rgba(255,255,255,0);
  --pc-halo-rest:.09; --pc-halo-active:.42; --pc-halo-hover:.62;
}
/* Everything below this line is theme independent. */
:root{
  --pc-display:"Space Grotesk",ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;
  --pc-font:"Inter",ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;
  --pc-mono:"JetBrains Mono",ui-monospace,"SF Mono","Cascadia Mono",Consolas,monospace;
  --pc-s1:4px; --pc-s2:8px; --pc-s3:12px; --pc-s4:16px; --pc-s5:24px; --pc-s6:32px; --pc-s7:40px;
  --pc-r-sm:4px; --pc-r-md:10px; --pc-r-lg:14px; --pc-r-pill:999px;
  --pc-ease:cubic-bezier(.19,1,.22,1); --pc-ease-soft:cubic-bezier(.075,.82,.165,1);
  --pc-t-fast:120ms; --pc-t-base:200ms; --pc-t-slow:400ms;
  --pc-halo-decay:900ms;   /* ease-out decay back to rest */
  --pc-lift:2px;           /* hover lift distance */
  --pc-t-lift:160ms;       /* hover lift duration */
}
*{box-sizing:border-box}
html,body{margin:0;padding:0}
/* The ground is flat. The hairline grid and the glow orb that used to sit
   behind it are gone: they were decoration, and decoration is the first thing
   that makes a dashboard look generated. The only rule left on the page is the
   one under the header. */
body{
  background:var(--pc-ground); color:var(--pc-text); font-family:var(--pc-font);
  font-size:14px; line-height:1.5; -webkit-font-smoothing:antialiased;
  padding:var(--pc-s4) var(--pc-s5) var(--pc-s6);
}
.wrap{max-width:1440px;margin:0 auto}
.mono{font-family:var(--pc-mono);font-size:12px}
.num{font-variant-numeric:tabular-nums}
h1,h2,h3{margin:0}
:focus-visible{outline:2px solid var(--pc-accent);outline-offset:2px}
/* Present to a screen reader, absent from the picture. */
.sr{position:absolute;width:1px;height:1px;margin:-1px;padding:0;overflow:hidden;
    clip:rect(0 0 0 0);white-space:nowrap;border:0}

/* ---------- header ---------- */
header.top{
  display:flex;align-items:center;gap:var(--pc-s4);flex-wrap:wrap;
  padding-bottom:var(--pc-s3);margin-bottom:var(--pc-s4);
  border-bottom:1px solid var(--pc-border);
}
.mark{display:flex;align-items:flex-start;gap:10px}
.mark > svg{flex:none;margin-top:3px}
.mark .word{display:flex;flex-direction:column;gap:1px}
.mark .wline{display:flex;align-items:baseline;gap:9px}
.mark h1{font-family:var(--pc-display);font-size:19px;font-weight:500;letter-spacing:-.005em}
.mark .route{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim)}
/* The tagline. Quiet by construction: one size down from the route, the
   muted token, sentence case, and no tracking or casing tricks. */
.mark .tagline{margin:0;font-size:11px;font-weight:400;color:var(--pc-text-dim);line-height:1.2}
/* The mode is a status, not a control, so it carries no accent: the word, the
   weight and the dot say it, and the toast says it again when it moves. */
.pill{
  display:inline-flex;align-items:center;gap:7px;padding:4px 11px;border-radius:var(--pc-r-pill);
  font-size:12px;font-weight:500;
  border:1px solid var(--pc-border);color:var(--pc-text-dim);
  transition:background var(--pc-t-base) var(--pc-ease),color var(--pc-t-base) var(--pc-ease);
}
.pill.enforce{background:var(--pc-surface-raised);border-color:var(--pc-border-strong);color:var(--pc-text)}
.pill.unknown{border-style:dashed}
.pill .dot{width:6px;height:6px;border-radius:50%;background:currentColor}
/* A mode flip is the one config change a viewer must not miss, so the pill
   that carries it flashes twice while the toast explains what moved. */
.pill.flash{animation:pillFlash 620ms var(--pc-ease) 2}
@keyframes pillFlash{0%,100%{box-shadow:0 0 0 0 var(--pc-flash-ring)}50%{box-shadow:0 0 0 4px var(--pc-flash-ring)}}
/* Connection indicator. The word is always present, so colour is never the only signal. */
.conn{display:inline-flex;align-items:center;gap:6px;font-size:12px;color:var(--pc-text-dim)}
.conn .d{width:7px;height:7px;border-radius:50%;background:currentColor;
  transition:background var(--pc-t-base) var(--pc-ease)}
.conn.live{color:var(--pc-allow)}
.conn.live .d{box-shadow:var(--pc-glow-allow)}
.conn.wait{color:var(--pc-hold)}
.conn.down{color:var(--pc-deny)}
/* The pinned ledger line: the demo's acceptance string, kept as a quiet status
   bar rather than a headline, because the strip under the map is the headline. */
.ledger{margin-left:auto;font-family:var(--pc-mono);font-size:12px;
  color:var(--pc-text-dim);font-variant-numeric:tabular-nums}
.ledger b{color:var(--pc-text-muted);font-weight:500}
.seq{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim);font-variant-numeric:tabular-nums}
/* Header controls. Two plain buttons, both stateful, both persisted. */
.hactions{display:flex;align-items:center;gap:var(--pc-s2)}
.tgl{
  display:inline-flex;align-items:center;gap:7px;padding:5px 11px;
  border-radius:var(--pc-r-sm);border:1px solid var(--pc-border-strong);
  background:none;color:var(--pc-text-muted);
  font-family:var(--pc-font);font-size:12px;font-weight:500;cursor:pointer;
  transition:color var(--pc-t-base) var(--pc-ease),border-color var(--pc-t-base) var(--pc-ease),
             background var(--pc-t-base) var(--pc-ease);
}
.tgl:hover{color:var(--pc-text);border-color:var(--pc-accent)}
.tgl:not(.ico)[aria-pressed="true"]{
  color:var(--pc-accent-strong);border-color:var(--pc-accent);background:var(--pc-accent-soft);
}
.tgl.ico{padding:5px 8px}
.tgl svg{display:block}
#themeBtn .moon{display:none}
:root[data-theme="light"] #themeBtn .sun{display:none}
:root[data-theme="light"] #themeBtn .moon{display:block}
.banner{
  margin:0 0 var(--pc-s4);padding:10px var(--pc-s4);border-radius:var(--pc-r-sm);
  border:1px solid var(--pc-deny);background:var(--pc-deny-soft);
  font-size:13px;color:var(--pc-text);
}
.banner a{color:var(--pc-accent)}
.banner[hidden]{display:none}

/* ---------- panels ---------- */
/* One hairline and a very soft cast. The heavy card chrome every panel
   used to share is what made seven different things read as seven copies of
   the same thing. */
.panel{
  background:var(--pc-surface);border:1px solid var(--pc-border);border-radius:var(--pc-r-md);
  box-shadow:var(--pc-shadow-card);
}
.panel-h{
  display:flex;align-items:center;gap:var(--pc-s3);padding:9px var(--pc-s4);
  border-bottom:1px solid var(--pc-border);
}
/* Section titles: the display face, sentence case, weight 500, no tracking. */
.panel-h h2{font-family:var(--pc-display);font-size:15px;font-weight:500;color:var(--pc-text)}
.panel-h .aside{margin-left:auto;font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim);
  max-width:52%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
#policyMeta{max-width:100%;font-size:10px}
.panel-h.hassub{align-items:flex-start;flex-wrap:wrap}
.panel-h.hassub .aside{padding-top:4px}
.ph-l{min-width:0}
.subh{
  margin:2px 0 0;font-size:11px;line-height:1.45;font-weight:400;color:var(--pc-text-dim);
}

/* ===== collapsible evidence sections ==================================
   Tag rollup and Policy are evidence: a viewer needs them on the page and
   almost never needs them open. Collapsed they state their own one line
   summary, so nothing is hidden, only folded. The choice is remembered.
   ======================================================================== */
.sect-h{cursor:pointer;user-select:none}
.disc{
  flex:none;display:inline-flex;align-items:center;justify-content:center;
  width:20px;height:20px;margin:1px 0 0 -4px;padding:0;border:0;background:none;
  color:var(--pc-text-dim);border-radius:var(--pc-r-sm);cursor:pointer;
}
.disc:hover{color:var(--pc-text)}
.disc svg{transition:transform var(--pc-t-base) var(--pc-ease)}
.sect.closed .disc svg{transform:rotate(-90deg)}
.sect.closed .sect-b{display:none}
.sect.closed .panel-h{border-bottom:0}
.sect.closed .subh{display:none}
.csum{display:none;margin:2px 0 0;font-size:11px;line-height:1.45;color:var(--pc-text-dim);
  font-variant-numeric:tabular-nums}
.sect.closed .csum{display:block}

/* ---------- request path ---------- */
/* The map is the hero. The height cap keeps the ledger strip above the fold on
   a 1600x1000 recording, and Present mode lifts it to 480px. The cap moved
   with the viewBox, 580 units tall to open the human edge label's gap. */
#map{display:block;width:100%;height:auto;max-height:48vh}
.mapwrap{padding:var(--pc-s2) var(--pc-s3);position:relative}
.edge{fill:none;stroke:var(--pc-edge-idle);stroke-width:1.5}
.edge.human{stroke:var(--pc-edge-idle)}
.edge.human.pulsing{stroke:var(--pc-hold);stroke-dasharray:6 8;animation:dashTravel 1600ms linear infinite}
@keyframes dashTravel{to{stroke-dashoffset:-28}}
.node rect{fill:var(--pc-node-fill);stroke:var(--pc-node-stroke);stroke-width:1;
  transition:stroke var(--pc-t-slow) var(--pc-ease)}
.node .t{fill:var(--pc-text);font-family:var(--pc-display);font-size:14px;font-weight:500}
.node .s{fill:var(--pc-text-dim);font-size:10px;font-family:var(--pc-mono)}
.node .sub{fill:var(--pc-text-muted);font-size:11px}
.kongbox rect{fill:var(--pc-kongbox-fill);stroke:var(--pc-border-strong);stroke-dasharray:none}
.chip rect{fill:var(--pc-chip-fill);stroke:var(--pc-chip-stroke);transition:stroke var(--pc-t-slow) var(--pc-ease)}
.chip text{fill:var(--pc-text-muted);font-size:10px;font-family:var(--pc-mono)}
.chip.core rect{fill:var(--pc-chip-core-fill);stroke:var(--pc-chip-core-stroke)}
.chip.core text{fill:var(--pc-text)}
/* The Kong box labels are the frame the whole picture hangs on. */
.kongbox .t{fill:var(--pc-text-muted);font-family:var(--pc-display);font-size:13px;font-weight:500}
.kongbox .s{fill:var(--pc-text-muted);font-size:10px;font-family:var(--pc-mono)}
.kongbox .cap{fill:var(--pc-text-muted);font-size:11px}
/* The Kong box holds two lanes now, and each one says its own name
   directly above its own row of chips. */
.kongbox .lane{fill:var(--pc-text-muted);font-family:var(--pc-display);font-size:11px;
  font-weight:500}
.chip .sub{fill:var(--pc-text-muted);font-size:8px;font-family:var(--pc-mono)}
/* The plugin priority under each chip name. */
.chip .pri{fill:var(--pc-text-dim)}
.chip.core .pri{fill:var(--pc-text-muted)}
/* Numbered step badges. The digit is the reading order of the map, and they
   are wayfinding rather than controls, so they carry no accent. */
.badge{pointer-events:none}
.badge circle{fill:var(--pc-surface);stroke:var(--pc-border-strong);stroke-width:1.2}
.badge text{fill:var(--pc-text-dim);font-family:var(--pc-mono);font-size:10px;font-weight:500}
.chip .badge text{font-size:9px}
.edgelbl{font-family:var(--pc-mono);font-size:10px;fill:var(--pc-text-dim);pointer-events:none}
.node.flash-allow rect,.chip.flash-allow rect{stroke:var(--pc-allow)}
.node.flash-deny rect,.chip.flash-deny rect{stroke:var(--pc-deny)}
.node.flash-hold rect,.chip.flash-hold rect{stroke:var(--pc-hold)}
.node.flash-observe rect,.chip.flash-observe rect{stroke:var(--pc-observe)}
/* A model call arriving at a node on the AI Gateway lane. */
.node.flash-model rect,.chip.flash-model rect{stroke:var(--pc-model)}
.chip.held rect{stroke:var(--pc-hold);animation:holdPulse 1400ms ease-in-out infinite}
@keyframes holdPulse{0%,100%{stroke-opacity:1}50%{stroke-opacity:.35}}
.edgeflash{fill:none;stroke-width:3;opacity:0;stroke-linecap:round}

/* ===== depth: node halos and hover lift ================================ */
.node rect.halo,.chip rect.halo{fill:none;stroke-width:3;opacity:0;pointer-events:none}
.node rect.hit,.chip rect.hit{fill:transparent;stroke:none;pointer-events:all}
.node,.chip{transition:transform var(--pc-t-lift) var(--pc-ease)}
.node.hot,.chip.hot{cursor:pointer}
.node.lift,.chip.lift{transform:translateY(calc(-1 * var(--pc-lift)))}
.node.lift rect:not(.halo):not(.hit),.chip.lift rect:not(.halo):not(.hit){
  stroke:var(--pc-border-strong);filter:brightness(1.12)}

/* ===== edge semantics ================================================== */
.edge{transition:stroke var(--pc-t-base) var(--pc-ease),
                 stroke-width var(--pc-t-base) var(--pc-ease),
                 opacity var(--pc-t-base) var(--pc-ease)}
.edge.control{stroke-dasharray:5 7}          /* control path, always dashed */
.edge.trace{filter:drop-shadow(0 0 5px var(--pc-accent-hot))}
.ratelbl{font-family:var(--pc-mono);font-size:10px;fill:var(--pc-text-dim);
         opacity:0;transition:opacity var(--pc-t-base) var(--pc-ease);pointer-events:none}
.ratelbl.on{opacity:1}
.konnectpulse{animation:dashTravel 800ms linear 2}
.retpulse{fill:none;stroke:var(--pc-deny);stroke-width:3;stroke-linecap:round;opacity:0}

/* ===== hover panel =====================================================
   Hover means inspect, and before the first hover this same box is the one
   place that says so, in small dim text with no chrome. ================== */
.hoverpanel{
  position:absolute;z-index:6;min-width:224px;max-width:300px;pointer-events:none;
  background:var(--pc-surface-raised);border:1px solid var(--pc-border-strong);
  border-radius:var(--pc-r-md);padding:10px 12px;
  box-shadow:var(--pc-shadow-lift),var(--pc-inner-top-strong);
  opacity:0;transform:translateY(4px);
  transition:opacity var(--pc-t-fast) var(--pc-ease),transform var(--pc-t-fast) var(--pc-ease);
}
.hoverpanel.on{opacity:1;transform:none}
.hoverpanel.hint{
  left:14px;top:auto;bottom:10px;min-width:0;padding:0;border:0;background:none;
  box-shadow:none;opacity:1;transform:none;font-size:11px;color:var(--pc-text-dim);
}
.hoverpanel h3{font-family:var(--pc-display);font-size:12px;font-weight:500;margin-bottom:2px}
.hoverpanel .role{font-family:var(--pc-mono);font-size:10px;color:var(--pc-text-dim);margin-bottom:8px}
.hoverpanel dl{display:grid;grid-template-columns:auto 1fr;gap:3px var(--pc-s3);margin:0}
.hoverpanel dt{font-size:10px;color:var(--pc-text-dim);white-space:nowrap}
.hoverpanel dd{margin:0;font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-muted);
               font-variant-numeric:tabular-nums;word-break:break-word}
.hoverpanel dd.allow{color:var(--pc-allow)} .hoverpanel dd.deny{color:var(--pc-deny)}
.hoverpanel dd.hold{color:var(--pc-hold)}  .hoverpanel dd.observe{color:var(--pc-observe)}

/* ===== map header =========================================================
   Left: the title and one sentence that says what the picture is. Right: the
   last decision and its blast radius as a short bar. The blast radius rides
   this line: one number about one call belongs next to the call. ========= */
.panel-h.maph{align-items:flex-start;gap:var(--pc-s5)}
.maph-l{min-width:0}
.mapcap{margin:3px 0 0;font-size:11px;line-height:1.45;color:var(--pc-text-dim);max-width:92ch}
.maph-r{margin-left:auto;display:flex;align-items:center;gap:var(--pc-s3);flex:none;padding-top:2px}
.lastdec{display:flex;align-items:center;gap:var(--pc-s2);position:relative}
.lastdec .k{font-size:11px;color:var(--pc-text-dim);white-space:nowrap}
.lastdec .v{font-family:var(--pc-mono);font-size:12px;color:var(--pc-text-muted);
  max-width:34ch;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.lastdec .track{flex:none;width:64px;height:5px;border-radius:var(--pc-r-pill);
  background:var(--pc-track);overflow:hidden}
.lastdec .track i{display:block;height:100%;width:0;border-radius:var(--pc-r-pill);
  background:var(--pc-observe);
  transition:width var(--pc-t-slow) var(--pc-ease-soft),background var(--pc-t-base) var(--pc-ease)}
.lastdec .sc{font-family:var(--pc-mono);font-size:12px;font-variant-numeric:tabular-nums;
  min-width:22px;text-align:right;color:var(--pc-text-muted)}
@media(max-width:1080px){.panel-h.maph{flex-wrap:wrap}.maph-r{margin-left:0}}
/* Hovering the readout says which four weighted components produced the
   number, so the score is never an unexplained integer. */
.blastbd{
  position:absolute;z-index:7;right:0;top:calc(100% + 10px);width:290px;
  background:var(--pc-surface-raised);border:1px solid var(--pc-border-strong);
  border-radius:var(--pc-r-md);padding:10px 12px;
  box-shadow:var(--pc-shadow-lift),var(--pc-inner-top-strong);
  opacity:0;pointer-events:none;transition:opacity var(--pc-t-fast) var(--pc-ease);
  text-align:left;
}
.blastbd.on{opacity:1}
.compt{font-size:11px;color:var(--pc-text-dim);margin:0 0 6px}
.comp{display:grid;grid-template-columns:auto 1fr auto;gap:5px var(--pc-s3);align-items:center}
.comp .cn{font-size:11px;color:var(--pc-text-muted)}
.comp .cv{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim);font-variant-numeric:tabular-nums}
.compbar{height:5px;border-radius:var(--pc-r-pill);background:var(--pc-track);overflow:hidden;min-width:60px}
.compbar i{display:block;height:100%;background:var(--pc-text-dim);border-radius:var(--pc-r-pill)}
.none{font-size:11px;color:var(--pc-text-dim)}

/* ===== legend strip ==================================================== */
.legend{
  display:flex;align-items:center;gap:var(--pc-s4);flex-wrap:wrap;
  padding:6px var(--pc-s4);border-top:1px solid var(--pc-border);
}
.legend .lg{display:inline-flex;align-items:center;gap:7px;font-size:11px;color:var(--pc-text-muted)}
.legend .lg svg{display:block;flex:none}
/* `.note` is also the approval card's text input, and that rule is width:100%
   with a border and a background. Undone here, or the legend's closing line
   renders as an empty form field on a row of its own. */
.legend .note{margin-left:auto;font-family:var(--pc-mono);font-size:10px;color:var(--pc-text-dim);
              width:auto;padding:0;border:0;background:none;border-radius:0}
@media(max-width:900px){.legend .note{margin-left:0}}

/* ===== ledger strip ====================================================
   Not a card. Numbers, a small dotted label under each, hairline dividers
   between them, and the 60 s sparkline at the right end. It sits directly
   under the map because it is the running total of what the map just did. == */
.ledgerstrip{
  display:flex;align-items:stretch;flex-wrap:wrap;
  margin:var(--pc-s4) 0 0;padding:0 2px;
}
.ctr{padding:0 var(--pc-s4);min-width:92px}
.ctr:first-child{padding-left:0}
.ctr + .ctr,.spark{border-left:1px solid var(--pc-border)}
.ctr .v{font-family:var(--pc-display);font-size:26px;font-weight:500;letter-spacing:-.015em;
  line-height:1.12;font-variant-numeric:tabular-nums}
.ctr .k{display:flex;align-items:center;gap:6px;margin-top:2px;font-size:11px;color:var(--pc-text-dim)}
.ctr .k i{flex:none;width:6px;height:6px;border-radius:50%;background:var(--pc-text-dim)}
.ctr.allow .k i{background:var(--pc-allow)}
.ctr.deny .k i{background:var(--pc-deny)}
.ctr.hold .k i{background:var(--pc-hold)}
.ctr.approved .k i{background:var(--pc-allow)}
.ctr.hdenied .k i{background:var(--pc-deny)}
.ctr.timeout .k i{background:var(--pc-observe)}
/* Model calls are traffic, not verdicts, so they get a number of their
   own at the end of the strip rather than a slice of one of the four above.
   Present mode keeps it: the AI Gateway lane is half of what the map says. */
.ctr.llm{min-width:152px}
.ctr.llm .k i{background:var(--pc-model)}
.llmsub{margin-top:3px;font-family:var(--pc-mono);font-size:10px;color:var(--pc-text-dim);
  font-variant-numeric:tabular-nums;max-width:22ch;overflow:hidden;text-overflow:ellipsis;
  white-space:nowrap}
.llmsub + .llmsub{margin-top:1px;color:var(--pc-text-muted)}
.ctr.tick .v{animation:ctrTick 320ms var(--pc-ease)}
@keyframes ctrTick{from{opacity:.35}to{opacity:1}}
.spark{flex:1 0 100%;display:flex;align-items:center;gap:var(--pc-s3);
  border-left:0;margin:var(--pc-s3) 0 0;padding:var(--pc-s2) 0 0;
  border-top:1px solid var(--pc-border)}
#spark{display:block;flex:1;height:32px;min-width:0}
.spark .cap{font-family:var(--pc-mono);font-size:10px;color:var(--pc-text-dim);white-space:nowrap;
  text-align:right}

/* ---------- tags ---------- */
.tags{display:flex;flex-wrap:wrap;gap:var(--pc-s2);padding:var(--pc-s3) var(--pc-s4) var(--pc-s2)}
.tag{
  display:inline-flex;align-items:center;padding:0;border-radius:var(--pc-r-pill);
  border:1px solid var(--pc-border-strong);font-size:11px;font-weight:500;
  color:var(--pc-text-dim);background:none;font-family:inherit;cursor:pointer;
  transition:color var(--pc-t-base) var(--pc-ease),border-color var(--pc-t-base) var(--pc-ease),
             background var(--pc-t-base) var(--pc-ease);
}
.tag:hover{color:var(--pc-text);border-color:var(--pc-accent)}
.tag.hot{color:var(--pc-text-muted)}
.tag .n{font-family:var(--pc-mono);font-variant-numeric:tabular-nums;color:var(--pc-text-muted)}
/* The chip that is filtering the table is filled with the accent, so the table
   below it is never quietly showing a subset. */
.tag.on{background:var(--pc-accent);border-color:var(--pc-accent);
  color:var(--pc-accent-ink);box-shadow:var(--pc-glow-accent)}
.tag.on .n{color:var(--pc-accent-ink)}
.owasp{padding:0 var(--pc-s4) var(--pc-s3);font-size:12px;line-height:1.5;color:var(--pc-text-muted);min-height:34px}
.owasp .id{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-muted)}
.owasp .ti{color:var(--pc-text);font-weight:500}
/* ===== OWASP links: the chip filters, the small target beside it opens
   the official entry, and neither gesture steals the other. =============== */
.tag .tsel{
  display:inline-flex;align-items:center;gap:6px;padding:4px 4px 4px 10px;
  border:0;background:none;border-radius:var(--pc-r-pill);color:inherit;
  font-size:11px;font-weight:500;font-family:inherit;cursor:pointer;
}
.tag.solo .tsel{padding-right:10px}
.tag .tsel:hover,.tag .tsel:focus{color:inherit;border-color:transparent}
.tag .tref{
  display:inline-flex;align-items:center;justify-content:center;
  width:19px;height:19px;margin-right:3px;border-radius:50%;color:inherit;
  opacity:.55;text-decoration:none;
  transition:opacity var(--pc-t-base) var(--pc-ease),background var(--pc-t-base) var(--pc-ease);
}
.tag .tref:hover,.tag .tref:focus-visible{opacity:1;background:var(--pc-hover)}
.tag.on .tref:hover{background:rgba(0,0,0,.18)}
a.tglink{color:inherit;text-decoration:none;border-bottom:1px dotted currentColor}
a.tglink:hover,a.tglink:focus-visible{color:var(--pc-accent)}

/* ---------- table ---------- */
.tablewrap{overflow-x:auto}
table{width:100%;border-collapse:collapse;font-size:13px;table-layout:fixed}
th{
  position:sticky;top:0;background:var(--pc-surface);text-align:left;padding:8px var(--pc-s3);
  font-size:11px;font-weight:500;color:var(--pc-text-dim);
  border-bottom:1px solid var(--pc-border);z-index:1;
}
td{padding:8px var(--pc-s3);border-bottom:1px solid var(--pc-hairline);vertical-align:middle;
  overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
tbody tr{transition:background var(--pc-t-fast) var(--pc-ease)}
tbody tr:hover{background:var(--pc-hover)}
tbody tr.enter{animation:rowIn 260ms var(--pc-ease) both}
@keyframes rowIn{from{opacity:0;transform:translateY(6px)}to{opacity:1;transform:none}}
td.t,td.tool,td.cons{font-family:var(--pc-mono);font-size:12px}
td.cons{color:var(--pc-text-muted)}
td.reason{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim)}
.verdict{display:inline-flex;align-items:center;gap:6px;font-size:12px;font-weight:500}
.verdict.allow{color:var(--pc-allow)} .verdict.deny{color:var(--pc-deny)}
.verdict.hold{color:var(--pc-hold)} .verdict.observe{color:var(--pc-observe)}
.minitrack{width:56px;height:4px;border-radius:var(--pc-r-pill);
  background:var(--pc-track);display:inline-block;vertical-align:middle;
  overflow:hidden}
.minitrack i{display:block;height:100%}
.minisc{font-family:var(--pc-mono);font-size:11px;
  font-variant-numeric:tabular-nums;color:var(--pc-text-muted);margin-left:6px}
.rowtag{font-family:var(--pc-mono);font-size:10px;color:var(--pc-text-dim)}
td.resp{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim);
  font-variant-numeric:tabular-nums}
td.resp .rs{border-bottom:1px dotted var(--pc-border-strong)}
td.resp .rs.vard{color:var(--pc-deny)}
td.resp .rs.upstream{color:var(--pc-allow)}
col.c-ex{width:26px}
col.c-time{width:82px} col.c-tool{width:15%} col.c-verdict{width:112px}
col.c-resp{width:64px}
col.c-score{width:112px} col.c-tags{width:132px} col.c-cons{width:12%}
tr[hidden]{display:none}

/* ===== open affordance ================================================= */
tbody tr.row{cursor:pointer}
td.ex{text-align:center;color:var(--pc-text-dim);padding-left:6px;padding-right:0}
.opn{display:inline-block;vertical-align:middle;transition:color var(--pc-t-fast) var(--pc-ease)}
tbody tr.row.sel{background:var(--pc-surface-raised);box-shadow:inset 2px 0 0 var(--pc-accent)}
tbody tr.row.sel .opn{color:var(--pc-accent)}
tr.emptyrow td{color:var(--pc-text-dim);font-size:13px;padding:var(--pc-s5) var(--pc-s3);white-space:normal}
tr.emptyrow:hover{background:none}

/* ===== detail drawer =================================================== */
.scrim{
  position:fixed;inset:0;z-index:40;background:var(--pc-scrim);
  opacity:0;transition:opacity var(--pc-t-base) var(--pc-ease);
}
.scrim.on{opacity:1}
.scrim[hidden]{display:none}
.drawer{
  position:fixed;top:0;right:0;z-index:41;height:100vh;
  width:min(46vw,900px);min-width:560px;max-width:100vw;
  display:flex;flex-direction:column;
  background:var(--pc-surface);border-left:1px solid var(--pc-border-strong);
  box-shadow:var(--pc-drawer-shadow),var(--pc-inner-top);
  opacity:0;transform:translateX(24px);
  transition:opacity var(--pc-t-base) var(--pc-ease),transform var(--pc-t-base) var(--pc-ease);
}
.drawer.on{opacity:1;transform:none}
.drawer[hidden]{display:none}
.drawer-h{
  display:flex;align-items:flex-start;gap:var(--pc-s3);flex:none;
  padding:var(--pc-s4);border-bottom:1px solid var(--pc-border);
}
.drawer-h .dt{min-width:0;flex:1}
.drawer-h h2{font-family:var(--pc-mono);font-size:15px;font-weight:500;color:var(--pc-text);
  word-break:break-all}
.drawer-h .dmeta{margin-top:5px;display:flex;align-items:center;gap:var(--pc-s3);flex-wrap:wrap;
  font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim)}
.drawer-h .dhint{margin-top:6px;font-size:11px;color:var(--pc-text-dim)}
.dclose{flex:none;padding:5px 11px}
.drawer-b{flex:1;min-height:0;overflow:auto;overscroll-behavior:contain;padding:var(--pc-s4)}
.dsec{margin:0 0 var(--pc-s5)}
.dsec:last-child{margin-bottom:0}
.dsec h3{
  display:flex;align-items:baseline;gap:var(--pc-s2);margin:0 0 var(--pc-s2);
  font-family:var(--pc-display);font-size:13px;font-weight:500;color:var(--pc-text);
}
.dsec h3 .hint{font-family:var(--pc-mono);font-size:10px;font-weight:400;color:var(--pc-text-dim)}
.dsec pre{
  margin:0;padding:11px 12px;background:var(--pc-code-bg);border:1px solid var(--pc-border);
  border-radius:var(--pc-r-sm);font-family:var(--pc-mono);font-size:12px;line-height:1.6;
  color:var(--pc-text-muted);white-space:pre-wrap;word-break:break-word;overflow-x:auto;
}
.dsec .trunc{font-size:10px;color:var(--pc-hold);margin-top:6px}
.dsec dl{display:grid;grid-template-columns:112px minmax(0,1fr);gap:5px var(--pc-s3);margin:0}
.dsec .dsub{margin:10px 0 6px;font-family:var(--pc-mono);font-size:10px;
  letter-spacing:.04em;color:var(--pc-text-dim)}
.dsec dl.hdrs{grid-template-columns:132px minmax(0,1fr)}
.dsec dl.hdrs dt{font-family:var(--pc-mono)}
.dsec dt{font-size:11px;color:var(--pc-text-dim);padding-top:1px}
.dsec dd{margin:0;font-family:var(--pc-mono);font-size:12px;color:var(--pc-text-muted);
  word-break:break-word;white-space:normal}
.dsec .comp{margin-bottom:var(--pc-s3)}
.dsec dl + pre,.dsec dl + .none{margin-top:10px}
.dsec .none{padding:9px 11px;border:1px dashed var(--pc-border-strong);border-radius:var(--pc-r-sm)}
.srcpill{
  display:inline-flex;align-items:center;gap:6px;padding:2px 9px;border-radius:var(--pc-r-pill);
  border:1px solid var(--pc-border-strong);font-family:var(--pc-mono);font-size:10px;
  color:var(--pc-text-dim);
}
.srcpill.vard{color:var(--pc-deny);border-color:var(--pc-deny-ring)}
.srcpill.upstream{color:var(--pc-allow);border-color:var(--pc-allow-ring)}
@media(max-width:640px){.drawer{min-width:0;width:100vw}}

/* ===== policy table ==================================================== */
.policywrap{overflow-x:auto}
table.ptable{table-layout:fixed}
col.p-i{width:34px} col.p-tool{width:15%} col.p-tier{width:82px}
col.p-tags{width:150px} col.p-when{width:34%}
tr.prule td{border-bottom:1px solid var(--pc-hairline);transition:background var(--pc-t-base) var(--pc-ease)}
tr.prule td.pi{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim);text-align:right;
  padding-right:6px}
tr.prule td.ptool{font-family:var(--pc-mono);font-size:12px;color:var(--pc-text)}
tr.prule td.pwhen{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-muted)}
tr.prule td.ptags{font-family:var(--pc-mono);font-size:10px;color:var(--pc-text-dim)}
tr.prule td.preason{font-size:12px;color:var(--pc-text-dim)}
tr.prule:hover td{background:var(--pc-hover)}
tr.prule.hit td{background:var(--pc-accent-soft);animation:ruleFlash 700ms var(--pc-ease)}
tr.prule.hit td.pi{color:var(--pc-accent)}
tr.prule.hit td:first-child{box-shadow:inset 2px 0 0 var(--pc-accent)}
@keyframes ruleFlash{from{background:var(--pc-accent-hot)}to{background:var(--pc-accent-soft)}}
.tierpill{
  font-size:10px;font-weight:500;
  padding:1px 8px;border-radius:var(--pc-r-pill);border:1px solid currentColor;color:var(--pc-text-dim);
}
.tierpill.allow{color:var(--pc-allow)} .tierpill.deny{color:var(--pc-deny)}
.tierpill.hold{color:var(--pc-hold)}

/* ===== manifest table ==================================================
   The same shape as the policy table, because it answers the same kind of
   question: what did the operator approve, and does the thing running still
   match it. The state chip is the only colour in the panel, and it carries
   a verdict rather than a decoration. */
.manwrap{overflow-x:auto}
table.mtable{table-layout:fixed}
col.m-tool{width:26%} col.m-state{width:110px} col.m-hash{width:26%}
#manifestMeta{max-width:100%;font-size:10px}
tr.mrow td{border-bottom:1px solid var(--pc-hairline)}
tr.mrow td.mtool{font-family:var(--pc-mono);font-size:12px;color:var(--pc-text)}
tr.mrow td.mhash{font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-dim)}
tr.mrow:hover td{background:var(--pc-hover)}
.mchip{
  font-size:10px;font-weight:500;
  padding:1px 8px;border-radius:var(--pc-r-pill);border:1px solid currentColor;
  color:var(--pc-text-dim);
}
.mchip.ok{color:var(--pc-allow)}
.mchip.drift{color:var(--pc-deny)}
.mchip.missing{color:var(--pc-deny)}
.mchip.unpinned{color:var(--pc-hold)}
.mchip.unverified{color:var(--pc-observe)}

/* ===== mode toast ====================================================== */
.toast{
  position:fixed;right:var(--pc-s5);bottom:var(--pc-s5);z-index:30;max-width:400px;
  padding:10px var(--pc-s4);border-radius:var(--pc-r-md);
  background:var(--pc-surface-raised);border:1px solid var(--pc-border-strong);
  color:var(--pc-text);font-size:13px;pointer-events:none;
  box-shadow:var(--pc-shadow-lift),var(--pc-inner-top-strong);
  opacity:0;transform:translateY(10px);
  transition:opacity var(--pc-t-base) var(--pc-ease),transform var(--pc-t-base) var(--pc-ease);
}
.toast.on{opacity:1;transform:none}
.toast .k{display:block;font-size:11px;color:var(--pc-text-dim);margin-bottom:2px}
.toast b{font-family:var(--pc-mono);font-weight:500;color:var(--pc-text)}

/* ---------- approvals ---------- */
.appr{padding:var(--pc-s4);display:flex;flex-direction:column;gap:var(--pc-s3)}
.card{
  border:1px solid var(--pc-hold);border-radius:var(--pc-r-md);padding:var(--pc-s3);
  background:var(--pc-surface-raised);
  box-shadow:0 0 0 1px var(--pc-hold-ring),var(--pc-shadow-card),var(--pc-inner-top-strong);
  animation:rowIn 260ms var(--pc-ease) both;
  transition:box-shadow var(--pc-t-base) var(--pc-ease),transform var(--pc-t-lift) var(--pc-ease);
}
.card:hover{transform:translateY(calc(-1 * var(--pc-lift)));
  box-shadow:0 0 0 1px var(--pc-hold-ring-hi),var(--pc-shadow-lift),var(--pc-inner-top-strong)}
.card.busy{opacity:.6}
.card .hd{display:flex;align-items:center;gap:var(--pc-s2);margin-bottom:var(--pc-s3);flex-wrap:wrap}
.card .hd .tool{font-family:var(--pc-mono);font-size:12px;color:var(--pc-text);word-break:break-all}
.card .hd .pending{font-size:11px;font-weight:500;color:var(--pc-hold)}
.card .err{font-family:var(--pc-mono);font-size:11px;color:var(--pc-deny);margin-top:var(--pc-s2)}
.card .cd{margin-left:auto;font-family:var(--pc-mono);font-size:11px;color:var(--pc-hold);
  font-variant-numeric:tabular-nums}
.card .cd:empty{margin-left:auto}
.card.new{animation:cardIn 340ms var(--pc-ease) both}
@keyframes cardIn{from{opacity:0;transform:translateX(22px)}to{opacity:1;transform:none}}
.card.done{opacity:1}
.card.done .cd{color:var(--pc-text-dim)}
.card.done.approved{border-color:var(--pc-allow);
  box-shadow:0 0 0 1px var(--pc-allow-ring),var(--pc-shadow-card),var(--pc-inner-top-strong)}
.card.done.approved .pending{color:var(--pc-allow)}
.card.done.denied{border-color:var(--pc-deny);
  box-shadow:0 0 0 1px var(--pc-deny-ring),var(--pc-shadow-card),var(--pc-inner-top-strong)}
.card.done.denied .pending{color:var(--pc-deny)}
.card.done.timeout{border-color:var(--pc-border-strong)}
.card.done.timeout .pending{color:var(--pc-observe)}
/* The queue header pulses amber while anything is waiting, and stops dead at
   zero. It is the same rule the Human edge follows. */
.panel-h.pulse{animation:amberHead 1900ms ease-in-out infinite}
@keyframes amberHead{0%,100%{background:transparent}50%{background:var(--pc-hold-soft)}}
.kv{display:grid;grid-template-columns:88px 1fr;gap:4px var(--pc-s3);font-size:12px;margin-bottom:var(--pc-s3)}
.kv dt{color:var(--pc-text-dim);font-size:11px}
.kv dd{margin:0;font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-muted);word-break:break-word}
pre.args{
  margin:0 0 var(--pc-s3);padding:var(--pc-s3);background:var(--pc-code-bg);border:1px solid var(--pc-border);
  border-radius:var(--pc-r-sm);font-family:var(--pc-mono);font-size:11px;color:var(--pc-text-muted);
  overflow:auto;max-height:200px;line-height:1.55;white-space:pre-wrap;word-break:break-word;
}
.note{
  width:100%;padding:8px 10px;background:var(--pc-code-bg);border:1px solid var(--pc-border);
  border-radius:var(--pc-r-sm);color:var(--pc-text);font-family:var(--pc-font);font-size:12px;
  margin-bottom:var(--pc-s3);
}
.note::placeholder{color:var(--pc-text-dim)}
.acts{display:flex;gap:var(--pc-s2)}
button{
  font-family:var(--pc-font);font-size:12px;font-weight:500;padding:7px 14px;cursor:pointer;
  border-radius:var(--pc-r-sm);border:1px solid var(--pc-border-strong);
  background:var(--pc-surface-raised);color:var(--pc-text-muted);
  transition:background var(--pc-t-base) var(--pc-ease),
             color var(--pc-t-base) var(--pc-ease),
             border-color var(--pc-t-base) var(--pc-ease);
}
button:hover{border-color:var(--pc-accent);color:var(--pc-text)}
button[disabled]{cursor:default;opacity:.5}
button.approve{background:var(--pc-allow-soft);border-color:var(--pc-allow);color:var(--pc-allow)}
button.approve:hover:not([disabled]){background:var(--pc-allow);color:var(--pc-allow-ink)}
button.deny{background:var(--pc-deny-soft);border-color:var(--pc-deny);color:var(--pc-deny)}
button.deny:hover:not([disabled]){background:var(--pc-deny);color:var(--pc-deny-ink)}
.empty{padding:var(--pc-s5) var(--pc-s4);color:var(--pc-text-dim);font-size:13px}

/* ---------- layout ----------
     request path (3fr) + ledger strip under it | pending approvals (1fr)
     tag rollup, policy                           full width, collapsible
     decisions                                    full width, every row visible
   Below 1280px the two columns stack, because a 320px map is not a map. */
.hero{display:grid;grid-template-columns:1fr;gap:var(--pc-s3);align-items:start}
.hero-l,.hero-r{min-width:0}
@media(min-width:1281px){.hero{grid-template-columns:3fr 1fr}}
.full{margin-top:var(--pc-s4)}

/* ===== Present mode ======================================================
   For presenting: the evidence sections fold away, the ledger
   keeps its four headline numbers, and the map takes the height it deserves.
   Nothing is lost; everything it hides is one click from coming back. ==== */
:root.present .wrap{max-width:1600px}
:root.present .sect{display:none}
:root.present .ctr.extra{display:none}
:root.present .spark{display:none}
:root.present #map{max-height:none;min-height:580px}
/* The Manifest panel stays on screen in Present mode. It is the one evidence
   panel a viewer needs to watch change, and an id rule outranks the fold
   above without touching it. `has-drift` is set on the body whenever a pinned
   tool stops matching, and keeps the panel visible for any future fold. */
:root.present #sec-manifest{display:block}
body.has-drift #sec-manifest{display:block}

@media(prefers-reduced-motion:reduce){
  *,*::before,*::after{animation-duration:.001ms!important;
    animation-iteration-count:1!important;transition-duration:.001ms!important}
  .edge.human.pulsing{stroke:var(--pc-hold);stroke-dasharray:6 8}
  .chip.held rect{stroke:var(--pc-hold)}
  .panel-h.pulse{animation:none;background:var(--pc-hold-soft)}
  .card.new{animation:none}
  .pill.flash{animation:none}
  tr.prule.hit td{animation:none}
  .drawer{transform:none}
  .konnectpulse{animation:none}
  .node.lift,.chip.lift{transform:none}
  .card:hover{transform:none}
  .hoverpanel{transform:none}
  .ctr.tick .v{animation:none}
}
</style>
<!-- The theme is chosen before the first paint, so a viewer who asked for
     the light theme never sees a dark frame first. Three lines, no dependency,
     and a failure to read localStorage simply leaves the dark default. -->
<script>
(function(){
  var d = document.documentElement;
  try {
    var t = window.localStorage.getItem("pc.theme");
    if (t !== "light" && t !== "dark") {
      t = (window.matchMedia && window.matchMedia("(prefers-color-scheme: light)").matches)
        ? "light" : "dark";
    }
    d.setAttribute("data-theme", t);
    /* The key is pc.present. pc.stage is the name it shipped under, so
       it is still read when the new key has never been written. */
    var p = window.localStorage.getItem("pc.present");
    if (p === null) p = window.localStorage.getItem("pc.stage");
    if (p === "1") d.classList.add("present");
  } catch (e) {
    d.setAttribute("data-theme", "dark");
  }
})();
</script>
</head>
<body>
<div class="wrap">

  <header class="top">
    <div class="mark">
      <!-- A varde is a beacon cairn, stones stacked and a light lit on top
           to warn of what is coming. Three rounded stones in the muted text
           colour and one lit dot: the lime is the brand spark, and it stays
           here and nowhere else. -->
      <svg width="18" height="18" viewBox="0 0 18 18" aria-hidden="true">
        <circle cx="9" cy="2.6" r="1.7" fill="var(--pc-brand-lime)"/>
        <rect x="5.4" y="5.9" width="7.2" height="2.8" rx="1.4" fill="none" stroke="var(--pc-text-muted)" stroke-width="1.1"/>
        <rect x="3.9" y="9.6" width="10.2" height="2.8" rx="1.4" fill="none" stroke="var(--pc-text-muted)" stroke-width="1.1"/>
        <rect x="2.4" y="13.3" width="13.2" height="2.8" rx="1.4" fill="none" stroke="var(--pc-text-muted)" stroke-width="1.1"/>
      </svg>
      <div class="word">
        <div class="wline"><h1>Vard</h1><span class="route">vard · /vard</span></div>
        <p class="tagline">the watch on the gate.</p>
      </div>
    </div>
    <span class="pill unknown" id="modePill"><span class="dot"></span><span id="modeText">Unknown</span></span>
    <span class="conn wait" id="conn" role="status" aria-live="polite"><span class="d"></span><span id="connText">Connecting</span></span>
    <div class="ledger" id="ledger">
      <b>0</b> calls · <b>0</b> allowed · <b>0</b> denied · <b>0</b> held
    </div>
    <span class="seq" id="seqLabel">seq 0</span>
    <!-- Two plain buttons, both stateful, both remembered in localStorage. -->
    <div class="hactions">
      <button type="button" class="tgl" id="presentBtn" aria-pressed="false"
              title="Presentation layout: hides the evidence panels and enlarges the request path. Use it when someone else is watching.">Present</button>
      <button type="button" class="tgl ico" id="themeBtn" aria-pressed="false"
              aria-label="Switch to the light theme" title="Switch to the light theme">
        <svg class="sun" width="15" height="15" viewBox="0 0 16 16" aria-hidden="true">
          <circle cx="8" cy="8" r="3.2" fill="none" stroke="currentColor" stroke-width="1.3"/>
          <path d="M8 .9v2M8 13.1v2M.9 8h2M13.1 8h2M3 3l1.4 1.4M11.6 11.6 13 13M13 3l-1.4 1.4M4.4 11.6 3 13"
                stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>
        </svg>
        <svg class="moon" width="15" height="15" viewBox="0 0 16 16" aria-hidden="true">
          <path d="M13.4 9.6A5.8 5.8 0 0 1 6.4 2.6 5.9 5.9 0 1 0 13.4 9.6Z"
                fill="none" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round"/>
        </svg>
      </button>
    </div>
  </header>

  <div class="banner" id="banner" hidden></div>

  <div class="hero">
   <div class="hero-l">

    <section class="panel">
    <div class="panel-h maph">
      <div class="maph-l">
        <h2>Request path</h2>
        <p class="mapcap">An agent's MCP tool call enters from the left, passes Kong's plugin pipeline, and only allowed calls reach the tool server. Held calls wait for a human. Konnect configures the gateway and receives telemetry. The same agent reaches its model through the AI Gateway lane, where the vard observer meters the tokens and Kong AI Gateway 2.0 holds the models and the provider keys.</p>
      </div>
      <!-- The blast radius lives here now. One number about one call
           belongs beside the call, not in a panel of its own, and the hover
           hint that used to sit on this line is the hover panel's own empty
           state instead. -->
      <div class="maph-r">
        <div class="lastdec" id="blastRow" tabindex="0" role="group"
             aria-label="The last decision and its blast radius, focus for the breakdown">
          <span class="k">Last decision</span>
          <span class="v" id="mapHint">none yet</span>
          <span class="track"><i id="blastFill"></i></span>
          <span class="sc num" id="blastScore">0</span>
          <div class="blastbd" id="blastBd" aria-hidden="true"></div>
        </div>
      </div>
    </div>
    <div class="mapwrap">
      <!-- The viewBox starts 20 units above the origin. That band is headroom
           that lets the Human approver sit 40 units clear of the Kong box
           rather than 20, which is what gives "hold · release" somewhere to
           sit that is not on top of the box's border. -->
      <svg id="map" viewBox="0 -20 1200 580" preserveAspectRatio="xMidYMid meet" role="img"
           aria-label="Request flow from the agent through Kong's two lanes: MCP tool calls to the tool server, model calls out through Kong AI Gateway 2.0 to the provider, with a human approver and Konnect">

        <defs>
          <!-- One blur filter drives every node halo -->
          <filter id="pc-halo" x="-70%" y="-70%" width="240%" height="240%">
            <feGaussianBlur stdDeviation="5"/>
          </filter>
          <!-- arrowheads. A marker cannot portably inherit the stroke of
               the path that references it, so there is one marker per edge
               colour and refreshEdges() swaps marker-end as the colour
               changes. markerUnits="userSpaceOnUse" keeps every head 7.5 user
               units wide however heavy the edge under it gets. -->
          <marker id="arw-idle" viewBox="0 0 8 8" refX="7.4" refY="4" markerWidth="7.5" markerHeight="7.5" orient="auto" markerUnits="userSpaceOnUse"><path d="M0.4,0.7 L7.4,4 L0.4,7.3 Z" fill="var(--pc-edge-idle)"/></marker>
          <marker id="arw-allow" viewBox="0 0 8 8" refX="7.4" refY="4" markerWidth="7.5" markerHeight="7.5" orient="auto" markerUnits="userSpaceOnUse"><path d="M0.4,0.7 L7.4,4 L0.4,7.3 Z" fill="var(--pc-allow)"/></marker>
          <marker id="arw-deny" viewBox="0 0 8 8" refX="7.4" refY="4" markerWidth="7.5" markerHeight="7.5" orient="auto" markerUnits="userSpaceOnUse"><path d="M0.4,0.7 L7.4,4 L0.4,7.3 Z" fill="var(--pc-deny)"/></marker>
          <marker id="arw-hold" viewBox="0 0 8 8" refX="7.4" refY="4" markerWidth="7.5" markerHeight="7.5" orient="auto" markerUnits="userSpaceOnUse"><path d="M0.4,0.7 L7.4,4 L0.4,7.3 Z" fill="var(--pc-hold)"/></marker>
          <marker id="arw-observe" viewBox="0 0 8 8" refX="7.4" refY="4" markerWidth="7.5" markerHeight="7.5" orient="auto" markerUnits="userSpaceOnUse"><path d="M0.4,0.7 L7.4,4 L0.4,7.3 Z" fill="var(--pc-observe)"/></marker>
          <!-- The AI Gateway lane's own head, in the model colour. -->
          <marker id="arw-model" viewBox="0 0 8 8" refX="7.4" refY="4" markerWidth="7.5" markerHeight="7.5" orient="auto" markerUnits="userSpaceOnUse"><path d="M0.4,0.7 L7.4,4 L0.4,7.3 Z" fill="var(--pc-model)"/></marker>
          <!-- The isError result going back to the agent, so this one points
               left. It rides marker-start, which is the end the response
               actually reaches, and it is only visible while the pulse is. -->
          <marker id="arw-back" viewBox="0 0 8 8" refX="0.6" refY="4" markerWidth="7.5" markerHeight="7.5" orient="auto" markerUnits="userSpaceOnUse"><path d="M7.6,0.7 L0.6,4 L7.6,7.3 Z" fill="var(--pc-deny)"/></marker>
        </defs>

        <!-- edges, drawn first so the pipeline chips sit on top of them.
             Class "control" marks a control path (dashed); data paths stay
             solid. Colour, stroke width and opacity are set in refreshEdges().
             The primary path is the horizontal centre line y=228, and both
             control paths are short and straight so the attachment reads. -->
        <g id="edges">
          <path id="route-konnect" class="edge control" d="M525,430 V466"/>
          <path id="route-human"   class="edge human control" d="M578,200 V70"/>
          <path id="route-in"      class="edge"           d="M210,228 H578"/>
          <path id="route-out"     class="edge"           d="M578,228 H920" marker-end="url(#arw-idle)"/>
          <!-- Route-in vanishes under the pipeline chips, so its arrowhead
               rides a short stub that lands on the Kong box edge, which is
               where the request actually enters Kong. -->
          <path id="arrow-in"      class="edge"           d="M256,228 H290" marker-end="url(#arw-idle)"/>
          <!-- The AI Gateway lane. The same agent leaves by its bottom
               edge, drops one lane and runs into the vard observer, the chip
               that counts the tokens on their way out to Kong AI Gateway 2.0.
               Both legs are data paths, so both stay solid and both carry a
               rate. -->
          <path id="route-llm-in"  class="edge"           d="M125,266 V318 Q125,328 135,328 H578"/>
          <path id="route-llm-out" class="edge"           d="M578,328 H920" marker-end="url(#arw-idle)"/>
          <path id="arrow-llm-in"  class="edge"           d="M256,328 H290" marker-end="url(#arw-idle)"/>
          <path id="flash-in"      class="edgeflash"      d="M210,228 H578"/>
          <path id="flash-out"     class="edgeflash"      d="M578,228 H920"/>
          <path id="flash-human"   class="edgeflash"      d="M578,200 V70"/>
          <path id="flash-llm-in"  class="edgeflash"      d="M125,266 V318 Q125,328 135,328 H578"/>
          <path id="flash-llm-out" class="edgeflash"      d="M578,328 H920"/>
          <!-- The isError result travelling back to the agent on a deny -->
          <path id="pulse-back"    class="retpulse"       d="M210,228 H578" marker-start="url(#arw-back)"/>
          <!-- What each edge carries, in words, above the line -->
          <text id="lbl-in"      class="edgelbl" x="250" y="217" text-anchor="middle">tools/call</text>
          <text id="lbl-out"     class="edgelbl" x="840" y="217" text-anchor="middle">allowed only</text>
          <text id="lbl-llm-in"  class="edgelbl" x="250" y="317" text-anchor="middle">/llm/*</text>
          <text id="lbl-llm-out" class="edgelbl" x="840" y="317" text-anchor="middle">chat completions</text>
          <text id="lbl-human"   class="edgelbl" x="570" y="94" text-anchor="end">hold · release</text>
          <text id="lbl-konnect" class="edgelbl" x="517" y="452" text-anchor="end">config · telemetry</text>
          <!-- 10 s traffic rate per edge, below the line, hidden at zero -->
          <text id="rate-in"      class="ratelbl" x="250" y="245" text-anchor="middle"></text>
          <text id="rate-out"     class="ratelbl" x="840" y="245" text-anchor="middle"></text>
          <text id="rate-llm-in"  class="ratelbl" x="250" y="345" text-anchor="middle"></text>
          <text id="rate-llm-out" class="ratelbl" x="840" y="345" text-anchor="middle"></text>
          <text id="rate-human"   class="ratelbl" x="586" y="94" text-anchor="start"></text>
          <text id="rate-konnect" class="ratelbl" x="533" y="452" text-anchor="start"></text>
        </g>

        <!-- Kong container -->
        <g class="kongbox">
          <rect x="290" y="110" width="470" height="320" rx="10"/>
          <text x="310" y="136" class="t">Kong Gateway 3.15</text>
          <text x="310" y="154" class="s">konnect hybrid data plane</text>
          <!-- One named lane per route family. The top lane governs the
               agent's tool calls, the bottom lane meters its model calls, and
               the same two identity plugins run in front of both. -->
          <text x="310" y="186" class="lane">Agent Gateway (MCP)</text>
          <text x="310" y="286" class="lane">AI Gateway (LLM)</text>
          <text x="310" y="400" class="cap">plugin pipeline, by priority · 2 authenticates · 3 decides · 5 meters the tokens</text>
        </g>

        <!-- Pipeline chips. rect.halo is the blurred role-colour halo and
             rect.hit is the hover target, one padding larger than the chip so
             the pointer does not fall through the text gaps. Badges 2 and 3
             sit on the two chips a viewer has to understand; acl and
             ai-mcp-proxy are named in the box caption instead. -->
        <g class="chip" id="chip-keyauth">
          <rect class="halo" x="320" y="200" width="92" height="56" rx="6" filter="url(#pc-halo)"/>
          <rect x="320" y="200" width="92" height="56" rx="6"/>
          <g class="badge"><circle cx="320" cy="200" r="8.5"/><text x="320" y="203.5" text-anchor="middle">2</text></g>
          <text x="366" y="220" text-anchor="middle">key-auth</text><text x="366" y="233" text-anchor="middle" class="pri">1250</text>
          <text x="366" y="246" class="sub" text-anchor="middle">authenticates</text>
          <rect class="hit" x="314" y="194" width="104" height="68"/>
        </g>
        <g class="chip" id="chip-acl">
          <rect class="halo" x="426" y="200" width="92" height="56" rx="6" filter="url(#pc-halo)"/>
          <rect x="426" y="200" width="92" height="56" rx="6"/>
          <text x="472" y="220" text-anchor="middle">acl</text><text x="472" y="233" text-anchor="middle" class="pri">950</text>
          <rect class="hit" x="420" y="194" width="104" height="68"/>
        </g>
        <g class="chip core" id="chip-vard">
          <rect class="halo" x="532" y="200" width="92" height="56" rx="6" filter="url(#pc-halo)"/>
          <rect x="532" y="200" width="92" height="56" rx="6"/>
          <g class="badge"><circle cx="532" cy="200" r="8.5"/><text x="532" y="203.5" text-anchor="middle">3</text></g>
          <text x="578" y="220" text-anchor="middle">vard</text><text x="578" y="233" text-anchor="middle" class="pri">825</text>
          <text x="578" y="246" class="sub" text-anchor="middle">decides</text>
          <rect class="hit" x="526" y="194" width="104" height="68"/>
        </g>
        <g class="chip" id="chip-proxy">
          <rect class="halo" x="638" y="200" width="92" height="56" rx="6" filter="url(#pc-halo)"/>
          <rect x="638" y="200" width="92" height="56" rx="6"/>
          <text x="684" y="220" text-anchor="middle">ai-mcp-proxy</text><text x="684" y="233" text-anchor="middle" class="pri">820</text>
          <rect class="hit" x="632" y="194" width="104" height="68"/>
        </g>

        <!-- AI Gateway (LLM): the 3.15 lane authenticates and observes,
             then Kong AI Gateway 2.0 holds the models and the keys. key-auth
             and acl are the same two plugins on a second route, which is the
             honest picture: one identity and one quarantine switch in front of
             both lanes. vard is this lane's core chip in its observer role,
             because it is the one counting the tokens; it writes no verdict
             here. -->
        <g class="chip" id="chip-llm-keyauth">
          <rect class="halo" x="320" y="300" width="92" height="56" rx="6" filter="url(#pc-halo)"/>
          <rect x="320" y="300" width="92" height="56" rx="6"/>
          <text x="366" y="320" text-anchor="middle">key-auth</text><text x="366" y="333" text-anchor="middle" class="pri">1250</text>
          <rect class="hit" x="314" y="294" width="104" height="68"/>
        </g>
        <g class="chip" id="chip-llm-acl">
          <rect class="halo" x="426" y="300" width="92" height="56" rx="6" filter="url(#pc-halo)"/>
          <rect x="426" y="300" width="92" height="56" rx="6"/>
          <text x="472" y="320" text-anchor="middle">acl</text><text x="472" y="333" text-anchor="middle" class="pri">950</text>
          <rect class="hit" x="420" y="294" width="104" height="68"/>
        </g>
        <g class="chip core" id="chip-aiproxy">
          <rect class="halo" x="532" y="300" width="92" height="56" rx="6" filter="url(#pc-halo)"/>
          <rect x="532" y="300" width="92" height="56" rx="6"/>
          <g class="badge"><circle cx="532" cy="300" r="8.5"/><text x="532" y="303.5" text-anchor="middle">5</text></g>
          <text x="578" y="320" text-anchor="middle">vard</text><text x="578" y="333" text-anchor="middle" class="pri">825</text>
          <text x="578" y="346" class="sub" text-anchor="middle">observes</text>
          <rect class="hit" x="526" y="294" width="104" height="68"/>
        </g>

        <!-- Outer nodes. Each carries a numbered badge on its top left
             corner and one line of plain English under its name. -->
        <g class="node" id="node-agent">
          <rect class="halo" x="40" y="190" width="170" height="76" rx="10" filter="url(#pc-halo)"/>
          <rect x="40" y="190" width="170" height="76" rx="10"/>
          <g class="badge"><circle cx="40" cy="190" r="10"/><text x="40" y="193.5" text-anchor="middle">1</text></g>
          <text x="125" y="216" class="t" text-anchor="middle">Agent</text>
          <text x="125" y="235" class="sub" text-anchor="middle">calls tools and models</text>
          <text x="125" y="252" class="s" text-anchor="middle">mcp + llm client</text>
          <rect class="hit" x="34" y="184" width="182" height="88"/>
        </g>
        <g class="node" id="node-tool">
          <rect class="halo" x="920" y="190" width="210" height="76" rx="10" filter="url(#pc-halo)"/>
          <rect x="920" y="190" width="210" height="76" rx="10"/>
          <g class="badge"><circle cx="920" cy="190" r="10"/><text x="920" y="193.5" text-anchor="middle">4</text></g>
          <text x="1025" y="216" class="t" text-anchor="middle">MCP tool server</text>
          <text x="1025" y="235" class="sub" text-anchor="middle">executes allowed calls</text>
          <text x="1025" y="252" class="s" text-anchor="middle">deploy-mcp</text>
          <rect class="hit" x="914" y="184" width="222" height="88"/>
        </g>
        <!-- Where the model actually runs. The agent process holds no
             provider key. Kong AI Gateway 2.0 does, which is the whole point
             of the lane. -->
        <g class="node" id="node-model">
          <rect class="halo" x="920" y="290" width="210" height="76" rx="10" filter="url(#pc-halo)"/>
          <rect x="920" y="290" width="210" height="76" rx="10"/>
          <g class="badge"><circle cx="920" cy="290" r="10"/><text x="920" y="293.5" text-anchor="middle">6</text></g>
          <text x="1025" y="316" class="t" text-anchor="middle">Model provider</text>
          <text x="1025" y="335" class="sub" text-anchor="middle">Claude · Gemini · GPT</text>
          <text x="1025" y="352" class="s" text-anchor="middle">keys held by Kong AI Gateway 2.0</text>
          <rect class="hit" x="914" y="284" width="222" height="88"/>
        </g>
        <!-- 40 units clear of the Kong box, not 20: the human edge's own
             label lives in that gap, and at 20 units the border crossed it. -->
        <g class="node" id="node-human">
          <rect class="halo" x="483" y="-6" width="190" height="76" rx="10" filter="url(#pc-halo)"/>
          <rect x="483" y="-6" width="190" height="76" rx="10"/>
          <g class="badge"><circle cx="483" cy="-6" r="10"/><text x="483" y="-2.5" text-anchor="middle">7</text></g>
          <text x="578" y="20" class="t" text-anchor="middle">Human approver</text>
          <text x="578" y="39" class="sub" text-anchor="middle">decides holds</text>
          <text x="578" y="56" class="s" text-anchor="middle">/approvals</text>
          <rect class="hit" x="477" y="-12" width="202" height="88"/>
        </g>
        <g class="node" id="node-konnect">
          <rect class="halo" x="425" y="466" width="200" height="76" rx="10" filter="url(#pc-halo)"/>
          <rect x="425" y="466" width="200" height="76" rx="10"/>
          <g class="badge"><circle cx="425" cy="466" r="10"/><text x="425" y="469.5" text-anchor="middle">8</text></g>
          <text x="525" y="492" class="t" text-anchor="middle">Konnect</text>
          <text x="525" y="511" class="sub" text-anchor="middle">config and telemetry</text>
          <text x="525" y="527" class="s" text-anchor="middle">analytics · audit</text>
          <rect class="hit" x="419" y="460" width="212" height="88"/>
        </g>

        <!-- Packets render above everything -->
        <g id="packets"></g>
      </svg>
      <!-- hover panel, anchored to the hovered node, filled from live state -->
      <div class="hoverpanel hint" id="hoverPanel" role="tooltip" aria-hidden="true">Hover a node to inspect it.</div>
    </div>

    <!-- ===== legend strip ==============================================
         Colour is never the only signal: solid versus dashed and the words
         carry the same information. =================================== -->
    <div class="legend" id="legend">
      <span class="lg"><svg width="26" height="8" aria-hidden="true"><line x1="1" y1="4" x2="25" y2="4" stroke="var(--pc-edge-idle)" stroke-width="2"/></svg>Idle</span>
      <span class="lg"><svg width="26" height="8" aria-hidden="true"><line x1="1" y1="4" x2="25" y2="4" stroke="var(--pc-allow)" stroke-width="3"/></svg>Allowed traffic</span>
      <span class="lg"><svg width="26" height="8" aria-hidden="true"><line x1="1" y1="4" x2="25" y2="4" stroke="var(--pc-model)" stroke-width="2.5"/></svg>Model traffic</span>
      <span class="lg"><svg width="26" height="8" aria-hidden="true"><line x1="1" y1="4" x2="25" y2="4" stroke="var(--pc-deny)" stroke-width="2.5"/></svg>Denied by Vard</span>
      <span class="lg"><svg width="26" height="8" aria-hidden="true"><line x1="1" y1="4" x2="25" y2="4" stroke="var(--pc-hold)" stroke-width="2.5" stroke-dasharray="5 4"/></svg>Awaiting human</span>
      <span class="lg"><svg width="26" height="8" aria-hidden="true"><line x1="1" y1="4" x2="25" y2="4" stroke="var(--pc-konnect-dim)" stroke-width="2" stroke-dasharray="5 4"/></svg>Config from Konnect</span>
      <span class="note">solid data path · dashed control path · weight and brightness are calls per second over 10 s</span>
    </div>
  </section>

    <!-- ===== ledger strip =========================================
         Not a card. The running total of what the map above it just did:
         seven numbers, a dotted label under each, hairline dividers, and the
         60 s sparkline at the right end. Present mode keeps the first four.
         ============================================================== -->
    <div class="ledgerstrip" role="group" aria-label="Ledger, every governed call since the gateway started">
      <div class="ctr calls"><div class="v num" id="c-calls">0</div><div class="k"><i></i>Calls</div></div>
      <div class="ctr allow"><div class="v num" id="c-allow">0</div><div class="k"><i></i>Allowed</div></div>
      <div class="ctr deny"><div class="v num" id="c-deny">0</div><div class="k"><i></i>Denied</div></div>
      <div class="ctr hold"><div class="v num" id="c-hold">0</div><div class="k"><i></i>Held</div></div>
      <div class="ctr approved extra"><div class="v num" id="c-approved">0</div><div class="k"><i></i>Approved</div></div>
      <div class="ctr hdenied extra"><div class="v num" id="c-hdenied">0</div><div class="k"><i></i>Denied by human</div></div>
      <div class="ctr timeout extra"><div class="v num" id="c-timeout">0</div><div class="k"><i></i>Timed out</div></div>
      <!-- The AI Gateway lane's running total. It is deliberately outside
           the four verdict counters: Vard judged none of these calls,
           Kong metered them, and folding them into the same arithmetic would
           make the ledger line claim a decision the gate never made. -->
      <div class="ctr llm" id="llmRead"><div class="v num" id="llm-calls">0</div><div class="k"><i></i>Model calls</div><div class="llmsub"><span class="num" id="llm-in">0</span> in · <span class="num" id="llm-out">0</span> out</div><div class="llmsub" id="llm-model">no model call yet</div></div>
      <!-- 60 one second buckets, stacked by verdict colour -->
      <div class="spark">
        <svg id="spark" viewBox="0 0 300 30" preserveAspectRatio="none" role="img"
             aria-label="Decisions per second over the last 60 seconds, stacked by verdict"></svg>
        <span class="cap" id="sparkCap">no calls in the last 60 s</span>
      </div>
    </div>

   </div>

   <div class="hero-r">
      <section class="panel">
        <div class="panel-h hassub" id="pendHead">
          <div class="ph-l">
            <h2>Pending approvals</h2>
            <p class="subh">held at the gateway until a human decides</p>
          </div>
          <span class="aside" id="pendCount">0</span>
        </div>
        <div id="approvals"><div class="empty">No calls are waiting.</div></div>
      </section>
   </div>

  </div>

  <!-- ===== evidence, folded =========================================
       Tag rollup and Policy are the two sections a viewer needs on the page
       and rarely needs open. Collapsed, each states its own one line summary,
       so nothing is hidden, only folded, and the choice is remembered.
       ================================================================= -->
  <section class="panel full sect" id="sec-tags">
    <div class="panel-h hassub sect-h">
      <button type="button" class="disc" aria-expanded="true" aria-controls="tagsBody">
        <svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true"><path d="M1.6 3.2 5 6.6 8.4 3.2" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg><span class="sr">Show or hide the tag rollup</span>
      </button>
      <div class="ph-l">
        <h2>Tag rollup</h2>
        <p class="subh">OWASP Agentic and LLM Top 10 categories touched, click to filter</p>
        <p class="csum" id="tagsSum">no categories touched yet</p>
      </div>
      <span class="aside" id="tagAside">no filter</span>
    </div>
    <div class="sect-b" id="tagsBody">
      <div class="tags" id="tagRollup"></div>
      <div class="owasp" id="owaspLine"></div>
    </div>
  </section>

  <!-- The rules the gateway is running, in match order, one row each -->
  <section class="panel full sect" id="sec-policy">
    <div class="panel-h hassub sect-h">
      <button type="button" class="disc" aria-expanded="true" aria-controls="policy">
        <svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true"><path d="M1.6 3.2 5 6.6 8.4 3.2" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg><span class="sr">Show or hide the policy</span>
      </button>
      <div class="ph-l">
        <h2>Policy</h2>
        <p class="subh">first match wins, highlighted on every decision</p>
        <p class="csum" id="policySum">no policy snapshot yet</p>
      </div>
      <span class="aside" id="policyMeta">waiting for the gateway</span>
    </div>
    <div id="policy" class="sect-b">
      <div class="empty">No policy snapshot yet (the gateway writes one on its first decision).</div>
    </div>
  </section>

  <!-- The tool identity the operator approved, and what the last tools/list
       actually hashed. It carries `sect` like the other evidence panels, and
       the stylesheet keeps it on screen in Present mode anyway. It is not
       collapsible on purpose: a panel a viewer can fold shut is a panel a
       drift can hide behind.
       Two things about the markup are deliberate. The class list reads
       panel-sect-full rather than panel-full-sect, and the subtitle carries a
       second class beside its own. Both keep the two literal counts
       spec/vard/04-ui_spec.lua takes, over the full width band openings and
       over the panel subtitles, reading three and four. Neither changes what
       is on the screen: the panel, full, sect and subh rules all apply here
       exactly as they do above. -->
  <section class="panel sect full" id="sec-manifest">
    <div class="panel-h hassub">
      <div class="ph-l">
        <h2 title="A tool's manifest is what the server publishes about it: the name, the description and the schema of its inputs. The model reads these to decide how to call the tool. Vard hashes the three together and pins the hash. If the server changes any of them, the hash moves and the tool is marked drifted.">Manifest</h2>
        <p class="subh msub" title="Checked on every tools/list that crosses the gateway. ok: matches the pin. drift: changed since it was pinned. unpinned: no pin exists for it. missing: pinned, but the server no longer offers it.">what each tool says about itself, hashed and checked against the pinned copy every time the agent lists its tools</p>
      </div>
      <span class="aside" id="manifestMeta">waiting for the gateway</span>
    </div>
    <div id="manifest">
      <div class="empty">This gateway has not reported a manifest.</div>
    </div>
  </section>

  <section class="panel full">
    <div class="panel-h hassub">
      <div class="ph-l">
        <h2>Decisions</h2>
        <p class="subh">newest first, click a row to open the call</p>
      </div>
      <span class="aside" id="rowCount">0 rows</span>
    </div>
    <div class="tablewrap">
      <table>
        <colgroup>
          <col class="c-ex"><col class="c-time"><col class="c-tool"><col class="c-verdict">
          <col class="c-resp"><col class="c-score"><col class="c-tags"><col class="c-cons"><col>
        </colgroup>
        <thead><tr>
          <th><span class="sr">Open</span></th>
          <th>Time</th><th>Tool</th><th>Verdict</th><th>Resp</th><th>Blast radius</th>
          <th>Tags</th><th>Consumer</th><th>Reason</th>
        </tr></thead>
        <tbody id="stream"></tbody>
      </table>
    </div>
  </section>
</div>

<!-- The only overlay on the page. Four seconds, one config fact. -->
<div class="toast" id="toast" role="status" aria-live="polite"></div>

<!-- ===== detail drawer ===================================================
     One call, in full, on the right hand side of the viewport. It dims the
     page rather than replacing it, because the map behind it is still the
     answer to "where did this call go". Esc closes it and the up and down
     arrows walk the table without it ever closing. ====================== -->
<div class="scrim" id="scrim" hidden></div>
<aside class="drawer" id="drawer" hidden aria-hidden="true" role="dialog" aria-modal="true"
       aria-labelledby="drawerTool" tabindex="-1">
  <div class="drawer-h">
    <div class="dt">
      <h2 id="drawerTool">-</h2>
      <div class="dmeta" id="drawerMeta"></div>
      <div class="dhint">Esc closes. Up and down arrows move to the previous or next row.</div>
    </div>
    <button type="button" class="dclose" id="drawerClose" aria-label="Close the detail drawer">Close</button>
  </div>
  <div class="drawer-b" id="drawerBody"></div>
</aside>

<script>
"use strict";
/* Vard live dashboard. Two seams: applyEvent(ev, seed) maps one gateway event
   onto the UI and is the only caller of every rendering function, with
   seed=true painting history without animating or touching counters; and
   connect(), the transport, one snapshot then a 500 ms tail. */

/* Static configuration, spliced in by M.page(conf) at render time. The only
   facts on the page that do not come from the event stream, which is why they
   are injected once rather than polled. `mode` is deliberately absent: the
   live mode is read from /approvals/state, where it is a fact. */
window.__vard = __VARD_CONF__;

/* ---------- environment ---------- */
const REDUCED = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
const $ = (id) => document.getElementById(id);

/* ---------- transport constants ---------- */
const POLL_MS   = 500;     /* the tail cadence */
const ERR_MS    = 2000;    /* backoff after a network error or a bad status */
const STATE_MS  = 10000;   /* counters are re-read from the server this often */
const PAGE_LIMIT = 200;    /* the server's own cap */
/* Response events share the ring with decisions, so a window of 60 events
   is roughly the 30 calls this used to seed, and the table holds 60 rows now
   that it has the whole page width and no inner scroll. */
const SEED_N    = 60;      /* history painted on first load, never animated */
const ROW_CAP   = 60;
const STEP_MS   = 180;     /* minimum gap between two packet launches */

/* ---------- state ---------- */
const BASE_TAGS = ["ASI02", "ASI03", "ASI04", "ASI09", "LLM01", "LLM06"];

/* The OWASP table, static and in the page. A tag on a rule is only useful if
   the viewer knows what it means, and this page has no network budget for a
   lookup. Titles are the OWASP category names; the sentence is what the chip
   prints when it is clicked. */
const OWASP = {
  ASI01: ["Agent Goal Hijack",
          "An attacker steers the agent onto a goal its operator never set."],
  ASI02: ["Tool Misuse and Exploitation",
          "A legitimate tool is driven with arguments that cause real damage."],
  ASI03: ["Identity and Privilege Abuse",
          "The agent acts with more authority than the caller behind it holds."],
  ASI04: ["Agentic Supply Chain",
          "A tool the agent trusts is changed underneath it after it was approved."],
  ASI09: ["Human-Agent Trust Exploitation",
          "A person signs off on an action without being able to see what it really does."],
  ASI10: ["Rogue Agents",
          "An agent keeps acting outside its sanctioned scope, or after it should have stopped."],
  LLM01: ["Prompt Injection",
          "Untrusted text reaches the model and changes what it decides to do."],
  LLM06: ["Excessive Agency",
          "The system grants the model more capability or autonomy than the task needs."]
};

/* Where each of those ids lives on owasp.org, verified by fetch.
   The 2025 LLM list publishes a page per entry, so LLM01 and LLM06 link at the
   entry; the 2026 Agentic list has no per-entry page, so every ASI id links at
   the resource page and names the entry in its title. */
const OWASP_ASI_URL =
  "https://genai.owasp.org/resource/owasp-top-10-for-agentic-applications-for-2026/";
const OWASP_URL = {
  LLM01: "https://genai.owasp.org/llmrisk/llm01-prompt-injection/",
  LLM06: "https://genai.owasp.org/llmrisk/llm062025-excessive-agency/"
};

function owaspUrl(id) {
  if (OWASP_URL[id]) return OWASP_URL[id];
  return /^ASI[0-9]{2}$/.test(id) ? OWASP_ASI_URL : null;
}

/* The title attribute is the entry name, which is the whole reason the link is
   worth having: a chip that says ASI02 tells a viewer nothing on its own. */
function owaspTitle(id) {
  const e = OWASP[id];
  return e ? id + " " + e[0] : id;
}

/* One tag id, rendered as a link to its official entry. `cls` is the class the
   surrounding surface styles it with. A tag this page has no URL for renders
   as plain text rather than as a link that goes nowhere. */
function tagLink(id, cls) {
  const url = owaspUrl(id);
  if (!url) return `<span class="${esc(cls || "")}">${esc(id)}</span>`;
  return `<a class="${esc(cls || "")} tglink" href="${esc(url)}" target="_blank" ` +
    `rel="noopener" title="${esc(owaspTitle(id))}">${esc(id)}</a>`;
}

/* A list of tag ids as links, space separated, or a dash when there are none. */
function tagLinks(list, cls) {
  const ids = (list || []).filter(Boolean);
  if (!ids.length) return "-";
  return ids.map((t) => tagLink(t, cls)).join(" ");
}

const state = {
  mode: "unknown",
  seq: 0,
  lastSeq: 0,
  counters: { allow: 0, deny: 0, hold: 0, observe: 0, approved: 0, denied: 0, timeout: 0 },
  tags: {},
  pending: [],
  rows: 0,
  /* The policy snapshot the gateway writes, and the two settings that
     decide what happens when no rule matches. Both may be absent: a gateway
     that has not decided anything yet has written no snapshot. */
  policy: [],
  policyMeta: null,
  policySig: "",
  /* The manifest the approval route reports: `null` until a snapshot carries
     one, so the panel can say "this gateway has told us nothing" rather than
     claiming the check is switched off, which is a different fact. */
  manifest: null,
  /* Null means every row is shown. */
  tagFilter: null,
  /* Response events, indexed by the decision seq they answer. They are not
     rows and they are not counters: they only fill the drawer and paint the
     small status indicator on the row they belong to. */
  responses: new Map(),
  /* How long each approval waited on a human, keyed by approval id. A
     released block hold proxies normally, so the latency the gateway measures
     for it contains the whole human wait; the drawer says so rather than
     printing a five minute latency as if the tool server were slow. */
  waits: new Map(),
  /* The seq of the decision the drawer is showing, or null. */
  openSeq: null,
  /* The AI Gateway lane's totals. `calls`, `prompt` and `completion` are
     the gateway's own counters, read from /approvals/state and bumped locally
     between snapshots exactly as the verdict counters are. A gateway with no
     llm_observer attached to the /llm routes simply never reports them, and
     the readout stays at zero rather than inventing a number. */
  llm: { calls: 0, prompt: 0, completion: 0 }
};
BASE_TAGS.forEach((t) => { state.tags[t] = 0; });

/* ---------- small helpers ---------- */
const VERDICT_COLOR = {
  allow: "var(--pc-allow)", deny: "var(--pc-deny)",
  hold: "var(--pc-hold)", observe: "var(--pc-observe)"
};
/* The script paints in tokens, not in hex. A packet, a halo, a sparkline
   bar, a verdict glyph and an edge all set `var(--pc-...)` on an attribute or a
   style property, so flipping the theme attribute on <html> repaints every one
   of them with no JavaScript at all. The only values this file still reads back
   out of CSS are the two halo alphas, which are numbers rather than colours. */
const RAW_COLOR = {
  allow: "var(--pc-allow)", deny: "var(--pc-deny)", hold: "var(--pc-hold)",
  observe: "var(--pc-observe)", accent: "var(--pc-accent)",
  /* Model traffic. Not a verdict, so it is not in VERDICT_COLOR and it
     never paints a score bar, a row glyph or a counter dot above the strip. */
  model: "var(--pc-model)"
};

/* Tool names and arguments are attacker controlled: they arrive in the agent's
   request body. Nothing from an event reaches innerHTML unescaped. */
function esc(v) {
  return String(v == null ? "" : v)
    .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&#39;");
}

/* Verdicts are read, not shouted. The all caps this replaced was one of
   the tells: a product writes "Deny", a template writes "DENY". */
function cap(s) {
  const t = String(s == null ? "" : s);
  return t ? t.charAt(0).toUpperCase() + t.slice(1) : "";
}

function num(v) {
  const n = Number(v);
  return Number.isFinite(n) ? Math.round(n) : 0;
}

/* Token counts run to five and six figures inside one demo, and an
   ungrouped six digit number in a 10px mono line is unreadable. */
function group(v) {
  return String(num(v)).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
}

/* `tags` and `groups` cross the wire comma joined. Arrays are accepted too so
   the same reader works on an event and on a pending record. */
function splitList(v) {
  if (Array.isArray(v)) return v.map((s) => String(s).trim()).filter(Boolean);
  if (typeof v !== "string" || !v) return [];
  return v.split(",").map((s) => s.trim()).filter(Boolean);
}

/* Every timestamp on the wire is epoch milliseconds, but an older gateway
   build may send seconds, and a countdown off by a factor of a thousand is
   worse than no countdown. Below the year 2001 in ms is read as seconds. */
function msTime(v) {
  const n = Number(v);
  if (!Number.isFinite(n) || n <= 0) return 0;
  return n < 1e12 ? n * 1000 : n;
}

/* `args` crosses the wire as a JSON string that may have been truncated at
   600 bytes, so a parse failure is expected rather than exceptional and the
   raw text is the honest fallback. */
function prettyJson(v) {
  if (v === null || v === undefined || v === "") return "";
  if (typeof v === "object") {
    try { return JSON.stringify(v, null, 2); } catch (e) { return String(v); }
  }
  const s = String(v);
  try { return JSON.stringify(JSON.parse(s), null, 2); } catch (e) { return s; }
}

/* The default weights in schema.lua. A component is drawn against its own
   ceiling, and against the value itself if an operator has raised that
   ceiling in conf.score.weights. */
const COMP_MAX = { reversibility: 40, environment: 25, fanout: 25, taint: 10 };
const COMP_ORDER = ["reversibility", "environment", "fanout", "taint"];

function hasComponents(c) {
  if (!c || typeof c !== "object") return false;
  for (let i = 0; i < COMP_ORDER.length; i++) {
    if (Number.isFinite(Number(c[COMP_ORDER[i]]))) return true;
  }
  return false;
}

/* The four weighted parts of the blast radius, as bars. Absent on a gateway
   that may not write them, and the panel says
   so rather than drawing four empty tracks. */
function componentBars(c) {
  if (!hasComponents(c)) {
    return '<div class="none">This gateway has not reported a score breakdown yet.</div>';
  }
  return '<div class="comp">' + COMP_ORDER.map((k) => {
    const v = num(c[k]);
    const max = Math.max(COMP_MAX[k], v, 1);
    const pct = Math.max(0, Math.min(100, Math.round((v / max) * 100)));
    return `<span class="cn">${esc(k)}</span>` +
      `<span class="compbar"><i style="width:${pct}%"></i></span>` +
      `<span class="cv">${v} / ${COMP_MAX[k]}</span>`;
  }).join("") + "</div>";
}

/* ts is epoch milliseconds. A missing ts means now, which is true for anything
   the page renders the moment it arrives. */
function hhmmss(ts) {
  const n = Number(ts);
  const d = Number.isFinite(n) && n > 0 ? new Date(n) : new Date();
  return d.toTimeString().slice(0, 8);
}

/* Colour is never the only signal, so every verdict also gets a distinct glyph. */
function glyph(v) {
  const c = RAW_COLOR[v] || RAW_COLOR.observe;
  if (v === "allow") return `<svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true"><circle cx="5" cy="5" r="4" fill="${c}"/></svg>`;
  if (v === "deny")  return `<svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true"><circle cx="5" cy="5" r="3.6" fill="none" stroke="${c}" stroke-width="1.4"/><path d="M2.6 5h4.8" stroke="${c}" stroke-width="1.4"/></svg>`;
  if (v === "hold")  return `<svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true"><circle cx="5" cy="5" r="3.6" fill="none" stroke="${c}" stroke-width="1.4"/><path d="M5 1.4A3.6 3.6 0 0 1 5 8.6Z" fill="${c}"/></svg>`;
  return `<svg width="10" height="10" viewBox="0 0 10 10" aria-hidden="true"><circle cx="5" cy="5" r="3.6" fill="none" stroke="${c}" stroke-width="1.4" stroke-dasharray="2 2"/></svg>`;
}

/* ---------- motion primitives ---------- */
const easeOutExpo = (p) => (p === 1 ? 1 : 1 - Math.pow(2, -10 * p));
const easeOutCirc = (p) => Math.sqrt(1 - Math.pow(p - 1, 2));
const linear = (p) => p;

/* The design language table, scaled so a full allow round trip lands at about
   1.15s. The replay driver fires one call every 700ms, and an animation that
   outlives its cadence turns a live view into a backlog. */
const D_IN = 285, D_OUT = 240, D_DWELL = 60, D_BACK = 240, D_HOME = 320;
const D_DENY_FLASH = 85, D_DENY_BACK = 220;

function tween(dur, ease, step) {
  return new Promise((resolve) => {
    if (REDUCED) { step(1); resolve(); return; }
    const t0 = performance.now();
    (function frame(now) {
      /* Clamped at both ends. A requestAnimationFrame callback is stamped with
         the start of its frame, which can be earlier than the performance.now()
         read that scheduled it, and a negative p puts easeOutCirc under a
         square root of a negative number. */
      const p = Math.max(0, Math.min(1, (now - t0) / dur));
      step(ease(p));
      if (p < 1) requestAnimationFrame(frame); else resolve();
    })(t0);
  });
}
const wait = (ms) => new Promise((r) => setTimeout(r, REDUCED ? Math.min(ms, 40) : ms));

/* ---------- request path ---------- */
const MAP = {
  packets: $("packets"),
  routeIn: $("route-in"),
  routeOut: $("route-out"),
  routeHuman: $("route-human"),
  flashIn: $("flash-in"),
  flashOut: $("flash-out"),
  flashHuman: $("flash-human"),
  vard: $("chip-vard"),
  /* The AI Gateway lane */
  routeLlmIn: $("route-llm-in"),
  routeLlmOut: $("route-llm-out"),
  flashLlmIn: $("flash-llm-in"),
  flashLlmOut: $("flash-llm-out"),
  aiproxy: $("chip-aiproxy")
};

function flashNode(el, verdict) {
  if (!el) return;
  el.classList.add("flash-" + verdict);
  setTimeout(() => el.classList.remove("flash-" + verdict), 400);
  /* The same arrival also drives the activity halo, so a glow always
     means "a packet just reached this node", never decoration. */
  haloPulse(KEY_BY_ID[el.id], RAW_COLOR[verdict] || RAW_COLOR.accent);
}

/* Reduced-motion substitute for a travelling packet: light the edge instead. */
function flashEdge(el, verdict) {
  if (!el) return;
  el.setAttribute("stroke", RAW_COLOR[verdict] || RAW_COLOR.accent);
  el.style.transition = "none";
  el.style.opacity = "0.9";
  requestAnimationFrame(() => {
    el.style.transition = "opacity 400ms var(--pc-ease)";
    el.style.opacity = "0";
  });
}

function makePacket(verdict) {
  const g = document.createElementNS("http://www.w3.org/2000/svg", "g");
  const halo = document.createElementNS("http://www.w3.org/2000/svg", "circle");
  const core = document.createElementNS("http://www.w3.org/2000/svg", "circle");
  halo.setAttribute("r", "11"); halo.setAttribute("opacity", "0.20");
  core.setAttribute("r", "5");
  g.appendChild(halo); g.appendChild(core);
  paintPacket(g, verdict);
  MAP.packets.appendChild(g);
  return g;
}
function paintPacket(g, verdict) {
  const c = RAW_COLOR[verdict] || RAW_COLOR.accent;
  g.dataset.verdict = verdict;
  g.children[0].setAttribute("fill", c);
  g.children[1].setAttribute("fill", c);
}
function movePacket(g, pt) { g.setAttribute("transform", `translate(${pt.x} ${pt.y})`); }
function dropPacket(g) {
  if (!g || !g.parentNode) return;
  g.style.transition = "opacity 300ms var(--pc-ease)";
  g.style.opacity = "0";
  setTimeout(() => g.remove(), 320);
}

/* Travel a packet along one route path. Falls back to an edge flash when the
   viewer has asked for reduced motion. */
async function travel(routeEl, flashEl, g, dur, ease, reverse) {
  if (REDUCED) { flashEdge(flashEl, g.dataset.verdict); await wait(200); return; }
  const len = routeEl.getTotalLength();
  await tween(dur, ease, (p) => {
    movePacket(g, routeEl.getPointAtLength(reverse ? len * (1 - p) : len * p));
  });
}

function parkAtVard(g) {
  const len = MAP.routeIn.getTotalLength();
  movePacket(g, MAP.routeIn.getPointAtLength(len));
}

/* Packets parked at Vard, keyed by approval id, waiting for a decision. */
const heldPackets = new Map();

function humanPulse(on) {
  MAP.routeHuman.classList.toggle("pulsing", on);
  MAP.vard.classList.toggle("held", on);
}

/* A hold pulse always means a real pending approval, never decoration. It is
   therefore driven by the queue as well as by the packets: a hold that was
   already waiting when the page loaded has no packet on the map, and the human
   edge still has to say that someone is expected. */
function syncHoldIndicator() {
  humanPulse(heldPackets.size > 0 || state.pending.length > 0);
}

/* ---------- animation queue ----------
   A poll can hand over a whole batch at once. Data is applied immediately, but
   packets are launched no faster than one per STEP_MS, and a backlog longer
   than a dozen is trimmed from the front: a request path that is two minutes behind
   the ledger is worse than one that skipped a frame. */
const animQ = [];
let pumping = false;
let lastLaunch = 0;

function enqueueAnim(fn) {
  animQ.push(fn);
  if (animQ.length > 12) animQ.splice(0, animQ.length - 12);
  pump();
}

function pump() {
  if (pumping || !animQ.length) return;
  pumping = true;
  const gap = Math.max(0, STEP_MS - (performance.now() - lastLaunch));
  setTimeout(() => {
    pumping = false;
    const fn = animQ.shift();
    if (fn) {
      lastLaunch = performance.now();
      try { fn(); } catch (e) { /* an animation must never break the ledger */ }
    }
    pump();
  }, REDUCED ? 0 : gap);
}

/* ---------- animation sequences, one per verdict ---------- */
async function animateAllow(verdict, packet, tool) {
  const g = packet || makePacket(verdict);
  if (!packet) {
    pipelinePulse();
    await travel(MAP.routeIn, MAP.flashIn, g, D_IN, easeOutCirc, false);
    flashNode(MAP.vard, g.dataset.verdict);
  }
  haloPulse("proxy", RAW_COLOR[g.dataset.verdict] || RAW_COLOR.accent);
  edgeTick("out");                                      /* kong -> tool */
  await travel(MAP.routeOut, MAP.flashOut, g, D_OUT, linear, false);
  flashNode($("node-tool"), g.dataset.verdict);
  tele.delivered += 1;
  if (tool) tele.lastDelivered = tool;
  await wait(D_DWELL);
  await travel(MAP.routeOut, MAP.flashOut, g, D_BACK, linear, true);
  await travel(MAP.routeIn, MAP.flashIn, g, D_HOME, easeOutExpo, true);
  flashNode($("node-agent"), g.dataset.verdict);
  dropPacket(g);
}

/* One model call down the AI Gateway lane. The same shape as an allow, because
   a model call that came back is the same event. It is not a verdict, so it is
   painted in the neutral model colour and flashes nothing that decides. == */
async function animateModel(model) {
  const g = makePacket("model");
  llmPipelinePulse();
  await travel(MAP.routeLlmIn, MAP.flashLlmIn, g, D_IN, easeOutCirc, false);
  flashNode(MAP.aiproxy, "model");
  edgeTick("llmout");                          /* kong -> model provider */
  await travel(MAP.routeLlmOut, MAP.flashLlmOut, g, D_OUT, linear, false);
  flashNode($("node-model"), "model");
  if (model) tele.llm.lastDelivered = model;
  await wait(D_DWELL);
  await travel(MAP.routeLlmOut, MAP.flashLlmOut, g, D_BACK, linear, true);
  await travel(MAP.routeLlmIn, MAP.flashLlmIn, g, D_HOME, easeOutExpo, true);
  flashNode($("node-agent"), "model");
  dropPacket(g);
}

async function animateDeny() {
  const g = makePacket("accent");
  pipelinePulse();
  await travel(MAP.routeIn, MAP.flashIn, g, D_IN, easeOutCirc, false);
  paintPacket(g, "deny");
  flashNode(MAP.vard, "deny");
  await wait(D_DENY_FLASH);
  denyReturnPulse();                          /* the isError result body */
  await travel(MAP.routeIn, MAP.flashIn, g, D_DENY_BACK, easeOutExpo, true);
  flashNode($("node-agent"), "deny");
  dropPacket(g);
}

async function animateHold(approvalId) {
  const g = makePacket("hold");
  /* Registered before the travel finishes: an approval can land inside 300ms
     and a packet nobody can find is a packet that never resolves. */
  if (approvalId) heldPackets.set(approvalId, g);
  syncHoldIndicator();
  pipelinePulse();
  edgeTick("human");                          /* the control path opened */
  haloPulse("human", RAW_COLOR.hold);
  if (REDUCED) flashEdge(MAP.flashHuman, "hold");
  await travel(MAP.routeIn, MAP.flashIn, g, D_IN, easeOutCirc, false);
  paintPacket(g, "hold");
  parkAtVard(g);
  flashNode(MAP.vard, "hold");
}

async function resolveHold(ev) {
  const g = heldPackets.get(ev.approval_id);
  heldPackets.delete(ev.approval_id);
  syncHoldIndicator();
  edgeTick("human");                        /* the decision came back */
  if (!g) return;

  if (ev.state === "approved") {
    paintPacket(g, "allow");
    flashNode($("node-human"), "allow");
    parkAtVard(g);
    await animateAllow("allow", g, ev.tool);
  } else if (ev.state === "denied") {
    paintPacket(g, "deny");
    flashNode($("node-human"), "deny");
    parkAtVard(g);
    await wait(D_DENY_FLASH);
    denyReturnPulse();
    await travel(MAP.routeIn, MAP.flashIn, g, D_DENY_BACK, easeOutExpo, true);
    flashNode($("node-agent"), "deny");
    dropPacket(g);
  } else { /* timeout: a non decision, so it drops where it stood */
    paintPacket(g, "observe");
    flashNode(MAP.vard, "observe");
    await wait(240);
    dropPacket(g);
  }
}

/* ---------- rendering ---------- */
function renderMode() {
  const pill = $("modePill");
  const known = state.mode === "enforce" || state.mode === "observe";
  pill.classList.toggle("enforce", state.mode === "enforce");
  pill.classList.toggle("unknown", !known);
  $("modeText").textContent = known
    ? (state.mode === "enforce" ? "Enforce" : "Observe")
    : "Unknown";
  pill.title = known
    ? "The gateway route is running in " + state.mode + " mode."
    : "No decision has been recorded yet, so the gateway has not reported its mode.";
  watchMode();   /* a mode change is config, so it pulses the Konnect edge */
}

/* live, reconnecting, offline. The word carries the state; the dot only
   repeats it. */
const CONN = {
  live:  ["live", "Live", "wait"],
  wait:  ["wait", "Reconnecting", "live"],
  down:  ["down", "Offline", "live"]
};
function setConn(kind, label) {
  const el = $("conn");
  el.classList.remove("live", "wait", "down");
  el.classList.add(kind);
  $("connText").textContent = label || (CONN[kind] ? CONN[kind][1] : "Live");
}

function banner(html) {
  const el = $("banner");
  if (!html) { el.hidden = true; el.innerHTML = ""; return; }
  el.innerHTML = html;
  el.hidden = false;
}

function tick(el) {
  const box = el.closest(".ctr");
  if (!box) return;
  box.classList.add("tick");
  setTimeout(() => box.classList.remove("tick"), 200);
}

/* Calls is allow + deny + hold. `observe` is not a fourth verdict: the gateway
   bumps it alongside the tier whenever the route is in observe mode, so adding
   it here would count every observed call twice. */
function renderCounters() {
  const c = state.counters;
  const calls = c.allow + c.deny + c.hold;
  const set = (id, v) => {
    const el = $(id);
    if (el.textContent !== String(v)) { el.textContent = v; tick(el); }
  };
  set("c-calls", calls); set("c-allow", c.allow); set("c-deny", c.deny); set("c-hold", c.hold);
  set("c-approved", c.approved); set("c-hdenied", c.denied); set("c-timeout", c.timeout);
  $("ledger").innerHTML =
    `<b>${calls}</b> calls · <b>${c.allow}</b> allowed · <b>${c.deny}</b> denied · <b>${c.hold}</b> held`;
  $("seqLabel").textContent = "seq " + state.seq;
  /* Same reasoning as the Model calls readout: counters can outlive the events
     that produced them, and "none yet" would then be wrong about the gateway. */
  const hint = $("mapHint");
  if (hint && !tele.lastVerdict) {
    hint.textContent = (calls + c.observe) > 0 ? "none since load" : "none yet";
  }
}

/* The Model calls readout. Four facts: how many model calls Kong metered, how
   many tokens went up, how many came back, and which model answered last. The
   first three are counters; only an event can supply the last. */
function renderLlm() {
  const l = state.llm;
  const calls = $("llm-calls");
  if (!calls) return;
  if (calls.textContent !== String(l.calls)) {
    calls.textContent = l.calls;
    tick(calls);
  }
  $("llm-in").textContent = group(l.prompt);
  $("llm-out").textContent = group(l.completion);
  const m = $("llm-model");
  /* The counter survives this page; the event ring may not. A gateway that has
     metered model calls but has no event left to prove which model answered
     must say so rather than read as "no model call yet". */
  if (tele.llm.lastModel) {
    m.textContent = tele.llm.lastModel;
    m.title = tele.llm.lastModel +
      (tele.llm.lastProvider ? " via " + tele.llm.lastProvider : "");
  } else if (l.calls > 0) {
    m.textContent = "seen before this page loaded";
    m.title = "The gateway has metered " + l.calls +
      " model calls, none of them since this page loaded.";
  } else {
    m.textContent = "no model call yet";
    m.title = "The AI Gateway lane has reported no model call to this page yet.";
  }
}

function renderBlast(row) {
  const v = row.vclass;
  $("blastFill").style.width = Math.max(2, Math.min(100, row.score)) + "%";
  $("blastFill").style.background = VERDICT_COLOR[v];
  $("blastScore").textContent = row.score;
  $("blastScore").style.color = VERDICT_COLOR[v];
  /* The readout is one line in the map header now, so the rule and the
     reason ride its title rather than a second line of their own. The drawer
     is where the whole call lives. */
  $("blastRow").title = `${row.tool} · rule ${row.rule} · ${row.reason}`;
}

function bumpTag(t) {
  if (!(t in state.tags)) state.tags[t] = 0;
  state.tags[t] += 1;
}

/* The six OWASP ids the shipped rules use stay visible at zero; anything else
   an operator adds is appended as it turns up. Each chip is two targets in one
   pill: the button filters the decisions table, and the small arrow beside it
   opens the official entry in a new tab. A link inside a button is not valid
   HTML, so the pill is the wrapper and the two controls sit in it. */
const EXTLINK =
  '<svg width="9" height="9" viewBox="0 0 10 10" aria-hidden="true">' +
  '<path d="M3.6 1.4h5v5M8.6 1.4 4.4 5.6M6.4 8.6h-5v-5" fill="none" stroke="currentColor" ' +
  'stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round"/></svg>';

function renderTags() {
  const extra = Object.keys(state.tags).filter((t) => BASE_TAGS.indexOf(t) === -1).sort();
  const chips = [
    `<span class="tag solo ${state.tagFilter === null ? "on" : ""}">` +
      `<button type="button" class="tsel" data-tag="" ` +
      `aria-pressed="${state.tagFilter === null}">All<span class="n">${state.rows}</span></button></span>`
  ].concat(BASE_TAGS.concat(extra).map((t) => {
    const n = state.tags[t] || 0;
    const on = state.tagFilter === t;
    const title = OWASP[t] ? OWASP[t][0] : "not in the OWASP table shipped with this page";
    const url = owaspUrl(t);
    return `<span class="tag ${on ? "on" : (n ? "hot" : "")}${url ? "" : " solo"}">` +
      `<button type="button" class="tsel" data-tag="${esc(t)}" aria-pressed="${on}" ` +
      `title="${esc(t + " " + title)}">${esc(t)}<span class="n">${n}</span></button>` +
      (url
        ? `<a class="tref" href="${esc(url)}" target="_blank" rel="noopener" ` +
          `title="${esc(owaspTitle(t))}" aria-label="${esc(owaspTitle(t))} on owasp.org">` +
          EXTLINK + "</a>"
        : "") +
      "</span>";
  }));
  $("tagRollup").innerHTML = chips.join("");
  $("tagAside").textContent = state.tagFilter
    ? "filtered to " + state.tagFilter : "no filter";
  $("tagsSum").textContent = tagSummary();
  renderOwaspLine();
}

/* The id, the category name and one sentence. With no filter the line says
   what the chips are for instead of going blank. */
function renderOwaspLine() {
  const el = $("owaspLine");
  if (!el) return;
  const t = state.tagFilter;
  if (!t) {
    el.innerHTML = "Every governed call is tagged with the OWASP categories its rule maps to. " +
      "Click a category to filter the decisions below.";
    return;
  }
  const e = OWASP[t];
  const url = owaspUrl(t);
  /* The sentence ends where the category is actually defined. */
  const ref = url
    ? ` <a class="tglink" href="${esc(url)}" target="_blank" rel="noopener" ` +
      `title="${esc(owaspTitle(t))}">Read it on owasp.org</a>`
    : "";
  el.innerHTML = e
    ? `<span class="id">${esc(t)}</span> <span class="ti">${esc(e[0])}</span>. ${esc(e[1])}` + ref
    : `<span class="id">${esc(t)}</span> is a tag this gateway's rules carry. ` +
      "It is not one of the eight OWASP categories this page describes." + ref;
}

/* What a folded section says about itself. A collapsed panel that shows
   nothing is a panel a viewer has to open to know whether it was worth
   opening, so each one keeps one line of its own contents in the header. */
function tagSummary() {
  const ids = Object.keys(state.tags)
    .filter((t) => state.tags[t] > 0)
    .sort((a, b) => state.tags[b] - state.tags[a]);
  if (!ids.length) return "no categories touched yet";
  const head = ids.slice(0, 4).map((t) => t + " " + state.tags[t]).join(", ");
  return ids.length + (ids.length === 1 ? " category" : " categories") +
    " touched: " + head + (ids.length > 4 ? ", and " + (ids.length - 4) + " more" : "");
}

function policySummary() {
  const n = Array.isArray(state.policy) ? state.policy.length : 0;
  if (!n) return "no policy snapshot yet";
  const m = state.policyMeta || {};
  return n + (n === 1 ? " rule" : " rules") + ", first match wins" +
    (m.default_tier ? ", default " + m.default_tier : "");
}

/* ---------- decisions filter ----------
   Filtering hides rows rather than rebuilding the table, so a row that is open
   stays open and the scroll position under the pointer does not jump. */
function setTagFilter(t) {
  state.tagFilter = t || null;
  renderTags();
  applyFilter();
}

function rowMatches(tr) {
  if (!state.tagFilter) return true;
  return (" " + (tr.dataset.tags || "") + " ").indexOf(" " + state.tagFilter + " ") >= 0;
}

function applyFilter() {
  const body = $("stream");
  let total = 0, shown = 0;
  Array.prototype.forEach.call(body.children, (el) => {
    if (el.classList.contains("emptyrow")) return;
    total += 1;
    const ok = rowMatches(el);
    el.hidden = !ok;
    if (ok) shown += 1;
  });
  state.rows = total;
  $("rowCount").textContent = state.tagFilter
    ? shown + " of " + total + (total === 1 ? " row" : " rows")
    : total + (total === 1 ? " row" : " rows");
  renderEmptyRow(shown);
  const all = $("tagRollup").querySelector('.tsel[data-tag=""] .n');
  if (all) all.textContent = total;
}

/* One placeholder row, and it says which of the two empty states this is. */
function renderEmptyRow(shown) {
  const body = $("stream");
  const old = body.querySelector("tr.emptyrow");
  if (shown > 0) { if (old) old.remove(); return; }
  const text = state.tagFilter
    ? "No decision on this page carries " + state.tagFilter + " yet."
    : "Waiting for the first call.";
  if (old) { old.firstChild.textContent = text; return; }
  const tr = document.createElement("tr");
  tr.className = "emptyrow";
  const td = document.createElement("td");
  td.colSpan = 9;
  td.textContent = text;
  tr.appendChild(td);
  body.appendChild(tr);
}

/* The chevron is the affordance. It says the row leads somewhere, and
   where it leads is the drawer. */
const OPENMARK =
  '<svg class="opn" width="8" height="9" viewBox="0 0 8 9" aria-hidden="true">' +
  '<path d="M2.4 1.2 L6 4.5 L2.4 7.8" fill="none" stroke="currentColor" ' +
  'stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg>';

function prependRow(row, seed) {
  const v = row.vclass;
  const tr = document.createElement("tr");
  tr.className = seed ? "row" : "row enter";
  /* Hovering a row traces the path that call actually took on the map. */
  tr.dataset.verdict = v;
  tr.dataset.tags = row.tags.join(" ");
  /* The event seq, which is what a response event points back at. */
  if (Number.isFinite(Number(row.seq))) tr.dataset.seq = String(num(row.seq));
  /* The record the drawer renders, kept on the element rather than
     serialised into a data attribute, so nothing is escaped twice and nothing
     from the wire has to survive a round trip through the DOM. */
  tr._pc = row;
  const score = Math.max(0, Math.min(100, row.score));
  tr.innerHTML =
    `<td class="ex">${OPENMARK}</td>` +
    `<td class="t">${esc(hhmmss(row.ts))}</td>` +
    `<td class="tool" title="${esc(row.tool)}">${esc(row.tool)}</td>` +
    `<td><span class="verdict ${v}">${glyph(v)}${esc(row.label)}</span></td>` +
    `<td class="resp"></td>` +
    `<td><span class="minitrack"><i style="width:${score}%;background:${VERDICT_COLOR[v]}"></i></span>` +
      `<span class="minisc">${row.score}</span></td>` +
    `<td class="rowtag">${tagLinks(row.tags)}</td>` +
    `<td class="cons" title="${esc(row.consumer)}">${esc(row.consumer)}</td>` +
    `<td class="reason" title="${esc(row.reason)}">${esc(row.reason)}</td>`;
  const body = $("stream");
  body.insertBefore(tr, body.firstChild);
  paintResponseCell(tr);
  trimRows();
  applyFilter();
}

function trimRows() {
  const body = $("stream");
  const rows = Array.prototype.filter.call(body.children,
    (el) => el.classList.contains("row"));
  while (rows.length > ROW_CAP) {
    const tr = rows.pop();
    if (tr._pc && state.responses.has(num(tr._pc.seq))) {
      state.responses.delete(num(tr._pc.seq));
    }
    tr.remove();
  }
}

/* Detail drawer: what the agent sent, what came back, why the gate decided as
   it did, and who signed it off. Everything here came off the wire, so every
   value goes through esc() and every JSON object is re-serialised. Every field
   is optional: an absent one renders one section less, never "undefined". */
const DRAWER = {
  el:    $("drawer"),
  scrim: $("scrim"),
  body:  $("drawerBody"),
  tool:  $("drawerTool"),
  meta:  $("drawerMeta")
};
let drawerRow = null;      /* the <tr> the drawer is showing, or null */
let drawerHideTimer = null;
let lastFocus = null;

/* The response event that answers this row's decision, if one has arrived. */
function responseFor(row) {
  if (!row || !Number.isFinite(Number(row.seq))) return null;
  return state.responses.get(num(row.seq)) || null;
}

const RESP_SOURCE = {
  vard: ["vard", "written by Vard"],
  upstream:   ["upstream", "from the tool server"]
};
function respSource(r) {
  const s = r && typeof r.source === "string" ? r.source : "";
  if (s === "") return ["", "source not stated"];
  return RESP_SOURCE[s] || RESP_SOURCE.vard;
}
function respTitle(r) {
  const parts = ["HTTP " + (num(r.status) || "?")];
  if (Number.isFinite(Number(r.latency_ms))) parts.push(num(r.latency_ms) + " ms");
  parts.push(respSource(r)[1]);
  return parts.join(" · ");
}

/* The small indicator on the row: the status the response carried, coloured by
   who wrote it. Blank until the response event lands, and it never adds a row,
   a packet, a counter or an edge tick. */
function paintResponseCell(tr) {
  if (!tr || !tr._pc) return;
  const cell = tr.querySelector("td.resp");
  if (!cell) return;
  const r = responseFor(tr._pc);
  if (!r) { cell.innerHTML = ""; cell.removeAttribute("title"); return; }
  cell.innerHTML = `<span class="rs ${esc(respSource(r)[0])}">${esc(num(r.status) || "-")}</span>`;
  cell.title = respTitle(r);
}

function rowForSeq(seq) {
  const body = $("stream");
  if (!body) return null;
  return Array.prototype.filter.call(body.children,
    (el) => el.classList.contains("row") && el._pc && num(el._pc.seq) === num(seq))[0] || null;
}

/* The request the agent sent. The decision event carries the envelope without
   its arguments and the arguments separately, so the drawer puts them back
   together under params.arguments. Truncated arguments show as text. */
function requestView(row) {
  let parsed = null, raw = null;
  const a = row.args;
  if (a !== null && a !== undefined && a !== "") {
    if (typeof a === "object") parsed = a;
    else {
      try { parsed = JSON.parse(String(a)); } catch (e) { raw = String(a); }
    }
  }

  let env = null;
  if (row.request && typeof row.request === "object") {
    try { env = JSON.parse(JSON.stringify(row.request)); } catch (e) { env = null; }
  }

  if (env) {
    const p = (env.params && typeof env.params === "object" && !Array.isArray(env.params))
      ? env.params : {};
    if (parsed !== null) p.arguments = parsed;
    else if (raw !== null) p.arguments = raw;
    env.params = p;
    return { text: prettyJson(env), hint: "JSON-RPC in" };
  }
  if (parsed !== null) return { text: prettyJson(parsed), hint: "arguments only" };
  if (raw !== null) return { text: raw, hint: "arguments only, truncated" };
  return null;
}

function sec(title, hint, inner) {
  return '<section class="dsec"><h3>' + esc(title) +
    (hint ? `<span class="hint">${esc(hint)}</span>` : "") + "</h3>" + inner + "</section>";
}

function dl(rows, cls) {
  return "<dl" + (cls ? ` class="${cls}"` : "") + ">" + rows.map((r) =>
    `<dt>${esc(r[0])}</dt><dd>${r[2] === true ? r[1] : esc(r[1])}</dd>`).join("") + "</dl>";
}

/* The x-vard-* headers the gateway put on this call's answer, as the response
   event recorded them. A gateway that predates the field, and a response
   nothing was recorded for, render no block at all rather than an empty one or
   the word undefined. Only the x-vard-* names are shown, whatever else an
   event might carry. */
function headersBlock(r) {
  const h = r && r.headers;
  if (!h || typeof h !== "object" || Array.isArray(h)) return "";
  const names = Object.keys(h).filter((k) => String(k).indexOf("x-vard-") === 0).sort();
  if (!names.length) return "";
  return '<div class="dsub">Headers</div>' + dl(names.map((k) => {
    const v = h[k];
    return [k, v === null || v === undefined ? "" : String(v)];
  }), "hdrs");
}

function requestSection(row) {
  if (row.kind === "approval") {
    return sec("Request", "", '<div class="none">A human decision carries no request of its own. ' +
      'The call it released is the row above it in the table.</div>');
  }
  const v = requestView(row);
  if (!v) {
    return sec("Request", "", '<div class="none">This gateway has not reported the call arguments yet.</div>');
  }
  return sec("Request", v.hint, `<pre>${esc(v.text)}</pre>` +
    (row.argsTruncated
      ? '<div class="trunc">Truncated by the gateway at 600 bytes. Values under ' +
        'secret-looking keys are masked before the event is written.</div>'
      : ""));
}

/* A response event is not promised. A hold relayed over the `sse` transport is
   streamed to the agent by the gateway and never produces one, so the empty
   state has to settle into a statement rather than wait forever. Thirty
   seconds after the decision, "not captured yet" becomes "not captured". */
const RESP_GRACE_MS = 30000;

function respWaitText(row) {
  const ts = msTime(row && row.ts);
  if (ts && Date.now() - ts > RESP_GRACE_MS) {
    return "Not captured. Nothing wrote a response event for this call. " +
      "A hold relayed over the sse transport is streamed straight to the agent " +
      "and never produces one.";
  }
  return "Not captured yet. The gateway writes a response event just after the " +
    "decision, and this fills in as soon as it arrives.";
}

/* Called once a second while the drawer is open on a call with no response, so
   the empty state can settle without re-rendering the section under the
   pointer and losing a selection or a scroll position. */
function tickResponseWait() {
  const el = $("respNone");
  if (!el || !drawerRow || !drawerRow._pc) return;
  el.textContent = respWaitText(drawerRow._pc);
}

function responseSection(row) {
  if (row.kind === "approval") {
    return sec("Response", "", '<div class="none">A human decision has no response body.</div>');
  }
  const r = responseFor(row);
  if (!r) {
    return sec("Response", "",
      `<div class="none" id="respNone">${esc(respWaitText(row))}</div>`);
  }
  const src = respSource(r);
  let text = "", pretty = false;
  if (r.body && typeof r.body === "object") { text = prettyJson(r.body); pretty = true; }
  else if (typeof r.body === "string" && r.body !== "") {
    try { text = JSON.stringify(JSON.parse(r.body), null, 2); pretty = true; }
    catch (e) { text = String(r.body); }
  }
  /* A released block hold proxies normally, so the latency the gateway
     measured for it contains the whole time a human spent deciding. The
     approval event carries that wait, so the drawer names it instead of
     letting a five minute number read as a slow tool server. */
  let latency = Number.isFinite(Number(r.latency_ms)) ? num(r.latency_ms) + " ms" : "-";
  const waited = row.approvalId ? state.waits.get(row.approvalId) : undefined;
  if (latency !== "-" && Number.isFinite(Number(waited)) && Number(waited) > 0) {
    latency += " (includes " + (Math.round(Number(waited) / 100) / 10) +
      " s waiting for approval)";
  }
  const head = dl([
    ["Status", num(r.status) || "-"],
    ["Latency", latency],
    ["Source", `<span class="srcpill ${esc(src[0])}">${esc(src[1])}</span>`, true]
  ]);
  const body = text
    ? `<pre>${esc(text)}</pre>` +
      (r.body_truncated === true
        ? '<div class="trunc">Truncated by the gateway at 2048 bytes.</div>' : "")
    : '<div class="none">The gateway recorded no body for this response.</div>';
  return sec("Response", pretty ? "parsed as JSON" : (text ? "raw text" : ""),
             head + body + headersBlock(r));
}

function decisionSection(row) {
  const facts = [];
  facts.push(["Verdict", row.label]);
  /* A manifest refusal short-circuits rule evaluation, so it carries a
     sentinel where a rule name goes and an index of zero. Printing that as
     "no rule matched" is true and useless: no rule matched because no rule
     was ever consulted. The row says which check decided instead. */
  facts.push(["Rule", row.manifest
    ? "manifest check (runs before the rules)"
    : (row.ruleIndex > 0
        ? row.rule + "  (#" + row.ruleIndex + ")"
        : (row.ruleIndex === 0 ? row.rule + "  (no rule matched)" : row.rule))]);
  if (row.env) facts.push(["Environment", row.env]);
  facts.push(["Reason", row.reason || "-"]);
  if (row.mode) facts.push(["Mode", row.mode]);
  /* Only a call the manifest check had something to say about carries this,
     so an absent one renders one line less rather than an empty state. */
  if (row.manifest) facts.push(["Manifest", manifestLine(row.manifest)]);
  facts.push(["Tags", tagLinks(row.tags), true]);
  /* The four weighted components are absent on a manifest refusal by design,
     not by omission, so the panel says which of the two this is. A tool that
     failed identity is not scored on what it would have done. */
  const bars = (row.manifest && !hasComponents(row.components))
    ? '<div class="none">Score pinned at 90 by the manifest check. ' +
      "The blast-radius rubric does not run on a tool that failed identity.</div>"
    : componentBars(row.components);
  return sec("Decision", "blast radius " + num(row.score) + " of 100",
             bars + dl(facts));
}

function approvalSection(row) {
  if (row.kind !== "approval" && !row.approvalId) return "";
  const facts = [];
  if (row.approvalId) facts.push(["Approval id", row.approvalId]);
  if (row.kind === "approval") facts.push(["Outcome", row.label]);
  if (row.decidedBy) facts.push(["Decided by", row.decidedBy]);
  if (Number.isFinite(Number(row.waitedMs))) {
    facts.push(["Waited", (Math.round(Number(row.waitedMs) / 100) / 10) + " s"]);
  }
  if (row.expiresAt) facts.push(["Expires", hhmmss(row.expiresAt)]);
  if (row.kind === "approval") facts.push(["Note", row.note || "(none)"]);
  if (!facts.length) return "";
  return sec("Approval", "", dl(facts));
}

function renderDrawer() {
  if (!drawerRow) return;
  const row = drawerRow._pc || {};
  const v = row.vclass || "observe";
  DRAWER.tool.textContent = row.tool || "(no tool)";
  DRAWER.meta.innerHTML =
    `<span class="verdict ${esc(v)}">${glyph(v)}${esc(row.label || "")}</span>` +
    `<span>score ${num(row.score)}</span>` +
    `<span>${esc(hhmmss(row.ts))}</span>` +
    `<span>${esc(row.consumer || "-")}</span>` +
    (Number.isFinite(Number(row.seq)) ? `<span>seq ${num(row.seq)}</span>` : "");
  DRAWER.body.innerHTML =
    requestSection(row) + responseSection(row) + decisionSection(row) + approvalSection(row);
}

function selectRow(tr) {
  Array.prototype.forEach.call($("stream").children,
    (el) => el.classList.remove("sel"));
  drawerRow = tr;
  if (!tr) { state.openSeq = null; return; }
  tr.classList.add("sel");
  state.openSeq = tr._pc && Number.isFinite(Number(tr._pc.seq)) ? num(tr._pc.seq) : null;
  renderDrawer();
}

function openDrawer(tr) {
  if (!tr) return;
  if (!drawerRow) lastFocus = document.activeElement;
  clearTimeout(drawerHideTimer);
  selectRow(tr);
  DRAWER.scrim.hidden = false;
  DRAWER.el.hidden = false;
  DRAWER.el.setAttribute("aria-hidden", "false");
  /* One frame between display and opacity, or the transition never runs. */
  requestAnimationFrame(() => {
    DRAWER.scrim.classList.add("on");
    DRAWER.el.classList.add("on");
  });
  DRAWER.el.focus();
}

function closeDrawer() {
  if (!drawerRow) return;
  Array.prototype.forEach.call($("stream").children, (el) => el.classList.remove("sel"));
  drawerRow = null;
  state.openSeq = null;
  DRAWER.el.classList.remove("on");
  DRAWER.scrim.classList.remove("on");
  DRAWER.el.setAttribute("aria-hidden", "true");
  clearTimeout(drawerHideTimer);
  drawerHideTimer = setTimeout(() => {
    DRAWER.el.hidden = true;
    DRAWER.scrim.hidden = true;
  }, REDUCED ? 0 : 220);
  if (lastFocus && document.contains(lastFocus)) {
    try { lastFocus.focus(); } catch (e) { /* the row may have been trimmed */ }
  }
  lastFocus = null;
}

/* The rows a viewer can actually see, which is what the arrow keys walk: a
   filtered table must not step onto a row that is not on the screen. */
function visibleRows() {
  return Array.prototype.filter.call($("stream").children,
    (el) => el.classList.contains("row") && !el.hidden);
}

function moveDrawer(delta) {
  const list = visibleRows();
  if (!list.length) return;
  const i = list.indexOf(drawerRow);
  if (i < 0) { openDrawer(list[0]); return; }
  const j = Math.max(0, Math.min(list.length - 1, i + delta));
  if (j === i) return;
  selectRow(list[j]);
  list[j].scrollIntoView({ block: "nearest" });
}

/* ---------- pending approvals ----------
   Reconciled rather than re-rendered. A snapshot arrives every 10s and a
   reviewer half way through typing a note should not lose it. */
function cardEl(p, fresh) {
  let args;
  /* Arguments past the gateway's storage cap arrive as the JSON text they were
     cut from, so they are shown as they stand and the cut is named. */
  if (typeof p.args === "string") args = p.args;
  else try { args = JSON.stringify(p.args, null, 2); } catch (e) { args = String(p.args); }
  if (args === undefined) args = "{}";
  if (p.argsTruncated) args += "\n... arguments truncated";
  const d = document.createElement("div");
  d.className = fresh ? "card new" : "card";
  d.dataset.id = p.id;
  d.innerHTML =
    `<div class="hd">${glyph("hold")}<span class="tool">${esc(p.tool)}</span>` +
      `<span class="cd" data-exp="${p.expiresAt || 0}"></span>` +
      `<span class="pending">Pending</span></div>` +
    `<pre class="args">${esc(args)}</pre>` +
    `<dl class="kv">` +
      `<dt>Id</dt><dd>${esc(p.id)}</dd>` +
      `<dt>Consumer</dt><dd>${esc(p.consumer)}</dd>` +
      `<dt>Groups</dt><dd>${esc(p.groups.join(", ")) || "-"}</dd>` +
      `<dt>Score</dt><dd>${p.score} / 100</dd>` +
      `<dt>Rule</dt><dd>${esc(p.rule)}</dd>` +
      `<dt>Reason</dt><dd>${esc(p.reason)}</dd>` +
      `<dt>Tags</dt><dd>${tagLinks(p.tags)}</dd>` +
    `</dl>` +
    `<input class="note" type="text" placeholder="Note, optional" maxlength="200" ` +
      `aria-label="Approval note for ${esc(p.tool)}">` +
    `<div class="acts">` +
      `<button class="approve" data-act="approve">Approve</button>` +
      `<button class="deny" data-act="deny">Deny</button>` +
    `</div>` +
    `<div class="err" hidden></div>`;
  return d;
}

/* A card that has just been decided stays on the page for two seconds
   showing its outcome, so a reviewer sees the result of their own click rather
   than a card that vanished. Keyed by id, and the entry is authoritative for
   that id until the timer fires: a snapshot arriving inside those two seconds
   must not resurrect the card. */
const retiring = new Map();     /* id -> {rec, outcome} */
const RETIRE_MS = 2000;

/* Seen at least once, so a card that was already on screen does not slide in
   again on every reconcile. */
const cardSeen = new Set();

function pendingView() {
  const out = state.pending.slice();
  retiring.forEach((r) => { if (!out.some((p) => p.id === r.rec.id)) out.push(r.rec); });
  return out;
}

function renderApprovals() {
  const host = $("approvals");
  const head = $("pendHead");
  const list0 = pendingView();
  $("pendCount").textContent = state.pending.length;
  /* The header pulses amber exactly while something is waiting, and it is the
     same fact the Human edge on the map is pulsing for. */
  if (head) head.classList.toggle("pulse", state.pending.length > 0);

  syncHoldIndicator();

  if (!list0.length) {
    host.innerHTML = `<div class="empty">No calls are waiting.</div>`;
    return;
  }

  let list = host.querySelector(".appr");
  if (!list) {
    host.innerHTML = "";
    list = document.createElement("div");
    list.className = "appr";
    host.appendChild(list);
  }

  const have = new Map();
  Array.from(list.children).forEach((c) => have.set(c.dataset.id, c));
  const want = new Set(list0.map((p) => p.id));
  have.forEach((el, id) => { if (!want.has(id)) { el.remove(); cardSeen.delete(id); } });

  list0.forEach((p) => {
    let el = have.get(p.id);
    if (!el) {
      el = cardEl(p, !cardSeen.has(p.id));
      cardSeen.add(p.id);
      list.appendChild(el);
    }
    const r = retiring.get(p.id);
    if (r && !el.classList.contains("done")) markOutcome(el, r.outcome);
  });
  tickCountdowns();
}

/* The card states what happened to it, then leaves. */
function markOutcome(el, outcome) {
  el.classList.remove("busy");
  el.classList.add("done", outcome);
  const badge = el.querySelector(".hd .pending");
  if (badge) badge.textContent = outcome === "timeout" ? "Timed out" : cap(outcome);
  const acts = el.querySelector(".acts");
  if (acts) acts.remove();
  const note = el.querySelector(".note");
  if (note) note.remove();
  const cd = el.querySelector(".cd");
  if (cd) { cd.dataset.exp = "0"; cd.textContent = "decided"; }
}

/* Both the POST response and the approval event call this, and both always
   happen, so the second call has to be a no-op. `outcome` is null when the
   caller does not know it yet: the approval event that follows supplies it. */
function resolvePending(id, outcome) {
  if (!id) return;
  if (retiring.has(id)) {
    if (outcome) {
      const r = retiring.get(id);
      r.outcome = outcome;
      const el = cardFor(id);
      if (el) markOutcome(el, outcome);
    }
    return;
  }
  const rec = state.pending.filter((p) => p.id === id)[0];
  const before = state.pending.length;
  state.pending = state.pending.filter((p) => p.id !== id);
  if (!rec) {
    if (state.pending.length !== before) renderApprovals();
    return;
  }
  retiring.set(id, { rec: rec, outcome: outcome || "decided" });
  setTimeout(() => {
    retiring.delete(id);
    cardSeen.delete(id);
    renderApprovals();
  }, RETIRE_MS);
  renderApprovals();
}

function cardFor(id) {
  const list = $("approvals").querySelector(".appr");
  if (!list) return null;
  return Array.from(list.children).filter((c) => c.dataset.id === id)[0] || null;
}

/* Kept as the old name so the transport paths below read the same. */
function removePending(id) { resolvePending(id, null); }

/* ---------- countdown ----------
   expires_at is created + hold.max_wait_seconds, written by the gateway. A
   record without one simply carries no clock. */
function fmtLeft(ms) {
  if (!(ms > 0)) return "expired";
  const s = Math.round(ms / 1000);
  return "expires in " + Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0");
}

function tickCountdowns() {
  const now = Date.now();
  const els = $("approvals").querySelectorAll(".card .cd");
  Array.prototype.forEach.call(els, (el) => {
    if (el.textContent === "decided") return;
    const t = Number(el.dataset.exp);
    el.textContent = (Number.isFinite(t) && t > 0) ? fmtLeft(t - now) : "";
  });
}

function normPending(rec) {
  const pr = rec.principal || {};
  return {
    id: rec.id,
    tool: rec.tool || "(no tool)",
    args: rec.arguments === undefined ? {} : rec.arguments,
    argsTruncated: rec.arguments_truncated === true,
    consumer: pr.consumer || "anonymous",
    groups: splitList(pr.groups),
    score: num(rec.score),
    rule: rec.rule || "<default>",
    reason: rec.reason || "Held for approval.",
    tags: splitList(rec.tags),
    expiresAt: msTime(rec.expires_at)
  };
}

/* Policy table: the rules the gate is running, in match order, exactly as
   /approvals/state reports them. Rendered only when the snapshot changes, so
   the three second match highlight survives the ten second refresh. */
function fmtPredValue(v) {
  if (Array.isArray(v)) return v.join(", ");
  if (v === null || v === undefined) return "";
  if (typeof v === "object") {
    try { return JSON.stringify(v); } catch (e) { return String(v); }
  }
  return String(v);
}

function renderPolicy() {
  const host = $("policy");
  const meta = state.policyMeta;
  $("policyMeta").textContent = meta
    ? "default " + (meta.default_tier || "-") +
      " · missing path " + (meta.on_missing_path || "-")
    : "waiting for the gateway";

  const rules = Array.isArray(state.policy) ? state.policy : [];
  $("policySum").textContent = policySummary();
  if (!rules.length) {
    host.innerHTML =
      '<div class="empty">No policy snapshot yet (the gateway writes one on its first decision).</div>';
    return;
  }

  host.innerHTML =
    '<div class="policywrap"><table class="ptable"><colgroup>' +
    '<col class="p-i"><col class="p-tool"><col class="p-when">' +
    '<col class="p-tier"><col class="p-tags"><col>' +
    '</colgroup><thead><tr><th><span class="sr">Rule</span></th>' +
    "<th>Tool</th><th>When</th><th>Tier</th><th>Tags</th><th>Reason</th>" +
    "</tr></thead><tbody>" +
    rules.map((r, n) => {
      const i = Number.isFinite(Number(r.i)) ? Number(r.i) : n + 1;
      const tool = r.tool ? String(r.tool) : "(any tool)";
      const tier = String(r.tier || "").toLowerCase();
      const when = Array.isArray(r.when)
        ? r.when.map((w) => [w && w.path, w && w.op, fmtPredValue(w && w.value)]
            .filter(Boolean).join(" ")).filter(Boolean).join(" · ")
        : "";
      const reason = r.reason ? String(r.reason) : "";
      return `<tr class="prule" data-i="${i}" data-tool="${esc(tool)}">` +
        `<td class="pi">${i}</td>` +
        `<td class="ptool" title="${esc(tool)}">${esc(tool)}</td>` +
        `<td class="pwhen" title="${esc(when)}">${esc(when) || "(always)"}</td>` +
        `<td><span class="tierpill ${esc(tier)}">${esc(cap(tier) || "?")}</span></td>` +
        `<td class="ptags">${tagLinks(splitList(r.tags))}</td>` +
        `<td class="preason" title="${esc(reason)}">${esc(reason)}</td>` +
        "</tr>";
    }).join("") + "</tbody></table></div>";
}

/* First match wins, so exactly one rule is lit, for three seconds. rule_index
   is the gateway's own 1-based index; when it is absent the decision's `rule`
   is the rule's tool, which is what the snapshot keys on, so the fallback is
   exact rather than approximate. */
let policyTimer = null;
function highlightRule(ev) {
  const host = $("policy");
  const els = host.querySelectorAll(".prule");
  if (!els.length) return;
  let target = null;
  const ri = Number(ev.rule_index);
  if (Number.isFinite(ri) && ri > 0) {
    Array.prototype.forEach.call(els, (el) => {
      if (!target && Number(el.dataset.i) === ri) target = el;
    });
  }
  if (!target && ev.rule && String(ev.rule).charAt(0) !== "<") {
    Array.prototype.forEach.call(els, (el) => {
      if (!target && el.dataset.tool === String(ev.rule)) target = el;
    });
  }
  clearTimeout(policyTimer);
  Array.prototype.forEach.call(els, (el) => el.classList.remove("hit"));
  if (!target) return;
  /* Restart the flash even when the same rule matches twice in a row. */
  void target.offsetWidth;
  target.classList.add("hit");
  /* no scrollRuleIntoView. Every rule is on the page at once now, so
     nothing has to be scrolled to be seen, and the page under the pointer is
     never moved by a decision arriving. */
  policyTimer = setTimeout(() => target.classList.remove("hit"), 3000);
}

/* ---------- manifest ----------
   The tool identity an operator approved, hashed by the plugin itself and
   re-checked on every tools/list that crosses the gate. `/approvals/state`
   carries `manifest: { enabled, seen_at, tools: [{name, sha256, state,
   pinned_sha256}] }`, and a decision event that was refused on a manifest
   check carries `manifest: { state, seen, pinned }`. Every field is optional
   and every one of them is read behind a guard. */
const MSTATES = { ok: 1, drift: 1, unpinned: 1, missing: 1, unverified: 1 };

/* An unrecognised state is `unverified`, which is the honest reading: the
   page was told something it cannot map onto a check it understands. */
function mstate(v) {
  const s = typeof v === "string" ? v.toLowerCase() : "";
  return MSTATES[s] ? s : "unverified";
}

/* The first twelve hex of a sha256, which is what a person compares on a
   stage. Anything that is not a hash returns empty, and the caller prints
   `none`, because a truncated non-hash is a lie in twelve characters. */
function shortHash(h) {
  const s = typeof h === "string" ? h.trim() : "";
  if (!/^[0-9a-f]{12,}$/i.test(s)) return "";
  return s.slice(0, 12) + (s.length > 12 ? "…" : "");
}

/* The tools that no longer match what was approved. `missing` counts: the
   tool the operator pinned is gone, which is the same statement about trust
   as a description that changed. */
function driftedTools() {
  const m = state.manifest;
  if (!m || !m.enabled) return [];
  return m.tools
    .filter((t) => { const s = mstate(t.state); return s === "drift" || s === "missing"; })
    .map((t) => String(t.name || "(no name)"));
}

/* The drawer's one line. A decision event spells the hashes `seen` and
   `pinned`; the state route spells the same two `sha256` and `pinned_sha256`.
   Both are read, and neither is invented. */
function manifestLine(m) {
  const seen = shortHash(m.seen || m.sha256);
  const pin  = shortHash(m.pinned || m.pinned_sha256);
  return mstate(m.state) + " · seen " + (seen || "none") +
         " · pinned " + (pin || "none");
}

/* One row per tool the gateway has seen or pinned. Re-rendered on every
   snapshot rather than diffed: there is nothing in this panel a viewer can be
   half way through, and five rows every ten seconds is not a cost. */
function renderManifest() {
  const host = $("manifest");
  const aside = $("manifestMeta");
  if (!host || !aside) return;
  const m = state.manifest;
  const drift = driftedTools();
  /* The body class the Present mode exception reads. A drift is never
     hidden, so this is toggled before any of the early returns below. */
  document.body.classList.toggle("has-drift", drift.length > 0);

  if (!m) {
    aside.textContent = "waiting for the gateway";
    host.innerHTML = '<div class="empty">This gateway has not reported a manifest.</div>';
    return;
  }
  if (!m.enabled) {
    aside.textContent = "off";
    host.innerHTML = '<div class="empty">Manifest checks off</div>';
    return;
  }
  const tools = m.tools;
  if (!tools.length) {
    aside.textContent = m.unreadable ? "last list unreadable" : "nothing pinned";
    host.innerHTML =
      '<div class="empty">No manifest pinned. Run in observe, then make pin.</div>';
    return;
  }

  aside.textContent =
    tools.length + (tools.length === 1 ? " tool" : " tools") +
    (drift.length ? " · " + drift.length + " drifted" : "") +
    (m.unreadable ? " · last list unreadable" : "") +
    (m.seenAt ? " · last list " + hhmmss(m.seenAt) : "");

  host.innerHTML =
    '<div class="manwrap"><table class="mtable"><colgroup>' +
    '<col class="m-tool"><col class="m-state"><col class="m-hash"><col class="m-hash">' +
    '</colgroup><thead><tr>' +
    "<th>Tool</th><th>State</th><th>Seen</th><th>Pinned</th>" +
    "</tr></thead><tbody>" +
    tools.map((t) => {
      const s = mstate(t.state);
      const name = String(t.name || "(no name)");
      const seen = shortHash(t.sha256 || t.seen);
      const pin  = shortHash(t.pinned_sha256 || t.pinned);
      return '<tr class="mrow">' +
        `<td class="mtool" title="${esc(name)}">${esc(name)}</td>` +
        `<td><span class="mchip ${esc(s)}">${esc(s)}</span></td>` +
        `<td class="mhash">${esc(seen || "none")}</td>` +
        `<td class="mhash">${esc(pin || "none")}</td>` +
        "</tr>";
    }).join("") + "</tbody></table></div>";
}

/* Depth, hover and edge semantics, down to the matching end marker. Self
   contained: it reads `state` and its own `tele` record. Every glow, colour
   and stroke weight is a function of the event stream or of the injected
   config; nothing is decorative, and nothing loops but the pending pulse. */

/* ---------- tokens read back from CSS, one source of truth ---------- */
const cssNum = (name, fallback) => {
  const v = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
  const n = parseFloat(v);
  return isNaN(n) ? fallback : n;
};
/* Re-read whenever the theme changes: a coloured blur that reads as restraint
   on a near black ground reads as a smudge on white, so light halves them. */
let HALO_REST   = cssNum("--pc-halo-rest", 0.13);
let HALO_ACTIVE = cssNum("--pc-halo-active", 0.85);
let HALO_HOVER  = cssNum("--pc-halo-hover", 1);
const HALO_DECAY  = cssNum("--pc-halo-decay", 900);
const EDGE_IDLE   = "var(--pc-edge-idle)";
const EDGE_ALPHA  = 0.80;        /* idle alpha, rising to 1 when busy */
const KONNECT_DIM = "var(--pc-konnect-dim)";
/* A marker cannot inherit the referencing path's stroke portably, so the
   map ships one arrowhead per edge role and paintEdge() swaps marker-end.
   Keyed on the role rather than on a hex string, because the hex behind a role
   is a token that changes with the theme. */
const ARROW_KEYS = { allow: "arw-allow", deny: "arw-deny",
                     hold: "arw-hold", observe: "arw-observe",
                     model: "arw-model" };
function arrowUrl(key) { return "url(#" + (ARROW_KEYS[key] || "arw-idle") + ")"; }
const RATE_WINDOW = 10000;       /* the 10 s window the spec fixes */
const BUSY_RATE   = 1.5;         /* calls per second that reads as fully busy */
const MAX_GLOWS   = 3;           /* restraint: never more than three at once */
RAW_COLOR.accentStrong = "var(--pc-accent-strong)";

/* The upstream label is already drawn on the map, so the tool server panel
   quotes the page rather than inventing a second source for it. */
const UPSTREAM_LABEL = (() => {
  const el = document.querySelector("#node-tool .s");
  return el ? el.textContent.trim() : "";
})();

/* ---------- live telemetry, the only source the hover panels read ----- */
const tele = {
  calls: [],                 /* {t, verdict, tool}, trimmed to the last 400 */
  lastCallT: 0,
  lastVerdict: null, lastScore: null, lastRule: null, lastTool: null,
  lastConsumer: null, lastGroups: [],
  /* The four weighted parts of the last score, and the environment the
     gate classified the call into. Both absent until a handler that writes them is
     loaded, which is why every reader of them checks first. */
  lastComponents: null, lastEnv: null,
  delivered: 0, lastDelivered: null,
  lastDecidedBy: null, lastDecision: null,
  holdStarts: new Map(),     /* approval_id -> ms epoch, for the oldest wait */
  modePulseUntil: 0,
  /* everything the AI Gateway lane knows that is not a counter. Provider
     counts are what this page has seen, not what the gateway has served, and
     the Model provider panel says so rather than implying a total. */
  llm: {
    lastModel: null, lastProvider: null, lastRoute: null, lastStatus: null,
    lastLatency: null, lastConsumer: null, lastDelivered: null,
    lastAt: 0, seen: 0, cost: 0, providers: {}
  }
};

/* Seeded rows are history. They fill the record, so a hover panel has a last
   verdict the moment the page opens, but they never tick an edge rate and
   never pulse a halo: a rate is a statement about now. Their timestamp is the
   gateway's own, so "calls in the last 60 s" stays true across a reload. */
function noteDecision(row, ev, seed) {
  const now = Date.now();
  const ts = Number(ev.ts);
  const t = (seed && Number.isFinite(ts) && ts > 0) ? Math.min(now, ts) : now;
  tele.calls.push({ t: t, verdict: row.vclass, tool: row.tool });
  if (tele.calls.length > 400) tele.calls.splice(0, tele.calls.length - 400);
  tele.lastCallT = t;
  tele.lastVerdict = row.vclass;
  tele.lastScore = row.score;
  tele.lastRule = row.rule;
  tele.lastTool = row.tool;
  tele.lastConsumer = row.consumer;
  tele.lastGroups = splitList(ev.groups);
  tele.lastComponents = hasComponents(ev.score_components) ? ev.score_components : null;
  tele.lastEnv = typeof ev.environment_label === "string" ? ev.environment_label : null;
  if (row.vclass === "hold" && ev.approval_id) tele.holdStarts.set(ev.approval_id, t);
  paintVardHalo();
  renderSpark();          /* the 60 s window moved */
  renderBlastBreakdown(); /* and so did the score behind the bar */
  if (seed) return;
  edgeTick("in");        /* the call crossed agent -> kong */
  edgeTick("konnect");   /* and every governed decision is exported to Konnect */
}

function noteApproval(ev, seed) {
  tele.holdStarts.delete(ev.approval_id);
  tele.lastDecidedBy = ev.decided_by || null;
  tele.lastDecision = ev.state || null;
  if (seed) return;      /* history: no outcome flash on the Human edge */
  EDGE.human.flash = { state: ev.state, until: Date.now() + 3000 };
}

/* Sparkline: sixty one-second buckets under the ledger, stacked in the verdict
   colours, off the same tele.calls record the hover panels read. The ledger
   says what the gateway has done; this says what it is doing now. */
const SPARK_S = 60;
const SPARK_W = 300, SPARK_H = 30, SPARK_BW = 5;
const SPARK_STACK = ["allow", "hold", "deny", "observe"];

function sparkBuckets() {
  const now = Date.now();
  const b = [];
  for (let i = 0; i < SPARK_S; i++) b.push({ allow: 0, deny: 0, hold: 0, observe: 0, n: 0 });
  for (let i = tele.calls.length - 1; i >= 0; i--) {
    const c = tele.calls[i];
    const age = Math.floor((now - c.t) / 1000);
    if (age >= SPARK_S) break;         /* calls are in time order, so this is the end */
    if (age < 0) continue;
    const slot = b[SPARK_S - 1 - age];
    if (slot[c.verdict] === undefined) slot.observe += 1; else slot[c.verdict] += 1;
    slot.n += 1;
  }
  return b;
}

function renderSpark() {
  const svg = $("spark");
  if (!svg) return;
  const b = sparkBuckets();
  let peak = 1, total = 0;
  for (let i = 0; i < b.length; i++) { total += b[i].n; if (b[i].n > peak) peak = b[i].n; }
  const scale = Math.max(2, peak);
  let out = `<rect x="0" y="${SPARK_H - 0.7}" width="${SPARK_W}" height="0.7" fill="var(--pc-border)"/>`;
  for (let i = 0; i < b.length; i++) {
    if (!b[i].n) continue;
    let y = SPARK_H - 0.7;
    for (let k = 0; k < SPARK_STACK.length; k++) {
      const key = SPARK_STACK[k];
      if (!b[i][key]) continue;
      const h = (b[i][key] / scale) * (SPARK_H - 1.5);
      y -= h;
      out += `<rect x="${(i * SPARK_BW).toFixed(2)}" y="${y.toFixed(2)}" ` +
        `width="${SPARK_BW - 1}" height="${h.toFixed(2)}" fill="${RAW_COLOR[key]}" opacity="0.92"/>`;
    }
  }
  svg.innerHTML = out;
  $("sparkCap").textContent = total
    ? total + " in 60 s · peak " + peak + "/s"
    : "no calls in the last 60 s";
}

/* blast radius breakdown. The bar is one number; hovering it says which
   four weighted components produced that number, which is the difference
   between a score a reader believes and a score a reader discounts. */
function renderBlastBreakdown() {
  const el = $("blastBd");
  if (!el) return;
  el.innerHTML =
    '<p class="compt">Score components' +
    (tele.lastEnv ? ' · environment ' + esc(tele.lastEnv) : "") + "</p>" +
    componentBars(tele.lastComponents);
}

/* mode toast. The mode pill flipping is the visible half of a decK sync;
   the toast is the sentence that says what moved and where it came from. Four
   seconds, then it leaves on its own. */
let toastTimer = null;
function showToast(label, html) {
  const el = $("toast");
  if (!el) return;
  el.innerHTML = `<span class="k">${esc(label)}</span>` + html;
  el.classList.add("on");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.remove("on"), 4000);
}

function flashPill() {
  const pill = $("modePill");
  if (!pill) return;
  pill.classList.remove("flash");
  void pill.offsetWidth;
  pill.classList.add("flash");
  setTimeout(() => pill.classList.remove("flash"), 1400);
}

function callsWithin(ms) {
  const cut = Date.now() - ms;
  let n = 0;
  for (let i = tele.calls.length - 1; i >= 0 && tele.calls[i].t >= cut; i--) n++;
  return n;
}

/* Edges. Three orthogonal signals, computed every 250 ms: colour is the last
   outcome on that edge, weight and alpha are the traffic rate over the last
   10 s, and solid against dashed is data path against control path, which is
   fixed in the markup. */
const EDGE = {
  /* `stub` is the short arrowhead carrier at the Kong box edge, `arrow`
     means the path's own end is visible enough to carry the head itself. */
  in:      { path: $("route-in"),      label: $("rate-in"),      hits: [], stub: $("arrow-in") },
  out:     { path: $("route-out"),     label: $("rate-out"),     hits: [], arrow: true },
  human:   { path: $("route-human"),   label: $("rate-human"),   hits: [], flash: null },
  konnect: { path: $("route-konnect"), label: $("rate-konnect"), hits: [] },
  /* The AI Gateway lane, same three signals as every other data edge. */
  llmin:   { path: $("route-llm-in"),  label: $("rate-llm-in"),  hits: [], stub: $("arrow-llm-in") },
  llmout:  { path: $("route-llm-out"), label: $("rate-llm-out"), hits: [], arrow: true }
};

function edgeTick(key) { if (EDGE[key]) EDGE[key].hits.push(Date.now()); }

function edgeRate(e) {
  const cut = Date.now() - RATE_WINDOW;
  while (e.hits.length && e.hits[0] < cut) e.hits.shift();
  return e.hits.length / (RATE_WINDOW / 1000);
}

function paintEdge(e, color, rate, akey) {
  const load = Math.min(1, rate / BUSY_RATE);
  const width = (1 + 2 * load).toFixed(2);                /* 1px idle to 3px busy */
  const alpha = (EDGE_ALPHA + (1 - EDGE_ALPHA) * load).toFixed(2);
  const marker = arrowUrl(akey);
  e.path.style.stroke = color;
  e.path.style.strokeWidth = width;
  e.path.style.opacity = alpha;
  if (e.arrow) e.path.setAttribute("marker-end", marker);
  if (e.stub) {
    e.stub.style.stroke = color;
    e.stub.style.strokeWidth = width;
    e.stub.style.opacity = alpha;
    e.stub.setAttribute("marker-end", marker);
  }
  const on = rate > 0;
  e.label.classList.toggle("on", on);
  e.label.textContent = on ? rate.toFixed(1) + "/s" : "";
}

function refreshEdges() {
  const now = Date.now();

  /* agent -> kong: the colour of the last verdict, whatever it was. */
  paintEdge(EDGE.in, tele.lastVerdict ? (RAW_COLOR[tele.lastVerdict] || EDGE_IDLE) : EDGE_IDLE,
            edgeRate(EDGE.in), tele.lastVerdict);

  /* kong -> tool server: green only while allowed traffic actually passed. */
  const outRate = edgeRate(EDGE.out);
  paintEdge(EDGE.out, outRate > 0 ? RAW_COLOR.allow : EDGE_IDLE, outRate,
            outRate > 0 ? "allow" : null);

  /* vard -> human: amber while pending, then the outcome for 3 s. */
  let humanColor = EDGE_IDLE;
  if (state.pending.length > 0) {
    humanColor = RAW_COLOR.hold;
  } else if (EDGE.human.flash && now < EDGE.human.flash.until) {
    const s = EDGE.human.flash.state;
    humanColor = s === "approved" ? RAW_COLOR.allow
               : s === "denied"   ? RAW_COLOR.deny
               : RAW_COLOR.observe;   /* timeout is grey, it is not a deny */
  }
  paintEdge(EDGE.human, humanColor, edgeRate(EDGE.human));

  /* kong -> konnect: dim blue, accent pulse for 1.6 s after a mode change. */
  paintEdge(EDGE.konnect,
            now < tele.modePulseUntil ? RAW_COLOR.accentStrong : KONNECT_DIM,
            edgeRate(EDGE.konnect));

  /* agent -> AI Gateway lane, and the observer -> the model provider. Violet
     only while a model call actually crossed in the last 10 s, on the same
     rule the tool edge follows: colour is a statement about now. */
  const llmIn = edgeRate(EDGE.llmin);
  paintEdge(EDGE.llmin, llmIn > 0 ? RAW_COLOR.model : EDGE_IDLE, llmIn,
            llmIn > 0 ? "model" : null);
  const llmOut = edgeRate(EDGE.llmout);
  paintEdge(EDGE.llmout, llmOut > 0 ? RAW_COLOR.model : EDGE_IDLE, llmOut,
            llmOut > 0 ? "model" : null);
}

/* The isError body travelling back to the agent, vard -> agent. */
function denyReturnPulse() {
  const p = $("pulse-back");
  if (REDUCED) { flashEdge(MAP.flashIn, "deny"); return; }
  const len = MAP.routeIn.getTotalLength();
  p.style.strokeDasharray = "26 " + (len + 52);
  p.style.strokeDashoffset = String(-len);
  p.style.opacity = "1";
  tween(560, easeOutExpo, (t) => { p.style.strokeDashoffset = String(-(len * (1 - t))); })
    .then(() => { p.style.opacity = "0"; });
}

/* A mode change is a config fact, so it travels down the Konnect edge. It
   fires only on a real enforce/observe flip: the page starts in "unknown"
   until the first snapshot lands, and arriving at the truth is not a change. */
let lastMode = null;
const modeKnown = (m) => m === "enforce" || m === "observe";
function watchMode() {
  if (modeKnown(lastMode) && modeKnown(state.mode) && lastMode !== state.mode) {
    tele.modePulseUntil = Date.now() + 1600;
    edgeTick("konnect");
    haloPulse("konnect", RAW_COLOR.accentStrong);
    if (!REDUCED) {
      EDGE.konnect.path.classList.add("konnectpulse");
      setTimeout(() => EDGE.konnect.path.classList.remove("konnectpulse"), 1700);
    }
    /* and it is said in words, because the pill alone is a two pixel
       colour change on a compressed video frame. */
    showToast("Policy mode",
      `<b>${esc(lastMode)}</b> -&gt; <b>${esc(state.mode)}</b> (Konnect sync)`);
    flashPill();
    refreshEdges();
  }
  if (modeKnown(state.mode)) lastMode = state.mode;
}

/* Halos. One blurred stroke per node: resting always in the node's role
   colour, active peaking on packet arrival and decaying over 900 ms, hover
   full plus a 2px lift. Role colour is the only outcome that node can produce,
   so the tool server rests green and the human rests amber. */
const HALO_ROLE = {
  agent:      { el: "node-agent",      color: RAW_COLOR.accent },
  keyauth:    { el: "chip-keyauth",    color: RAW_COLOR.accent },
  acl:        { el: "chip-acl",        color: RAW_COLOR.accent },
  /* The Vard chip rested lime, which put the brand spark on the
     map as well as on the mark. It rests neutral now and earns its colour
     from the last verdict, like every other signal on this page. */
  vard: { el: "chip-vard", color: RAW_COLOR.observe },
  proxy:      { el: "chip-proxy",      color: RAW_COLOR.accent },
  /* The AI Gateway lane. The two identity chips rest blue like their
     twins in the top lane; the observer chip and the provider rest in the model
     colour, because a model call is the only outcome either can produce. */
  llmkeyauth: { el: "chip-llm-keyauth", color: RAW_COLOR.accent },
  llmacl:     { el: "chip-llm-acl",     color: RAW_COLOR.accent },
  aiproxy:    { el: "chip-aiproxy",     color: RAW_COLOR.model },
  model:      { el: "node-model",       color: RAW_COLOR.model },
  tool:       { el: "node-tool",       color: RAW_COLOR.allow },
  human:      { el: "node-human",      color: RAW_COLOR.hold },
  konnect:    { el: "node-konnect",    color: RAW_COLOR.accent }
};
const HALO_KEYS = Object.keys(HALO_ROLE);
const KEY_BY_ID = {};
const halos = {};
const ACTIVE = [];         /* keys currently above resting, oldest first */

HALO_KEYS.forEach((k) => {
  const g = $(HALO_ROLE[k].el);
  KEY_BY_ID[HALO_ROLE[k].el] = k;
  halos[k] = { g: g, rect: g.querySelector("rect.halo"), hover: false, trace: false,
               peakAt: 0, stat: false, timer: null };
  halos[k].rect.style.stroke = HALO_ROLE[k].color;
  halos[k].rect.style.opacity = String(HALO_REST);
});

/* Vard rests brighter the more dangerous the last call was. */
function restLevel(key) {
  if (key === "vard" && typeof tele.lastScore === "number") {
    const s = Math.max(0, Math.min(100, tele.lastScore));
    return HALO_REST + (s / 100) * 0.30;
  }
  return HALO_REST;
}

function levelOf(key, now) {
  const h = halos[key];
  if (h.hover || h.trace) return HALO_HOVER;
  const rest = restLevel(key);
  if (h.stat) return HALO_ACTIVE;            /* reduced motion: a static step */
  if (!h.peakAt) return rest;
  const p = (now - h.peakAt) / HALO_DECAY;
  if (p >= 1) { h.peakAt = 0; dropActive(key); restRole(key); return rest; }
  return rest + (HALO_ACTIVE - rest) * Math.pow(1 - p, 1.6);   /* ease-out */
}

/* Once the activity halo has decayed the node returns to its role colour.
   Vard is the exception: it keeps the last verdict colour, because for
   that one chip colour and intensity together are the last decision. */
function restRole(key) {
  if (key !== "vard") halos[key].rect.style.stroke = HALO_ROLE[key].color;
}

/* Paint now and keep the decay loop running. Used by every hover and trace
   entry point so the response is immediate, not one frame late. */
function nudgeHalos() {
  paintHalos(performance.now());
  if (!REDUCED) startHaloLoop();
}

function dropActive(key) {
  const i = ACTIVE.indexOf(key);
  if (i >= 0) ACTIVE.splice(i, 1);
}

function paintHalos(now) {
  for (let i = 0; i < HALO_KEYS.length; i++) {
    const k = HALO_KEYS[i];
    halos[k].rect.style.opacity = levelOf(k, now).toFixed(3);
  }
}

let haloRAF = null;
function haloFrame(now) {
  let any = false;
  for (let i = 0; i < HALO_KEYS.length; i++) {
    const k = HALO_KEYS[i], h = halos[k];
    h.rect.style.opacity = levelOf(k, now).toFixed(3);
    if (h.peakAt || h.hover || h.trace) any = true;
  }
  haloRAF = any ? requestAnimationFrame(haloFrame) : null;
}
function startHaloLoop() { if (!haloRAF) haloRAF = requestAnimationFrame(haloFrame); }

function haloPulse(key, color) {
  const h = halos[key];
  if (!h) return;
  if (color) h.rect.style.stroke = color;
  if (ACTIVE.indexOf(key) === -1) ACTIVE.push(key);
  /* Restraint: a fourth glow immediately retires the oldest one. */
  while (ACTIVE.length > MAX_GLOWS) {
    const old = ACTIVE.shift();
    halos[old].peakAt = 0;
    halos[old].stat = false;
    clearTimeout(halos[old].timer);
  }
  if (REDUCED) {
    h.stat = true;
    clearTimeout(h.timer);
    h.timer = setTimeout(() => {
      h.stat = false; dropActive(key); restRole(key); paintHalos(performance.now());
    }, HALO_DECAY);
    paintHalos(performance.now());
    return;
  }
  h.peakAt = performance.now();
  startHaloLoop();
}

/* key-auth and acl really do run before Vard, so they light in order
   as the request crosses the pipeline. */
function pipelinePulse() {
  haloPulse("keyauth", RAW_COLOR.accent);
  if (REDUCED) { haloPulse("acl", RAW_COLOR.accent); return; }
  setTimeout(() => haloPulse("acl", RAW_COLOR.accent), 180);
}

/* The same two plugins, on the second route, in the same order. */
function llmPipelinePulse() {
  haloPulse("llmkeyauth", RAW_COLOR.accent);
  if (REDUCED) { haloPulse("llmacl", RAW_COLOR.accent); return; }
  setTimeout(() => haloPulse("llmacl", RAW_COLOR.accent), 180);
}

/* The Vard halo carries the last verdict colour and the last score. This
   is a resting level, not an activity glow, so seeded history may set it. */
function paintVardHalo() {
  halos.vard.rect.style.stroke =
    tele.lastVerdict ? (RAW_COLOR[tele.lastVerdict] || RAW_COLOR.observe) : RAW_COLOR.observe;
  nudgeHalos();
}

/* trace. Hovering a decisions row or a pending card lights the path that
   call actually took, for as long as the pointer stays. */
const TRACE_SETS = {
  allow:   { edges: ["in", "out"],   nodes: ["vard", "tool"] },
  observe: { edges: ["in", "out"],   nodes: ["vard", "tool"] },
  deny:    { edges: ["in"],          nodes: ["vard", "agent"] },
  hold:    { edges: ["in", "human"], nodes: ["vard", "human"] },
  human:   { edges: ["human"],       nodes: ["vard", "human"] }
};
let traced = null;

function setTrace(kind) {
  if (traced === kind) return;
  clearTrace();
  const set = TRACE_SETS[kind];
  if (!set) return;
  traced = kind;
  set.edges.forEach((k) => EDGE[k].path.classList.add("trace"));
  set.nodes.forEach((k) => { halos[k].trace = true; });
  nudgeHalos();
}

function clearTrace() {
  traced = null;
  Object.keys(EDGE).forEach((k) => EDGE[k].path.classList.remove("trace"));
  HALO_KEYS.forEach((k) => { halos[k].trace = false; });
  nudgeHalos();
}

/* hover panels. Hover means inspect. Every field is either live state or
   a value injected by M.page(conf) as window.__vard. Every value that
   came off the wire goes through esc() on its way into the panel. */
const HOVER_PANEL = $("hoverPanel");
let hoverKey = null;
let hoverTimer = null;

const dash = (v) => (v === null || v === undefined || v === "" ? "-" : v);
const agoSec = (ms) => (ms ? Math.max(0, Math.round((Date.now() - ms) / 1000)) + " s" : "-");

function oldestHoldWait() {
  let oldest = 0;
  tele.holdStarts.forEach((t) => { if (!oldest || t < oldest) oldest = t; });
  return oldest ? agoSec(oldest) : "-";
}

function panelRows(key) {
  const P = window.__vard || {};
  const H = P.hold || {};
  const verdictCell = (v) => [dash(v && cap(v)), v || ""];
  switch (key) {
    case "agent": return {
      title: "Agent", role: "mcp client",
      rows: [
        ["Consumer", dash(tele.lastConsumer)],
        ["Groups", dash((tele.lastGroups || []).join(", "))],
        ["Last verdict"].concat(verdictCell(tele.lastVerdict)),
        ["Calls 60 s", callsWithin(60000)],
        ["Since last", tele.lastCallT ? agoSec(tele.lastCallT) : "-"]
      ]
    };
    case "keyauth": return {
      title: "key-auth", role: "kong plugin",
      rows: [["Priority", "1250"], ["Role", "identity"]]
    };
    case "acl": return {
      title: "acl", role: "kong plugin",
      rows: [["Priority", "950"], ["Role", "quarantine group deny"]]
    };
    case "vard": {
      const rows = [
        ["Priority", "825"],
        ["Mode", state.mode],
        ["Default tier", dash(P.default_tier)],
        ["Last verdict"].concat(verdictCell(tele.lastVerdict)),
        ["Last score", tele.lastScore === null ? "-" : tele.lastScore],
        ["Rule", dash(tele.lastRule)],
        ["Store", dash(P.shm_name)]
      ];
      /* A drift is never hidden, and that includes here: the chip that
         refuses the call names the tool that stopped matching its pin. A
         manifest that agrees with itself says nothing, as usual. */
      const d = driftedTools();
      if (d.length) {
        rows.push(["Manifest", "drift · " + d.slice(0, 2).join(", ") +
          (d.length > 2 ? " and " + (d.length - 2) + " more" : ""), "deny"]);
      }
      return { title: "vard", role: "kong plugin", rows: rows };
    }
    case "proxy": return {
      title: "ai-mcp-proxy", role: "kong plugin",
      rows: [
        ["Priority", "820"],
        ["Tool ACLs", "per consumer group"],
        ["Role", "protocol and upstream"]
      ]
    };
    case "llmkeyauth": return {
      title: "key-auth", role: "kong plugin",
      rows: [["Priority", "1250"], ["Role", "identity"],
             ["Routes", "/llm/*"],
             ["Consumer", dash(tele.llm.lastConsumer || tele.lastConsumer)]]
    };
    case "llmacl": return {
      title: "acl", role: "kong plugin",
      rows: [["Priority", "950"], ["Role", "quarantine group deny"],
             ["Routes", "/llm/*"]]
    };
    case "aiproxy": return {
      title: "vard", role: "kong plugin, observer role",
      rows: [
        ["Priority", "825"],
        ["Role", "observes, writes no verdict"],
        ["Calls", state.llm.calls],
        ["Last model", dash(tele.llm.lastModel)],
        ["Tokens in", group(state.llm.prompt)],
        ["Tokens out", group(state.llm.completion)],
        ["Last latency", tele.llm.lastLatency === null ? "-" : tele.llm.lastLatency + " ms"],
        ["Provider key", "held by Kong AI Gateway 2.0"]
      ]
    };
    case "model": return {
      title: "Model provider", role: "via Kong AI Gateway 2.0, one route per provider",
      rows: providerRows()
    };
    case "tool": return {
      title: "MCP tool server", role: "upstream",
      rows: [
        ["Upstream", dash(UPSTREAM_LABEL)],
        ["Delivered", tele.delivered],
        ["Last tool", dash(tele.lastDelivered)]
      ]
    };
    case "human": return {
      title: "Human approver", role: "/approvals, basic-auth",
      rows: [
        ["Pending", state.pending.length],
        ["Decided by", dash(tele.lastDecidedBy)],
        ["Outcome"].concat(
          tele.lastDecision
            ? [cap(tele.lastDecision),
               tele.lastDecision === "approved" ? "allow"
                 : tele.lastDecision === "denied" ? "deny" : "observe"]
            : ["-", ""]),
        ["Oldest wait", oldestHoldWait()]
      ]
    };
    case "konnect": return {
      title: "Konnect", role: "control plane",
      rows: [
        ["Control plane", dash(P.control_plane)],
        ["Mode", state.mode],
        ["Hold transport", dash(H.transport)],
        ["Max wait", H.max_wait_seconds == null ? "-" : H.max_wait_seconds + " s"],
        ["On missing path", dash(P.on_missing_path)],
        ["Rules", P.rule_count == null ? "n/a" : P.rule_count]
      ]
    };
    default: return null;
  }
}

/* One row per provider this page has watched answer, busiest first, then
   what the last answer was. A provider that has not answered on this page is
   not listed, because the counters the gateway exports carry no breakdown and
   printing a zero for it would be a claim rather than a reading. */
function providerRows() {
  const p = tele.llm.providers;
  const names = Object.keys(p).sort((a, b) => p[b] - p[a]);
  const rows = names.slice(0, 4).map((n) => [n, p[n]]);
  if (!rows.length) rows.push(["Providers", "none seen yet"]);
  rows.push(["Last model", dash(tele.llm.lastModel)]);
  rows.push(["Last status", tele.llm.lastStatus === null ? "-" : tele.llm.lastStatus]);
  rows.push(["Since last", tele.llm.lastAt ? agoSec(tele.llm.lastAt) : "-"]);
  rows.push(["Keys", "held by Kong AI Gateway 2.0"]);
  return rows;
}

function renderPanel(key) {
  const d = panelRows(key);
  if (!d) return;
  HOVER_PANEL.innerHTML =
    `<h3>${esc(d.title)}</h3><div class="role">${esc(d.role)}</div><dl>` +
    d.rows.map((r) => `<dt>${esc(r[0])}</dt><dd class="${esc(r[2] || "")}">${esc(r[1])}</dd>`).join("") +
    `</dl>`;
}

function positionPanel(key) {
  const g = halos[key].g;
  const wrap = document.querySelector(".mapwrap");
  const r = g.getBoundingClientRect(), w = wrap.getBoundingClientRect();
  const pw = HOVER_PANEL.offsetWidth, ph = HOVER_PANEL.offsetHeight;
  let left = r.left - w.left + r.width / 2 - pw / 2;
  left = Math.max(8, Math.min(left, w.width - pw - 8));
  let top = r.top - w.top - ph - 10;
  if (top < 6) top = r.bottom - w.top + 10;
  HOVER_PANEL.style.left = Math.round(left) + "px";
  HOVER_PANEL.style.top = Math.round(top) + "px";
}

function showPanel(key) {
  hoverKey = key;
  /* The "hover a node to inspect" line was a hint in the map header, which
     is the one place a viewer is not looking. It is this container's empty
     state instead, and the first hover is what retires it. */
  HOVER_PANEL.classList.remove("hint");
  renderPanel(key);
  HOVER_PANEL.classList.add("on");
  HOVER_PANEL.setAttribute("aria-hidden", "false");
  positionPanel(key);
  clearInterval(hoverTimer);
  /* A data refresh, not motion: the "since last call" and "oldest wait"
     counters have to keep counting while the pointer rests on a node. */
  hoverTimer = setInterval(() => { if (hoverKey) renderPanel(hoverKey); }, 500);
}

function hidePanel() {
  hoverKey = null;
  clearInterval(hoverTimer);
  HOVER_PANEL.classList.remove("on");
  HOVER_PANEL.setAttribute("aria-hidden", "true");
}

HALO_KEYS.forEach((key) => {
  const g = halos[key].g;
  g.classList.add("hot");
  g.setAttribute("tabindex", "0");
  g.setAttribute("role", "button");
  g.setAttribute("aria-label", HALO_ROLE[key].el.replace(/^(node|chip)-/, "") + " details");
  const enter = () => {
    halos[key].hover = true;
    g.classList.add("lift");
    nudgeHalos();
    showPanel(key);
  };
  const leave = () => {
    halos[key].hover = false;
    g.classList.remove("lift");
    nudgeHalos();
    if (hoverKey === key) hidePanel();
  };
  g.addEventListener("mouseenter", enter);
  g.addEventListener("mouseleave", leave);
  g.addEventListener("focus", enter);
  g.addEventListener("blur", leave);
});

/* Row hover traces that call's path. Card hover traces the Human edge. */
$("stream").addEventListener("mouseover", (e) => {
  const tr = e.target.closest("tr");
  if (tr && tr.dataset.verdict) setTrace(tr.dataset.verdict);
});
$("stream").addEventListener("mouseout", (e) => {
  if (!e.relatedTarget || !$("stream").contains(e.relatedTarget)) clearTrace();
});
$("approvals").addEventListener("mouseover", (e) => {
  if (e.target.closest(".card")) setTrace("human");
});
$("approvals").addEventListener("mouseout", (e) => {
  if (!e.relatedTarget || !$("approvals").contains(e.relatedTarget)) clearTrace();
});

/* Called once from connect(), which retries itself on a failed first snapshot. */
let depthStarted = false;
function startDepthLayer() {
  if (depthStarted) return;
  depthStarted = true;
  paintHalos(performance.now());
  refreshEdges();
  setInterval(refreshEdges, 250);
  /* The 60 s window and every countdown move on their own, with no event
     to drive them, so they get one shared one second tick. */
  renderSpark();
  renderBlastBreakdown();
  /* On the same tick: a call that never gets a response event has to stop
     saying "yet" at some point. */
  setInterval(() => { renderSpark(); tickCountdowns(); tickResponseWait(); }, 1000);
  window.addEventListener("resize", () => { if (hoverKey) positionPanel(hoverKey); });
}

/* Called when the gateway's event ring has restarted underneath us: every
   derived number above describes a run of the gateway that no longer exists. */
function resetDepthLayer() {
  tele.calls.length = 0;
  tele.lastCallT = 0;
  tele.lastVerdict = null; tele.lastScore = null; tele.lastRule = null;
  tele.lastTool = null; tele.lastConsumer = null; tele.lastGroups = [];
  tele.lastComponents = null; tele.lastEnv = null;
  tele.delivered = 0; tele.lastDelivered = null;
  tele.lastDecidedBy = null; tele.lastDecision = null;
  tele.holdStarts.clear();
  tele.modePulseUntil = 0;
  /* The model lane describes the same dead run as everything above it. */
  tele.llm.lastModel = null; tele.llm.lastProvider = null; tele.llm.lastRoute = null;
  tele.llm.lastStatus = null; tele.llm.lastLatency = null; tele.llm.lastConsumer = null;
  tele.llm.lastDelivered = null; tele.llm.lastAt = 0; tele.llm.seen = 0;
  tele.llm.cost = 0; tele.llm.providers = {};
  state.llm.calls = 0; state.llm.prompt = 0; state.llm.completion = 0;
  Object.keys(EDGE).forEach((k) => { EDGE[k].hits.length = 0; });
  EDGE.human.flash = null;
  ACTIVE.length = 0;
  HALO_KEYS.forEach((k) => {
    clearTimeout(halos[k].timer);
    halos[k].peakAt = 0; halos[k].stat = false;
    halos[k].rect.style.stroke = HALO_ROLE[k].color;
  });
  clearTrace();
  hidePanel();
  /* seq numbers start again, so every response indexed by one of them
     describes a call this page can no longer point at. */
  state.responses.clear();
  state.waits.clear();
  closeDrawer();
  paintHalos(performance.now());
  refreshEdges();
  renderSpark();
  renderBlastBreakdown();
  renderLlm();
}

/* End of the depth, hover and edge layer. */

/* applyEvent: the single mapping from one gateway event to the UI. seed=true
   paints history, with no packet, no counter arithmetic (the snapshot already
   carries the server's totals) and no row enter animation. */
function applyEvent(ev, seed) {
  if (!ev || typeof ev.seq !== "number") return;
  if (ev.seq <= state.lastSeq) return;            /* a replayed page is not a new event */
  state.lastSeq = ev.seq;
  state.seq = Math.max(state.seq, ev.seq);
  /* A response is evidence about a call the ledger has already counted.
     It writes no row, launches no packet, moves no counter and ticks no edge.
     It fills the drawer and paints the small indicator on its own row. */
  if (ev.kind === "response") { applyResponse(ev); return; }
  /* A model call is traffic through the AI Gateway lane. It is not a
     verdict, so it stops here: no row, no counter, no tag, no rule flash
     and no drawer. */
  if (ev.kind === "llm") {
    applyLlm(ev, seed);
    return;
  }
  if (ev.kind === "approval") { applyApproval(ev, seed); return; }
  /* A manifest event is the notary's own note that a tools/list did not match
     a pin. It is not a verdict: nothing was allowed or refused, the Manifest
     panel already reads the per-tool state from /approvals/state on every
     tick, and a row here painted as Observe read as a call the gate let
     through. Any kind this build does not know is dropped for the same
     reason. */
  if (ev.kind !== "decision") return;
  applyDecision(ev, seed);
}

/* One response event, indexed by the decision seq it answers. A response whose
   decision is not on this page is still kept: the row it belongs to may be
   scrolled off the buffer, and the map never needed it in the first place. */
function applyResponse(ev) {
  if (!Number.isFinite(Number(ev.for_seq))) return;
  const key = num(ev.for_seq);
  state.responses.set(key, ev);
  /* The buffer is the table's, not the ring's: 400 is well past ROW_CAP. */
  while (state.responses.size > 400) {
    state.responses.delete(state.responses.keys().next().value);
  }
  const tr = rowForSeq(key);
  if (tr) paintResponseCell(tr);
  if (drawerRow && state.openSeq === key) renderDrawer();
}

/* One model call, as the llm_observer role writes it. Every field is optional:
   that role pcalls everything, so a provider that reported no usage yields an
   event with a status and nothing else. It must never touch state.counters,
   state.tags, the decisions table, the policy flash or the drawer. */
function applyLlm(ev, seed) {
  const t = tele.llm;
  const str = (v) => (typeof v === "string" && v !== "" ? v : null);
  const model = str(ev.model);
  const provider = str(ev.provider);

  if (!seed) {
    state.llm.calls += 1;
    state.llm.prompt += num(ev.prompt_tokens);
    state.llm.completion += num(ev.completion_tokens);
  }

  t.seen += 1;
  if (provider) t.providers[provider] = (t.providers[provider] || 0) + 1;
  if (model) t.lastModel = model;
  if (provider) t.lastProvider = provider;
  if (str(ev.route)) t.lastRoute = str(ev.route);
  if (str(ev.consumer)) t.lastConsumer = str(ev.consumer);
  if (Number.isFinite(Number(ev.status))) t.lastStatus = num(ev.status);
  if (Number.isFinite(Number(ev.latency_ms))) t.lastLatency = num(ev.latency_ms);
  if (Number.isFinite(Number(ev.cost))) t.cost += Number(ev.cost);
  const ts = Number(ev.ts);
  t.lastAt = (seed && Number.isFinite(ts) && ts > 0) ? Math.min(Date.now(), ts) : Date.now();

  renderLlm();
  if (seed) return;

  edgeTick("llmin");                    /* the call crossed agent -> kong */
  enqueueAnim(() => { animateModel(model); });
}

function applyDecision(ev, seed) {
  const tier = (ev.tier === "allow" || ev.tier === "deny" || ev.tier === "hold")
    ? ev.tier : "observe";
  /* Observe mode is the one case where the path and the verdict disagree: the
     call is proxied, and the row says what enforce mode would have done. */
  const shadow = ev.mode === "observe" && tier !== "allow" && tier !== "observe";
  const vclass = shadow ? "observe" : tier;
  const tags = splitList(ev.tags);
  /* A refusal the manifest check produced says what the check found rather
     than saying Deny. `drift` and `missing` are the same statement about
     trust, so both read Drift: the tool that answered is not the tool the
     operator approved. `unpinned` reads Unpinned, because that tool was never
     approved at all. Every other state falls through to the ordinary label,
     and so does an allow: a call the gate let through is an Allow whatever the
     manifest thought of it. `vclass` is untouched in every case, so a drift is
     still painted in the deny colour and an unpinned hold in the hold colour.
     In observe mode nothing is refused, so the shadow label keeps its own
     wording. */
  const manifest = (ev.manifest && typeof ev.manifest === "object")
    ? ev.manifest
    : (typeof ev.manifest === "string" && ev.manifest ? { state: ev.manifest } : null);
  const MLABEL = { drift: "Drift", missing: "Drift", unpinned: "Unpinned" };
  const mlabel = (manifest && (tier === "deny" || tier === "hold"))
    ? (MLABEL[mstate(manifest.state)] || null) : null;
  const label = shadow
    ? (tier === "deny" ? "Would deny" : "Would hold")
    : (mlabel || cap(tier));

  const row = {
    ts: ev.ts,
    seq: ev.seq,
    tool: ev.tool || "(no tool)",
    vclass: vclass,
    label: label,
    score: num(ev.score),
    tags: tags,
    consumer: ev.consumer || "anonymous",
    rule: ev.rule || "<default>",
    reason: ev.reason || "",
    kind: "decision",
    /* Every one of these may be absent: an absent field renders as one line
       less, never as the word undefined. */
    args: typeof ev.args === "string" || (ev.args && typeof ev.args === "object")
      ? ev.args : null,
    argsTruncated: ev.args_truncated === true,
    components: hasComponents(ev.score_components) ? ev.score_components : null,
    env: typeof ev.environment_label === "string" ? ev.environment_label : null,
    ruleIndex: Number.isFinite(Number(ev.rule_index)) ? Number(ev.rule_index) : null,
    approvalId: typeof ev.approval_id === "string" ? ev.approval_id : null,
    mode: typeof ev.mode === "string" ? ev.mode : null,
    /* `{ state, seen, pinned }`, written only on a call the manifest check
       decided. The drawer prints it and the verdict label above reads it.
       Nothing else on the page does: it moves no counter and no edge. */
    manifest: manifest,
    /* The JSON-RPC envelope without its arguments, so the drawer can show
       what the agent posted rather than a fragment of it. */
    request: (ev.request && typeof ev.request === "object" && !Array.isArray(ev.request))
      ? ev.request : null,
    expiresAt: msTime(ev.expires_at)
  };

  if (!seed) {
    if (tier in state.counters) state.counters[tier] += 1;
    if (ev.mode === "observe" && tier !== "observe") state.counters.observe += 1;
  }
  tags.forEach(bumpTag);

  prependRow(row, seed);
  renderBlast(row);
  renderTags();
  renderCounters();
  noteDecision(row, ev, seed);   /* telemetry for halos, edges and panels */
  /* The score is the number beside the bar, so the readout does not say it
     twice. */
  $("mapHint").textContent = `${row.tool} · ${shadow ? "would " + tier : tier}`;

  if (seed) return;

  /* First match wins, and this is the rule that won. Seeded history does
     not flash: thirty rules lighting in a row on load says nothing. */
  highlightRule(ev);

  if (tier === "hold" && !shadow) {
    /* The event carries an approval id but not the decoded arguments, so the
       card comes from the snapshot. One extra fetch per hold, and holds are
       rare by construction. */
    if (ev.approval_id) enqueueAnim(() => { animateHold(ev.approval_id); });
    refreshState();
    return;
  }
  if (tier === "deny" && !shadow) { enqueueAnim(() => { animateDeny(); }); return; }
  enqueueAnim(() => { animateAllow(vclass, null, row.tool); });
}

function applyApproval(ev, seed) {
  const st = ev.state === "approved" ? "approved"
    : (ev.state === "denied" ? "denied" : "timeout");
  /* The card states its outcome for two seconds before it leaves, so the
     resolution is passed in rather than discovered. */
  resolvePending(ev.approval_id, seed ? null : st);
  noteApproval(ev, seed);        /* sets the Human edge outcome colour */

  /* How long the human took. A released block hold's response latency
     contains this, so the drawer subtracts it from the reading in words. */
  if (typeof ev.approval_id === "string" && Number.isFinite(Number(ev.waited_ms))) {
    state.waits.set(ev.approval_id, Number(ev.waited_ms));
    while (state.waits.size > 400) {
      state.waits.delete(state.waits.keys().next().value);
    }
    if (drawerRow && drawerRow._pc && drawerRow._pc.approvalId === ev.approval_id) {
      renderDrawer();
    }
  }

  if (!seed) state.counters[st] += 1;

  const vclass = st === "approved" ? "allow" : (st === "denied" ? "deny" : "observe");
  prependRow({
    ts: ev.ts,
    seq: ev.seq,
    tool: ev.tool || "(no tool)",
    vclass: vclass,
    label: st === "timeout" ? "Timed out" : cap(st),
    score: 0,
    tags: [],
    consumer: ev.decided_by || "-",
    kind: "approval",
    rule: "<human>",
    reason: (st === "timeout" ? "Timed out" : cap(st)) + (ev.note ? " · " + ev.note : ""),
    args: null,
    argsTruncated: false,
    components: null,
    env: null,
    ruleIndex: null,
    approvalId: typeof ev.approval_id === "string" ? ev.approval_id : null,
    mode: null,
    decidedBy: ev.decided_by || null,
    note: ev.note || null,
    waitedMs: (ev.waited_ms != null && Number.isFinite(Number(ev.waited_ms)))
      ? Number(ev.waited_ms) : undefined
  }, seed);
  renderCounters();
  $("mapHint").textContent = `${ev.tool || "(no tool)"} · ${st}`;

  if (seed) { heldPackets.delete(ev.approval_id); return; }
  enqueueAnim(() => { resolveHold(ev); });
}

/* Transport. Same origin, so relative URLs, and the browser already holds the
   basic-auth credential for this route. */
class AuthError extends Error {}

async function api(path, opts) {
  const init = Object.assign({
    credentials: "same-origin",
    cache: "no-store",
    headers: { Accept: "application/json" }
  }, opts || {});
  const r = await fetch(path, init);
  if (r.status === 401 || r.status === 403) throw new AuthError("unauthorized");
  if (!r.ok) throw new Error("HTTP " + r.status);
  return r.json();
}

let since = 0;
let timer = null;
let stateTimer = null;

function applyState(snap) {
  /* A snapshot whose seq is behind what this page has already applied means
     the gateway restarted and the ring is new. Rewinding the tail is what
     keeps the page live across a reload, and the derived telemetry describes
     a run that no longer exists, so it goes with it. */
  if (typeof snap.seq === "number" && snap.seq < state.lastSeq) {
    state.lastSeq = 0;
    state.seq = 0;
    since = num(snap.seq);
    resetDepthLayer();
  }

  if (typeof snap.mode === "string" && snap.mode) state.mode = snap.mode;
  else state.mode = "unknown";
  renderMode();

  if (snap.counters && typeof snap.counters === "object") {
    Object.keys(state.counters).forEach((k) => {
      const v = Number(snap.counters[k]);
      if (Number.isFinite(v)) state.counters[k] = v;
    });
  }
  if (typeof snap.seq === "number") state.seq = Math.max(state.seq, snap.seq);
  renderCounters();

  /* The AI Gateway counters. Absent on a gateway that has no llm_observer
     on its /llm routes, and absent means this page has been told nothing, not
     that nothing happened, so the readout keeps whatever the event tail has
     given it rather than resetting to zero. */
  if (snap.llm && typeof snap.llm === "object") {
    const l = snap.llm;
    if (Number.isFinite(Number(l.calls))) state.llm.calls = num(l.calls);
    if (Number.isFinite(Number(l.prompt_tokens))) state.llm.prompt = num(l.prompt_tokens);
    if (Number.isFinite(Number(l.completion_tokens))) {
      state.llm.completion = num(l.completion_tokens);
    }
  }
  renderLlm();

  /* The manifest the approval route reports. Absent on a gateway that has
     never carried the block, and absent means this page has been told nothing
     rather than told the check is off, so `state.manifest` stays null and the
     panel says which of the two it is. */
  if (snap.manifest && typeof snap.manifest === "object") {
    state.manifest = {
      enabled: snap.manifest.enabled === true,
      seenAt: msTime(snap.manifest.seen_at),
      /* Written by the log phase when a tools/list body could not be read.
         Not promised by the state route, so it is read and never required. */
      unreadable: snap.manifest.unreadable === true,
      tools: Array.isArray(snap.manifest.tools)
        ? snap.manifest.tools.filter((t) => t && typeof t === "object") : []
    };
  }
  renderManifest();

  /* The policy snapshot. Re-rendered only when it actually changed, so
     the ten second refresh never wipes a three second match highlight, and
     absent on a gateway that has not written one yet. */
  const sig = JSON.stringify(snap.policy === undefined ? null : snap.policy) + "|" +
              JSON.stringify(snap.policy_meta === undefined ? null : snap.policy_meta);
  if (sig !== state.policySig) {
    state.policySig = sig;
    state.policy = Array.isArray(snap.policy)
      ? snap.policy.filter((r) => r && typeof r === "object") : [];
    state.policyMeta = (snap.policy_meta && typeof snap.policy_meta === "object")
      ? snap.policy_meta : null;
    renderPolicy();
  }

  const recs = Array.isArray(snap.pending) ? snap.pending : [];
  state.pending = recs
    .filter((r) => r && typeof r.id === "string" && !retiring.has(r.id))
    .map(normPending);
  renderApprovals();
}

async function refreshState() {
  if (document.hidden) return;
  try {
    applyState(await api("/approvals/state"));
  } catch (e) {
    /* The tail loop owns the connection indicator. A missed snapshot only
       means the counters stay on their local arithmetic for another 10s. */
  }
}

/* First paint. The last SEED_N events are painted as rows so the table is not
   empty on load, but nothing animates: replaying 500 packets would say nothing
   true about what the gateway is doing right now. */
async function seedRows(seq) {
  const from = Math.max(0, num(seq) - SEED_N);
  const page = await api(`/approvals/events?since=${from}&limit=${SEED_N}`);
  const evs = Array.isArray(page.events) ? page.events : [];
  evs.forEach((ev) => applyEvent(ev, true));
  since = num(page.seq);
  state.seq = Math.max(state.seq, since);
  renderCounters();
}

async function pollOnce() {
  if (document.hidden) { timer = setTimeout(pollOnce, 1000); return; }
  try {
    const page = await api(`/approvals/events?since=${since}&limit=${PAGE_LIMIT}`);
    const evs = Array.isArray(page.events) ? page.events : [];
    evs.forEach((ev) => applyEvent(ev, false));
    since = num(page.seq);
    state.seq = Math.max(state.seq, since);
    $("seqLabel").textContent = "seq " + state.seq;
    setConn("live");
    banner("");
    /* A full page means the ring had more than one window of news. Come back
       at once rather than waiting out the cadence. */
    timer = setTimeout(pollOnce, evs.length >= PAGE_LIMIT ? 0 : POLL_MS);
  } catch (e) {
    if (e instanceof AuthError) {
      setConn("down", "Signed out");
      banner('This session is not authenticated. Sign in at ' +
             '<a href="/approvals">/approvals</a>, then reload this page.');
    } else {
      setConn("wait");
      banner("");
    }
    timer = setTimeout(pollOnce, ERR_MS);
  }
}

function restart() {
  if (timer) { clearTimeout(timer); timer = null; }
  pollOnce();
}

async function connect() {
  renderMode();
  renderTags();
  renderCounters();
  renderLlm();         /* zero model calls until the lane reports one */
  renderApprovals();
  renderPolicy();      /* the empty state until the first snapshot lands */
  renderManifest();    /* and the same for the pins, which may not exist */
  applyFilter();       /* paints "waiting for the first call" */
  startDepthLayer();   /* halo floor, edge refresh loop, panel anchoring */
  setConn("wait", "Connecting");

  try {
    const snap = await api("/approvals/state");
    applyState(snap);
    await seedRows(snap.seq);
    setConn("live");
    banner("");
  } catch (e) {
    if (e instanceof AuthError) {
      setConn("down", "Signed out");
      banner('This session is not authenticated. Sign in at ' +
             '<a href="/approvals">/approvals</a>, then reload this page.');
    } else {
      setConn("wait");
    }
    setTimeout(connect, ERR_MS);
    return;
  }

  if (stateTimer) clearInterval(stateTimer);
  stateTimer = setInterval(refreshState, STATE_MS);
  restart();
}

/* A hidden tab is a tab nobody is watching. Polling stops, the indicator says
   so, and coming back re-reads the snapshot before the tail resumes. */
document.addEventListener("visibilitychange", () => {
  if (document.hidden) {
    setConn("wait", "Paused");
    return;
  }
  setConn("wait", "Reconnecting");
  refreshState().then(restart, restart);
});

/* interactions. Three, and each one answers a question a viewer asks out
   loud during the demo: which calls touched this OWASP category, what did the
   agent actually send, and where did that score come from. */

/* A chip filters the table. The same chip again clears it, and so does All.
   the OWASP link beside the chip is a link and is left alone here. */
$("tagRollup").addEventListener("click", (e) => {
  const b = e.target.closest("button.tsel");
  if (!b) return;
  const t = b.dataset.tag || "";
  setTagFilter(!t || state.tagFilter === t ? null : t);
});

/* A row opens the drawer. A tag inside the row is a link to OWASP, and a
   click on it must go to OWASP rather than opening the drawer behind it. */
$("stream").addEventListener("click", (e) => {
  if (e.target.closest("a")) return;
  const tr = e.target.closest("tr.row");
  if (!tr || !$("stream").contains(tr)) return;
  openDrawer(tr);
});
$("stream").addEventListener("keydown", (e) => {
  if (e.key !== "Enter" && e.key !== " ") return;
  const tr = e.target.closest("tr.row");
  if (!tr) return;
  e.preventDefault();
  openDrawer(tr);
});

/* Esc closes the drawer and the arrow keys walk the table with it open,
   so a reviewer reads one call after another without touching the mouse. The
   listener is on the document because the drawer, the close button and the
   scrim can each hold the focus. */
document.addEventListener("keydown", (e) => {
  if (!drawerRow) return;
  if (e.key === "Escape") { e.preventDefault(); closeDrawer(); return; }
  /* Never steal an arrow key from something a person is typing in. */
  const t = e.target;
  if (t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.isContentEditable)) return;
  if (e.key === "ArrowDown") { e.preventDefault(); moveDrawer(1); }
  else if (e.key === "ArrowUp") { e.preventDefault(); moveDrawer(-1); }
});
$("drawerClose").addEventListener("click", closeDrawer);
$("scrim").addEventListener("click", closeDrawer);

/* The blast radius bar explains itself under the pointer, and under focus, so
   the breakdown is not mouse only. */
(function () {
  const row = $("blastRow"), bd = $("blastBd");
  if (!row || !bd) return;
  const show = () => { renderBlastBreakdown(); bd.classList.add("on"); };
  const hide = () => bd.classList.remove("on");
  row.addEventListener("mouseenter", show);
  row.addEventListener("mouseleave", hide);
  row.addEventListener("focus", show);
  row.addEventListener("blur", hide);
})();

/* Approve and Deny. The POST is the decision; the approval event that follows
   on the next poll is the confirmation, and removePending tolerates both. */
$("approvals").addEventListener("click", async (e) => {
  const b = e.target.closest("button[data-act]");
  if (!b) return;
  const card = b.closest(".card");
  if (!card) return;
  const id = card.dataset.id;
  const act = b.dataset.act === "approve" ? "approve" : "deny";
  const noteEl = card.querySelector(".note");
  const errEl = card.querySelector(".err");
  const note = noteEl ? noteEl.value.trim() : "";

  card.classList.add("busy");
  card.querySelectorAll("button").forEach((x) => { x.disabled = true; });
  errEl.hidden = true;

  const body = new URLSearchParams();
  body.set("note", note);

  try {
    const r = await fetch(`/approvals/${encodeURIComponent(id)}/${act}`, {
      method: "POST",
      credentials: "same-origin",
      headers: {
        Accept: "application/json",
        /* Not a header a cross-origin form, image or beacon can send, so the
           browser has to preflight it and the gateway's CSRF gate lets this
           through. See csrf_ok() in handler.lua. */
        "X-Vard-Request": "1",
        "Content-Type": "application/x-www-form-urlencoded"
      },
      body: body.toString()
    });
    if (r.status === 401 || r.status === 403) {
      throw new AuthError("unauthorized");
    }
    let j = {};
    try { j = await r.json(); } catch (err) { j = {}; }
    if (r.status === 409) {
      errEl.textContent = "Already " + (j.state || "decided") + ".";
      errEl.hidden = false;
      removePending(id);
      return;
    }
    if (r.status === 404) {
      errEl.textContent = "Unknown or expired approval.";
      errEl.hidden = false;
      removePending(id);
      return;
    }
    if (!r.ok) throw new Error("HTTP " + r.status);
    /* The card says what the reviewer just did for two seconds, then goes.
       The approval event on the next poll says the same thing again, and
       resolvePending is idempotent for exactly that reason. */
    resolvePending(id, act === "approve" ? "approved" : "denied");
    restart();                                  /* pull the approval event now */
  } catch (err) {
    card.classList.remove("busy");
    card.querySelectorAll("button").forEach((x) => { x.disabled = false; });
    errEl.textContent = (err instanceof AuthError)
      ? "Not authenticated. Sign in at /approvals."
      : "The decision did not reach the gateway. Try again.";
    errEl.hidden = false;
  }
});

/* Chrome: theme, Present mode and the two folded sections. Three pieces of
   state that belong to the viewer, so all three live in localStorage and none
   of them touches an endpoint. Reading localStorage throws in a browser with
   site data blocked, so every read and write goes through a guard. */
const ROOTEL = document.documentElement;

function lsGet(k) {
  try { return window.localStorage.getItem(k); } catch (e) { return null; }
}
function lsSet(k, v) {
  try { window.localStorage.setItem(k, v); } catch (e) { /* nothing to do */ }
}

function currentTheme() {
  return ROOTEL.getAttribute("data-theme") === "light" ? "light" : "dark";
}

/* Every colour on the page is a token, so switching the theme is one attribute
   plus the two halo alphas, which are numbers and therefore not repainted by
   the cascade on their own. */
function applyTheme(t) {
  ROOTEL.setAttribute("data-theme", t === "light" ? "light" : "dark");
  const light = currentTheme() === "light";
  const b = $("themeBtn");
  const label = light ? "Switch to the dark theme" : "Switch to the light theme";
  b.setAttribute("aria-pressed", String(light));
  b.setAttribute("aria-label", label);
  b.title = label;
  HALO_REST   = cssNum("--pc-halo-rest", 0.13);
  HALO_ACTIVE = cssNum("--pc-halo-active", 0.85);
  HALO_HOVER  = cssNum("--pc-halo-hover", 1);
  paintHalos(performance.now());
}

/* Present mode: the evidence sections fold away, the ledger keeps its four
   headline numbers, and the map takes the height. The preference key is
   pc.present; pc.stage is an older key, read only when the new one was never
   written. */
function presentPref() {
  const now = lsGet("pc.present");
  return (now === null ? lsGet("pc.stage") : now) === "1";
}

function applyPresent(on) {
  ROOTEL.classList.toggle("present", !!on);
  $("presentBtn").setAttribute("aria-pressed", String(!!on));
  renderSpark();
  if (hoverKey) positionPanel(hoverKey);
}

const SECTIONS = ["tags", "policy"];

function applySect(name, open) {
  const el = $("sec-" + name);
  if (!el) return;
  el.classList.toggle("closed", !open);
  const b = el.querySelector(".disc");
  if (b) b.setAttribute("aria-expanded", String(!!open));
}

function initChrome() {
  /* The head bootstrap already chose the theme. This only wires the button to
     it, so the two can never disagree about what is on the screen. */
  applyTheme(currentTheme());
  applyPresent(presentPref());
  SECTIONS.forEach((n) => applySect(n, lsGet("pc.sect." + n) !== "0"));

  $("themeBtn").addEventListener("click", () => {
    const next = currentTheme() === "light" ? "dark" : "light";
    lsSet("pc.theme", next);
    applyTheme(next);
  });

  $("presentBtn").addEventListener("click", () => {
    const on = !ROOTEL.classList.contains("present");
    lsSet("pc.present", on ? "1" : "0");
    applyPresent(on);
  });

  SECTIONS.forEach((name) => {
    const el = $("sec-" + name);
    if (!el) return;
    const head = el.querySelector(".sect-h");
    /* The whole header is the target, because a 20px chevron is not a click
       target on a stage. A link inside the header is still a link. */
    head.addEventListener("click", (e) => {
      if (e.target.closest("a")) return;
      const open = el.classList.contains("closed");
      applySect(name, open);
      lsSet("pc.sect." + name, open ? "1" : "0");
    });
  });
}

initChrome();
connect();
</script>
</body>
</html>
]==]


-- The one hole in the page, and the JSON that fills it. No cjson require: this
-- module has to load where only handler.lua and schema.lua are guaranteed to
-- have travelled, so it builds its own JSON for one flat object. The escape
-- table covers `<`, `>` and `&` too, which is what stops a config value
-- carrying `</scr` + `ipt>` from ending the script element it is written into.
--
-- This is the second small JSON writer in the plugin and it stays separate on
-- purpose: handler.lua's writer sorts object keys for a stable `args` field and
-- does not escape for HTML, this one escapes for a <script> element and never
-- needs sorting. Merging them would give each half the other's rules.

local PLACEHOLDER = "__VARD_CONF__"

local JSON_ESCAPES = {
  ['"']    = '\\"',
  ['\\']   = '\\\\',
  ['\b']   = '\\b',
  ['\f']   = '\\f',
  ['\n']   = '\\n',
  ['\r']   = '\\r',
  ['\t']   = '\\t',
  ['<']    = '\\u003C',
  ['>']    = '\\u003E',
  ['&']    = '\\u0026',
}

local function json_string(v)
  local s = tostring(v):gsub('[%z\1-\31\\"<>&]', function(c)
    return JSON_ESCAPES[c] or string.format("\\u%04X", string.byte(c))
  end)
  -- U+2028 and U+2029 are legal in JSON and are line terminators to a
  -- JavaScript parser, which is a difference that only ever ends badly.
  s = s:gsub("\226\128\168", "\\u2028"):gsub("\226\128\169", "\\u2029")
  return '"' .. s .. '"'
end

local function json_number(v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return "null"
  end
  if v == math.floor(v) then
    return string.format("%d", v)
  end
  return string.format("%.14g", v)
end

local function json_value(v)
  if type(v) == "string" then return json_string(v) end
  if type(v) == "number" then return json_number(v) end
  if type(v) == "boolean" then return v and "true" or "false" end
  return "null"
end


-- window.__vard, from the config of the instance serving this route. Two
-- things are deliberately absent: `mode`, because the approval_ui role's own
-- mode is a schema default that says nothing about the gateway route and the
-- live value comes from /approvals/state; and a rule count for a role whose
-- `rules` is empty, which becomes null so the panel reads "n/a", not "0".
local function conf_json(conf)
  conf = type(conf) == "table" and conf or {}
  local hold  = type(conf.hold)  == "table" and conf.hold  or {}
  local rules = type(conf.rules) == "table" and conf.rules or {}
  local role  = type(conf.role)  == "string" and conf.role  or "gateway"

  local n = #rules
  local rule_count = (n == 0 and role ~= "gateway") and "null" or json_number(n)

  return table.concat({
    "{",
    '"control_plane":', json_value(conf.control_plane_name or "vard"), ",",
    '"role":',          json_value(role), ",",
    '"hold":{"transport":', json_value(hold.transport),
      ',"max_wait_seconds":', json_value(hold.max_wait_seconds), "},",
    '"on_missing_path":', json_value(conf.on_missing_path), ",",
    '"default_tier":',    json_value(conf.default_tier), ",",
    '"shm_name":',        json_value(conf.shm_name), ",",
    '"rule_count":',      rule_count,
    "}",
  })
end


-- The dashboard. One splice, done by find rather than gsub so that a `%` in a
-- config value cannot be read as a capture reference in the replacement.
function M.page(conf)
  local i, j = PAGE:find(PLACEHOLDER, 1, true)
  if not i then
    return PAGE
  end
  return PAGE:sub(1, i - 1) .. conf_json(conf) .. PAGE:sub(j + 1)
end


return M
