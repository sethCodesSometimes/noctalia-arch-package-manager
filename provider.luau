--!nonstrict
-- provider.luau — the /pkg launcher provider.
--
-- The provider answers six kinds of input:
--
--   (nothing)          the landing page: what is indexed, and where to go
--   <term>             repository packages (index scan) plus AUR packages (RPC)
--   installed <term>   the same, restricted to what is installed
--   aur <term>         the AUR half only
--   !<name>            one package in detail, with the actions for it
--   ?remove <name>     the confirmation step before a removal
--
-- Two invariants shape the code:
--
--   Nothing here scans the index. A scan is a native fzf (or grep) over a TSV
--   file whose output Luau only parses, because a plugin callback is capped at
--   25 ms of CPU and three consecutive overruns auto-disable the plugin. A 90k
--   row index read in Luau would blow that budget on the first keystroke.
--
--   Nothing here runs pacman for writing. The provider asks the service, which
--   owns transactions, through the shared plugin state.
--
-- Row semantics the launcher imposes:
--
--   A row with a `query` rewrites the input to that query (the prefix is added
--   for us) and skips onActivate — so it drills in and keeps the panel open.
--   A row without one calls onActivate, and the panel closes unless that handler
--   calls launcher.setQuery(). So package rows, action rows and the two
--   cancellation rows get ids; information rows get the query that produced
--   them, which makes Enter redraw the same view instead of closing.

local aur = require("./lib/aur.luau")
local config = require("./lib/config.luau")
local index = require("./lib/index.luau")
local pacman = require("./lib/pacman.luau")
local search = require("./lib/search.luau")
local util = require("./lib/util.luau")

local TITLE = "Arch Packages"

-- How many terms of results to keep. Enough for a user who backspaces a word,
-- small enough that the memory stays in the kilobytes.
local CACHE_LIMIT = 24

-- The panel sorts rows by score, so these constants are what put a status line
-- above a hint above an action above any package.
local SCORE_STATUS = 100000
local SCORE_HINT = 90000
local SCORE_ACTION = 80000
local SCORE_FIELD = 70000

local generation = 0
local current = nil
local repoCache = {}
local aurCache = {}
local cached = {}
local cacheOrder = {}
local aurPending = {}
local sources = {}
local details = {}
local indexState = {}

-- The view renderers reference each other — a search view asks for the "no
-- results" line, the confirmation view asks for the detail view's helpers — so
-- they are forward declared here and assigned below. A local declared after a
-- function that calls it would compile to a global lookup and fail at runtime.
local emptyRow, renderSearch, renderCurrent, renderLanding, renderDetail, renderConfirm

-- --- Cache ----------------------------------------------------------------

-- Repository scans are per mode: "installed f" and "f" are different questions
-- and must not share an answer.
local function scanKey(parsed)
  return parsed.mode .. "\t" .. parsed.term
end

-- AUR answers depend on the term alone, so they are shared between the default
-- mode and "aur <term>" — otherwise the same term would be fetched twice.
local function aurKey(term)
  return "aur\t" .. term
end

