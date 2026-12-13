--!nonstrict
-- terminal.luau — launch a terminal emulator running one command.
--
-- The terminal install mode used to hand the whole command to
-- noctalia.runInTerminal, which only ever opens Noctalia's own default. This
-- module lets the user pin a specific emulator (Alacritty, foot, kitty, ...)
-- and still degrades to the host's choice for "automatic".
--
-- Nothing here runs anything. It knows two things: which emulators are
-- installed, and how to ask one of them to run "/bin/sh -c <script>". Keeping
-- that per-emulator knowledge in one place is what lets the service and the
-- tests agree on whether a terminal spells it "-e" or "--".

local util = require("./util.luau")

local terminal = {}

-- How each emulator takes the command:
--
--   prefix   the arguments that come before the command. Most terminals use an
--            option that consumes the rest ("-e" or "--"); three take the
--            command as the first non-option argument and need no prefix.
--   single   the option takes exactly one argument, a command line string that
--            the emulator parses itself. Only used where argv would be
--            ambiguous, because a string round trip is the one place a package
--            name could be split into two words.
terminal.REGISTRY = {
  alacritty          = { prefix = { "-e" } },
  foot               = { prefix = {} },
  kitty              = { prefix = {} },
  wezterm            = { prefix = { "start", "--" } },
  ["gnome-terminal"] = { prefix = { "--" } },
  konsole            = { prefix = { "-e" } },
  xterm              = { prefix = { "-e" } },
  urxvt              = { prefix = { "-e" } },
  st                 = { prefix = { "-e" } },
  ["xfce4-terminal"] = { prefix = { "-e" }, single = true },
  terminator         = { prefix = { "-e" }, single = true },
  tilix              = { prefix = { "-e" }, single = true },
}

-- Preference order for "automatic". Wayland-first, because this plugin exists
-- to serve a Wayland shell, then the X terminals for everyone else.
terminal.AUTO_ORDER = {
  "alacritty", "foot", "kitty", "wezterm",
  "gnome-terminal", "konsole", "xfce4-terminal",
  "terminator", "tilix", "xterm", "urxvt", "st",
}

-- Which emulator to use, given the setting value.
--
-- A named value must be a known emulator and be installed. "auto" walks the
-- preference order and returns the first installed one. Returns the canonical
-- key (which is also the binary name), or nil when nothing is usable.
function terminal.resolve(setting)
  if setting ~= nil and setting ~= "auto" then
    if terminal.REGISTRY[setting] ~= nil and noctalia.commandExists(setting) then
      return setting
    end
    return nil
  end
  for _, key in ipairs(terminal.AUTO_ORDER) do
    if noctalia.commandExists(key) then
      return key
    end
  end
  return nil
end

-- The argv that makes <key> run "/bin/sh -c <script>", or nil for a key the
-- registry does not know.
--
-- The argv form goes straight to the program, so a package name can contain
-- anything and still arrive as one word. The single-string form quotes the
-- script so the emulator's own parser hands sh the same one word back.
function terminal.argv(key, script)
  local emulator = terminal.REGISTRY[key]
  if emulator == nil then
    return nil
  end
  local argv = { key }
  for _, flag in ipairs(emulator.prefix) do
    argv[#argv + 1] = flag
  end
  if emulator.single then
    argv[#argv + 1] = "/bin/sh -c " .. util.shellQuote(script)
  else
    argv[#argv + 1] = "/bin/sh"
    argv[#argv + 1] = "-c"
    argv[#argv + 1] = script
  end
  return argv
end

return terminal
