--!nonstrict
-- config.luau — settings resolution, shared by the service and the provider.
--
-- Both entries read the same root-level settings through this module, so a
-- setting is described (and defaulted) exactly once. Every getter falls back
-- to a working default: a half-written config should degrade, not disable the
-- plugin.

local config = {}

local VALID_ENGINES = { auto = true, fzf = true, grep = true }
local VALID_HELPERS = { auto = true, paru = true, yay = true, off = true }
local VALID_MODES = { polkit = true, terminal = true }

-- Must stay in step with lib/terminal.luau's registry, which is what actually
-- launches one of these.
local VALID_TERMINALS = {
  auto = true,
  alacritty = true,
  foot = true,
  kitty = true,
  wezterm = true,
  ["gnome-terminal"] = true,
  konsole = true,
  ["xfce4-terminal"] = true,
  terminator = true,
  tilix = true,
  xterm = true,
  urxvt = true,
  st = true,
}

-- getConfig hands back whatever the user typed, including "" for a string that
-- was cleared, so every getter treats "unset" and "blank" the same way.
local function text(key, fallback)
  local value = noctalia.getConfig(key)
  if type(value) ~= "string" then
    return fallback
  end
  value = value:gsub("^%s+", ""):gsub("%s+$", "")
  if value == "" then
    return fallback
  end
  return value
end

local function number(key, fallback, min, max)
  local value = tonumber(noctalia.getConfig(key))
  if value == nil then
    return fallback
  end
  if min ~= nil and value < min then
    return min
  end
  if max ~= nil and value > max then
    return max
  end
  return value
end

local function flag(key, fallback)
  local value = noctalia.getConfig(key)
  if value == nil then
    return fallback
  end
  -- Only an explicit false turns a bool off; anything else keeps it on so a
  -- malformed value cannot silently disable a feature.
  return value ~= false
end

-- "auto" | "fzf" | "grep"
function config.searchEngine()
  local value = text("search_engine", "auto")
  if VALID_ENGINES[value] then
    return value
  end
  return "auto"
end

function config.resultLimit()
  return math.floor(number("result_limit", 30, 5, 60))
end

function config.aurEnabled()
  return flag("aur_enabled", true)
end

-- "auto" | "paru" | "yay" | "off"
function config.aurHelper()
  local value = text("aur_helper", "auto")
  if VALID_HELPERS[value] then
    return value
  end
  return "auto"
end

-- "polkit" | "terminal"
function config.installMode()
  local value = text("install_mode", "terminal")
  if VALID_MODES[value] then
    return value
  end
  return "terminal"
end

-- "auto" | one of the lib/terminal.luau keys
function config.terminalEmulator()
  local value = text("terminal_emulator", "auto")
  if VALID_TERMINALS[value] then
    return value
  end
  return "auto"
end

function config.confirmRemove()
  return flag("confirm_remove", true)
end

function config.indexMaxAgeSeconds()
  return number("index_max_age_hours", 24, 1, 720) * 3600
end

function config.offerPolkitRule()
  return flag("offer_polkit_rule", false)
end

-- The plugin data dir: per plugin, survives updates, never inside pluginDir().
function config.dataDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  return dir
end

return config
