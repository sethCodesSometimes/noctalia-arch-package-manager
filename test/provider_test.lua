-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- provider_test.lua — the /pkg provider end to end: query parsing, the search
-- view, the AUR merge, detail, confirmation, actions, and the index watch.

local h = require("harness")

local util = h.module("util")
local index = h.module("index")

local suite = "provider"

-- --- Fixtures -------------------------------------------------------------

local INDEX = table.concat({
  "firefox\tcore\t128.0.2-1\t1\t0\tFast, Private & Safe Web Browser",
  "firefox-esr\textra\t128.0.2-1\t1\t0\tExtended support release",
  "webkit2gtk\textra\t2.40.5-1\t0\t0\tWeb engine for GTK",
}, "\n") .. "\n"

local QI = table.concat({
  "Name            : firefox",
  "Version         : 128.0.2-1",
  "Description     : Fast, Private & Safe Web Browser",
  "Architecture    : x86_64",
  "URL             : https://www.mozilla.org/firefox",
  "Licenses        : MPL-2.0",
  "Depends On      : libxt  libx11  libxss",
  "Required By     : firefox-i18n-en-us  firefox-docs",
  "Installed Size  : 320.14 MiB",
  "Packager        : Andreas Radke <andyrtr@archlinux.org>",
  "Build Date      : Wed 01 Jan 2025",
  "Install Date    : Thu 02 Jan 2025",
  "Install Reason  : Explicitly installed",
  "Installed From  : core",
  "Validated By    : SHA-256 Sum",
}, "\n") .. "\n\n"

local function scanResponder(stdout)
  return function(cmd)
    if type(cmd) == "string" and cmd:find("pacman %-Qi", 1, true) then
      return { exitCode = 2, stdout = "", stderr = "" }
    end
    return { exitCode = 0, stdout = stdout or INDEX, stderr = "" }
  end
end

local function qResponder(stdout, exitCode)
  return function()
    return { exitCode = exitCode or 0, stdout = stdout or "", stderr = "" }
  end
end

local function aurResponder(payload)
  return function()
    return { ok = true, status = 200, body = payload }
  end
end

local function fresh()
  h.startEntry("provider.luau")
end

-- --- Landing --------------------------------------------------------------

fresh()
onQuery("")
do
  local rows = h.results("")
  h.check("landing shows the index status", rows[1].title, "Building the package index…")
  h.ok("information rows carry no id", rows[1].id == nil, rows[1].id)
  h.check("landing offers the installed drill", h.rowByTitle(rows, "Installed packages") ~= nil, true)
  h.check("landing offers the aur drill", h.rowByTitle(rows, "AUR packages") ~= nil, true)
  h.check("landing offers the rebuild", h.rowByTitle(rows, "Rebuild the package index") ~= nil, true)
  h.check("no polkit offer by default", h.rowByTitle(rows, "Install the polkit rule"), nil)
end

-- --- Search with results --------------------------------------------------

h.setting("result_limit", 30)
fresh()
h.respond(scanResponder())
h.httpRespond(aurResponder(table.concat({
  '{"type":"search","resultcount":2,"results":[',
  '{"Name":"firefox-nightly","Version":"130.0-1","Maintainer":"m","Description":"For-testing build"},',
  '{"Name":"firefox-beta","Version":"129.0-1","Maintainer":"m","Description":"Beta build"}',
  "]}",
}, "")))
onQuery("fire")
do
  local rows = h.results("fire")
  h.ok("a scan command was issued", type(h.cmds[1]) == "string" and h.cmds[1]:find("fzf", 1, true) ~= nil, tostring(h.cmds[1]))
  local ff = h.rowByTitle(rows, "firefox")
  h.ok("the repository match renders", ff ~= nil, h.titles(rows))
  if ff then
    h.ok("repo rows show their source first", ff.subtitle:match("^core · 128%.0%.2%-1") ~= nil, ff.subtitle)
    h.check("installed repository rows are marked", ff.category, "Installed")
    h.check("installed rows get the check glyph", ff.glyph, "check")
    h.check("package rows drill in", ff.query, "!firefox")
    h.ok("matches carry a positive score", ff.score > 0, tostring(ff.score))
  end
  local nightly = h.rowByTitle(rows, "firefox-nightly")
  h.ok("the aur match renders", nightly ~= nil, h.titles(rows))
  if nightly then
    h.check("aur rows carry a query too", nightly.query, "!firefox-nightly")
    h.check("aur rows are categorised separately", nightly.category, "AUR")
    h.check("aur rows get their own glyph", nightly.glyph, "world-download")
    h.ok("aur rows start with the marker", nightly.subtitle:find("^aur · 130%.0%-1", 1) ~= nil, nightly.subtitle)
  end
  h.check("the best name match ranks first", rows[1].title, "firefox")
