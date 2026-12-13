-- The test dir is the require root for Linux: derive it from the script path
-- so the suites run from any working directory.
package.path = (arg and arg[0] or "test/x.lua"):match("^(.*)[/\\][^/\\]+$") .. "/?.lua;" .. package.path

-- aur_test.lua — the AUR RPC half: encoding, URL building, response parsing,
-- the request guards, and the too-many-results retry.

local h = require("harness")

local aur = h.module("aur")
local util = h.module("util")

local suite = "aur"

-- --- Encoding and URLs ----------------------------------------------------

h.check("safe word characters pass through", aur.urlEncode("firefox-2.1_std"), "firefox-2.1_std")
h.check("spaces become %20", aur.urlEncode("a b"), "a%20b")
h.check("slashes are escaped", aur.urlEncode("a/b"), "a%2Fb")
h.check("high bytes are uppercased hexadecimal", aur.urlEncode("é"), "%C3%A9")
h.check("~ . stay literal", aur.urlEncode("~."), "~.")

h.check("search defaults to name-desc", aur.searchUrl("fire"), "https://aur.archlinux.org/rpc/v5/search/fire?by=name-desc")
h.check("search can narrow to name only", aur.searchUrl("fire", "name"), "https://aur.archlinux.org/rpc/v5/search/fire?by=name")
h.check("a term is percent-encoded into the path", aur.searchUrl("a b"), "https://aur.archlinux.org/rpc/v5/search/a%20b?by=name-desc")
h.check("info URL keeps just the name", aur.infoUrl("firefox"), "https://aur.archlinux.org/rpc/v5/info?arg=firefox")
h.check("the web page URL matches the AUR layout", aur.pageUrl("firefox"), "https://aur.archlinux.org/packages/firefox")

-- --- Normalisation --------------------------------------------------------

do
  local row = aur.normalize({
    Name = "pkgx", Version = "1.2-1", Description = "Cool", Maintainer = "alice",
    NumVotes = 42, Popularity = 0.132, URL = "https://example.com",
    OutOfDate = 1700000000, LastModified = 1690000000,
  })
  h.check("name is copied", row.name, "pkgx")
  h.check("aur rows carry their source in repo", row.repo, "aur")
  h.check("version is stringified", row.version, "1.2-1")
  h.check("votes are numbers", row.votes, 42)
  h.check("maintainer is kept", row.maintainer, "alice")
  h.check("out of date is a boolean", row.outOfDate == true, true)
  h.check("rows are never pre-marked installed", row.installed == false, true)
end

do
  local row = aur.normalize({ Name = "orphan", Maintainer = nil, OutOfDate = nil })
  h.check("a null maintainer becomes an empty string", row.maintainer, "")
  h.check("no OutOfDate means current", row.outOfDate == false, true)
end

h.check("a non-table is rejected", aur.normalize("text"), nil)
h.check("an empty name is rejected", aur.normalize({ Name = "" }), nil)

-- --- Payload helpers ------------------------------------------------------

h.check("bodyError reads an error object", aur.bodyError({ type = "error", error = "Too many package results" }), "Too many package results")
h.check("a success object is no error", aur.bodyError({ type = "multiinfo", results = {} }), nil)
h.check("a non-table body is no error", aur.bodyError("nope"), nil)
h.check("an empty error message is still an error", aur.bodyError({ type = "error", error = "" }), "error")

h.check("isTooManyResults recognises the server's words",
  aur.isTooManyResults(aur.error("aur.server_error", { message = "Too many package results. Use a more specific search term." })), true)
h.check("other server errors are not retried", aur.isTooManyResults(aur.error("aur.server_error", { message = "Something else" })), false)
h.check("non-server errors are not retried", aur.isTooManyResults(aur.error("aur.http_error")), false)

