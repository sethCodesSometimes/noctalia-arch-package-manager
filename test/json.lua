-- Minimal JSON decoder for the test harness. Plain Lua's load() cannot be used
-- for JSON: values like {"text":"a \"quoted\" b"} contain \" escapes that Lua
-- consumes differently, so a real parser is required to be a faithful stand-in
-- for noctalia.json.decode.
local json = {}

local function skipWs(s, i)
  while i <= #s and s:sub(i, i):match("%s") do i = i + 1 end
  return i
end

local parseValue

local function parseString(s, i)
  -- s:sub(i) == '"..."'
  local out, j = {}, i + 1
  while j <= #s do
    local c = s:sub(j, j)
    if c == "\\" then
      local nxt = s:sub(j + 1, j + 1)
      local map = { n = "\n", t = "\t", r = "\r", b = "\b", f = "\f", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
      if nxt == "u" then
        local hex = s:sub(j + 2, j + 5)
        out[#out + 1] = utf8 and utf8.char(tonumber(hex, 16) or 63)
          or string.char(tonumber(hex, 16) or 63)
        j = j + 6
      else
        out[#out + 1] = map[nxt] or nxt
        j = j + 2
      end
    elseif c == '"' then
      return table.concat(out), j + 1
    else
      out[#out + 1] = c
      j = j + 1
    end
  end
  error("unterminated string")
end

local function parseArray(s, i)
  local arr = {}
  i = skipWs(s, i + 1)
  if s:sub(i, i) == "]" then return arr, i + 1 end
  while true do
    local v
    v, i = parseValue(s, skipWs(s, i))
    arr[#arr + 1] = v
    i = skipWs(s, i)
    local c = s:sub(i, i)
    if c == "," then i = i + 1
    elseif c == "]" then return arr, i + 1
    else error("bad array at " .. i) end
  end
end

local function parseObject(s, i)
  local obj = {}
  i = skipWs(s, i + 1)
  if s:sub(i, i) == "}" then return obj, i + 1 end
  while true do
    local k, v
    k, i = parseString(s, skipWs(s, i))
    i = skipWs(s, i)
    if s:sub(i, i) ~= ":" then error("expected : at " .. i) end
    v, i = parseValue(s, skipWs(s, i + 1))
    obj[k] = v
    i = skipWs(s, i)
    local c = s:sub(i, i)
    if c == "," then i = i + 1
    elseif c == "}" then return obj, i + 1
    else error("bad object at " .. i) end
  end
end

parseValue = function(s, i)
  i = skipWs(s, i)
  local c = s:sub(i, i)
  if c == "{" then return parseObject(s, i) end
  if c == "[" then return parseArray(s, i) end
  if c == '"' then return parseString(s, i) end
  if s:sub(i, i + 3) == "true" then return true, i + 4 end
  if s:sub(i, i + 4) == "false" then return false, i + 5 end
  if s:sub(i, i + 3) == "null" then return nil, i + 4 end
  local num = s:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", i)
  if num and num ~= "" then return tonumber(num), i + #num end
  error("bad value at " .. i .. ": " .. s:sub(i, i + 10))
end

function json.decode(str)
  if type(str) ~= "string" or str == "" then return nil end
  local ok, res = pcall(function()
    local v = parseValue(str, 1)
    return v
  end)
  if not ok then return nil end
  return res
end

return json
