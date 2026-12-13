-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- index_test.lua — the local index: build commands, parsing, staleness, and a
-- real-awk run of the join program that ships with the plugin.

local h = require("harness")

local index = h.module("index")
local util = h.module("util")

local suite = "index"

-- --- Shapes and build commands -------------------------------------------

h.ok("default environment has expac, so shape is expac", index.shape() == "expac")

h.command("expac", false)
h.check("without expac the shape falls back to pacman -Sl", index.shape(), "sl")
h.check("descriptions available iff expac", index.hasDescriptions() == false, true)
h.command("expac", true)
h.check("descriptions back once expac is present", index.hasDescriptions() == true, true)

local raw = index.rawCommand()
h.ok("raw command uses the expac listing first", raw:find("expac -S", 1, true) ~= nil, raw)
h.ok("raw listing goes through the raw file", raw:find("> /data/raw.tsv") ~= nil, raw)
h.ok("raw command keeps the tab escapes literal", raw:find("'%n\\t%r\\t%v\\t%d'", 1, true) ~= nil, raw)

h.command("expac", false)
h.ok("raw fallback is pacman -Sl", raw:find("pacman -Sl", 1, true) ~= nil or index.rawCommand():find("pacman -Sl", 1, true) ~= nil)
h.command("expac", true)

local flags = index.flagsCommand()
h.ok("flags step reads explicitly-installed names", flags:find("pacman -Qqe", 1, true) ~= nil, flags)
h.ok("flags step reads every installed name", flags:find("pacman -Qq", 1, true) ~= nil, flags)
h.ok("flags are tagged e and i", flags:find("s/^/e\\t/") ~= nil and flags:find("s/^/i\\t/") ~= nil, flags)

local join = index.joinCommand()
h.ok("join writes the awk program through a heredoc", join:find("<<'ARCH_PKGS_AWK'", 1, true) ~= nil, join)
h.ok("join names the shape the listing was written with", join:find("-v shape=expac", 1, true) ~= nil, join)
h.ok("join passes the flags and count files", join:find("-v flags") ~= nil and join:find("-v countfile") ~= nil, join)
h.ok("join renames via mv so the index appears whole", join:find("mv /data/index.tsv.tmp /data/index.tsv", 1, true) ~= nil, join)

local cleanup = index.cleanupCommand()
h.ok("cleanup drops the raw and flags intermediates in one rm",
  cleanup:find("rm -f /data/raw.tsv /data/flags.tsv", 1, true) ~= nil, cleanup)
