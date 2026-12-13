-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- search_test.lua — scan commands, scoring, merging, and row composition.

local h = require("harness")

local search = h.module("search")
local util = h.module("util")

local suite = "search"

-- --- Engine selection -----------------------------------------------------

h.check("an explicit fzf setting wins even without fzf", search.resolveEngine("fzf"), "fzf")
h.check("an explicit grep setting wins even with fzf", search.resolveEngine("grep"), "grep")

do
  h.command("fzf", false)
  h.check("auto falls back to grep without fzf", search.resolveEngine("auto"), "grep")
  h.command("fzf", true)
  h.check("auto prefers fzf when present", search.resolveEngine("auto"), "fzf")
end

-- --- Scan commands --------------------------------------------------------

local OPTS = { term = "fire", mode = "", limit = 30, path = "/data/index.tsv", descriptions = true }
local OPTS_NO_DESC = { term = "fire", mode = "", limit = 30, path = "/data/index.tsv", descriptions = false }

do
  local cmd = search.command("fzf", OPTS)
  h.ok("two-pass fzf matches name and description columns",
    cmd:find("--nth=1") ~= nil and cmd:find("--nth=6") ~= nil, cmd)
  h.ok("the two passes are one grouped pipeline", cmd:find("{ ") ~= nil, cmd)
  h.ok("a why-not is preserved inside the group", cmd:find(" ; ") ~= nil, cmd)
  h.ok("the scan ends with a visible-row head", cmd:find("| head -n 300", 1, true) ~= nil, cmd)
end

do
  local cmd = search.command("fzf", OPTS_NO_DESC)
  h.ok("without descriptions there is one pass", cmd:find("--nth=1") ~= nil, cmd)
  h.ok("...and no description pass", cmd:find("--nth=6") == nil, cmd)
  h.ok("one pass has no group wrappers", cmd:find("{ ") == nil, cmd)
end

do
  local cmd = search.command("fzf", { term = "fire", mode = "installed", limit = 30, path = "/data/index.tsv", descriptions = true })
  h.ok("installed mode filters on the installed column",
    cmd:find("awk %-F'\\t' '%$4==1'") ~= nil, cmd)
end

do
  local cmd = search.command("grep", OPTS)
  h.ok("grep mode uses the substring matcher", cmd:find("grep %-iF %-m") ~= nil, cmd)
  h.check("grep caps candidates", cmd:find("%-m 150") ~= nil, true)
  local installed_cmd = search.command("grep", { term = "fire", mode = "installed", limit = 30, path = "/data/index.tsv", descriptions = true })
  h.ok("grep mode also filters installed", installed_cmd:find("%$4==1") ~= nil, installed_cmd)
end

-- A hostile term has to survive fzf's --filter= quoting exactly once.
do
  local nasty = "a'b\"c$(echo x); d `echo y`"
  local cmd = search.command("fzf", { term = nasty, mode = "", limit = 30, path = "/data/index.tsv", descriptions = false })
  local quoted = util.shellQuote(nasty)
  local occurrences, at = 0, 1
  while true do
    local found = cmd:find(quoted, at, true)
    if found == nil then break end
    occurrences = occurrences + 1
    at = found + #quoted
  end
  h.check("the hostile term appears only inside one quoting", occurrences, 1)
end

-- Actually round-trip the quoting through a real sh: the whole point is that a
-- matched word comes back identical, whatever it contains. The probe is itself
-- quoted, so a bug in shellQuote cannot break out of this wrapper (and the
-- payload below is harmless if it ever did run).
do
  local nasty = "a'b\"c$(echo x); d `echo y`"
  local quoted = util.shellQuote(nasty)
  local script = ("set -- %s; [ \"$1\" = %s ]"):format(quoted, quoted)
  local ok = os.execute("sh -c " .. util.shellQuote(script))
  h.ok("shellQuote survives a real sh round trip", ok, script)
end

-- A term that starts with a dash must not be read as an option.
do
  local cmd = search.command("grep", { term = "-rf", mode = "", limit = 30, path = "/data/index.tsv", descriptions = true })
  h.ok("grep guards its term with --", cmd:find("grep %-iF %-m 150 %-%- %-rf") ~= nil, cmd)
end

-- --- Scoring --------------------------------------------------------------