do
  local payload = {
    type = "search", resultcount = 2,
    results = {
      { Name = "a", Version = "1" },
      { Name = "b", Version = "2" },
      { Name = "c", Version = "3" },
    },
  }
  h.check("parseSearch stops at the limit", #aur.parseSearch(payload, 2), 2)
  h.check("parseSearch skips nothing valid", #aur.parseSearch(payload, nil), 3)
  h.check("an empty result list is a valid empty answer", #aur.parseSearch({ type = "search", results = {} }), 0)
  h.check("a malformed payload is an empty answer", #aur.parseSearch({}), 0)

  local info = aur.parseInfo({ type = "multiinfo", results = { { Name = "x", Version = "9" } } })
  h.check("parseInfo takes the first result", info.version, "9")
  h.check("parseInfo on no results", aur.parseInfo({ type = "multiinfo", results = {} }), nil)
end

-- --- HTTP behaviour -------------------------------------------------------

local calls
local function captureHandler(body)
  calls = {}
  return function(request)
    calls[#calls + 1] = request.url
    return { ok = true, status = 200, body = body }
  end
end

do -- status error
  local done
  h.httpRespond(function()
    return { ok = false, status = 500, body = "" }
  end)
  aur.search("firefox", 10, function(ok, _rows, err)
    done = { ok = ok, err = err }
  end)
  h.ok("an HTTP failure is reported", done ~= nil, "search should have answered")
  if done then
    h.check("...as an http error", done.err.key, "aur.http_error")
  end
end

do -- oversized body, guarded before decoding
  h.httpRespond(function()
    return { ok = true, status = 200, body = string.rep("x", aur.MAX_BODY + 1) }
  end)
  local done
  aur.search("firefox", 10, function(ok, _rows, err)
    done = { ok = ok, err = err }
  end)
  h.ok("an oversized answer is refused", done ~= nil, "search should have answered")
  if done then
    h.check("...with a size error", done.err.key, "aur.response_too_large")
  end
end

do -- server reports failure in the body, status still 200
  h.httpRespond(function()
    return { ok = true, status = 200, body = '{"type":"error","error":"Too many package results. Use a more specific search term."}' }
  end)
  local done
  aur.search("fire", 10, function(ok, _rows, err)
    done = { ok = ok, err = err }
  end)
  h.ok("a body error surfaces as a failure", done ~= nil, "search should have answered")
  if done then
    h.check("...and is the server error", done.err.key, "aur.server_error")
  end
end

do -- a non-200 body that would decode is still rejected
  h.httpRespond(function()
    return { ok = true, status = 404, body = '{"type":"error","error":"Unknown endpoint"}' }
  end)
  local done
  aur.info("x", function(ok, _row, err)
    done = { ok = ok, err = err }
  end)
  h.ok("a 404 is not parsed as success", done ~= nil, "info should have answered")
  if done then
    h.check("...it is an http error", done.err.key, "aur.http_error")
    h.check("...and the status is reported", done.err.args.status, "404")
  end
end

do -- bad json
  h.httpRespond(function()
    return { ok = true, status = 200, body = "not json at all" }
  end)
  local done
  aur.search("firefox", 10, function(ok, _rows, err)
    done = { ok = ok, err = err }
  end)
  h.ok("undecodable json is a failure", done ~= nil, "search should have answered")
  if done then
    h.check("...as bad_json", done.err.key, "aur.bad_json")
  end
end

do -- empty body
  h.httpRespond(function()
    return { ok = true, status = 200, body = "" }
  end)
  local done
  aur.search("firefox", 10, function(ok, _rows, err)
    done = { ok = ok, err = err }
  end)
  h.ok("an empty body is a failure", done ~= nil, "search should have answered")
  if done then
    h.check("...as empty_response", done.err.key, "aur.empty_response")
  end
end

do -- term gate happens before any request
  h.httpCalls = {}
  h.httpRespond(function()
    return { ok = true, status = 200, body = "{}" }
  end)
  local done
  aur.search("f", 10, function(ok, _rows, err)
    done = { ok = ok, err = err }
  end)
  h.check("a one-character term does not reach the network", #h.httpCalls, 0)
  h.ok("...and is rejected up front", done ~= nil, "search should have answered")
  if done then
    h.check("...with the too-short error", done.err.key, "aur.term_too_short")
  end
end

do -- a successful search returns rows
  h.httpRespond(captureHandler('{"type":"search","resultcount":2,"results":[' ..
    '{"Name":"firefox","Version":"128.0.2-1","Maintainer":"m","Description":"browser"},' ..
    '{"Name":"firefox-nightly","Version":"130.0-1","Maintainer":"m","Description":"build"}]}'))
  local rows
  aur.search("firefox", 10, function(ok, value)
    if ok then rows = value end
  end)
  h.ok("a normal search succeeds", rows ~= nil, "search callback")
  if rows then
    h.check("it keeps only the package rows", #rows, 2)
    h.check("the first result is the first server row", rows[1].name, "firefox")
  end
end

do -- too many results: one narrow retry, by name only
  h.httpCalls = {}
  h.httpRespond(function(request)
    if request.url:find("name-desc", 1, true) then
      return { ok = true, status = 200, body = '{"type":"error","error":"Too many package results. Use a more specific search term."}' }
    end
    if request.url:find("by=name", 1, true) then
      return { ok = true, status = 200, body = '{"type":"search","resultcount":1,"results":[' ..
        '{"Name":"firefox","Version":"128.0.2-1","Maintainer":"m","Description":"browser"}]}' }
    end
    return { ok = true, status = 200, body = "{}" }
  end)
  local rows, urls, done = {}, {}, nil
  aur.search("fire", 10, function(ok, value)
    done = true
    if ok then rows = value end
  end)
  h.ok("a too-many-results is retried and succeeds", done == true and rows ~= nil, "search callback")
  h.check("it made exactly two requests", #h.httpCalls, 2)
  h.ok("the retry is the name-only field",
    h.httpCalls[2].url:find("by=name", 1, true) ~= nil, h.httpCalls[2].url)
end

-- --- Error -> text --------------------------------------------------------

h.check("errorText substitutes from the catalogs",
  aur.errorText(aur.error("aur.server_error", { message = "x y" })), "The AUR said: x y")
h.check("errorText tolerates nil", aur.errorText(nil), "")
h.check("no translation keys went missing", #h.missingKeys, 0)

h.finish(suite)