-- test/harness.lua
-- Runs the plugin's Luau under plain Lua by faking the Noctalia plugin API.
--
-- Every host function the plugin touches is stubbed here with the same shape the
-- real one returns, so a test asserts on behaviour rather than on mocks:
--
--   runAsync  -> { exitCode, stdout, stderr }   (or a bare bool with no callback)
--   http      -> { ok, status, body }
--   fileInfo  -> { size, mtime, isDir }         (nil when absent)
--   listDir   -> array of names, or nil
--   tr()      -> the real {placeholder} substitution out of translations/en.json
--   fuzzyScore-> a subsequence scorer standing in for the host's fzy, including
--                its "no match is nil" contract, which the ranking depends on
--
-- Deferred responses are opt-in: the normal test resolves a command or an HTTP
-- request synchronously so a test reads top to bottom. The tests that are *about
-- ordering* (a superseded search result, a transaction that finishes later) call
-- h.defer() and decide when each callback fires.
--
-- The virtual filesystem lets index staleness be tested without touching
-- /var/lib/pacman: mtime comparisons are the whole staleness mechanism.

local HERE = (arg ~= nil and arg[0] or "test/harness.lua"):match("^(.*)[/\\][^/\\]+$") or "test"
local json = dofile(HERE .. "/json.lua")

local h = {}

h.PLUGIN_DIR = os.getenv("ARCH_PKGS_DIR") or "arch-pkgs"

-- --- Counters -------------------------------------------------------------

local checks, failures = 0, 0
local skipped = 0

function h.check(name, got, want)
  checks = checks + 1
  if tostring(got) == tostring(want) then
    print(("  ok   %-52s %s"):format(name, tostring(got)))
  else
    failures = failures + 1
    print(("  FAIL %-52s got=%s want=%s"):format(name, tostring(got), tostring(want)))
  end
end

function h.ok(name, condition, detail)
  checks = checks + 1
  if condition then
    print(("  ok   %-52s"):format(name))
  else
    failures = failures + 1
    print(("  FAIL %-52s %s"):format(name, detail or "condition is false"))
  end
end

function h.skip(name, why)
  skipped = skipped + 1
  print(("  skip %-52s %s"):format(name, why or ""))
end

function h.finish(suite)
  print(("  --  %s: %d checks, %d failed, %d skipped"):format(suite or "suite", checks, failures, skipped))
  os.exit(failures == 0 and 0 or 1)
end

-- --- State ----------------------------------------------------------------

h.settings = {}
h.cmds = {}
h.logs = {}
h.notifications = {}
h.stateStore = {}
h.stateWatchers = {}
h.setQueryCalls = {}
h.rowSets = {}
h.missingKeys = {}
h.missingLogs = {}
h.httpCalls = {}
h.terminals = {}
h.clipboard = nil
h.madeDirs = {}
h.commandExists = {
  pacman = true, expac = true, fzf = true, grep = true, awk = true,
  sed = true, mv = true, ["xdg-open"] = true, pkexec = true,
  paru = true, yay = false, sudo = true,
}
h.vfs = {}
h.dirs = {}
h.runHandler = nil
h.httpHandler = nil
h.deferred = false
h.pendingCmds = {}
h.pendingHttp = {}
h.now = 1760000000000
h.terminalOk = true

local translations = nil

-- --- Helpers to build a scenario -----------------------------------------

function h.setting(key, value)
  h.settings[key] = value
end

function h.nowMs(value)
  if value ~= nil then
    h.now = value
    return h.now
  end
  return h.now
end

-- Virtual file. mtime is what staleness reads.
function h.file(path, content, mtime)
  h.vfs[path] = { content = content or "", mtime = mtime or 0 }
end

-- A virtual file can be removed too, to simulate a poll target that has never
-- been written.
function h.rm(path)
  h.vfs[path] = nil
end

function h.stat(path, mtime, isDir)
  if isDir then
    h.vfs[path] = { content = "", mtime = mtime or 0, isDir = true }
  else
    h.vfs[path] = { content = (h.vfs[path] and h.vfs[path].content) or "", mtime = mtime or 0 }
  end
end

function h.directory(path, names, mtime)
  h.dirs[path] = names or {}
  h.vfs[path] = { content = "", mtime = mtime or 0, isDir = true }
end

function h.command(name, exists)
  h.commandExists[name] = exists
end

function h.respond(fn)
  h.runHandler = fn
end

-- Queue responses instead of answering immediately.
function h.defer()
  h.deferred = true
end

function h.httpRespond(fn)
  h.httpHandler = fn
end

function h.state(key, value)
  h.stateStore[key] = value
  for _, watcher in ipairs(h.stateWatchers[key] or {}) do
    watcher(value)
  end
end

-- --- Behaviour queries ----------------------------------------------------

