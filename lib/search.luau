--!nonstrict
-- search.luau — turning a query into launcher rows.
--
-- Two rules shape this module:
--
--   1. Nothing here scans the index. The scan is a native fzf (or grep) over a
--      TSV file; Luau only parses the few dozen rows that come back, which is
--      what keeps a query inside the plugin's 25 ms callback budget.
--   2. Ranking is done here, not by the scan. The scan decides *recall* (which
--      rows are candidates at all); noctalia.fuzzyScore decides the order, with
--      a description match worth half a name match — the same weighting
--      elephant's pacman provider uses.
--
-- Engines:
--
--   fzf   `--filter` is the same fuzzy matcher elephant scores with, and ranks
--         a 90k row index in ~50 ms.
--   grep  the fallback when fzf is not installed. It is a substring matcher, so
--         it has worse recall: "ffox" will not find firefox.

local util = require("./util.luau")

local search = {}

-- Candidates considered per query. Larger than the visible limit so the Luau
-- re-rank has something to reorder, small enough that parsing stays trivial.
local CANDIDATE_FACTOR = 5
local CANDIDATE_CEILING = 200

-- A fzy score at or below zero is a match the user did not mean; dropping it
-- keeps junk out of the tail of short result lists.
local MIN_SCORE = 0

-- fzf needs a real tab as its delimiter: its default tokenizer splits on
-- spaces too, which would shift every field number in a TSV whose descriptions
-- contain spaces.
local TAB = "\t"

function search.engineAvailable(name)
  return noctalia.commandExists(name)
end

-- "auto" resolves to fzf when present, grep otherwise.
function search.resolveEngine(setting)
  if setting == "fzf" then
    return "fzf"
  end
  if setting == "grep" then
    return "grep"
  end
  if search.engineAvailable("fzf") then
    return "fzf"
  end
  return "grep"
end

-- awk filter that keeps only installed rows (column 4).
local function installedFilter()
  return "awk -F'\\t' '$4==1'"
end

-- One fzf pass over a single column of the index.
local function fzfPass(nth, term, path)
  -- --nth restricts matching to one column. fzf's own ranking is used for
  -- candidate selection only; the order the user sees comes from
  -- noctalia.fuzzyScore in rank()/merge() below.
  return table.concat({
    "LC_ALL=C fzf",
    "--delimiter=" .. util.shellQuote(TAB),
    "--nth=" .. nth,
    "--no-color",
    "--filter=" .. util.shellQuote(term),
    "< " .. path,
  }, " ")
end

