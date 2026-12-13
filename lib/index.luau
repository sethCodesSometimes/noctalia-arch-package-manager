--!nonstrict
-- index.luau — the local repository index: where it lives, how it is built,
-- when it is stale, and how its rows and pacman's own output are parsed.
--
-- The index is a tab separated file, one row per repository package:
--
--     name <TAB> repo <TAB> version <TAB> installed <TAB> explicit <TAB> description
--
-- It is built by shell tools rather than in Luau on purpose. A repository set
-- is ~90k rows / ~7 MB on a typical machine, and a plugin callback is capped
-- at 25 ms of CPU (three consecutive overruns auto-disable the plugin), so the
-- join has to happen in awk. The payoff is that fzf, grep and awk can all read
-- the same file, which is what keeps every keystroke cheap.
--
-- Two shapes of source are supported:
--
--   expac -S        full listing with descriptions — the primary source
--   pacman -Sl      names, versions and installed markers only — the fallback
--                    for a machine without expac, where search is name-only
--
-- expac writes tab separated rows directly; pacman -Sl writes whitespace
-- separated "repo name version [installed]" rows. The awk program below
-- normalises both into the index format, joins the installed/explicit name
-- lists onto them, and leaves the row count in a side file.

local util = require("./util.luau")

local index = {}

index.SYNC_DIR = "/var/lib/pacman/sync"
index.LOCAL_DIR = "/var/lib/pacman/local"
index.INDEX_FILE = "index.tsv"

-- The join step. Written to disk as prog.awk on every build so a user can read
-- (and hand-modify) exactly what the plugin ran.
--
-- Inputs:
--   -f prog.awk    this program
--   flags=         a file of "<kind><TAB><name>" rows, kind "i" installed,
--                  "e" explicitly installed (pacman -Qq / -Qqe)
--   countfile=     where to leave the row count
--   shape=         "expac" (tab separated input) or "sl" (pacman -Sl output)
--
-- On stdin: the raw listing. On stdout: the index.
index.AWK_PROGRAM = [[
BEGIN {
  FS = "\t"
  OFS = "\t"

  while ((getline line < flags) > 0) {
    tab = index(line, "\t")
    if (tab == 0) continue
    kind = substr(line, 1, tab - 1)
    name = substr(line, tab + 1)
    if (name == "") continue
    installedNames[name] = 1
    if (kind == "e") explicitNames[name] = 1
  }
  close(flags)
}

{
  if (shape == "sl") {
    line = $0
    sub(/^[ \t]+/, "", line)
    if (split(line, fields, /[ \t]+/) < 3) next
    repo = fields[1]
    name = fields[2]
    version = fields[3]
    installedFlag = (line ~ /\[installed\]/) ? 1 : 0
    description = ""
  } else {
    name = $1
    repo = $2
    version = $3
    description = $4
    # A description containing a tab would silently shift the columns, so put
    # the tail back together rather than trusting $4 alone.
    for (i = 5; i <= NF; i++) description = description "\t" $i
    installedFlag = (name in installedNames) ? 1 : 0
  }

  if (name == "") next
  count++
  print name, repo, version, installedFlag, ((name in explicitNames) ? 1 : 0), description
}

END {
  # count + 0 so an empty listing leaves "0" behind rather than a blank file
  # that readCount() would have to treat as "no count at all".
  if (countfile != "") print count + 0 > countfile
  close(countfile)
}
]]

-- Which listing the build uses. Resolved per build rather than cached, so
-- installing expac takes effect on the next rebuild without a restart.
function index.shape()
  if noctalia.commandExists("expac") then
    return "expac"
  end
  return "sl"
end

function index.hasDescriptions()
  return index.shape() == "expac"
end

local function inDataDir(name)
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  return dir .. "/" .. name
end

index.path = function()
  return inDataDir(index.INDEX_FILE)
end

index.rawPath = function()
  return inDataDir("raw.tsv")
end

index.flagsPath = function()
  return inDataDir("flags.tsv")
end

index.awkPath = function()
  return inDataDir("prog.awk")
end

index.countPath = function()
  return inDataDir("index.count")
end

index.tmpPath = function()
  return inDataDir("index.tsv.tmp")
end

index.txnLogPath = function()
  return inDataDir("last-pacman.log")
end

index.txnExitPath = function()
  return inDataDir("pacman.exit")
end