end

-- --- No results -----------------------------------------------------------

fresh()
h.respond(scanResponder(""))
h.httpRespond(aurResponder('{"type":"search","resultcount":0,"results":[]}'))
onQuery("zzz")
do
  local rows = h.results("zzz")
  h.check("an empty search explains itself", rows[1].title, "No package matches")
  h.check("...as an information row", rows[1].id == nil, true)
end

-- --- Installed mode cooks a different command -----------------------------

h.setting("result_limit", 30)
fresh()
h.respond(function(cmd)
  if type(cmd) == "string" and cmd:find("$4==1", 1, true) then
    -- The scan command carries the installed filter; what comes back is only
    -- what that command would have produced.
    return { exitCode = 0, stdout = "firefox\tcore\t128.0.2-1\t1\t0\tFast browser\n", stderr = "" }
  end
  return { exitCode = 0, stdout = INDEX, stderr = "" }
end)
h.httpCalls = {}
onQuery("fire")
h.httpCalls = {}
onQuery("installed fire")
do
  local cmd = h.cmds[2]
  h.ok("installed mode filters the scan", type(cmd) == "string" and cmd:find("$4==1", 1, true) ~= nil, tostring(cmd))
  h.check("installed mode skips the AUR", #h.httpCalls, 0)
  local rows = h.results("installed fire")
  for _, row in ipairs(rows) do
    if row.title and row.title:sub(1, 6) ~= "No ins" then
      h.ok("every row is installed", row.category == "Installed", row.title)
    end
  end
end

-- --- A one-character term in aur mode -------------------------------------

fresh()
onQuery("aur f")
do
  local rows = h.results("aur f")
  local expected = "Type at least 2 characters to search the AUR"
  h.check("short aur terms get the hint", rows[1].title, expected)
  h.check("no scan happens for a one-letter mode term", #h.cmds, 0)
end

-- --- A superseded answer is dropped ---------------------------------------

fresh()
h.defer()
h.respond(scanResponder())
h.httpRespond(aurResponder('{"type":"search","resultcount":0,"results":[]}'))
onQuery("fir")
onQuery("fire")
h.check("both queries have been rendered", #h.rowSets, 2)
h.flushCmd(1) -- the old "fir" answer arrives late
h.check("the superseded answer draws nothing", #h.rowSets, 2)
h.check("the newer view is still showing", h.lastQuery(), "fire")
h.flush()
h.check("the fresh answer renders in place", h.lastQuery(), "fire")

-- --- The settle gate withholds a repository-only frame --------------------

fresh()
h.defer()
h.respond(scanResponder())
h.httpRespond(aurResponder('{"type":"search","resultcount":1,"results":[' ..
  '{"Name":"firefox-nightly","Version":"130.0-1","Maintainer":"m","Description":"For-testing build"}]}'))
onQuery("fire")
h.flushCmd(1) -- the local scan answers first; the AUR request is still queued
do
  local rows = h.results("fire")
  -- A repository-only frame would anchor the highlight to a repository row, and
  -- the AUR rows that arrive later would push that highlight below the top.
  h.check("no repository-only frame is drawn while the AUR is pending", rows[1].title, "Searching…")
  h.ok("...so no package row is drawn early", h.rowByTitle(rows, "firefox") == nil, h.titles(rows))
end
h.flush()
do
  local rows = h.results("fire")
  h.ok("both halves draw once the AUR answers", h.rowByTitle(rows, "firefox-nightly") ~= nil, h.titles(rows))
end

-- --- Detail from pacman ---------------------------------------------------

fresh()
h.respond(scanResponder(QI))
onQuery("!firefox")
do
  local rows = h.results("!firefox")
  h.check("the info path ran pacman -Qi", h.cmds[1] == index.infoCommand("firefox"), true)
  local header = h.rowByTitle(rows, "firefox")
  h.ok("the header shows the answer line", header ~= nil and header.subtitle == "core · 128.0.2-1", header and header.subtitle or "missing")
  h.check("the description row", h.rowByTitle(rows, "Fast, Private & Safe Web Browser") ~= nil, true)
  h.check("licence field", h.rowByTitle(rows, "MPL-2.0") ~= nil, true)
  h.check("packager field", h.rowByTitle(rows, "Andreas Radke <andyrtr@archlinux.org>") ~= nil, true)
  local requiredBy = h.rowByTitle(rows, "firefox-i18n-en-us, firefox-docs")
  if requiredBy then
    h.check("the dependents count uses the plural", requiredBy.subtitle, "Required by 2 packages")
  end
  h.check("an installed package can be reinstalled", h.rowByTitle(rows, "Reinstall firefox") ~= nil, true)
  h.check("an installed package can be removed", h.rowByTitle(rows, "Remove firefox") ~= nil, true)
  h.check("...but not installed again", h.rowByTitle(rows, "Install firefox"), nil)
  h.check("details keep the view open", rows[1].query, "!firefox")
end

-- --- Detail falls back to the AUR -----------------------------------------

fresh()
h.respond(qResponder("", 2))
h.httpRespond(aurResponder('{"type":"multiinfo","resultcount":1,"results":[' ..
  '{"Name":"willow","Version":"1.0-1","Maintainer":"m","Description":"Tiling WM","URL":"https://example.com","NumVotes":9001,"Popularity":3.1,"OutOfDate":0}]}'))
onQuery("!willow")
do
  local rows = h.results("!willow")
  local header = h.rowByTitle(rows, "willow")
  h.ok("the aur half answers", header ~= nil and header.subtitle == "aur · 1.0-1", header and header.subtitle or "missing")
  h.check("aur rows get an install action", h.rowByTitle(rows, "Install willow") ~= nil, true)
  local votes = h.rowByTitle(rows, "9001")
  h.ok("aur rows get the votes", votes ~= nil, h.titles(rows))
  if votes then
    h.check("...with a plain value label", votes.subtitle, "Votes")
  end
  local pop = h.rowByTitle(rows, "3.1")
  h.ok("aur rows get the popularity", pop and pop.subtitle == "Pop", h.titles(rows))
  h.check("aur rows get the maintainer", h.rowByTitle(rows, "m") ~= nil, true)
  h.check("aur rows open the aur page", h.rowByTitle(rows, "Open the package page") ~= nil, true)
end

-- --- Unknown package ------------------------------------------------------

fresh()
h.respond(qResponder("", 2))
h.httpRespond(aurResponder('{"type":"multiinfo","resultcount":0,"results":[]}'))
onQuery("!ghost")
do
  local rows = h.results("!ghost")
  local notFound = h.rowByTitle(rows, "ghost is in neither your repositories nor the AUR")
  h.ok("the not-found row explains", notFound ~= nil, h.titles(rows))
  h.ok("unknown packages can still be copied", h.rowByTitle(rows, "Copy the package name") ~= nil, h.titles(rows))
end

-- --- Confirmation ---------------------------------------------------------

h.setting("confirm_remove", true)
fresh()
h.respond(scanResponder(QI))
onQuery("!firefox")
onActivate("act:remove:firefox")
h.check("removal asks first", h.setQueryCalls[1], "?remove firefox")

onQuery("?remove firefox")
do
  local rows = h.results("?remove firefox")
  h.check("the confirmation asks outright", h.rowByTitle(rows, "Remove firefox?") ~= nil, true)
  h.check("the confirmation shows what is installed", h.rowByTitle(rows, "Explicitly installed") ~= nil, true)
  h.check("the confirmation agrees on removal", h.rowByTitle(rows, "Remove it") ~= nil, true)
  h.check("the confirmation can be cancelled", h.rowByTitle(rows, "Keep it") ~= nil, true)
end

-- --- Skip confirmation, run straight -------------------------------------

h.setting("confirm_remove", false)
fresh()
h.respond(scanResponder(QI))
onQuery("!firefox")
onActivate("act:remove:firefox")
do
  local command = h.lastCommand()
  h.check("removal requests the service directly", command ~= nil and command.action, "remove")
  h.check("...for the right package", command.name, "firefox")
  h.check("...with the repository as the source", command.source, "repo")
end

-- --- Install and reinstall ------------------------------------------------

h.setting("confirm_remove", true)
fresh()
h.respond(scanResponder(table.concat({
  "Name            : webkit2gtk",
  "Version         : 2.40.5-1",
  "Description     : Web engine for GTK",
  "Repository      : extra",
  "URL             : https://webkitgtk.org",
}, "\n") .. "\n\n"))
onQuery("!webkit2gtk")
onActivate("act:install:webkit2gtk")
do
  local command = h.lastCommand()
  h.check("an uninstalled package can be installed", command.action, "install")
  h.check("...with its repository", command.source, "repo")
end
onActivate("act:reinstall:firefox")
h.check("reinstall is its own request", h.lastCommand().action, "reinstall")

-- --- AUR without a helper is signposted, not attempted --------------------

h.command("paru", false)
h.command("yay", false)
fresh()
h.respond(qResponder("", 2))
h.httpRespond(aurResponder('{"type":"multiinfo","resultcount":1,"results":[' ..
  '{"Name":"paru-bin","Version":"2.0-1","Maintainer":"m","NumVotes":1,"Popularity":0}]}'))
onQuery("!paru-bin")
h.check("the detail explains the missing helper", h.rowByTitle(h.results("!paru-bin"), "No AUR helper found") ~= nil, true)
onActivate("act:install:paru-bin")
h.check("no helper means no request", h.lastCommand(), nil)
h.ok("...and a warning is shown", #h.notifications > 0 and h.notifications[#h.notifications].level == "error", h.notificationsText())
h.command("paru", true)

-- --- Copied names and opened pages ----------------------------------------

fresh()
h.respond(scanResponder(QI))
onQuery("!firefox")
onActivate("act:copy:firefox")
h.check("copy puts the name on the clipboard", h.clipboard, "firefox")
h.ok("copy notifies", #h.notifications >= 1, h.notificationsText())

-- --- Rebuild and polkit actions -------------------------------------------

fresh()
onQuery("")
onActivate("act:build")
h.check("rebuild asks the service", h.lastCommand().action, "build")

fresh()
onActivate("act:drill:aur")
h.check("aur drill rewrites the query", h.setQueryCalls[1], "aur ")
onActivate("act:drill:installed")
h.check("installed drill rewrites the query", h.setQueryCalls[2], "installed ")

-- --- The index watch invalidates the search cache -------------------------

fresh()
h.respond(scanResponder())
onQuery("fire")
local scansBefore = #h.cmds
h.state("index", { ready = true, count = 28857, descriptions = true, at = 1700000000 })
h.ok("a published index re-scans the open search", #h.cmds > scansBefore, tostring(scansBefore))
onQuery("")
do
  local rows = h.results("")
  local line = h.rowByTitle(rows, "28,857 packages indexed")
  h.ok("the landing reads the published count", line ~= nil, h.titles(rows))
end

-- --- Landing with the polkit offer ----------------------------------------

h.setting("offer_polkit_rule", true)
fresh()
onQuery("")
h.check("the polkit offer appears when requested",
  h.rowByTitle(h.results(""), "Install the polkit rule") ~= nil, true)

-- --- A failed transaction surfaces on the landing -------------------------

fresh()
onQuery("")
local failedName = "vim"
h.state("lastTransaction", { status = "failed", name = failedName, log = "/data/last-pacman.log" })
h.file("/data/last-pacman.log", "error: could not satisfy dependencies\n")
onQuery("")
do
  local rows = h.results("")
  local marker = h.rowByTitle(rows, "The last transaction on vim failed")
  h.ok("a failed install is reported above all", marker ~= nil, h.titles(rows))
  h.check("...with a way to open the log", h.rowByTitle(rows, "Open the last pacman log") ~= nil, true)
end

h.check("no translation keys went missing", #h.missingKeys, 0)

h.finish(suite)