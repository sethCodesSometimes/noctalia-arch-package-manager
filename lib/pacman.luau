--!nonstrict
-- pacman.luau — the commands that read from and write to pacman.
--
-- Every argv here is a table, never a shell string, and the shell only ever
-- sees them after util.shellQuote has been applied to each word. A package name
-- comes from the network (the AUR), so it is untrusted input: "foo;rm -rf ~" is
-- a syntactically legal AUR package name and must stay one argv word.
--
-- Nothing in this module runs anything. It only builds argv, so the same
-- builder serves the detached polkit transaction and the terminal window, and
-- the tests can assert on the exact words that would run.

local util = require("./util.luau")

local pacman = {}

-- The basename of the polkit rule shipped in polkit/ and installed into
-- /etc/polkit-1/rules.d. 50 rather than 49 so it sorts after arch-updater's
-- rule, which authorizes a related but not identical action.
pacman.POLKIT_RULE_NAME = "50-arch-pkgs-pacman.rules"
pacman.POLKIT_RULE_PATH = "/etc/polkit-1/rules.d/" .. pacman.POLKIT_RULE_NAME

-- Which helper (if any) installs AUR packages.
--
-- "auto" prefers paru over yay because paru runs makepkg unprivileged and only
-- escalates for the pacman steps, which is what makes `--sudo pkexec` work as
-- cleanly as it does. Returns nil when AUR installs are unavailable, which is
-- the signal to hide the install action for an AUR package rather than to fail
-- at the prompt.
function pacman.helper(setting)
  if setting == "off" then
    return nil
  end
  if setting == "paru" or setting == "yay" then
    return noctalia.commandExists(setting) and setting or nil
  end
  for _, candidate in ipairs({ "paru", "yay" }) do
    if noctalia.commandExists(candidate) then
      return candidate
    end
  end
  return nil
end

-- The command that obtains root, per install mode.
--
-- polkit goes through pkexec, which Noctalia's own polkit agent answers, so the
-- password prompt is the shell's own dialog. terminal keeps sudo in a real
-- terminal, where the user can also read the output of an AUR build.
local function escalate(mode)
  if mode == "terminal" then
    return "sudo"
  end
  return "pkexec"
end

-- Install one package.
--
-- source == "repo": pacman alone.
-- source == "aur":  the helper, escalating only for the pacman parts.
--
-- --needed keeps a reinstall request from being a no-op on an already
-- installed package; --skipreview on paru because a diff nobody can read is
-- not a review.
--
-- Polkit runs detached with no terminal to answer pacman, so it is forced
-- through with --noconfirm. Terminal mode keeps the prompt, where the user
-- can read it and answer it.
local function autoYes(mode)
  return mode == "polkit"
end

function pacman.installArgv(name, source, mode, helper)
  local sudo = escalate(mode)
  local argv
  if source == "aur" then
    if helper == nil then
      return nil
    end
    argv = { helper, "-S", "--needed" }
    if autoYes(mode) then
      argv[#argv + 1] = "--noconfirm"
    end
    if helper == "paru" then
      argv[#argv + 1] = "--skipreview"
    end
    argv[#argv + 1] = "--sudo"
    argv[#argv + 1] = sudo
    argv[#argv + 1] = name
    return argv
  end
  local base = { sudo, "pacman", "-S", "--needed" }
  if autoYes(mode) then
    base[#base + 1] = "--noconfirm"
  end
  base[#base + 1] = name
  return base
end

-- Reinstall: -S without --needed, so pacman rebuilds it even though the
-- database considers it present.
function pacman.reinstallArgv(name, source, mode, helper)
  local sudo = escalate(mode)
  if source == "aur" then
    if helper == nil then
      return nil
    end
    local argv = { helper, "-S" }
    if autoYes(mode) then
      argv[#argv + 1] = "--noconfirm"
    end
    if helper == "paru" then
      argv[#argv + 1] = "--skipreview"
    end
    argv[#argv + 1] = "--sudo"
    argv[#argv + 1] = sudo
    argv[#argv + 1] = name
    return argv
  end
  local base = { sudo, "pacman", "-S" }
  if autoYes(mode) then
    base[#base + 1] = "--noconfirm"
  end
  base[#base + 1] = name
  return base
end

-- Remove one package.
--
-- Plain -R on purpose: -s would sweep away now-unneeded dependencies, and
-- -n would edit files this plugin has no business editing. A removal that
-- leaves orphans behind is visible to the user; a silent cascade is not.
function pacman.removeArgv(name, mode)
  local base = { escalate(mode), "pacman", "-R" }
  if autoYes(mode) then
    base[#base + 1] = "--noconfirm"
  end
  base[#base + 1] = name
  return base
end

-- The web page for a package, either the repositories' package search result
-- for the exact repository or the AUR page.
function pacman.repoPageUrl(repo, name)
  if repo == nil or repo == "" then
    return nil
  end
  return "https://archlinux.org/packages/" .. repo .. "/" .. name .. "/"
end

function pacman.aurPageUrl(name)
  return "https://aur.archlinux.org/packages/" .. name
end

-- Install the polkit rule shipped with this plugin.
--
-- Noctalia runs its own polkit agent, so a generic "manage packages" rule is
-- what lets pkexec authenticate without a password prompt. Writing it is
-- privileged, which is why it is an explicit action rather than something the
-- plugin does behind the user's back.
function pacman.installPolkitRuleCommand(rulePath)
  return {
    "pkexec",
    "install",
    "-m",
    "644",
    "-o",
    "root",
    "-g",
    "root",
    rulePath,
    "/etc/polkit-1/rules.d/" .. pacman.POLKIT_RULE_NAME,
  }
end

return pacman