do
  local row = { name = "firefox", description = "Fast, Private & Safe Web Browser" }
  local nameScore = search.scoreRow(row, "fire")
  local tailScore = search.scoreRow({ name = "webkit2gtk", description = "firefox web engine" }, "fire")
  h.ok("a term matching the name scores", nameScore ~= nil and nameScore > 0)
  h.ok("a description-only match scores too", tailScore ~= nil and tailScore > 0)
  h.ok("a description match is worth at most half", tailScore < nameScore)
  h.check("a non-match is not a row", search.scoreRow(row, "zzz"), nil)
  h.check("an empty term matches nothing", search.scoreRow(row, ""), nil)
end

do
  local rows = {
    { name = "firefox", description = "A browser" },
    { name = "firefox-esr", description = "A browser" },
    { name = "webkit2gtk", description = "No" },
  }
  local ranked = search.rank(rows, "firefox", 5)
  h.check("non-matching rows are dropped", #ranked, 2)
  h.check("the exact name ranks first", ranked[1].row.name, "firefox")
  h.check("limit is respected", #search.rank(rows, "firefox", 1), 1)
end

do
  local same = { name = "alpha", description = "x" }
  local repoRows = { same, { name = "beta", description = "y" } }
  local aurRows = { { name = "alpha", description = "x" }, { name = "gamma", description = "z" } }
  local merged = search.merge(repoRows, aurRows, "a", 10)
  h.check("a duplicate name keeps the repository copy", #merged, 3)
  h.check("the repository copy wins the source", merged[1].source, "repo")
  local sources = {}
  for _, entry in ipairs(merged) do
    sources[entry.row.name] = entry.source
  end
  h.check("beta stayed repository", sources.beta, "repo")
  h.check("gamma came from the AUR", sources.gamma, "aur")
end

-- --- Row composition ------------------------------------------------------

h.check("truncate keeps a short string whole", search.truncate("abc", 80), "abc")
h.check("truncate ends a long string in an ellipsis", search.truncate("abcdefgh", 5), "abcd…")
h.check("truncate counts characters, not bytes", search.truncate("日本語のテキスト", 5), "日本語の…")
do
  -- The cut must stay valid UTF-8: no byte of a split codepoint may survive.
  local cut = search.truncate("あいうえお", 2)
  h.check("a multibyte cut never splits a codepoint", #cut, 6) -- あ (3 bytes) + …
end

do
  local repo = { name = "firefox", repo = "core", version = "128.0.2-1", description = "Fast browser", installed = true }
  local sub = search.subtitle(repo, "repo")
  h.ok("repo subtitle carries repo, version, description", sub:match("^core · 128%.0%.2%-1 · Fast browser") ~= nil, sub)
  h.ok("an installed marker is appended", sub:match("· " .. util.tr("rows.installed")) ~= nil, sub)

  local aur = { name = "pkgx", repo = "aur", version = "1.2-1", description = "Cool", maintainer = "", votes = 42, popularity = 0.1234, outOfDate = true, installed = false }
  local asub = search.subtitle(aur, "aur")
  h.ok("aur subtitle starts with the aur marker", asub:find("^aur · 1%.2%-1", 1) ~= nil, asub)
  h.check("popularity sits just after the version",
    asub:match("^aur · 1%.2%-1 · (.-) · "), util.tr("rows.popularity", { value = "0.123" }))
  h.ok("an orphan is marked", asub:find(util.tr("rows.orphan"), 1, true) ~= nil, asub)
  h.ok("votes render", asub:find(util.tr("rows.votes", { count = "42" }), 1, true) ~= nil, asub)

  local nopop = search.subtitle(
    { name = "plain", repo = "aur", version = "1-1", description = "d", maintainer = "m", votes = 0 }, "aur"
  )
  h.ok("popularity is omitted when it is unavailable",
    nopop:find(util.tr("rows.popularity", { value = "0" }), 1, true) == nil, nopop)
end

do
  h.check("explicit source wins", search.rowSource({ repo = "aur" }, "repo"), "repo")
  h.check("repo == aur is inferred as aur", search.rowSource({ repo = "aur" }), "aur")
  h.check("repo rows are repo", search.rowSource({ repo = "extra" }), "repo")
end

do
  local row = { name = "firefox", repo = "core", version = "1", description = "d" }
  local result = search.resultRow(row, 5, "repo")
  h.check("result row has a stable id", result.id, "pkg:firefox")
  h.check("result rows drill in", result.query, "!firefox")
  h.check("the score survives", result.score, 5)
  h.check("package rows get a glyph", result.glyph, "package")
  h.check("installed rows get the check glyph", search.resultRow({ name = "x", repo = "core", installed = true }, 1, "repo").glyph, "check")
end

h.check("no translation keys went missing", #h.missingKeys, 0)

h.finish(suite)