-- Step 1: the raw repository listing.
function index.rawCommand()
  local raw = util.shellQuote(index.rawPath())
  if index.shape() == "expac" then
    return "LC_ALL=C expac -S '%n\\t%r\\t%v\\t%d' > " .. raw
  end
  return "LC_ALL=C pacman -Sl > " .. raw
end

-- Step 2: the installed name lists, tagged so the join knows which is which.
function index.flagsCommand()
  local flags = util.shellQuote(index.flagsPath())
  return table.concat({
    -- pacman -Qqe: explicitly installed (what a user chose to keep)
    "pacman -Qqe | sed 's/^/e\\t/' > " .. flags,
    -- pacman -Qq: every installed package, AUR and foreign included
    "pacman -Qq | sed 's/^/i\\t/' >> " .. flags,
  }, "\n")
end

-- Step 3: the join. The awk program is written with a quoted heredoc so the
-- escapes reach awk exactly as written here, then the result is renamed into
-- place so a reader never sees a half-written index.
function index.joinCommand()
  return table.concat({
    "cat > " .. util.shellQuote(index.awkPath()) .. " <<'ARCH_PKGS_AWK'",
    index.AWK_PROGRAM,
    "ARCH_PKGS_AWK",
    table.concat({
      "awk",
      "-v flags=" .. util.shellQuote(index.flagsPath()),
      "-v countfile=" .. util.shellQuote(index.countPath()),
      "-v shape=" .. index.shape(),
      "-f " .. util.shellQuote(index.awkPath()),
      util.shellQuote(index.rawPath()),
      ">",
      util.shellQuote(index.tmpPath()),
    }, " "),
    "mv " .. util.shellQuote(index.tmpPath()) .. " " .. util.shellQuote(index.path()),
  }, "\n")
end

-- Step 4: drop the intermediates. prog.awk and index.count are kept: they are
-- tiny and they make a surprising index reproducible by hand.
function index.cleanupCommand()
  return "rm -f " .. util.shellQuote(index.rawPath()) .. " " .. util.shellQuote(index.flagsPath())
end

function index.buildSteps()
  return {
    index.rawCommand(),
    index.flagsCommand(),
    index.joinCommand(),
    index.cleanupCommand(),
  }
end

function index.readCount()
  local text = noctalia.readFile(index.countPath())
  if type(text) ~= "string" then
    return nil
  end
  return tonumber(util.trim(text))
end

-- The newest mtime pacman itself wrote: a database sync, or any change to the
-- local database directory (which happens on every install and remove).
--
-- Stat'ing the local directory as a whole rather than its ~2000 per package
-- subdirectories is what keeps this check inside one cheap callback.
function index.newestStateMtime()
  local newest = 0
  local names = noctalia.listDir(index.SYNC_DIR)
  if type(names) == "table" then
    for _, name in ipairs(names) do
      if type(name) == "string" and name:match("%.db$") then
        local info = noctalia.fileInfo(index.SYNC_DIR .. "/" .. name)
        if info ~= nil and info.mtime > newest then
          newest = info.mtime
        end
      end
    end
  end
  local localInfo = noctalia.fileInfo(index.LOCAL_DIR)
  if localInfo ~= nil and localInfo.isDir and localInfo.mtime > newest then
    newest = localInfo.mtime
  end
  return newest
end

-- Does the index need rebuilding, and why. The reason is only used for the log.
function index.needsRebuild(now, maxAgeSeconds)
  local info = noctalia.fileInfo(index.path())
  if info == nil or info.isDir then
    return true, "missing"
  end
  if info.mtime < index.newestStateMtime() then
    return true, "stale"
  end
  if maxAgeSeconds ~= nil and maxAgeSeconds > 0 and (now - info.mtime) > maxAgeSeconds then
    return true, "aged"
  end
  return false, nil
end

-- What the provider needs to describe the index in the launcher.
function index.meta()
  local info = noctalia.fileInfo(index.path())
  if info == nil or info.isDir then
    return nil
  end
  return {
    mtime = info.mtime,
    size = info.size,
    count = index.readCount(),
    descriptions = index.hasDescriptions(),
  }
end

