-- Uncapped counters for the TEST SUMMARY line BotManager logs every Config.SummaryPeriod seconds: totals for a whole
-- round, where the per-event log lines stop after Config.LogLimit.

local Stats = {
    counts = {},
}

function Stats.Add(name, amount)
    Stats.counts[name] = (Stats.counts[name] or 0) + (amount or 1)
end

-- A new level: the totals start again, so each level's TEST SUMMARY is its own round.
function Stats.Reset()
    Stats.counts = {}
end

function Stats.Get(name)
    return Stats.counts[name] or 0
end

-- "name value" pairs in a fixed order, then any other counter alphabetically.
function Stats.Summary(order)
    local parts, seen = {}, {}
    for _, name in ipairs(order) do
        seen[name] = true
        table.insert(parts, string.format("%s %s", name, tostring(Stats.Get(name))))
    end
    local rest = {}
    for name in pairs(Stats.counts) do
        if not seen[name] then
            table.insert(rest, name)
        end
    end
    table.sort(rest)
    for _, name in ipairs(rest) do
        table.insert(parts, string.format("%s %s", name, tostring(Stats.counts[name])))
    end
    return table.concat(parts, ", ")
end

return Stats
