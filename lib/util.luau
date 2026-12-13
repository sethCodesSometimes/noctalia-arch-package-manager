--!nonstrict
-- util.luau — the few helpers both entries need.
--
-- Everything here is deliberately free of plugin state so it can be unit
-- tested against a stubbed noctalia API (see test/).

local util = {}

-- Tag every log line so plugin logs are greppable when several plugins are
-- loaded at once.
util.TAG = "arch-pkgs"

function util.log(message)
  noctalia.log("[" .. util.TAG .. "] " .. tostring(message))
end

function util.info(title, body)
  noctalia.notify(title, body)
end

function util.warn(title, body)
  noctalia.notifyError(title, body)
end

-- Translation with a substitution table. Kept as a wrapper so the tests can
-- assert on the key instead of the translated string.
function util.tr(key, subst)
  if subst == nil then
    return noctalia.tr(key)
  end
  return noctalia.tr(key, subst)
end

-- Plural key for a count: "<key>.one" / "<key>.other".
--
-- noctalia.trp would do this, but it also injects `count` as the raw number,
-- which would undo the thousands separators util.formatCount adds. So the
-- variant is picked here and the substitution stays under this module's control.
function util.plural(baseKey, count)
  if tonumber(count) == 1 then
    return baseKey .. ".one"
  end
  return baseKey .. ".other"
end

-- 1234 -> "1,234". Counts in subtitles and confirmation screens are read at a
-- glance, and an unseparated 1,234-package count is easy to misread.
function util.formatCount(count)
  local text = tostring(math.floor(tonumber(count) or 0))
  local grouped = text:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (grouped:gsub("^,", ""))
end

function util.trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Single-quote a word for /bin/sh.
--
-- Everything user typed (the search term) reaches a shell through here, so the
-- quoting has to survive every metacharacter: ' -> '\'' inside a single quoted
-- string is the only escape POSIX sh guarantees.
function util.shellQuote(s)
  s = tostring(s)
  if s == "" then
    return "''"
  end
  if s:match("^[%w%._%+%-%/:=@,]+$") then
    return s
  end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- Quote an argv vector and join it into one command line.
function util.commandLine(argv)
  local parts = {}
  for _, word in ipairs(argv) do
    parts[#parts + 1] = util.shellQuote(word)
  end
  return table.concat(parts, " ")
end

-- The shell script a terminal install window runs.
--
-- It executes the command line, then only when that command exits non-zero
-- does it print a hint and wait for Enter, so the window stays open long
-- enough to read the error instead of closing in place. A clean install
-- reaches the prompt in one pass and the window closes as before. The exit
-- status is propagated, so the emulator still sees the real result.
function util.holdOnFailure(cmdline)
  return table.concat({
    cmdline,
    "archpkgs_rc=$?",
    'if [ "$archpkgs_rc" -ne 0 ]; then',
    '  echo "arch-pkgs: command failed (exit code $archpkgs_rc). Press Enter to close the window."',
    "  read -r _ || :",
    "fi",
    'exit "$archpkgs_rc"',
  }, "\n")
end
-- Run shell command strings one after another, stopping at the first failure.
--
-- Used for the index build, where each step writes one file and the next reads
-- it. The alternative — one giant "a && b && c" string — would report a failure
-- without saying which step failed.
--
-- steps: array of shell command strings
-- done:  function(ok, indexOfFailedStep, resultOfFailedStep)
function util.chain(steps, done)
  local i = 0

  local function step()
    i = i + 1
    local command = steps[i]
    if command == nil then
      done(true, nil, nil)
      return
    end
    local accepted = noctalia.runAsync(command, function(result)
      if result.exitCode ~= 0 then
        done(false, i, result)
        return
      end
      step()
    end)
    if not accepted then
      -- The host refused the spawn (too many in flight, shutting down).
      done(false, i, { exitCode = -1, stdout = "", stderr = "command was not accepted" })
    end
  end

  step()
end

-- A shell script that runs argv, captures everything it prints, and leaves the
-- exit status in exitPath for the caller to poll.
--
-- pacman transactions can run for minutes (an AUR build), which is longer than
-- the 60 s ceiling on a runAsync callback, so the transaction is detached and
-- its completion is detected by the exit file instead.
function util.transactionScript(argv, logPath, exitPath)
  return table.concat({
    "rm -f " .. util.shellQuote(exitPath) .. " " .. util.shellQuote(logPath),
    "{ " .. util.commandLine(argv) .. " ; } > " .. util.shellQuote(logPath) .. " 2>&1",
    -- The exit status of a group is that of its last command.
    "echo $? > " .. util.shellQuote(exitPath),
  }, "\n")
end

-- The last few non-empty lines of a log, for a notification body.
function util.tailLines(text, count)
  local lines = {}
  for line in tostring(text or ""):gmatch("[^\n]+") do
    lines[#lines + 1] = line
    if #lines > count then
      table.remove(lines, 1)
    end
  end
  return table.concat(lines, "\n")
end

-- Bytes as a short human string, for the one message that reports a size.
function util.humanSize(bytes)
  bytes = tonumber(bytes) or 0
  if bytes < 1024 then
    return tostring(bytes) .. " B"
  end
  if bytes < 1024 * 1024 then
    return string.format("%.0f KiB", bytes / 1024)
  end
  return string.format("%.1f MiB", bytes / (1024 * 1024))
end

-- Split on runs of whitespace, dropping empties.
function util.words(text)
  local out = {}
  for word in tostring(text or ""):gmatch("%S+") do
    out[#out + 1] = word
  end
  return out
end

return util
