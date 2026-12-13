--!nonstrict
-- aur.luau — the AUR half: live search over the public RPC interface.
--
-- Why the network instead of a local AUR index: the full metadata dump is
-- packages-meta-v1.json.gz, ~10 MB gzipped and ~60 MB of JSON, refreshed by
-- nobody on a schedule worth trusting. Parsing that inside a 25 ms plugin
-- callback is impossible, and elephant's answer (download the dump once, keep a
-- msgp cache) buys staleness and 10 MB of disk for a list of packages that
-- pacman itself already knows how to build. Searching live costs one request
-- per debounced keystroke burst and is never stale.
--
-- The RPC is easy to abuse by accident, so the guards here are deliberate:
--
--   * arg must be at least 2 characters, or the server answers with the entire
--     database.
--   * by=name-desc matches descriptions as well as names, and "fire" style short
--     terms hit the result ceiling; the response is then retried by name only.
--   * Too many results comes back as HTTP 200 with an error object, not an HTTP
--     error, so it has to be read out of the body.
--   * A body over MAX_BODY is not decoded at all: it is a server telling us the
--     answer does not fit in a plugin callback.

local util = require("./util.luau")

local aur = {}

aur.BASE = "https://aur.archlinux.org/rpc/v5"
-- The v5 routes put the search term itself in the path and take the search
-- field as a `by` query parameter; the info route takes `arg` and has no
-- trailing slash (a trailing slash is a 404).
aur.SEARCH_ENDPOINT = aur.BASE .. "/search/"
aur.INFO_ENDPOINT = aur.BASE .. "/info"

-- Below this the server refuses the query ("Too few arguments").
aur.MIN_TERM = 2

-- Above this the answer is not decoded. Measured on a real query, `fire` by
-- name-desc returns ~390 KB and `terminal` ~1.5 MB, so 400 KB is a boundary
-- that separates "usable" from "would blow the callback budget" with room for
-- both.
aur.MAX_BODY = 400 * 1024

-- Percent-encode for a query string.
--
-- Done in Luau rather than through noctalia.string.urlEncode so this module has
-- no dependency on the host's string library: the fallback in the tests is the
-- same code path that runs in production.
function aur.urlEncode(text)
  return (tostring(text):gsub("[^%w%-%_%.~]", function(char)
    return string.format("%%%02X", string.byte(char))
  end))
end

function aur.searchUrl(term, by)
  local field = by or "name-desc"
  return aur.SEARCH_ENDPOINT .. aur.urlEncode(term) .. "?by=" .. aur.urlEncode(field)
end

function aur.infoUrl(name)
  return aur.INFO_ENDPOINT .. "?arg=" .. aur.urlEncode(name)
end

function aur.pageUrl(name)
  return "https://aur.archlinux.org/packages/" .. aur.urlEncode(name)
end