-- The scan command for one query.
--
-- opts.term         the raw term, already trimmed by the caller
-- opts.mode         "installed" restricts to installed packages
-- opts.limit        visible row budget, used to size the candidate cap
-- opts.path         the index file
-- opts.descriptions false when the index was built without expac, which skips
--                   the description pass (there would be nothing to match)
--
-- fzf runs twice when descriptions exist: once over the name column, once over
-- the description column. A single pass over both lets a short term's
-- description hits crowd the real name matches out of the candidate window —
-- "ffox" ranks xorg-mkfontscale above firefox once descriptions are
-- searchable, but firefox is first when they are not. Two passes cost ~40 ms
-- and fix that; a row both passes return is collapsed by merge().
--
-- The installed filter runs *after* the scan rather than before it: rewriting
-- a 7 MB filtered copy to a temporary file per keystroke is far more I/O than
-- filtering the candidates, and the candidate cap is generous enough that
-- filtering the tail still leaves a full screen of installed packages.
function search.command(engine, opts)
  local term = opts.term or ""
  local path = util.shellQuote(opts.path)
  local limit = opts.limit or 30
  local perPass = math.min(CANDIDATE_CEILING, limit * CANDIDATE_FACTOR)

  if engine == "grep" then
    local parts = {
      -- The whole line is searched, so a description hit is a candidate too;
      -- rank() decides what it is worth.
      "LC_ALL=C grep -iF -m " .. perPass .. " -- " .. util.shellQuote(term) .. " " .. path,
    }
    if opts.mode == "installed" then
      parts[#parts + 1] = installedFilter()
    end
    parts[#parts + 1] = "head -n " .. perPass
    return table.concat(parts, " | ")
  end

  local passes = { fzfPass(1, term, path) }
  if opts.descriptions then
    passes[#passes + 1] = fzfPass(6, term, path)
  end

  local scan
  local total = perPass
  if #passes == 1 then
    scan = passes[1] .. " | head -n " .. perPass
  else
    local wrapped = {}
    for _, pass in ipairs(passes) do
      wrapped[#wrapped + 1] = pass .. " | head -n " .. perPass
    end
    -- The braces keep both passes inside one group, so the installed filter
    -- below still sees all of them and the group's exit status stays 0.
    scan = "{ " .. table.concat(wrapped, " ; ") .. " ; }"
    total = perPass * #passes
  end

  local parts = { scan }
  if opts.mode == "installed" then
    parts[#parts + 1] = installedFilter()
  end
  parts[#parts + 1] = "head -n " .. total
  return table.concat(parts, " | ")
end

-- Score one row against the term, or nil when it does not match at all.
function search.scoreRow(row, term)
  if row == nil or term == "" then
    return nil
  end
  local nameScore = noctalia.fuzzyScore(term, row.name)
  local descScore = nil
  if row.description ~= nil and row.description ~= "" then
    descScore = noctalia.fuzzyScore(term, row.description)
  end
  if nameScore == nil then
    if descScore == nil then
      return nil
    end
    -- Name did not match, so the description match is all there is.
    return descScore * 0.5
  end
  if descScore == nil then
    return nameScore
  end
  return math.max(nameScore, descScore * 0.5)
end

-- Rank, drop non-matches, and trim to the limit.
function search.rank(rows, term, limit)
  local scored = {}
  for _, row in ipairs(rows or {}) do
    local score = search.scoreRow(row, term)
    if score ~= nil and score > MIN_SCORE then
      scored[#scored + 1] = { row = row, score = score }
    end
  end
  -- Ties broken by name so the same query always produces the same order.
  table.sort(scored, function(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    end
    return a.row.name < b.row.name
  end)
  local out = {}
  local cap = limit or #scored
  for i = 1, math.min(cap, #scored) do
    out[i] = scored[i]
  end
  return out
end

-- Merge scanned repository rows with AUR rows, keeping the repository copy of
-- any name that exists in both, then rank the combined set.
function search.merge(repoRows, aurRows, term, limit)
  local seen = {}
  local combined = {}
  for _, row in ipairs(repoRows or {}) do
    if not seen[row.name] then
      seen[row.name] = true
      combined[#combined + 1] = { row = row, source = "repo" }
    end
  end
  for _, row in ipairs(aurRows or {}) do
    if not seen[row.name] then
      seen[row.name] = true
      combined[#combined + 1] = { row = row, source = "aur" }
    end
  end

  local scored = {}
  for _, entry in ipairs(combined) do
    local score = search.scoreRow(entry.row, term)
    if score ~= nil and score > MIN_SCORE then
      -- AUR packages can only be installed through a helper, so they sit just
      -- behind an equally good repository match rather than above it.
      if entry.source == "aur" then
        score = score * 0.9
      end
      scored[#scored + 1] = { row = entry.row, score = score, source = entry.source }
    end
  end
  table.sort(scored, function(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    end
    return a.row.name < b.row.name
  end)

  local out = {}
  local cap = limit or #scored
  for i = 1, math.min(cap, #scored) do
    out[i] = scored[i]
  end
  return out
end

-- Cut to at most `max` characters, ending in an ellipsis.
--
-- Character based rather than byte based: a Japanese description cut mid
-- codepoint renders as a replacement glyph, and byte counting would show a
-- third of the characters a Latin one gets for the same budget. The scan walks
-- UTF-8 lead bytes, so an invalid byte still terminates rather than looping.
function search.truncate(text, max)
  if type(text) ~= "string" then
    return ""
  end
  if #text <= max then
    return text
  end
  local out, at, chars = {}, 1, 0
  while at <= #text and chars < max - 1 do
    local lead = text:byte(at)
    local len = 1
    if lead >= 0xF0 then
      len = 4
    elseif lead >= 0xE0 then
      len = 3
    elseif lead >= 0xC0 then
      len = 2
    end
    out[#out + 1] = text:sub(at, at + len - 1)
    at = at + len
    chars = chars + 1
  end
  return table.concat(out) .. "…"
end

local function popularity(value)
  local number = tonumber(value)
  if number == nil then
    return ""
  end
  local formatted = string.format("%.3g", number)
  return formatted
end

-- The subtitle is the only place a row can carry metadata: the Noctalia
-- launcher has no preview pane, so the second line has to do the work.
function search.subtitle(row, source)
  local parts = {}
  if source == "aur" then
    parts[#parts + 1] = "aur"
    parts[#parts + 1] = row.version
    -- Popularity rides directly behind the version: it is the AUR's own quality
    -- signal and the most useful thing to see before the description.
    local pop = popularity(row.popularity)
    if pop ~= "" then
      parts[#parts + 1] = util.tr("rows.popularity", { value = pop })
    end
    if row.description ~= nil and row.description ~= "" then
      parts[#parts + 1] = search.truncate(row.description, 80)
    end
    if row.outOfDate then
      parts[#parts + 1] = util.tr("rows.out_of_date")
    end
    if row.maintainer == nil or row.maintainer == "" then
      parts[#parts + 1] = util.tr("rows.orphan")
    end
    local votes = tonumber(row.votes)
    if votes ~= nil and votes > 0 then
      parts[#parts + 1] = util.tr("rows.votes", { count = string.format("%d", votes) })
    end
  else
    parts[#parts + 1] = row.repo
    parts[#parts + 1] = row.version
    if row.description ~= nil and row.description ~= "" then
      parts[#parts + 1] = search.truncate(row.description, 80)
    end
    if row.installed then
      parts[#parts + 1] = util.tr("rows.installed")
    end
  end
  return table.concat(parts, " · ")
end

function search.glyph(row, source)
  if source == "aur" then
    return "world-download"
  end
  if row.installed then
    return "check"
  end
  return "package"
end

function search.category(row, source)
  if source == "aur" then
    return "AUR"
  end
  if row.installed then
    return "Installed"
  end
  return "Repositories"
end

-- Which half a row came from. AUR rows are marked in the index shape itself
-- (repo == "aur"), so a caller that scanned only one half can leave source unset.
function search.rowSource(row, source)
  if source ~= nil then
    return source
  end
  if row ~= nil and row.repo == "aur" then
    return "aur"
  end
  return "repo"
end

-- One launcher result row.
--
-- query = "!name" is what keeps the launcher open: a row with a query has its
-- input replaced (prefix included) and onActivate is skipped, so Enter drills
-- into this provider's detail view instead of closing the panel.
function search.resultRow(row, score, source)
  local kind = search.rowSource(row, source)
  return {
    id = "pkg:" .. row.name,
    title = row.name,
    subtitle = search.subtitle(row, kind),
    glyph = search.glyph(row, kind),
    category = search.category(row, kind),
    query = "!" .. row.name,
    score = score,
  }
end

return search
