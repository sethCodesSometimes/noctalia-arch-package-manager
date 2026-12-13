-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- service_test.lua — the service entry: the index build chain, staleness
-- refresh, detached transactions, polling, and the polkit rule install.

local h = require("harness")

local suite = "service"

-- The service starts its own build when it loads, so the harness must be ready
-- to answer commands before dofile runs. The index file and count are seeded
-- so publishIndex has something to report.
local now = 1700000000
h.nowMs(now * 1000)
h.stat("/data/index.tsv", now - 1000)
h.file("/data/index.count", "28857\n")

local function freshService()
  h.respond(function()
    return { exitCode = 0, stdout = "", stderr = "" }
  end)
  h.startEntry("service.luau")
end

-- --- Startup --------------------------------------------------------------

freshService()
h.check("the update tick is two seconds", h.updateInterval, 2000)
h.check("startup builds the four steps", #h.cmds, 4)
h.ok("the first step reads the repositories",
  type(h.cmds[1]) == "string" and h.cmds[1]:find("expac", 1, true) ~= nil, tostring(h.cmds[1]))
h.ok("the join step ships the awk program",
  type(h.cmds[3]) == "string" and h.cmds[3]:find("ARCH_PKGS_AWK", 1, true) ~= nil, tostring(h.cmds[3]))
do
  local state = h.stateStore.index
  h.check("the index is published", state ~= nil and state.ready == true, true)
  h.check("...with the row count", state.count, 28857)
  h.check("...with the source shape", state.descriptions == true, true)
end

-- --- Staleness ------------------------------------------------------------

freshService()
h.stat("/var/lib/pacman/local", now - 100, true) -- an install moved the local database
h.cmds = {}
update()
h.check("a stale index triggers a rebuild", #h.cmds, 4)

freshService()
h.stat("/var/lib/pacman/local", now - 2000, true)
h.cmds = {}
update()
h.check("a fresh index triggers nothing", #h.cmds, 0)

-- --- Transactions ---------------------------------------------------------

-- Detached transactions are the polkit path; the plugin's default is the
-- terminal window, so the detached cases pin the mode explicitly.
h.setting("install_mode", "polkit")
freshService()
h.cmds = {}
h.state("command", { action = "install", name = "vim", source = "repo" })
do
  local detached = h.cmds[#h.cmds]
  h.ok("a transaction is detached", type(detached) == "table" and detached[1] == "/bin/sh" and detached[2] == "-c",
    tostring(detached))
  local script = type(detached) == "table" and detached[3] or ""
  h.ok("the script runs the polkit install",
    script:find("pkexec pacman %-S %-%-needed %-%-noconfirm vim") ~= nil, script)
  h.ok("the script leaves an exit file to poll", script:find("/data/pacman.exit", 1, true) ~= nil, script)
  h.ok("the script keeps the whole log", script:find("/data/last-pacman.log", 1, true) ~= nil, script)
  h.check("the transaction is marked running", h.stateStore.lastTransaction.status, "running")
  h.check("the user is told", h.notifications[1].title, "Running vim…")
end

h.state("command", { action = "install", name = "gcc", source = "repo" })
h.check("a second transaction is refused", #h.cmds, 1)
h.ok("...with a busy warning", h.notifications[#h.notifications].level == "error", h.notificationsText())

-- --- Polling --------------------------------------------------------------

h.file("/data/pacman.exit", "0\n")
h.file("/data/last-pacman.log", "checking dependencies...\n:: Installing...\ndone!\n")
h.cmds = {}
update()
h.check("a finished transaction is noticed", h.stateStore.lastTransaction.status, "ok")
h.check("...and the local index is rebuilt", #h.cmds, 4)
h.check("...with a success notification", h.notifications[#h.notifications].title, "vim finished")

freshService()
h.state("command", { action = "install", name = "imagemagick", source = "repo" })
h.file("/data/pacman.exit", "1\n")
h.file("/data/last-pacman.log", "warning: cannot satisfy 'libjpeg'\nerror: could not satisfy dependencies\n")
h.cmds = {}
update()
h.check("a failed transaction is recorded", h.stateStore.lastTransaction.status, "failed")
h.check("...with its exit code", h.stateStore.lastTransaction.code, 1)
h.ok("...and the useful tail is told",
  h.notifications[#h.notifications].body:find("error: could not satisfy dependencies", 1, true) ~= nil,
  h.notifications[#h.notifications].body)

freshService()
h.rm("/data/pacman.exit") -- the previous failure polled its exit file; this one must stall
h.state("command", { action = "install", name = "paru-bin", source = "aur" })
h.nowMs(h.nowMs() + (1800 + 15) * 1000)
h.cmds = {}
update()
h.check("a stalled transaction times out", h.stateStore.lastTransaction.status, "timeout")
h.check("...and the index is rebuilt anyway", #h.cmds, 4)

-- --- Terminal mode --------------------------------------------------------

h.setting("install_mode", "terminal")
h.setting("aur_helper", "off")
freshService()
h.cmds = {}
h.state("command", { action = "install", name = "vim", source = "repo" })
h.check("automatic terminal mode opens a window", #h.terminals, 1)
h.ok("...with the same command", h.terminals[1]:find("sudo pacman %-S %-%-needed vim") ~= nil, h.terminals[1])
h.ok("...that keeps the prompt", h.terminals[1]:find("--noconfirm", 1, true) == nil, h.terminals[1])
h.check("...and detaches nothing", #h.cmds, 0)
h.check("...reported as its own status", h.stateStore.lastTransaction.status, "terminal")

-- A pinned emulator is launched by the plugin itself, not by the host.
h.setting("terminal_emulator", "alacritty")
h.command("alacritty", true)
freshService()
h.cmds = {}
h.state("command", { action = "install", name = "vim", source = "repo" })
h.check("a pinned emulator is launched directly", #h.cmds, 1)
do
  local argv = h.cmds[1]
  h.ok("...as alacritty -e sh -c ...",
    type(argv) == "table" and argv[1] == "alacritty" and argv[2] == "-e"
      and argv[3] == "/bin/sh" and argv[4] == "-c", tostring(argv))
  h.ok("...carrying the install command",
    argv[5]:find("sudo pacman %-S %-%-needed vim") ~= nil, argv[5])
end
h.check("...and not through the host", #h.terminals, 0)

-- An AUR install keeps its helper through the pinned emulator.
h.setting("aur_helper", "paru")
freshService()
h.cmds = {}
h.state("command", { action = "install", name = "paru-bin", source = "aur" })
do
  local argv = h.cmds[#h.cmds]
  h.ok("an AUR install still runs paru",
    type(argv) == "table" and argv[1] == "alacritty"
      and argv[5]:find("paru %-S %-%-needed %-%-skipreview %-%-sudo sudo paru%-bin") ~= nil,
    tostring(argv))
end

-- A configured emulator that is not installed is reported, not ignored.
h.setting("terminal_emulator", "kitty")
h.command("kitty", false)
freshService()
h.cmds = {}
h.state("command", { action = "install", name = "vim", source = "repo" })
h.check("a missing emulator starts nothing", #h.cmds, 0)
h.check("...and no host window either", #h.terminals, 0)
h.check("...and the problem is explained",
  h.notifications[#h.notifications].title, "kitty is not installed; pick another terminal or set it to Automatic")

h.setting("terminal_emulator", "auto")
h.setting("install_mode", "polkit")
h.setting("aur_helper", "auto")

-- --- IPC ------------------------------------------------------------------

freshService()
h.cmds = {}
onIpc("build")
h.check("ipc build starts a rebuild", #h.cmds, 4)

h.cmds = {}
onIpc("remove", '{"name":"gcc"}')
do
  local detached = h.cmds[#h.cmds]
  local script = type(detached) == "table" and detached[3] or ""
  h.ok("ipc removal detaches pacman -R",
    script:find("pkexec pacman %-R %-%-noconfirm gcc") ~= nil, script)
end

freshService()
h.cmds = {}
onIpc("install", '{"name":"paru-bin","source":"aur"}')
h.check("ipc install with a helper starts", #h.cmds, 1)

-- --- The polkit rule ------------------------------------------------------

-- The plugin dir is absolute under run.sh; build the source path the same way
-- the service does so the virtual file lands where fileExists looks for it.
local source = h.PLUGIN_DIR .. "/polkit/50-arch-pkgs-pacman.rules"
local target = "/etc/polkit-1/rules.d/50-arch-pkgs-pacman.rules"

freshService()
h.cmds = {}
h.state("command", { action = "polkit_rule" })
h.check("a missing rule is not installed by magic", #h.cmds, 0)
h.check("...but the problem is explained", h.notifications[#h.notifications].title, "This plugin ships no polkit rule")

h.file(source, "# rule\n")
h.cmds = {}
h.state("command", { action = "polkit_rule" })
h.check("a fresh rule is installed", #h.cmds, 1)
do
  local detached = h.cmds[1]
  local script = type(detached) == "table" and detached[3] or ""
  h.ok("...through pkexec install",
    script:find("pkexec install %-m 644 %-o root %-g root") ~= nil, script)
  h.ok("...into the rules directory",
    script:find("/etc/polkit%-1/rules%.d/50%-arch%-pkgs%-pacman%.rules") ~= nil, script)
end

h.file(target, "old rule\n")
h.cmds = {}
h.state("command", { action = "polkit_rule" })
h.check("an installed rule is left alone", #h.cmds, 0)
h.check("...and that is reported", h.notifications[#h.notifications].title, "The polkit rule is already installed")

-- --- Misc ----------------------------------------------------------------

onConfigChanged()
h.ok("a settings edit is logged", h.logText():find("settings changed", 1, true) ~= nil, h.logText())

onIpc("brew", "")
h.ok("an unknown command is logged, not run", h.logText():find("ignoring unknown command: brew", 1, true) ~= nil, h.logText())
h.check("...and nothing was started", #h.cmds, 0)

h.check("no translation keys went missing", #h.missingKeys, 0)

h.finish(suite)