local function remember(key)
  if cached[key] then
    return
  end
  cached[key] = true
  cacheOrder[#cacheOrder + 1] = key
  if #cacheOrder > CACHE_LIMIT then
    local dropped = table.remove(cacheOrder, 1)
    cached[dropped] = nil
    repoCache[dropped] = nil
    aurCache[dropped] = nil
  end
end

local function forgetScans()
  repoCache = {}
  cached = {}
  cacheOrder = {}
end

local function noteSources(rows, source)
  for _, row in ipairs(rows or {}) do
    if sources[row.name] == nil then
      sources[row.name] = source
    end
  end
end

-- --- Query parsing --------------------------------------------------------

local function parseQuery(text)
  local trimmed = util.trim(text or "")
  if trimmed == "" then
    return { kind = "search", mode = "", term = "" }
  end

  local name = trimmed:match("^!(%S+)$")
  if name ~= nil then
    return { kind = "detail", mode = "", term = "", name = name }
  end

  local action, target = trimmed:match("^%?(%a+)%s+(%S+)$")
  if action ~= nil then
    return { kind = "confirm", mode = "", term = "", action = action, name = target }
  end

  -- A leading word is a mode only when it is one of the two whole words defined
  -- here. A one-letter alias would eat a search term more often than it would
  -- save a keystroke ("/pkg i" means "find something with an i in it").
  local word, rest = trimmed:match("^(%a+)%s+(.*)$")
  if word ~= nil and (word == "installed" or word == "aur") then
    return { kind = "search", mode = word, term = util.trim(rest) }
  end
  if trimmed == "installed" or trimmed == "aur" then
    return { kind = "search", mode = trimmed, term = "" }
  end

  return { kind = "search", mode = "", term = trimmed }
end

-- --- Row builders ---------------------------------------------------------

-- A line of information rather than something to pick: no id, and the query
-- that produced it, so Enter redraws the view instead of closing the launcher.
local function statusRow(text, title, subtitle, glyph)
  return {
    title = title,
    subtitle = subtitle,
    glyph = glyph or "info",
    query = text,
    score = SCORE_STATUS,
  }
end

-- Something to pick. No query, so onActivate runs and decides what happens.
local function actionRow(id, title, subtitle, glyph, score)
  return {
    id = id,
    title = title,
    subtitle = subtitle,
    glyph = glyph or "preferences-system-apply",
    score = score or SCORE_ACTION,
  }
end

-- Thousands separators live in util.formatCount so both entries agree on how a
-- count reads; this alias keeps the render functions terse.
local formatCount = util.formatCount
local plural = util.plural

local function indexStatusLine()
  local meta = indexState
  if meta == nil or meta.ready ~= true then
    return util.tr("rows.index_building")
  end
  local line = util.tr(plural("rows.index_ready", meta.count), { count = formatCount(meta.count) })
  if meta.descriptions == false then
    line = line .. " · " .. util.tr("rows.index_no_descriptions")
  end
  return line
end

-- --- Search ---------------------------------------------------------------

function renderSearch(text, parsed)
  local limit = config.resultLimit()
  local repoRows = repoCache[scanKey(parsed)]
  local aurRows = aurCache[aurKey(parsed.term)]

  -- Settle gate. The launcher keeps the highlight on the row the user had
  -- selected, matched by (provider, id). A repository-only frame followed by a
  -- merge that inserts AUR rows above it leaves the highlight on the repository
  -- row it anchored — one step below the top. So no package rows are emitted
  -- until every source this query will draw from has answered; the frame that
  -- replaces the AUR wait is a status row, which carries no id to anchor to.
  local expectsRepo = parsed.mode ~= "aur"
  local expectsAur = config.aurEnabled() and parsed.mode ~= "installed"
    and #parsed.term >= aur.MIN_TERM
  local repoReady = not expectsRepo or repoRows ~= nil
  local aurReady = not expectsAur or aurRows ~= nil or not aurPending[aurKey(parsed.term)]

  if not (repoReady and aurReady) then
    launcher.setResults(text, {
      statusRow(text, util.tr("rows.searching"), indexStatusLine(), "hourglass"),
    })
    return
  end

  local ranked
  if parsed.mode == "aur" then
    ranked = search.rank(aurRows or {}, parsed.term, limit)
  else
    ranked = search.merge(repoRows or {}, aurRows or {}, parsed.term, limit)
  end

  local rows = {}
  for _, entry in ipairs(ranked) do
    rows[#rows + 1] = search.resultRow(entry.row, entry.score, entry.source)
  end

  if #rows == 0 then
    rows[#rows + 1] = emptyRow(text, parsed)
  end

  launcher.setResults(text, rows)
end

-- What to say when a query matched nothing. Each case is different advice: the
-- user either has not finished typing, or is waiting for a scan, or the answer
-- really is "no such package".
function emptyRow(text, parsed)
  local termLength = #parsed.term
  local wantsAur = config.aurEnabled() and parsed.mode ~= "installed"

  if wantsAur and termLength > 0 and termLength < aur.MIN_TERM then
    return statusRow(
      text,
      util.tr("rows.aur_needs_more", { min = tostring(aur.MIN_TERM) }),
      util.tr("rows.aur_needs_more_sub"), "world-download"
    )
  end
  if parsed.mode ~= "aur" and repoCache[scanKey(parsed)] == nil then
    return statusRow(text, util.tr("rows.searching"), indexStatusLine(), "hourglass")
  end
  if parsed.mode == "installed" then
    return statusRow(text, util.tr("rows.nothing_installed"), nil, "check")
  end
  if parsed.mode == "aur" then
    return statusRow(text, util.tr("rows.nothing_aur"), util.tr("rows.nothing_aur_sub"), "world-download")
  end
  return statusRow(text, util.tr("rows.nothing"), indexStatusLine(), "hourglass")
end

function renderCurrent()
  if current == nil then
    return
  end
  local text = current.query
  local parsed = current.parsed

  if parsed.kind == "detail" then
    renderDetail(text, parsed, details[parsed.name])
  elseif parsed.kind == "confirm" then
    renderConfirm(text, parsed)
  elseif parsed.term == "" then
    renderLanding(text, parsed)
  else
    renderSearch(text, parsed)
  end
end

local function scanIndex(parsed, gen)
  local key = scanKey(parsed)
  if repoCache[key] ~= nil then
    return
  end
  local path = index.path()
  if path == nil then
    repoCache[key] = {}
    return
  end

  local cmd = search.command(search.resolveEngine(config.searchEngine()), {
    term = parsed.term,
    mode = parsed.mode,
    limit = config.resultLimit(),
    path = path,
    descriptions = indexState.descriptions ~= false,
  })

  noctalia.runAsync(cmd, function(result)
    -- A superseded query has already bumped the generation; its answer is
    -- dropped rather than allowed to overwrite the current rows.
    if generation ~= gen then
      return
    end
    if result.exitCode ~= 0 then
      util.log("index scan failed: " .. tostring(result.stderr))
    end
    local rows = index.parseLines(result.stdout)
    noteSources(rows, "repo")
    repoCache[key] = rows
    remember(key)
    renderCurrent()
  end)
end

local function fetchAur(parsed, gen)
  local key = aurKey(parsed.term)
  if aurCache[key] ~= nil or aurPending[key] then
    return
  end
  aurPending[key] = true

  aur.search(parsed.term, config.resultLimit() * 2, function(ok, rows, err)
    aurPending[key] = nil
    if generation ~= gen or current == nil or current.parsed.term ~= parsed.term then
      return
    end
    if not ok then
      -- Deliberately not cached: the next keystroke that produces this term
      -- again should retry rather than show a permanent empty AUR.
      util.log("aur search failed: " .. aur.errorText(err))
      return
    end
    aurCache[key] = rows
    noteSources(rows, "aur")
    remember(key)
    renderCurrent()
  end)
end

local function runSearch(parsed, gen)
  if parsed.mode ~= "aur" then
    scanIndex(parsed, gen)
  end
  if config.aurEnabled() and parsed.mode ~= "installed" and #parsed.term >= aur.MIN_TERM then
    fetchAur(parsed, gen)
  end
  -- Draw immediately with whatever is cached, so a repeated term has no blank
  -- frame and a new term shows a "Searching…" line while the scan runs.
  renderCurrent()
end

-- --- Landing --------------------------------------------------------------

function renderLanding(text, parsed)
  local rows = {}
  rows[#rows + 1] = statusRow(text, indexStatusLine(), util.tr("rows.landing_hint"), "package")

  if parsed.mode == "" then
    rows[#rows + 1] = actionRow(
      "act:drill:installed", util.tr("rows.landing_installed"),
      util.tr("rows.landing_installed_sub"), "check", SCORE_HINT
    )
    if config.aurEnabled() then
      rows[#rows + 1] = actionRow(
        "act:drill:aur", util.tr("rows.landing_aur"),
        util.tr("rows.landing_aur_sub"), "world-download", SCORE_HINT - 1
      )
    end
    rows[#rows + 1] = actionRow(
      "act:build", util.tr("rows.landing_rebuild"), util.tr("rows.landing_rebuild_sub"),
      "view-refresh", SCORE_HINT - 2
    )
    if config.offerPolkitRule() then
      rows[#rows + 1] = actionRow(
        "act:polkit_rule", util.tr("rows.landing_polkit"),
        util.tr("rows.landing_polkit_sub"), "system-lock-screen", SCORE_HINT - 3
      )
    end
  else
    local label = parsed.mode == "installed" and util.tr("rows.landing_installed") or util.tr("rows.landing_aur")
    rows[#rows + 1] = statusRow(text, label, util.tr("rows.landing_type_to_search"), "hourglass")
  end

  -- A failed transaction goes above everything else: when the user comes back to
  -- the launcher, "why did my install fail" is usually the question.
  local last = noctalia.state.get("lastTransaction")
  if type(last) == "table" and (last.status == "failed" or last.status == "timeout") then
    rows[#rows + 1] = statusRow(
      text,
      util.tr("rows.last_failed", { name = tostring(last.name) }),
      util.tr("rows.last_failed_sub"), "dialog-warning"
    )
    if type(last.log) == "string" and last.log ~= "" and noctalia.fileExists(last.log) then
      rows[#rows + 1] = actionRow(
        "act:log", util.tr("rows.open_log"), tostring(last.log), "text-x-generic", SCORE_ACTION - 1
      )
    end
  end

  launcher.setResults(text, rows)
end

-- --- Detail ---------------------------------------------------------------

-- Turn `pacman -Qi` / `pacman -Si` output into one record.
local function recordFromBlocks(name, blocks)
  local first = blocks[1]
  if first == nil then
    return nil
  end

  local repositories = {}
  for _, block in ipairs(blocks) do
    local repo = index.infoRepository(block)
    if repo ~= "" then
      repositories[#repositories + 1] = { repo = repo, version = block["Version"] or "" }
    end
  end

  return {
    name = name,
    source = "repo",
    installed = index.infoIsInstalled(first),
    version = first["Version"] or "",
    repo = index.infoRepository(first),
    repositories = repositories,
    description = first["Description"] or "",
    architecture = first["Architecture"] or "",
    licenses = first["Licenses"] or "",
    groups = first["Groups"] or "",
    installedSize = first["Installed Size"] or "",
    downloadSize = first["Download Size"] or "",
    depends = first["Depends On"] or "",
    optionalDeps = first["Optional Deps"] or "",
    provides = first["Provides"] or "",
    conflicts = first["Conflicts With"] or "",
    requiredBy = first["Required By"] or "",
    requiredByCount = index.infoRequiredByCount(first),
    packager = first["Packager"] or "",
    buildDate = first["Build Date"] or "",
    validatedBy = first["Validated By"] or "",
    installReason = first["Install Reason"] or "",
    installDate = first["Install Date"] or "",
    homepage = first["URL"] or "",
  }
end

local function recordFromAur(name, row)
  if row == nil then
    return nil
  end
  local maintainer = row.maintainer
  if maintainer == nil or maintainer == "" then
    maintainer = util.tr("rows.orphan_short")
  end
  return {
    name = name,
    source = "aur",
    -- pacman did not know this package one line ago, so it cannot be installed.
    installed = false,
    version = row.version or "",
    repo = "aur",
    description = row.description or "",
    votes = string.format("%d", row.votes or 0),
    popularity = string.format("%.3g", row.popularity or 0),
    maintainer = maintainer,
    outOfDate = row.outOfDate and true or false,
    homepage = row.url or "",
  }
end

local function detailLine(record)
  if record == nil then
    return util.tr("rows.loading")
  end
  if record.source == "aur" then
    return "aur · " .. (record.version or "")
  end
  local parts = {}
  if record.repo ~= nil and record.repo ~= "" then
    parts[#parts + 1] = record.repo
  end
  if record.version ~= nil and record.version ~= "" then
    parts[#parts + 1] = record.version
  end
  return table.concat(parts, " · ")
end

-- Dependency lists run to hundreds of names. The truncation keeps a row readable
-- and the count keeps the truncation honest about what is missing.
local function longValue(value, maxChars)
  if value == nil or value == "" or value == "None" then
    return nil
  end
  local words = util.words(value)
  local shown = search.truncate(table.concat(words, ", "), maxChars or 120)
  if #words > 6 then
    shown = shown .. util.tr("rows.more_items", { count = formatCount(#words) })
  end
  return shown
end

function renderDetail(text, parsed, record)
  local name = parsed.name
  local rows = {}

  -- Two closures so every row below carries the current view's query and this
  -- function does not have to thread "text" through twenty calls.
  local function field(label, value, glyph)
    if value == nil or value == "" or value == "None" then
      return nil
    end
    return {
      title = value,
      subtitle = label,
      glyph = glyph or "info",
      query = text,
      score = SCORE_FIELD,
    }
  end
  local function list(label, value, glyph)
    return field(label, longValue(value), glyph)
  end

  rows[#rows + 1] = {
    title = name,
    subtitle = detailLine(record),
    glyph = record ~= nil and record.source == "aur" and "world-download" or "package",
    query = text,
    score = SCORE_STATUS + 10,
  }

  if record == nil then
    rows[#rows + 1] = statusRow(text, util.tr("rows.loading"), util.tr("rows.loading_sub"), "hourglass")
    launcher.setResults(text, rows)
    return
  end

  if record.source == "unknown" then
    rows[#rows + 1] = statusRow(
      text, util.tr("rows.not_found", { name = name }),
      util.tr("rows.not_found_sub"), "dialog-error"
    )
    rows[#rows + 1] = actionRow(
      "act:copy:" .. name, util.tr("rows.copy_name"), name, "edit-copy", SCORE_ACTION - 3
    )
    launcher.setResults(text, rows)
    return
  end

  if record.description ~= nil and record.description ~= "" then
    rows[#rows + 1] = {
      title = record.description,
      subtitle = util.tr("rows.description"),
      glyph = "info",
      query = text,
      score = SCORE_STATUS,
    }
  end

  if record.source == "repo" and type(record.repositories) == "table" then
    -- pacman -Si prints one block per repository carrying the package; the first
    -- is the one an install would use, and the rest are worth one row each.
    for i, entry in ipairs(record.repositories) do
      if i <= 3 then
        rows[#rows + 1] = field(
          util.tr("rows.available_in", { repo = entry.repo }), entry.version, "package"
        )
      end
    end
  end

  rows[#rows + 1] = field(util.tr("rows.architecture"), record.architecture)
  rows[#rows + 1] = field(util.tr("rows.licenses"), record.licenses)
  rows[#rows + 1] = field(util.tr("rows.groups"), record.groups)
  rows[#rows + 1] = field(util.tr("rows.installed_size"), record.installedSize)
  rows[#rows + 1] = field(util.tr("rows.download_size"), record.downloadSize)
  rows[#rows + 1] = list(util.tr("rows.depends_on"), record.depends, "link")
  rows[#rows + 1] = list(util.tr("rows.optional_deps"), record.optionalDeps, "link")
  rows[#rows + 1] = list(util.tr("rows.provides"), record.provides, "link")
  rows[#rows + 1] = list(util.tr("rows.conflicts"), record.conflicts, "link")

  if (record.requiredByCount or 0) > 0 then
    local requiredBy = record.requiredByCount
    rows[#rows + 1] = field(
      util.tr(plural("rows.required_by", requiredBy), { count = formatCount(requiredBy) }),
      longValue(record.requiredBy), "link"
    )
  end

  if record.source == "aur" then
    rows[#rows + 1] = field(util.tr("rows.votes_label"), record.votes, "starred")
    rows[#rows + 1] = field(util.tr("rows.popularity_label"), record.popularity, "starred")
    rows[#rows + 1] = field(util.tr("rows.maintainer"), record.maintainer, "preferences-system-users")
    if record.outOfDate then
      rows[#rows + 1] = field(
        util.tr("rows.out_of_date"), util.tr("rows.out_of_date_sub"), "dialog-warning"
      )
    end
  else
    rows[#rows + 1] = field(util.tr("rows.packager"), record.packager)
    rows[#rows + 1] = field(util.tr("rows.build_date"), record.buildDate)
    rows[#rows + 1] = field(util.tr("rows.validated_by"), record.validatedBy, "security-check")
  end

  if record.installReason ~= nil and record.installReason ~= "" then
    rows[#rows + 1] = field(util.tr("rows.install_reason"), record.installReason, "package")
    rows[#rows + 1] = field(util.tr("rows.install_date"), record.installDate)
  end

  rows[#rows + 1] = field(util.tr("rows.homepage"), search.truncate(record.homepage, 70), "emblem-web")

  local requiredByCount = record.requiredByCount or 0
  local helper = pacman.helper(config.aurHelper())
  if record.source == "aur" and helper == nil then
    rows[#rows + 1] = statusRow(
      text, util.tr("rows.no_aur_helper"), util.tr("rows.no_aur_helper_sub"), "dialog-warning"
    )
  elseif record.installed then
    rows[#rows + 1] = actionRow(
      "act:reinstall:" .. name, util.tr("rows.reinstall", { name = name }),
      util.tr("rows.reinstall_sub"), "package-refresh", SCORE_ACTION
    )
    rows[#rows + 1] = actionRow(
      "act:remove:" .. name, util.tr("rows.remove", { name = name }),
      util.tr(plural("rows.remove_sub", requiredByCount), { count = formatCount(requiredByCount) }),
      "trash", SCORE_ACTION - 1
    )
  else
    local sourceLabel = record.source == "aur" and "AUR" or util.tr("rows.repositories")
    rows[#rows + 1] = actionRow(
      "act:install:" .. name, util.tr("rows.install", { name = name }),
      util.tr("rows.install_sub", { source = sourceLabel }), "emblem-download", SCORE_ACTION
    )
  end

  local pageUrl = record.source == "aur" and pacman.aurPageUrl(name) or pacman.repoPageUrl(record.repo, name)
  if pageUrl ~= nil then
    rows[#rows + 1] = actionRow(
      "act:page:" .. name, util.tr("rows.open_page"), pageUrl, "emblem-web", SCORE_ACTION - 2
    )
  end
  rows[#rows + 1] = actionRow(
    "act:copy:" .. name, util.tr("rows.copy_name"), name, "edit-copy", SCORE_ACTION - 3
  )

  local out = {}
  for _, row in ipairs(rows) do
    if row ~= nil then
      out[#out + 1] = row
    end
  end
  launcher.setResults(text, out)
end

-- --- Removal confirmation -------------------------------------------------

function renderConfirm(text, parsed)
  local name = parsed.name
  local record = details[name]
  local rows = {}

  rows[#rows + 1] = {
    title = util.tr("rows.confirm_remove_title", { name = name }),
    subtitle = detailLine(record),
    glyph = "dialog-warning",
    query = text,
    score = SCORE_STATUS + 10,
  }

  local function field(label, value, glyph)
    if value == nil or value == "" or value == "None" then
      return nil
    end
    return {
      title = value,
      subtitle = label,
      glyph = glyph or "info",
      query = text,
      score = SCORE_FIELD,
    }
  end

  if record ~= nil then
    rows[#rows + 1] = field(util.tr("rows.install_reason"), record.installReason, "package")
    rows[#rows + 1] = field(util.tr("rows.installed_size"), record.installedSize)
    if (record.requiredByCount or 0) > 0 then
      local requiredBy = record.requiredByCount
      rows[#rows + 1] = field(
        util.tr(plural("rows.required_by", requiredBy), { count = formatCount(requiredBy) }),
        longValue(record.requiredBy), "link"
      )
    end
  end

  rows[#rows + 1] = actionRow(
    "act:remove:" .. name, util.tr("rows.confirm_remove_action"),
    util.tr("rows.confirm_remove_sub"), "trash", SCORE_ACTION
  )
  rows[#rows + 1] = actionRow(
    "act:cancel:" .. name, util.tr("rows.confirm_cancel"),
    util.tr("rows.confirm_cancel_sub"), "window-close", SCORE_ACTION - 1
  )

  local out = {}
  for _, row in ipairs(rows) do
    if row ~= nil then
      out[#out + 1] = row
    end
  end
  launcher.setResults(text, out)
end

-- --- Detail loading -------------------------------------------------------

local function loadDetail(parsed, gen)
  local name = parsed.name
  if details[name] ~= nil then
    return
  end

  noctalia.runAsync(index.infoCommand(name), function(result)
    if generation ~= gen then
      return
    end

    local record = nil
    if result.exitCode == 0 then
      record = recordFromBlocks(name, index.parseInfoBlocks(result.stdout))
    end

    if record ~= nil then
      details[name] = record
      sources[name] = "repo"
      renderCurrent()
      return
    end

    if not config.aurEnabled() then
      -- Cached as "unknown" so the view stops showing "Loading…" and the scan is
      -- not repeated for a package pacman will never know either.
      details[name] = { name = name, source = "unknown", installed = false }
      renderCurrent()
      return
    end

    -- Neither pacman query knew it, so the only place left it can exist is the
    -- AUR — and the only way to find out is to ask.
    aur.info(name, function(ok, row)
      if generation ~= gen then
        return
      end
      local found = ok and recordFromAur(name, row) or nil
      if found ~= nil then
        sources[name] = "aur"
        details[name] = found
      else
        details[name] = { name = name, source = "unknown", installed = false }
      end
      renderCurrent()
    end)
  end)
end

-- --- Actions --------------------------------------------------------------

local function requestTransaction(action, name)
  if action == "remove" and config.confirmRemove() then
    launcher.setQuery("?remove " .. name)
    return
  end

  local source = sources[name] or "repo"
  if action ~= "remove" and source == "aur" and pacman.helper(config.aurHelper()) == nil then
    util.warn(TITLE, util.tr("rows.no_aur_helper"))
    return
  end

  -- The service owns transactions: one at a time, one notification, one log.
  noctalia.state.set("command", { action = action, name = name, source = source })
end

local function openUrl(url)
  if url == nil or url == "" then
    return
  end
  if not noctalia.runAsync({ "xdg-open", url }) then
    util.warn(TITLE, util.tr("rows.open_failed"))
  end
end

-- --- Entry ----------------------------------------------------------------

function onQuery(text)
  generation = generation + 1
  local gen = generation
  local parsed = parseQuery(text)
  current = { query = text, parsed = parsed, gen = gen }

  if parsed.kind == "detail" then
    -- Draw with whatever is cached first, so a warm detail view appears at once.
    renderCurrent()
    loadDetail(parsed, gen)
    return
  end

  if parsed.kind == "confirm" then
    renderCurrent()
    return
  end

  if parsed.term == "" then
    renderCurrent()
    return
  end

  runSearch(parsed, gen)
end

function onActivate(id)
  if type(id) ~= "string" or id == "" then
    return
  end

  local drill = id:match("^act:drill:(%a+)$")
  if drill ~= nil then
    if drill ~= "aur" or config.aurEnabled() then
      launcher.setQuery(drill .. " ")
    end
    return
  end

  if id == "act:build" then
    noctalia.state.set("command", { action = "build" })
    return
  end

  if id == "act:polkit_rule" then
    noctalia.state.set("command", { action = "polkit_rule" })
    return
  end

  if id == "act:log" then
    local last = noctalia.state.get("lastTransaction")
    if type(last) == "table" and type(last.log) == "string" then
      openUrl(last.log)
    end
    return
  end

  local action, name = id:match("^act:(%a+):(.+)$")
  if action == nil then
    return
  end

  if action == "install" or action == "reinstall" or action == "remove" then
    requestTransaction(action, name)
    return
  end

  if action == "cancel" then
    launcher.setQuery("!" .. name)
    return
  end

  if action == "copy" then
    noctalia.copyToClipboard(name, "text/plain")
    util.info(TITLE, util.tr("rows.copied", { name = name }))
    return
  end

  if action == "page" then
    local record = details[name]
    if record == nil then
      -- No record means no repository to build a repo URL from; the AUR page is
      -- the only guess available, and a page row is only ever rendered when a
      -- record exists.
      openUrl(pacman.aurPageUrl(name))
    elseif record.source == "aur" then
      openUrl(pacman.aurPageUrl(name))
    else
      openUrl(pacman.repoPageUrl(record.repo, name))
    end
  end
end

-- A rebuilt index invalidates every cached scan: those rows were ranked against
-- the old file, and the installed flags may all have changed. If the launcher
-- is sitting on a search view, that view is re-run against the fresh file
-- rather than being left to show "Searching…" until the user types again.
noctalia.state.watch("index", function(value)
  indexState = type(value) == "table" and value or {}
  forgetScans()
  if current ~= nil and current.parsed.kind == "search" and current.parsed.term ~= "" then
    generation = generation + 1
    runSearch(current.parsed, generation)
  else
    renderCurrent()
  end
end)

local published = noctalia.state.get("index")
indexState = type(published) == "table" and published or {}
