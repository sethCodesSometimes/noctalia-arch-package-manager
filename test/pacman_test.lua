-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- pacman_test.lua — the argv builders. These are the sentences the plugin
-- actually hands to pkexec, sudo, paru or yay, so the tests assert the exact
-- words and the absence of any shell-level trickery.

local h = require("harness")

local pacman = h.module("pacman")
local util = h.module("util")

local suite = "pacman"

-- --- Helper selection -----------------------------------------------------

h.command("paru", true)
h.command("yay", false)
h.check("auto prefers paru", pacman.helper("auto"), "paru")

h.command("paru", false)
h.command("yay", true)
h.check("auto falls back to yay", pacman.helper("auto"), "yay")

h.command("paru", false)
h.command("yay", false)
h.check("auto with no helper means none", pacman.helper("auto"), nil)
h.check("off means none even with a helper present", pacman.helper("off"), nil)
h.command("paru", false)
h.check("an explicitly chosen but absent helper means none", pacman.helper("paru"), nil)
h.command("paru", true)

-- --- Install --------------------------------------------------------------

do
  local argv = pacman.installArgv("vim", "repo", "polkit", nil)
  h.check("repo install uses pkexec + pacman",
    table.concat(argv, "|"), "pkexec|pacman|-S|--needed|--noconfirm|vim")
end

do
  local argv = pacman.installArgv("vim", "repo", "terminal", nil)
  h.check("terminal mode escalates with sudo", argv[1], "sudo")
  h.ok("...and keeps the prompt (no --noconfirm)",
    table.concat(argv, "|"):find("--noconfirm", 1, true) == nil, table.concat(argv, "|"))
end

do
  local argv = pacman.installArgv("paru-bin", "aur", "polkit", "paru")
  h.check("paru installs via paru with a reviewed skip",
    table.concat(argv, "|"), "paru|-S|--needed|--noconfirm|--skipreview|--sudo|pkexec|paru-bin")
end

do
  local argv = pacman.installArgv("paru-bin", "aur", "polkit", "yay")
  h.ok("yay gets no --skipreview", table.concat(argv, "|"):find("--skipreview", 1, true) == nil)
  h.check("yay still escalates for the pacman half", argv[5] .. " " .. argv[6], "--sudo pkexec")
end

h.check("install of an aur package without a helper is not offered",
  pacman.installArgv("x", "aur", "polkit", nil), nil)

-- --- Reinstall and remove -------------------------------------------------

h.check("reinstall drops --needed",
  table.concat(pacman.reinstallArgv("vim", "repo", "polkit", nil), "|"),
  "pkexec|pacman|-S|--noconfirm|vim")

h.check("a terminal reinstall keeps the prompt",
  table.concat(pacman.reinstallArgv("vim", "repo", "terminal", nil), "|"),
  "sudo|pacman|-S|vim")

h.check("remove is a plain -R",
  table.concat(pacman.removeArgv("vim", "polkit"), "|"),
  "pkexec|pacman|-R|--noconfirm|vim")

h.check("a terminal removal keeps the prompt",
  table.concat(pacman.removeArgv("vim", "terminal"), "|"),
  "sudo|pacman|-R|vim")

-- --- The name stays one argv word -----------------------------------------

do
  local name = "evil; rm -rf /tmp/arch-pkgs-nope; echo pwned"
  local line = util.commandLine(pacman.installArgv(name, "repo", "polkit", nil))
  h.ok("a hostile name is quoted into one word", line:find("'" .. name .. "'", 1, true) ~= nil, line)
  -- Round trip: sh must see the name as a single argument. The whole probe is
  -- itself quoted so a bug in shellQuote cannot break out of the wrapper.
  local script = ("set -- %s; [ \"$#\" = 6 ]"):format(line)
  h.ok("sh counts exactly the six argv words", os.execute("sh -c " .. util.shellQuote(script)), script)
end

-- --- Pages and the polkit rule --------------------------------------------

h.check("a repo page URL keeps the repo", pacman.repoPageUrl("extra", "vim"), "https://archlinux.org/packages/extra/vim/")
h.check("an empty repo has no repo page", pacman.repoPageUrl("", "vim"), nil)
h.check("the AUR page URL", pacman.aurPageUrl("paru-bin"), "https://aur.archlinux.org/packages/paru-bin")

do
  local argv = pacman.installPolkitRuleCommand("/plugin/50-arch-pkgs-pacman.rules")
  h.check("the polkit rule install is a plain argv",
    table.concat(argv, "|"),
    "pkexec|install|-m|644|-o|root|-g|root|/plugin/50-arch-pkgs-pacman.rules|" ..
      "/etc/polkit-1/rules.d/50-arch-pkgs-pacman.rules")
end

h.check("the shipped rule sorts after arch-updater's", (pacman.POLKIT_RULE_NAME < "49-arch-updater-pacman.rules") == false, true)

h.finish(suite)