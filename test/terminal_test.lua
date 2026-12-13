-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- terminal_test.lua — which emulator is chosen, and the argv that runs the
-- command inside it. These are the words handed to runAsync, so the tests
-- assert the exact shape each emulator needs ("-e", "--", or nothing).

local h = require("harness")

local terminal = h.module("terminal")
local util = h.module("util")
local pacman = h.module("pacman")

local suite = "terminal"

-- --- Detection ------------------------------------------------------------

-- Start from nothing on PATH; each case turns one emulator on.
h.command("alacritty", false)
h.command("foot", false)
h.command("kitty", false)
h.command("wezterm", false)
h.command("gnome-terminal", false)
h.command("konsole", false)
h.command("xfce4-terminal", false)
h.command("terminator", false)
h.command("tilix", false)
h.command("xterm", false)
h.command("urxvt", false)
h.command("st", false)

h.check("nothing installed means no automatic answer", terminal.resolve("auto"), nil)

h.command("foot", true)
h.check("automatic picks the first installed emulator", terminal.resolve("auto"), "foot")

h.command("alacritty", true)
h.check("...and prefers the earlier one once it appears", terminal.resolve("auto"), "alacritty")
h.command("foot", false)

h.check("an explicit emulator that is not installed means none", terminal.resolve("kitty"), nil)
h.command("kitty", true)
h.check("...is honoured once it is installed", terminal.resolve("kitty"), "kitty")
h.command("kitty", false)
h.check("an unknown value means none", terminal.resolve("not-a-terminal"), nil)

-- --- argv -----------------------------------------------------------------

do
  local argv = terminal.argv("alacritty", "sudo pacman -S vim")
  h.check("alacritty takes the command after -e",
    table.concat(argv, "|"), "alacritty|-e|/bin/sh|-c|sudo pacman -S vim")
end

do
  local argv = terminal.argv("foot", "true")
  h.check("foot takes the command as its first argument",
    table.concat(argv, "|"), "foot|/bin/sh|-c|true")
end

do
  local argv = terminal.argv("kitty", "true")
  h.check("kitty takes the command as its first argument",
    table.concat(argv, "|"), "kitty|/bin/sh|-c|true")
end

do
  local argv = terminal.argv("wezterm", "true")
  h.check("wezterm uses start --",
    table.concat(argv, "|"), "wezterm|start|--|/bin/sh|-c|true")
end

do
  local argv = terminal.argv("gnome-terminal", "true")
  h.check("gnome-terminal uses the -- separator",
    table.concat(argv, "|"), "gnome-terminal|--|/bin/sh|-c|true")
end

do
  local argv = terminal.argv("konsole", "true")
  h.check("konsole uses -e", table.concat(argv, "|"), "konsole|-e|/bin/sh|-c|true")
end

do
  local argv = terminal.argv("xfce4-terminal", "sudo pacman -S vim")
  h.check("a re-parsing emulator gets one quoted command line",
    table.concat(argv, "|"), "xfce4-terminal|-e|/bin/sh -c 'sudo pacman -S vim'")
end

h.check("an unknown emulator has no argv", terminal.argv("nope", "true"), nil)

-- --- The install window stays open on failure -----------------------------

do
  local script = util.holdOnFailure("sudo pacman -S vim")
  local lines = {}
  for line in script:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  h.check("the wrapped script runs the command first", lines[1], "sudo pacman -S vim")
  h.ok("...and only holds on a non-zero exit", script:find('if [ "$archpkgs_rc" -ne 0 ]', 1, true) ~= nil, script)
  h.ok("...reading Enter to close", script:find("read -r _", 1, true) ~= nil, script)
  h.check("...and exits with the command's own status", lines[#lines], 'exit "$archpkgs_rc"')
end

-- --- A hostile package name stays one word --------------------------------

do
  local name = "evil; rm -rf /tmp/arch-pkgs-nope; echo pwned"
  local script = util.commandLine(pacman.installArgv(name, "repo", "terminal", nil))
  local argv = terminal.argv("alacritty", script)
  h.ok("a hostile name reaches alacritty as one word",
    argv[5]:find("'" .. name .. "'", 1, true) ~= nil, argv[5])
end

do
  local name = "evil; rm -rf /tmp/arch-pkgs-nope; echo pwned"
  local script = util.holdOnFailure(util.commandLine(pacman.installArgv(name, "repo", "terminal", nil)))
  local argv = terminal.argv("alacritty", script)
  h.ok("...and one wrapped in the hold script still reaches it as one word",
    argv[5]:find("'" .. name .. "'", 1, true) ~= nil, argv[5])
end

h.finish(suite)