function h.results(query)
  local set = h.rowSets[#h.rowSets]
  if set == nil then
    return {}
  end
  if query ~= nil and set.query ~= query then
    return {}
  end
  return set.rows
end

function h.lastQuery()
  local set = h.rowSets[#h.rowSets]
  return set ~= nil and set.query or nil
end

function h.titles(rows)
  local out = {}
  for _, row in ipairs(rows or {}) do
    out[#out + 1] = row.title
  end
  return table.concat(out, " | ")
end

function h.rowByTitle(rows, title)
  for _, row in ipairs(rows or {}) do
    if row.title == title then
      return row
    end
  end
  return nil
end

function h.notificationsText()
  local out = {}
  for _, n in ipairs(h.notifications) do
    out[#out + 1] = n.level .. ": " .. n.title .. " / " .. tostring(n.body)
  end
  return table.concat(out, "\n")
end

-- The last state the provider put in front of the service.
function h.lastCommand()
  return h.stateStore.command
end

-- --- Loading --------------------------------------------------------------

-- The host resolves require("./lib/x.luau") against the plugin directory; the
-- preloads below do the same thing for plain Lua, which has no path notion for
-- such names. Lib modules that require "./util.luau" (a relative reference that
-- works inside the plugin dir) share the same table through its alias.
local MODULES = { "util", "config", "index", "search", "pacman", "aur", "terminal" }
for _, name in ipairs(MODULES) do
  local path = h.PLUGIN_DIR .. "/lib/" .. name .. ".luau"
  package.preload["./lib/" .. name .. ".luau"] = function()
    return dofile(path)
  end
end
package.preload["./util.luau"] = function()
  return require("./lib/util.luau")
end

function h.loadEntry(entry)
  onQuery, onActivate, onEnable, onExit, onConfigChanged, onIpc, update = nil, nil, nil, nil, nil, nil, nil
  return dofile(h.PLUGIN_DIR .. "/" .. entry)
end

-- A fresh entry with fresh records. The shared modules (util, index, search,
-- ...) are stateless, while the entry files keep their state in file locals, so
-- a re-dofile is a genuine reset — which is what each scenario in the provider
-- and service suites needs.
function h.startEntry(entry)
  h.stateWatchers = {}
  h.stateStore = {}
  h.rowSets = {}
  h.setQueryCalls = {}
  h.cmds = {}
  h.notifications = {}
  h.missingKeys = {}
  h.httpCalls = {}
  h.terminals = {}
  h.clipboard = nil
  h.pendingCmds = {}
  h.pendingHttp = {}
  h.deferred = false
  return h.loadEntry(entry)
end

function h.logText()
  return table.concat(h.logs, "\n")
end

function h.module(name)
  return require("./lib/" .. name .. ".luau")
end

-- --- Response plumbing ----------------------------------------------------

local function answer(command)
  if h.runHandler ~= nil then
    local result = h.runHandler(command)
    if result ~= nil then
      return result
    end
  end
  return { exitCode = 0, stdout = "", stderr = "" }
end

local function answerHttp(request)
  if h.httpHandler ~= nil then
    local response = h.httpHandler(request)
    if response ~= nil then
      return response
    end
  end
  return { ok = true, status = 200, body = "{}" }
end

-- Drain queued callbacks. Chains (a callback that issues the next command) are
-- drained too, which is what the index build and the detail view do.
function h.flush(limit)
  h.deferred = false
  local rounds = 0
  local cap = limit or 40
  while rounds < cap and (#h.pendingCmds > 0 or #h.pendingHttp > 0) do
    local cmds = h.pendingCmds
    local http = h.pendingHttp
    h.pendingCmds = {}
    h.pendingHttp = {}
    for _, item in ipairs(cmds) do
      item.callback(answer(item.command))
    end
    for _, item in ipairs(http) do
      item.callback(answerHttp(item.request))
    end
    rounds = rounds + 1
  end
  return rounds
end

-- Resolve exactly one queued command, by index (1-based). Lets a test fire an
-- older response *after* a newer one, which is the ordering that a stale-response
-- guard has to survive.
function h.flushCmd(index)
  local item = table.remove(h.pendingCmds, index or 1)
  if item == nil then
    return false
  end
  item.callback(answer(item.command))
  return true
end

function h.pendingCount()
  return #h.pendingCmds + #h.pendingHttp
end

function h.pendingCmd(index)
  return h.pendingCmds[index or 1]
end

-- --- The stubbed host API -------------------------------------------------

local function translate(key, subst)
  if translations == nil then
    local raw = io.open(h.PLUGIN_DIR .. "/translations/en.json", "rb")
    if raw ~= nil then
      translations = {}
      local flat = json.decode(raw:read("*a") or "")
      raw:close()
      local function walk(node, prefix)
        if type(node) == "table" then
          for child, value in pairs(node) do
            walk(value, prefix == "" and child or (prefix .. "." .. child))
          end
        elseif type(node) == "string" then
          translations[prefix] = node
        end
      end
      walk(flat, "")
    else
      translations = {}
    end
  end

  local template = translations[key]
  if template == nil then
    h.missingKeys[#h.missingKeys + 1] = key
    return key
  end
  if subst == nil then
    return template
  end
  return (template:gsub("{([%w_]+)}", function(name)
    local value = subst[name]
    if value == nil then
      return "{" .. name .. "}"
    end
    return tostring(value)
  end))
end

-- A stand-in for the host's fzy scorer with the contract the ranking depends
-- on: nil when the needle is not a subsequence of the haystack, otherwise a
-- number that favours shorter, tighter matches.
local function fuzzyScore(pattern, text)
  if pattern == nil or pattern == "" then
    return 0
  end
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local needle, hay = pattern:lower(), text:lower()
  local at, score, last = 1, 0, -2
  for i = 1, #needle do
    local found = hay:find(needle:sub(i, i), at, true)
    if found == nil then
      return nil
    end
    score = score + (found == last + 1 and 8 or 1)
    last = found
    at = found + 1
  end
  -- Shorter haystacks score higher, so a name match beats the same characters
  -- spread across a long description.
  return (score * 100) / (#hay + 1)
end

local noctalia = {}

function noctalia.log(message)
  h.logs[#h.logs + 1] = tostring(message)
end

function noctalia.notify(title, body)
  h.notifications[#h.notifications + 1] = { level = "info", title = title, body = body }
end

function noctalia.notifyError(title, body)
  h.notifications[#h.notifications + 1] = { level = "error", title = title, body = body }
end

noctalia.tr = translate
noctalia.fuzzyScore = fuzzyScore
noctalia.getConfig = function(key) return h.settings[key] end
noctalia.nowMs = function() return h.now end
noctalia.commandExists = function(name) return h.commandExists[name] == true end
noctalia.setUpdateInterval = function(ms)
  h.updateInterval = ms
end
noctalia.pluginDataDir = function() return "/data" end
noctalia.pluginDir = function() return h.PLUGIN_DIR end

function noctalia.runAsync(command, callback, _timeout)
  h.cmds[#h.cmds + 1] = command
  if callback == nil then
    return true
  end
  if h.deferred then
    h.pendingCmds[#h.pendingCmds + 1] = { command = command, callback = callback }
    return true
  end
  callback(answer(command))
  return true
end

function noctalia.runInTerminal(command)
  h.terminals[#h.terminals + 1] = command
  return h.terminalOk
end

function noctalia.http(request, callback)
  h.httpCalls[#h.httpCalls + 1] = request
  if h.deferred then
    h.pendingHttp[#h.pendingHttp + 1] = { request = request, callback = callback }
    return true
  end
  callback(answerHttp(request))
  return true
end

function noctalia.fileInfo(path)
  local entry = h.vfs[path]
  if entry == nil then
    return nil
  end
  return {
    size = entry.size or #entry.content,
    mtime = entry.mtime,
    isDir = entry.isDir == true,
  }
end

function noctalia.fileExists(path)
  return h.vfs[path] ~= nil
end

function noctalia.mkdirAll(path)
  h.madeDirs[#h.madeDirs + 1] = path
  return true
end

function noctalia.readFile(path)
  local entry = h.vfs[path]
  if entry == nil then
    return nil
  end
  return entry.content
end

function noctalia.writeFile(path, content)
  h.vfs[path] = { content = content, mtime = h.now / 1000 }
  return true
end

function noctalia.listDir(path)
  local names = h.dirs[path]
  if names == nil then
    return nil, "not a directory"
  end
  return names
end

noctalia.json = {}
function noctalia.json.decode(text)
  local ok, value = pcall(json.decode, text)
  if not ok then
    return nil, tostring(value)
  end
  return value
end

noctalia.json.encode = function(value)
  return value
end

noctalia.copyToClipboard = function(text, _mime)
  h.clipboard = text
  return true
end

noctalia.state = {
  get = function(key) return h.stateStore[key] end,
  set = function(key, value)
    h.stateStore[key] = value
    for _, watcher in ipairs(h.stateWatchers[key] or {}) do
      watcher(value)
    end
  end,
  watch = function(key, callback)
    h.stateWatchers[key] = h.stateWatchers[key] or {}
    h.stateWatchers[key][#h.stateWatchers[key] + 1] = callback
  end,
}

local launcher = {
  -- The host rewrites the input and re-queries; recording the value is enough
  -- for a test to assert on the rewrite and then drive onQuery itself.
  setQuery = function(query)
    h.setQueryCalls[#h.setQueryCalls + 1] = query
  end,
  setResults = function(query, rows)
    h.rowSets[#h.rowSets + 1] = { query = query, rows = rows }
  end,
}

_G.noctalia = noctalia
_G.launcher = launcher

return h