-- Normalise one RPC result object into the row shape the rest of the plugin
-- uses — the same shape an index row has, so the same renderer and the same
-- fuzzyScore apply to both halves of a search.
function aur.normalize(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local name = raw.Name
  if type(name) ~= "string" or name == "" then
    return nil
  end
  local maintainer = raw.Maintainer
  if maintainer ~= nil and maintainer ~= "" then
    maintainer = tostring(maintainer)
  else
    -- The RPC sends null for an orphan, which is worth showing: nobody is going
    -- to fix the build when it breaks.
    maintainer = ""
  end
  return {
    name = name,
    repo = "aur",
    version = raw.Version ~= nil and tostring(raw.Version) or "",
    description = raw.Description ~= nil and tostring(raw.Description) or "",
    installed = false,
    explicit = false,
    votes = tonumber(raw.NumVotes) or 0,
    popularity = tonumber(raw.Popularity) or 0,
    maintainer = maintainer,
    url = raw.URL ~= nil and tostring(raw.URL) or "",
    outOfDate = raw.OutOfDate ~= nil and tonumber(raw.OutOfDate) ~= nil,
    lastModified = tonumber(raw.LastModified) or 0,
  }
end

-- The RPC reports failures in the body, not the status code.
function aur.bodyError(payload)
  if type(payload) ~= "table" then
    return nil
  end
  if payload.type ~= "error" then
    return nil
  end
  local message = payload.error
  if type(message) ~= "string" or message == "" then
    return "error"
  end
  return message
end

-- Turn a decoded search payload into rows, ordered as the server ordered them
-- (by votes) with the term's own fuzzy score applied on top by the caller.
function aur.parseSearch(payload, limit)
  local rows = {}
  if type(payload) ~= "table" or type(payload.results) ~= "table" then
    return rows
  end
  for _, raw in ipairs(payload.results) do
    local row = aur.normalize(raw)
    if row ~= nil then
      rows[#rows + 1] = row
      if limit ~= nil and #rows >= limit then
        break
      end
    end
  end
  return rows
end

-- Turn a decoded info payload into a single row.
function aur.parseInfo(payload)
  if type(payload) ~= "table" or type(payload.results) ~= "table" then
    return nil
  end
  return aur.normalize(payload.results[1])
end

-- An error as a translation key plus substitutions, never as a finished string:
-- the retry below has to recognise "too many results" from the *server's* words,
-- which a translated message would have replaced.
function aur.error(key, args)
  return { key = key, args = args }
end

function aur.errorText(err)
  if err == nil then
    return ""
  end
  return util.tr(err.key, err.args)
end

-- The one RPC failure worth retrying differently: the same term with a narrower
-- search field.
function aur.isTooManyResults(err)
  if err == nil or err.key ~= "aur.server_error" then
    return false
  end
  local message = err.args ~= nil and tostring(err.args.message or "") or ""
  return message:find("Too many package results") ~= nil
end

-- Run an RPC request.
--
-- done(ok, value, err) — value on success, an err table on failure.
--
-- parse(payload) returns the value, or nil plus an err table.
function aur.request(url, done, parse)
  noctalia.http({ url = url, method = "GET" }, function(response)
    if response == nil or not response.ok or response.status ~= 200 then
      local status = response ~= nil and tostring(response.status) or "?"
      done(false, nil, aur.error("aur.http_error", { status = status }))
      return
    end
    local body = response.body
    if type(body) ~= "string" or body == "" then
      done(false, nil, aur.error("aur.empty_response"))
      return
    end
    if #body > aur.MAX_BODY then
      done(false, nil, aur.error("aur.response_too_large", { size = util.humanSize(#body) }))
      return
    end

    local payload = noctalia.json.decode(body)
    if payload == nil then
      done(false, nil, aur.error("aur.bad_json"))
      return
    end

    local message = aur.bodyError(payload)
    if message ~= nil then
      done(false, nil, aur.error("aur.server_error", { message = message }))
      return
    end

    local value, parseError = parse(payload)
    if value == nil then
      done(false, nil, parseError or aur.error("aur.no_results"))
      return
    end
    done(true, value, nil)
  end)
end

-- Search the AUR. done(ok, rows, err).
function aur.search(term, limit, done)
  if #term < aur.MIN_TERM then
    done(false, nil, aur.error("aur.term_too_short", { min = tostring(aur.MIN_TERM) }))
    return
  end

  aur.request(aur.searchUrl(term, "name-desc"), function(ok, rows, err)
    if ok then
      done(true, rows, nil)
      return
    end
    -- Only "too many results" is worth retrying narrower: a network error or an
    -- oversized body will not improve by changing the search field.
    if not aur.isTooManyResults(err) then
      done(false, nil, err)
      return
    end
    aur.request(aur.searchUrl(term, "name"), done, function(payload)
      return aur.parseSearch(payload, limit)
    end)
  end, function(payload)
    return aur.parseSearch(payload, limit)
  end)
end

-- One package's AUR metadata. done(ok, row, err).
function aur.info(name, done)
  aur.request(aur.infoUrl(name), done, aur.parseInfo)
end

return aur
