--!nonstrict
-- service.luau — owns the index, and every process that writes to pacman.
--
-- Two jobs, both of which have to live in one entry because both need to be
-- serialised:
--
--   The index. Built at startup and rebuilt whenever pacman's own state is
--   newer than the index file, so a `pacman -Syu` or an install from a terminal
--   is picked up without anyone asking.
--
--   Transactions. A pacman run is privileged, slow, and singular: pacman takes
--   its own database lock, and two concurrent pkexec prompts is a bad
--   experience. The launcher provider therefore only ever *requests* a
--   transaction through the shared state, and this entry decides whether and how
--   it runs.
--
-- Transactions run detached rather than through a runAsync callback because a
-- callback is capped at 60 s and an AUR build routinely takes longer. The
-- wrapper writes the exit status to a file; the update tick notices the file,
-- which costs one stat and no subprocess.

local config = require("./lib/config.luau")
local index = require("./lib/index.luau")
local pacman = require("./lib/pacman.luau")
local terminal = require("./lib/terminal.luau")
local util = require("./lib/util.luau")

-- How often the tick looks for work. Also the poll rate for a running
-- transaction, which sets how long a finished install waits for its
-- notification.
local TICK_MS = 2000

-- A transaction that has produced no exit file for half an hour is not going to
-- produce one. Stop tracking it so the plugin does not stay "busy" forever after
-- a reboot mid-build.
local TXN_STALL_SECONDS = 1800

local TITLE = "Arch Packages"

local building = false
local rebuildQueued = false
local running = nil

local function nowSeconds()
  return math.floor(noctalia.nowMs() / 1000)
end

-- --- Index ----------------------------------------------------------------

local function publishIndex()
  local meta = index.meta()
  if meta == nil then
    noctalia.state.set("index", { ready = false, count = 0, at = nowSeconds() })
    return
  end
  noctalia.state.set("index", {
    ready = true,
    count = meta.count or 0,
    mtime = meta.mtime,
    size = meta.size,
    -- Without expac the index has no descriptions, which changes both what the
    -- search can find and what the provider tells the user about it.
    descriptions = meta.descriptions and true or false,
    at = nowSeconds(),
  })
end

local function reportBuildFailure(step)
  util.warn(util.tr("service.build_failed", { step = tostring(step) }))
  publishIndex()
end

local function build(reason)
  local dir = config.dataDir()
  if dir == nil then
    util.log("no plugin data directory available")
    return
  end
  if building then
    -- A rebuild that arrives mid-build is not worth interrupting the one in
    -- flight: whatever made this one necessary also exists after it finishes,
    -- and the staleness check runs again on the next tick.
    rebuildQueued = true
    return
  end

  if not noctalia.fileExists(dir) then
    noctalia.mkdirAll(dir)
  end

  building = true
  util.log("building index (" .. tostring(reason) .. ")")

  util.chain(index.buildSteps(), function(ok, step)
    building = false
    if ok then
      util.log("index built")
      publishIndex()
    else
      reportBuildFailure(step)
    end
    if rebuildQueued then
      rebuildQueued = false
      build("queued")
    end
  end)
end

local function refreshIfStale()
  local needs, reason = index.needsRebuild(nowSeconds(), config.indexMaxAgeSeconds())
  if needs then
    build(reason)
  end
end

-- --- Transactions ---------------------------------------------------------

local function publishLastTransaction(status, name, code)
  noctalia.state.set("lastTransaction", {
    status = status,
    name = name,
    code = code,
    -- Where the full pacman output is kept, so the launcher can offer to open it.
    log = index.txnLogPath(),
    at = nowSeconds(),
  })
end

-- Nothing may start while a transaction is in flight. pacman would refuse the
-- second one anyway, but the refusal arrives as an exit code after the user has
-- already answered a password prompt.
local function announceBusy(name)
  util.warn(util.tr("service.transaction_busy", { name = name }))
end

local function startDetached(argv, name, opts)
  local logPath = index.txnLogPath()
  local exitPath = index.txnExitPath()
  local accepted = noctalia.runAsync({ "/bin/sh", "-c", util.transactionScript(argv, logPath, exitPath) })
  if not accepted then
    util.warn(util.tr("service.transaction_refused"))
    return false
  end
  running = {
    name = name,
    label = opts.label,
    needsRebuild = opts.needsRebuild ~= false,
    logPath = logPath,
    exitPath = exitPath,
    startedAt = nowSeconds(),
  }
  publishLastTransaction("running", name, nil)
  util.info(util.tr("service.transaction_started", { name = name }))
  return true
end

-- Open a terminal window running one command line.
--
-- "Automatic" is left to noctalia.runInTerminal, which honours the shell's own
-- $TERMINAL and PATH discovery; the plugin's own list is only a last resort if
-- the host finds nothing. A pinned emulator is launched here instead, so the
-- user's choice wins over whatever Noctalia would have picked.
--
-- Returns "ok", "missing" (a pinned emulator that is not installed) or
-- "refused" (nothing could be opened), so the caller can say the right thing.
local function openInTerminal(cmdline)
  local emulator = config.terminalEmulator()
  if emulator ~= "auto" then
    if terminal.resolve(emulator) == nil then
      return "missing"
    end
    if noctalia.runAsync(terminal.argv(emulator, cmdline)) then
      return "ok"
    end
    return "refused"
  end
  if noctalia.runInTerminal(cmdline) then
    return "ok"
  end
  local fallback = terminal.resolve("auto")
  if fallback ~= nil and noctalia.runAsync(terminal.argv(fallback, cmdline)) then
    return "ok"
  end
  return "refused"
