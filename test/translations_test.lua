-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- translations_test.lua — every translation and setting key the plugin refers
-- to must exist in translations/en.json, and every {placeholder} in a template
-- has to be supplied somewhere. A missing key makes the host render the raw key
-- and log a warning, so this is a correctness check, not a style one.

local h = require("harness")

local suite = "translations"

local PLUGIN = h.PLUGIN_DIR

-- --- Flatten en.json the same way the harness's tr() does ------------------

local function flatten(root)
  local leaves = {}
  local function walk(node, prefix)
    if type(node) == "table" then
      for child, value in pairs(node) do
        walk(value, prefix == "" and child or (prefix .. "." .. child))
      end
    elseif type(node) == "string" then
      leaves[prefix] = node
    end
  end
  walk(root, "")
  return leaves
end

local raw = assert(io.open(PLUGIN .. "/translations/en.json", "rb"))
local HERE = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") or "test"
local en = flatten(dofile(HERE .. "/json.lua").decode(raw:read("*a")))
raw:close()

-- --- Every key the source uses exists -------------------------------------

local files = {
  "provider.luau", "service.luau",
  "lib/util.luau", "lib/config.luau", "lib/index.luau",
  "lib/search.luau", "lib/pacman.luau", "lib/aur.luau", "lib/terminal.luau",
}

local usedKeys, missingKeys = {}, {}
local keyPattern = 'util%.tr%("([^"]+)"'
local errorPattern = 'aur%.error%("([^"]+)"'
local pluralPattern = 'util%.plural%("([^"]+)"'

for _, file in ipairs(files) do
  local text = assert(io.open(PLUGIN .. "/" .. file, "rb")):read("*a")
  for name in text:gmatch(keyPattern) do
    usedKeys[name] = true
  end
  for name in text:gmatch(errorPattern) do
    usedKeys[name] = true
  end
  for name in text:gmatch(pluralPattern) do
    usedKeys[name] = true
  end
end

for key in pairs(usedKeys) do
  local present = en[key] or en[key .. ".one"] or en[key .. ".other"]
  if not present then
    missingKeys[#missingKeys + 1] = key
  end
end
h.check("every used key exists in en.json", #missingKeys, 0)
for _, key in ipairs(missingKeys) do
  print(("      missing: %s"):format(key))
end

-- --- Every {placeholder} in a template is supplied by a call site ---------

-- Leaf plural keys only ever receive {count}, through util.plural.
local function placeholders(template)
  local out = {}
  for name in tostring(template):gmatch("{([%w_]+)}") do
    out[name] = true
  end
  return out
end

local function callSiteArgs(text)
  -- Which substitution names each tr/error call site provides. Substitution
  -- tables are flat (`{ count = x, name = y }`), so a no-nesting scan holds.
  local provided = {}
  for key, body in text:gmatch('util%.tr%("([^"]+)",%s*{([^{}]*)}') do
    provided[key] = provided[key] or {}
    for name in body:gmatch("([%w_]+)%s*=") do
      provided[key][name] = true
    end
  end
  for key, body in text:gmatch('aur%.error%("([^"]+)",%s*{([^{}]*)}') do
    provided[key] = provided[key] or {}
    for name in body:gmatch("([%w_]+)%s*=") do
      provided[key][name] = true
    end
  end
  return provided
end

local supplied = {}
for _, file in ipairs(files) do
  local text = assert(io.open(PLUGIN .. "/" .. file, "rb")):read("*a")
  local perFile = callSiteArgs(text)
  for key, names in pairs(perFile) do
    supplied[key] = supplied[key] or {}
    for name in pairs(names) do
      supplied[key][name] = true
    end
  end
end

local uncovered = {}
for key, template in pairs(en) do
  local ph = placeholders(template)
  if next(ph) then
    for name in pairs(ph) do
      local base = key:match("^(.*)%.one$") or key:match("^(.*)%.other$")
      if not (supplied[key] and supplied[key][name]) and not (base ~= nil and name == "count") then
        uncovered[#uncovered + 1] = ("%s -> {%s}"):format(key, name)
      end
    end
  end
end
h.check("every placeholder has a provider", #uncovered, 0)
for _, item in ipairs(uncovered) do
  print(("      uncovered: %s"):format(item))
end
assert(#uncovered == 0, "missing placeholder providers")

-- --- Rendering every template with all known names leaves no braces --------

local known = {
  count = "42", min = "2", name = "firefox", repo = "extra", source = "AUR",
  status = "200", message = "x y", size = "1.2 MiB", value = "0.5", step = "3",
  emulator = "alacritty",
}
local rendered = true
for key, template in pairs(en) do
  h.ok(("template %s renders"):format(key), noctalia.tr(key, known):find("{", 1, true) == nil)
  if noctalia.tr(key, known):find("{", 1, true) ~= nil then
    rendered = false
  end
end
h.check("no template leaves a literal placeholder", rendered, true)

-- --- plugin.toml settings line up with translation keys -------------------

local toml = assert(io.open(PLUGIN .. "/plugin.toml", "rb")):read("*a")
local settings = {}
for line in toml:gmatch("[^\n]+") do
  local key = line:match("^%s*key%s*=%s*\"([^\"]+)\"")
  if key then
    settings[key] = true
  end
end

local bad = {}
for key in pairs(settings) do
  if not en["settings." .. key .. ".label"] or not en["settings." .. key .. ".description"] then
    bad[#bad + 1] = key
  end
end
h.check("every setting has label and description translations", #bad, 0)
for _, key in ipairs(bad) do
  print(("      setting: %s"):format(key))
end

-- Every label_key reference in plugin.toml (settings and their options) has
-- to resolve to a translation leaf.
local missingLabels = {}
for label in toml:gmatch('label_key%s*=%s*"([^"]+)"') do
  if not en[label] then
    missingLabels[#missingLabels + 1] = label
  end
end
h.check("every label_key in plugin.toml exists in en.json", #missingLabels, 0)
for _, label in ipairs(missingLabels) do
  print(("      label: %s"):format(label))
end

h.finish(suite)