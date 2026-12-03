-- Log lines with a per-kind limit, so an event that repeats every tick stays readable in the TONGA log.
-- With Config.DebugLog off only Notice / Warn are printed; Info / Limited go to a recent-lines buffer for `!bots report`.

local Config = require('../Shared/Config')
local Clock = require('Clock')

local Log = {}

local counts = {}

local RECENT_LINES = 2000 -- (400 held only the last ~30 s with 32 bots)
local recent = {}       -- ring of "[t] message" lines
local recentNext = 1
local recentKindAt = {} -- kind -> Clock.now of its last buffered line

local function remember(message)
    recent[recentNext] = string.format("[%7.1f] %s", Clock.now, message)
    recentNext = recentNext % RECENT_LINES + 1
end

-- Always logged: what a server host needs (loaded, bots added, humans joining, rounds).
-- (TONGA puts "[Tonga-Bots]" in front of a plugin's print lines itself.)
function Log.Notice(message)
    remember(message)
    print("info", message)
end

function Log.Warn(message)
    remember("WARN " .. message)
    print("warn", message)
end

-- Debug and test lines: logged only with Config.DebugLog.
function Log.Info(message)
    remember(message)
    if Config.DebugLog then
        print("info", message)
    end
end

-- Logs message under kind until kind has logged Config.LogLimit lines. Without Config.DebugLog, the buffer keeps one
-- line a second per kind instead (no limit), so a report made late in a round still has its recent events.
function Log.Limited(kind, message)
    if not Config.DebugLog then
        if Clock.now - (recentKindAt[kind] or -1) >= 1.0 then
            recentKindAt[kind] = Clock.now
            remember(message)
        end
        return
    end
    local count = counts[kind] or 0
    if count >= Config.LogLimit then
        return
    end
    counts[kind] = count + 1
    Log.Info(message .. (count + 1 == Config.LogLimit and " (further '" .. kind .. "' lines suppressed)" or ""))
end

-- The buffered lines, oldest first.
function Log.Recent()
    local lines = {}
    for k = 0, RECENT_LINES - 1 do
        local line = recent[(recentNext - 1 + k) % RECENT_LINES + 1]
        if line then
            table.insert(lines, line)
        end
    end
    return lines
end

-- A new level: every kind logs again (each level of a test rotation gets its own event lines).
function Log.ResetLimits()
    counts = {}
    recentKindAt = {}
end

return Log