end

local function startTransaction(action, name, source)
  if type(name) ~= "string" or name == "" then
    return
  end
  if running ~= nil then
    announceBusy(running.name)
    return
  end

  local mode = config.installMode()
  local helper = pacman.helper(config.aurHelper())
  local argv

  if action == "remove" then
    argv = pacman.removeArgv(name, mode)
  elseif action == "reinstall" then
    argv = pacman.reinstallArgv(name, source, mode, helper)
  else
    argv = pacman.installArgv(name, source, mode, helper)
  end

  if argv == nil then
    -- Only reachable for an AUR package with no helper available.
    util.warn(util.tr("service.no_aur_helper"))
    return
  end

  if mode == "terminal" then
    -- A detached sudo has no terminal to type a password into, so this mode
    -- opens a real window running the command and stops tracking it. The local
    -- database directory's mtime still moves when it finishes, which is what
    -- triggers the rebuild below. The window only keeps itself open when the
    -- command fails, so an error stays readable instead of closing in place.
    local status = openInTerminal(util.holdOnFailure(util.commandLine(argv)))
    if status ~= "ok" then
      if status == "missing" then
        util.warn(util.tr("service.terminal_emulator_missing", { emulator = config.terminalEmulator() }))
      else
        util.warn(util.tr("service.terminal_unavailable"))
      end
      return
    end
    util.info(util.tr("service.terminal_opened", { name = name }))
    publishLastTransaction("terminal", name, nil)
    return
  end

  startDetached(argv, name, { label = action, needsRebuild = true })
end

local function finishTransaction(code, log)
  local finished = running
  running = nil

  if code == 0 then
    util.info(util.tr("service.transaction_succeeded", { name = finished.name }))
    publishLastTransaction("ok", finished.name, 0)
  else
    -- The last lines of pacman's own output are the useful part of a failure;
    -- the useful *part*, not all of it, because a notification is not a log
    -- viewer. The full log stays on disk for the launcher's "open log" row.
    util.warn(
      util.tr("service.transaction_failed", { name = finished.name }), util.tailLines(log, 3)
    )
    publishLastTransaction("failed", finished.name, code)
  end

  -- A package transaction moved /var/lib/pacman/local, so the installed and
  -- explicit columns of the index are now wrong. Installing the polkit rule
  -- touched no package state and does not need the rebuild.
  if finished.needsRebuild ~= false then
    build("after-transaction")
  end
end

local function pollTransaction()
  local info = noctalia.fileInfo(running.exitPath)
  if info == nil or info.isDir then
    if nowSeconds() - running.startedAt > TXN_STALL_SECONDS then
      local name = running.name
      running = nil
      util.warn(util.tr("service.transaction_timeout", { name = name }))
      publishLastTransaction("timeout", name, nil)
      build("after-timeout")
    end
    return
  end

  local code = tonumber(util.trim(noctalia.readFile(running.exitPath) or "")) or -1
  local log = noctalia.readFile(running.logPath) or ""
  finishTransaction(code, log)
end

-- --- Commands -------------------------------------------------------------

local function installPolkitRule()
  local source = noctalia.pluginDir() .. "/polkit/" .. pacman.POLKIT_RULE_NAME
  if not noctalia.fileExists(source) then
    util.warn(util.tr("service.polkit_rule_missing"))
    return
  end
  if noctalia.fileExists(pacman.POLKIT_RULE_PATH) then
    util.info(util.tr("service.polkit_rule_present"))
    return
  end
  startDetached(pacman.installPolkitRuleCommand(source), "polkit rule", { label = "polkit_rule", needsRebuild = false })
end

-- One shape for every request, whether it arrives from the launcher provider
-- through the shared state or from a shell via
-- `noctalia msg plugin seth/arch-pkgs:index all <action> '<json>'`.
local function handleCommand(command)
  if type(command) ~= "table" then
    return
  end
  local action = command.action
  if action == "build" then
    build("requested")
  elseif action == "install" or action == "reinstall" or action == "remove" then
    startTransaction(action, command.name, command.source)
  elseif action == "polkit_rule" then
    installPolkitRule()
  else
    util.log("ignoring unknown command: " .. tostring(action))
  end
end

-- --- Entry lifecycle ------------------------------------------------------

noctalia.setUpdateInterval(TICK_MS)

-- A settings edit restarts a service that does not define this. That would drop
-- the transaction bookkeeping of an install that is still running, so the
-- handlers re-read their settings on every call instead and the service stays up.
function onConfigChanged()
  util.log("settings changed")
end

function onIpc(event, payload)
  local command = { action = event }
  if payload ~= nil and payload ~= "" then
    local decoded = noctalia.json.decode(payload)
    if type(decoded) == "table" then
      for key, value in pairs(decoded) do
        command[key] = value
      end
      if command.action == nil then
        command.action = event
      end
    else
      util.log("ignoring unparseable ipc payload: " .. tostring(payload))
      return
    end
  end
  handleCommand(command)
end

function update()
  if running ~= nil then
    pollTransaction()
    return
  end
  if building then
    return
  end
  refreshIfStale()
end

noctalia.state.watch("command", handleCommand)

build("startup")
