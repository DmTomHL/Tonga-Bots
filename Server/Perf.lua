-- Where the bots' time goes: ms per tick for each part (os.clock), logged every Config.SummaryPeriod as "TEST PERF:"
-- (average, worst tick, share). On a listen server a slow tick is the player's own lag.

local Config = require('../Shared/Config')
local Log = require('Log')

local Perf = {}

local parts = {}   -- name -> { total, worst, tickTotal }
local order = {}
local ticks = 0
local timer = 0.0

local function part(name)
    local p = parts[name]
    if not p then
        p = { total = 0.0, worst = 0.0, tick = 0.0 }
        parts[name] = p
        table.insert(order, name)
    end
    return p
end

-- A start mark for Perf.Stop.
function Perf.Start()
    return os.clock()
end

-- Adds the time since `start` to `name` (this tick).
function Perf.Stop(name, start)
    local p = part(name)
    p.tick += os.clock() - start
end

-- How evenly ticks come (TEST TICKS): wall time between ticks, in buckets. A long gap is a stall; gaps near 0 after it
-- are catch-up ticks, which deliver a human's input in clumps.
local GAP_BUCKETS = { 3, 12, 22, 40, 80 } -- ms upper bounds; the last bucket is everything above
local gapCounts = { 0, 0, 0, 0, 0, 0 }
local lastTickEnd = nil
local worstGap = 0.0

local function noteGap(now)
    if lastTickEnd then
        local gap = (now - lastTickEnd) * 1000
        worstGap = math.max(worstGap, gap)
        local bucket = #GAP_BUCKETS + 1
        for i, bound in ipairs(GAP_BUCKETS) do
            if gap < bound then
                bucket = i
                break
            end
        end
        gapCounts[bucket] += 1
    end
    lastTickEnd = now
end

-- End of a simulation tick: folds this tick in, and logs every Config.SummaryPeriod.
function Perf.EndTick(deltaTime, botCount)
    noteGap(os.clock())
    ticks += 1
    for _, name in ipairs(order) do
        local p = parts[name]
        p.total += p.tick
        p.worst = math.max(p.worst, p.tick)
        p.tick = 0.0
    end
    timer += deltaTime
    if timer < math.max(Config.SummaryPeriod or 60, 1) then
        return
    end
    local whole = parts.total and parts.total.total or 0
    local columns = {}
    for _, name in ipairs(order) do
        local p = parts[name]
        table.insert(columns, string.format("%s %.2f ms avg / %.1f worst (%.0f%%)", name, p.total * 1000 / ticks, p.worst * 1000,
            whole > 0 and p.total * 100 / whole or 0))
    end
    -- (Kept for `!bots perf` / `!bots report`, Report.lua.)
    Perf.last = {
        string.format("TEST PERF: %d bots, %d ticks in %.0f s (%.1f /s) - %s", botCount, ticks, timer, ticks / timer,
            table.concat(columns, ", ")),
        string.format("TEST TICKS: %d bots, gaps between ticks - under 3 ms (back to back) %d, 3-12 ms %d, 12-22 ms %d, 22-40 ms %d, 40-80 ms %d, over 80 ms %d; worst %.1f ms",
            botCount, gapCounts[1], gapCounts[2], gapCounts[3], gapCounts[4], gapCounts[5], gapCounts[6], worstGap),
    }
    Perf.lastTotal = parts.total and { avg = parts.total.total * 1000 / ticks, worst = parts.total.worst * 1000, bots = botCount,
        tickRate = ticks / timer, worstGap = worstGap } or nil
    Log.Info(Perf.last[1])
    Log.Info(Perf.last[2])
    gapCounts, worstGap = { 0, 0, 0, 0, 0, 0 }, 0.0
    parts, order, ticks, timer = {}, {}, 0, 0.0
end

function Perf.Reset()
    parts, order, ticks, timer = {}, {}, 0, 0.0
    gapCounts, worstGap = { 0, 0, 0, 0, 0, 0 }, 0.0
    lastTickEnd = nil
    Perf.last = nil
    Perf.lastTotal = nil
end

return Perf