-- Split one index row. Written as an explicit scan rather than a pattern
-- match: this runs for every row a search returns, and a description can
-- contain anything except a newline (including the tabs the split protects
-- against).
function index.parseLine(line)
  if type(line) ~= "string" or line == "" then
    return nil
  end

  local fields = {}
  local start = 1
  while true do
    local tab = line:find("\t", start, true)
    if tab == nil then
      fields[#fields + 1] = line:sub(start)
      break
    end
    fields[#fields + 1] = line:sub(start, tab - 1)
    start = tab + 1
  end

  local name = fields[1]
  if name == nil or name == "" then
    return nil
  end

  -- The description column can itself contain tabs: the awk join puts the tail
  -- of a shifted expac row back together with literal tabs, so whatever comes
  -- after the sixth tab belongs to the description, not to the columns.
  local description = fields[6] or ""
  for i = 7, #fields do
    description = description .. "\t" .. fields[i]
  end

  return {
    name = name,
    repo = fields[2] or "",
    version = fields[3] or "",
    installed = fields[4] == "1",
    explicit = fields[5] == "1",
    description = description,
  }
end

-- The inverse of parseLine, used by the tests and by anything that needs to
-- write a synthetic row.
function index.formatRow(row)
  return table.concat({
    row.name or "",
    row.repo or "",
    row.version or "",
    row.installed and "1" or "0",
    row.explicit and "1" or "0",
    row.description or "",
  }, "\t")
end

-- Parse a whole captured stdout into rows.
function index.parseLines(text)
  local rows = {}
  if type(text) ~= "string" then
    return rows
  end
  for line in text:gmatch("[^\n]+") do
    local row = index.parseLine(line)
    if row ~= nil then
      rows[#rows + 1] = row
    end
  end
  return rows
end

-- Parse pacman's own "Key : value" output, from either `pacman -Qi` or
-- `pacman -Si`, into one table per block.
--
-- Blocks matter: `pacman -Si firefox` prints a separate block per repository
-- that carries the package (on a CachyOS or EndeavourOS box that is often
-- two), and a flat merge would silently report the last repository instead of
-- the one the install would actually use.
--
-- Long values (dependency lists) wrap onto indented continuation lines, which
-- are folded back into the value they belong to. A blank line ends a block, so
-- a continuation line is never attached to the wrong key.
function index.parseInfoBlocks(text)
  local blocks = {}
  local block = nil
  local key = nil
  for line in (tostring(text or "") .. "\n"):gmatch("(.-)\n") do
    if line == "" then
      block = nil
      key = nil
    else
      local name, value = line:match("^%s*(%S.-)%s*:%s*(.*)$")
      if name ~= nil then
        if block == nil then
          block = {}
          blocks[#blocks + 1] = block
        end
        key = name
        block[key] = value
      elseif key ~= nil and block ~= nil then
        block[key] = block[key] .. " " .. util.trim(line)
      end
    end
  end
  return blocks
end

-- The first block, for the common single-block case (`pacman -Qi`).
function index.parseInfo(text)
  return index.parseInfoBlocks(text)[1] or {}
end

-- One command that answers "tell me about this package" for a package that may
-- be installed, available in a repository, or neither.
--
-- `pacman -Qi` is tried first because it is the only one of the three that
-- knows about an installed AUR package, and it carries the install reason and
-- install date. `-Si` answers for a repository package that is not installed.
-- Which one answered is visible in the parsed keys, so a single spawn covers
-- both cases and the failure path is simply "not found" -> ask the AUR.
function index.infoCommand(name)
  local quoted = util.shellQuote(name)
  return "pacman -Qi " .. quoted .. " 2>/dev/null || pacman -Si " .. quoted
end

-- Whether parsed `pacman -Qi` output describes an installed package.
function index.infoIsInstalled(info)
  return info ~= nil and info["Install Reason"] ~= nil
end

-- The repository a package belongs to. `pacman -Qi` calls it "Installed From";
-- `pacman -Si` calls it "Repository"; neither appears for an AUR-only package.
function index.infoRepository(info)
  if info == nil then
    return ""
  end
  return info["Installed From"] or info["Repository"] or ""
end

-- How many installed packages require this one. "None" is pacman's way of
-- saying zero, and it shows up often enough to be worth handling.
function index.infoRequiredByCount(info)
  local value = info ~= nil and info["Required By"] or nil
  if value == nil or value == "" or value == "None" then
    return 0
  end
  local count = 0
  for _ in value:gmatch("%S+") do
    count = count + 1
  end
  return count
end

return index
