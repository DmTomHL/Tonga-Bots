-- Load governor: measures what the bots cost (budget Config.BotWorkBudgetMs per second) and scales the costly per-bot
-- work by a load 0..1 that rises fast and eases off slowly:
--   scan interval  0.25 -> 0.6 s  (target re-evaluations)
--   sight checks   4 -> 3 -> 2    per scan (past load 0.3 / 0.6)
--   far thinking   1 -> 2 -> 3    bots more than 150 m from every human think every Nth time (past load 0.4 / 0.7)
--   path searches  1.5 -> 0.5 ms  per 30 Hz tick (NavMesh:SetSearchBudget, scaled to the server's tick)

local Config = require('../Shared/Config')
local Clock = require('Clock')

local Governor = {}

local load = 0.0
local pendingWork, pendingTime, pendingTicks = 0.0, 0.0, 0

-- After a tick: the load follows the greater of bot work over budget and the server falling behind its tick (5% long
-- is none, 35% is full), smoothed every second tick.
function Governor.Update(workSeconds, deltaTime)
    if deltaTime <= 0 then
        return
    end
    pendingWork, pendingTime, pendingTicks = pendingWork + workSeconds, pendingTime + deltaTime, pendingTicks + 1
    if pendingTicks < 2 then
        return
    end
    local msPerSecond = pendingWork * 1000 / pendingTime
    local budget = Config.BotWorkBudgetMs
    local botPressure = (budget and budget > 0) and math.clamp((msPerSecond - budget) / budget, 0, 1) or 0
    local tickRate = math.max(Clock.TickRate(), 1)
    local tickPressure = math.clamp((pendingTime / pendingTicks * tickRate - 1.05) / 0.3, 0, 1)
    pendingWork, pendingTime, pendingTicks = 0.0, 0.0, 0
    local target = math.max(botPressure, tickPressure)
    load += (target - load) * (target > load and 0.3 or 0.02)
    -- Path search time per tick: 1.5 -> 0.5 ms per 30 Hz tick, the same per second at any tick rate (nominal dt, not hitch dt).
    NavMesh:SetSearchBudget((1.5 - 1.0 * load) * (30 / tickRate))
end

function Governor.Load()
    return load
end

function Governor.ScanInterval()
    return 0.25 + 0.35 * load
end

function Governor.LosChecks()
    return load > 0.6 and 2 or load > 0.3 and 3 or 4
end

function Governor.FarThinkEvery()
    return load > 0.7 and 3 or load > 0.4 and 2 or 1
end

function Governor.Reset()
    load = 0.0
    pendingWork, pendingTime, pendingTicks = 0.0, 0.0, 0
end

return Governor