h.ok("cleanup keeps prog.awk and the count", cleanup:find("prog.awk", 1, true) == nil, cleanup)
h.check("build is exactly four steps", #index.buildSteps(), 4)

-- --- Row parsing ----------------------------------------------------------

local row = index.parseLine(index.formatRow({
  name = "firefox", repo = "core", version = "128.0.2-1",
  installed = true, explicit = false, description = "Fast web browser",
}))
h.check("round trip keeps the name", row.name, "firefox")
h.check("round trip keeps version", row.version, "128.0.2-1")
h.check("round trip keeps the installed flag", row.installed == true, true)
h.check("round trip keeps the explicit flag", row.explicit == false, true)
h.check("round trip keeps the description", row.description, "Fast web browser")

do
  -- A description containing a tab is the one thing the parser must not lose.
  local row = index.parseLine("weird\textra\t1-1\t0\t0\ta\tb\tc")
  h.check("a tab inside a description survives", row.description, "a\tb\tc")
  h.check("...without shifting the columns", row.repo, "extra")
end

h.check("empty lines are not rows", index.parseLine(""), nil)
h.check("a missing name is rejected", index.parseLine("\tcore\t1-1\t0\t0\tdesc"), nil)
h.check("non-string input is not a row", index.parseLine(42), nil)

do
  local rows = index.parseLines("firefox\tcore\t128-1\t0\t0\tA browser\n\nvim\textra\t9-1\t1\t1\tEditor\n")
  h.check("parseLines keeps two good rows", #rows, 2)
  h.check("first row parsed", rows[1].name, "firefox")
  h.check("second row parsed", rows[2].name, "vim")
end

do
  -- A bare word is still a row (name only): the awk join guarantees the full
  -- shape, but a hand-built or truncated file must not crash the parser.
  local nameOnly = index.parseLine("broken")
  h.check("a bare word becomes a name-only row", nameOnly and nameOnly.name, "broken")
  h.check("...with empty columns", nameOnly.repo == "" and nameOnly.description == "", true)
end

-- --- pacman info output ---------------------------------------------------

-- A full `pacman -Si` sample: two repository blocks (CachyOS carries firefox
-- in core and in its own repo), with wrapped continuation lines and one value
-- containing colons.
local SAMPLE = [[Repository      : core
Name            : firefox
Version         : 128.0.2-1
Description     : Fast, Private & Safe Web Browser
URL             : https://www.mozilla.org/firefox
Licenses        : MPL-2.0
Depends On      : alsa-lib  brotli  fontconfig  gtk3  icu
                  libxt  libx11  libxss  libotr  sqlite  zlib
Required By     : firefox-i18n-en-us  firefox-docs
Optional Deps   : h264ify: improve H.264 support
                  uget: download manager
Install Reason  : Explicitly installed

Repository      : cachyos
Name            : firefox
Version         : 128.0.2-1-cachyos
Description     : Fast, Private & Safe Web Browser
URL             : https://www.mozilla.org/firefox
Licenses        : MPL-2.0
]]

local blocks = index.parseInfoBlocks(SAMPLE)
h.check("two repository blocks are two blocks", #blocks, 2)
h.check("first block has the repository", blocks[1]["Repository"], "core")
h.check("second block has its own version", blocks[2]["Version"], "128.0.2-1-cachyos")
h.ok("wrapped Depends On is folded back together", blocks[1]["Depends On"]:find("libx11  libxss", 1, true) ~= nil, blocks[1]["Depends On"])
h.check("a value containing colons stays whole", blocks[1]["URL"], "https://www.mozilla.org/firefox")
h.ok("optional deps keep their advice text", blocks[1]["Optional Deps"]:find("h264ify: improve H.264 support", 1, true) ~= nil, blocks[1]["Optional Deps"])
h.ok("a blank line ends the block", blocks[1]["Required By"] ~= nil, "Required By should belong to block one")

local one = index.parseInfo("Name : firefox\nInstall Reason : Explicitly installed\n")
h.check("a single block is the whole answer", one["Install Reason"], "Explicitly installed")
h.check("infoIsInstalled reads the install reason", index.infoIsInstalled(one), true)
h.ok("infoIsInstalled is false without one", not index.infoIsInstalled({ Name = "x" }))
h.check("infoRepository prefers Installed From", index.infoRepository({ ["Installed From"] = "cachyos", Repository = "core" }), "cachyos")
h.check("infoRepository reads Repository otherwise", index.infoRepository({ Repository = "core" }), "core")
h.check("infoRepository is empty for an AUR-only package", index.infoRepository({}), "")
h.check("Required By None means zero", index.infoRequiredByCount({ ["Required By"] = "None" }), 0)
h.check("Required By missing means zero", index.infoRequiredByCount({}), 0)
h.check("Required By counts words, not commas", index.infoRequiredByCount({ ["Required By"] = "firefox-i18n-en-us python" }), 2)

local info = index.infoCommand("firefox")
h.ok("info command tries -Qi first", info:find("pacman -Qi firefox 2>/dev/null || pacman -Si firefox", 1, true) ~= nil, info)
local hostile = index.infoCommand("it's bad; rm -rf /")
h.ok("info command quotes an unfriendly name", hostile:find("pacman -Qi 'it'\\''s bad; rm -rf /'", 1, true) ~= nil, hostile)

-- --- Staleness ------------------------------------------------------------

local now = 1700000000

h.ok("a missing index always needs a rebuild", ({ index.needsRebuild(now, 86400) })[1])

do
  h.file("/data/index.tsv", "row\n", now - 1000)
  h.check("a fresh index is not rebuilt", not index.needsRebuild(now, 86400), true)

  -- A synced database newer than the index means pacman knows more than we do.
  h.directory("/var/lib/pacman/sync", { "core.db", "extra.db", "core.db.sig" })
  h.file("/var/lib/pacman/sync/core.db", "", now - 2000)
  h.file("/var/lib/pacman/sync/extra.db", "", now - 4000)
  h.file("/var/lib/pacman/sync/core.db.sig", "", now - 3000)
  h.check("newestStateMtime picks the newest db", index.newestStateMtime(), now - 2000)

  h.file("/var/lib/pacman/sync/core.db", "", now - 500)
  local needs, why = index.needsRebuild(now, 86400)
  h.check("a db newer than the index is stale", needs == true, true)
  h.check("...and says why", why, "stale")

  -- An install touches the local database directory, not its files.
  h.stat("/var/lib/pacman/local", now - 100, true)
  h.check("the local directory is newer state again", index.newestStateMtime(), now - 100)
end

do
  -- Put pacman's state far in the past: the only reason to rebuild now is age.
  h.file("/data/index.tsv", "row\n", now - 90000)
  h.file("/var/lib/pacman/sync/core.db", "", now - 200000)
  h.file("/var/lib/pacman/sync/extra.db", "", now - 200000)
  h.file("/var/lib/pacman/sync/core.db.sig", "", now - 200000)
  h.stat("/var/lib/pacman/local", now - 200000, true)

  local needs, why = index.needsRebuild(now, 86400)
  h.ok("an index left for over a day is aged out", needs, why)
  h.check("...and says why", why, "aged")
  h.check("an age ceiling of zero disables aging", not index.needsRebuild(now, 0), true)
end

do
  h.file("/data/index.tsv", "a\nb\nc\n", now - 1000)
  h.file("/data/index.count", "90001\n")
  local meta = index.meta()
  h.check("meta reads the count", meta.count, 90001)
  h.check("meta reports descriptions", meta.descriptions == true, true)
  h.check("meta reports a size", meta.size, 6)
  h.check("readCount trims and converts", index.readCount(), 90001)
end

do
  h.file("/data/index.count", "")
  h.check("a blank count file is no count at all", index.readCount(), nil)
end

-- --- The awk join, run against the real program ---------------------------

local function runAwk(shape, rawText, flagsText)
  if not h.commandExists.awk then
    return nil
  end
  local function writeTemp(content)
    local path = os.tmpname()
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
    return path
  end
  local prog, raw, flags = writeTemp(index.AWK_PROGRAM), writeTemp(rawText), writeTemp(flagsText)
  local count, out = os.tmpname(), os.tmpname()
  -- Temp paths are safe shell words; the rest of the shell quoting is covered
  -- by index.joinCommand's build and the pacman tests.
  local command = ("awk -v flags=%s -v countfile=%s -v shape=%s -f %s %s > %s"):format(
    flags, count, shape, prog, raw, out)
  local ok = os.execute(command)
  if not ok then
    return nil, "awk failed"
  end
  local f = io.open(out, "rb")
  local text = f and f:read("*a") or ""
  if f then f:close() end
  local c = io.open(count, "rb")
  local n = c and util.trim(c:read("*a") or "") or ""
  if c then c:close() end
  return { line = text, count = n }
end

if h.commandExists.awk then
  do
    local result, err = runAwk("expac",
      "firefox\tcore\t128.0.2-1\tFast web browser\nvim\textra\t9.1.0-1\tA better vi\n",
      "e\tvim\ni\tfirefox\n")
    h.ok("awk integration ran", result ~= nil, tostring(err))
    if result then
      local lines = index.parseLines(result.line)
      h.check("awk wrote one row per input package", #lines, 2)
      h.check("firefox is installed (flag list says so)", lines[1].installed, true)
      h.check("firefox was not explicit", lines[1].explicit, false)
      h.check("vim is installed and explicit", lines[2].installed and lines[2].explicit, true)
      h.check("descriptions survive the join", lines[2].description, "A better vi")
      h.check("the count file holds the row count", result.count, "2")
    end
  end

  do
    -- A description containing a tab must not move the version column.
    local result, err = runAwk("expac", "weird\textra\t1.0-1\tpart one\tpart two\n", "")
    h.ok("awk ran the tab-in-description case", result ~= nil, tostring(err))
    if result then
      local row = index.parseLines(result.line)[1]
      h.check("version stays the third column", row.version, "1.0-1")
      h.check("the description is the whole tail", row.description, "part one\tpart two")
    end
  end

  do
    -- The pacman -Sl fallback shape.
    local result, err = runAwk("sl", "core firefox 128.0.2-1\ncore linux 6.5.9-1 [installed]\ngarbage\n", "e\tlinux\n")
    h.ok("awk ran the pacman -Sl shape", result ~= nil, tostring(err))
    if result then
      local lines = index.parseLines(result.line)
      h.check("the malformed line is skipped", #lines, 2)
      h.check("-Sl marks repo and name correctly", lines[1].repo == "core" and lines[1].name == "firefox", true)
      h.check("-Sl uses the bracket to mark installed", lines[2].installed, true)
      h.check("explicit flags still join onto -Sl rows", lines[2].explicit, true)
      h.check("-Sl has no descriptions", lines[1].description, "")
    end
  end
else
  h.skip("awk integration", "awk is not installed")
end

h.finish(suite)