-- Copyright 2026 the Vard authors. Licensed under the Apache License 2.0.
--
-- luacheck configuration for the vard plugin.
--   luacheck .        (or: pongo lint)

std = "ngx_lua"
unused_args = false
redefined = false
max_line_length = 120

globals = {
  "kong",
  "ngx.IS_CLI",
}

not_globals = {
  "string.len",
  "table.getn",
}

-- Whitespace warnings, named one by one rather than as the whole 6xx family. 611 to 614 are
-- cosmetic (blank lines, trailing whitespace); 631 "line is too long" is deliberately NOT
-- ignored, because max_line_length above is the rule we want enforced.
ignore = {
  "611", -- a line consists of nothing but whitespace
  "612", -- a line contains trailing whitespace
  "613", -- trailing whitespace in a string
  "614", -- trailing whitespace in a comment
}

exclude_files = {
  "**/.lua",
  "**/.rocks",
  "**/.luarocks",
}

files["spec/**/*.lua"] = {
  std = "+busted",
}

-- ui.lua embeds the dashboard as one Lua long string: a base64 favicon and hand-written
-- markup lines that cannot be wrapped without changing what the browser renders.
files["kong/plugins/vard/ui.lua"] = {
  max_line_length = false,
}
