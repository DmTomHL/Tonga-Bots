-- The team director, once a second: which flag each bot goes for, so a team spreads over the flags, guards up to a
-- third of its bots on held flags, and keeps attackers on a flag while they make progress. Applied via Conquest.Choose.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')
local Perception = require('../Combat/Perception')
local Vehicles = require('../Vehicles')

local Director = {}

local PERIOD = 1.0
local LOG_PERIOD = 30.0

local timer = 0.0
local logTimer = 0.0

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function clearAll(bots)
    for _, bot in ipairs(bots) do
        if bot.objective then
            bot.objective.directorKey = nil
        end
    end
end

local function updateTeam(team, units, objectives, logNow)
    local nf = #objectives
    local counts, guards = {}, {}
    local hostile = 0
    for f = 1, nf do
        counts[f], guards[f] = 0, 0
        if not Points.Secured(objectives[f], team) then
            hostile += 1
        end
    end
    local function indexOf(key)
        for f = 1, nf do
            if objectives[f].key == key then
                return f
            end
        end
        return nil
    end
    local function held(f)
        return Points.Secured(objectives[f], team)
    end
    local function contested(f)
        return objectives[f].contested
    end
    local function guardCap(f)
        local cap = objectives[f].maxCapture
        return contested(f) and math.max(cap, 6) or math.min(cap, 4)
    end
    local n = #units

    if hostile == 0 then
        -- Everything held: patrol, spread evenly (the nearest flag with the fewest so far).
        for _, u in ipairs(units) do
            local o = u.bot.objective
            local keep = indexOf(o.directorKey)
            local best, bestScore = 1, math.huge
            for f = 1, nf do
                local score = flat(objectives[f].position, u.position) + counts[f] * 200 - (f == keep and 60 or 0)
                if score < bestScore then
                    best, bestScore = f, score
                end
            end
            o.directorKey = objectives[best].key
            o.directorRole = 3
            counts[best] += 1
        end
    else
        -- Guards: keep posted guards on flags still held (within the caps), then fill contested / nearby held flags.
        local budget = math.min(n // 3, n - 1)
        for _, u in ipairs(units) do
            local o = u.bot.objective
            local f = indexOf(o.directorKey)
            if budget > 0 and o.directorRole == 2 and f and held(f) and guards[f] < guardCap(f) then
                u.used = true
                guards[f] += 1
                counts[f] += 1
                budget -= 1
            end
        end
        while budget > 0 do
            local bestUnit, bestFlag, bestScore = nil, nil, math.huge
            for f = 1, nf do
                if held(f) and guards[f] < guardCap(f) then
                    for _, u in ipairs(units) do
                        if not u.used then
                            local d = flat(objectives[f].position, u.position)
                            if d <= 150 then
                                local score = d - (guards[f] > 0 and 250 or 0) - (contested(f) and 300 or 0)
                                if score < bestScore then
                                    bestUnit, bestFlag, bestScore = u, f, score
                                end
                            end
                        end
                    end
                end
            end
            if not bestUnit then
                break
            end
            bestUnit.used = true
            bestUnit.bot.objective.directorKey = objectives[bestFlag].key
            bestUnit.bot.objective.directorRole = 2
            guards[bestFlag] += 1
            counts[bestFlag] += 1
            budget -= 1
        end
        -- Attackers: commitment first (closing in, or inside), within the share.
        local attackers = 0
        for _, u in ipairs(units) do
            attackers += u.used and 0 or 1
        end
        local share = (attackers + hostile - 1) // hostile + 1
        local squadFlag = {} -- squadId -> preferred hostile flag index (keeps bot fireteams pushing together)
        for _, u in ipairs(units) do
            if not u.used then
                local o = u.bot.objective
                local f = indexOf(o.directorKey)
                if f and o.directorRole == 1 and not held(f) then
                    local d = flat(objectives[f].position, u.position)
                    if d < o.directorBest - 10 then
                        o.directorBest = d
                        o.directorProgressAt = Clock.now
                    end
                    local inside = Points.IsInside(objectives[f], u.bot.player)
                    if inside and not o.directorArrivedAt then
                        o.directorArrivedAt = Clock.now
                    elseif not inside then
                        o.directorArrivedAt = nil
                    end
                    local progressing = Clock.now - o.directorProgressAt < 45
                    if counts[f] < share and (hostile == 1 or progressing or inside) then
                        u.used = true
                        counts[f] += 1
                        local sq = u.bot.player.squadId or 0
                        if sq >= 1 and not squadFlag[sq] then
                            squadFlag[sq] = f
                        end
                    end
                end
            end
        end
        -- The rest: uncovered hostile flags first, then reinforce; contested, neutral and recently lost flags first.
        for _, u in ipairs(units) do
            if not u.used then
                local o = u.bot.objective
                local sq = u.bot.player.squadId or 0
                local mateFlag = sq >= 1 and squadFlag[sq] or nil
                -- An attacker here was not kept on its flag (no progress for 45 s, or over the share): somewhere else.
                local previous = (o.directorRole == 1 and hostile > 1) and indexOf(o.directorKey) or nil
                local uncovered = false
                for f = 1, nf do
                    uncovered = uncovered or (not held(f) and counts[f] == 0 and f ~= previous)
                end
                local best, bestScore = nil, math.huge
                for f = 1, nf do
                    if not held(f) and f ~= previous and not (uncovered and counts[f] > 0) and counts[f] < share then
                        local retake = Points.RecentlyLost(objectives[f], team)
                        local score = flat(objectives[f].position, u.position) + counts[f] * (retake and 700 or 1400)
                        score -= contested(f) and 350 or 0
                        score -= objectives[f].team == 0 and 250 or 0
                        score -= retake and 600 or 0
                        score -= (mateFlag == f) and 180 or 0
                        if score < bestScore then
                            best, bestScore = f, score
                        end
                    end
                end
                if not best then
                    -- Every share full: the nearest hostile flag.
                    for f = 1, nf do
                        if not held(f) and (not best or flat(objectives[f].position, u.position) < flat(objectives[best].position, u.position)) then
                            best = f
                        end
                    end
                end
                if best then
                    if o.directorKey ~= objectives[best].key or o.directorRole ~= 1 then
                        o.directorKey = objectives[best].key
                        o.directorRole = 1
                        o.directorBest = flat(objectives[best].position, u.position)
                        o.directorProgressAt = Clock.now
                        o.directorArrivedAt = nil
                        Stats.Add("directorAssignments")
                    end
                    u.used = true
                    counts[best] += 1
                    if sq >= 1 and not squadFlag[sq] then
                        squadFlag[sq] = best
                    end
                end
            end
        end
    end
    -- Guards defend; the director's word replaces the bot's own garrison draw.
    for _, u in ipairs(units) do
        u.bot.objective.defenderRole = u.bot.objective.directorRole == 2
    end
    if logNow then
        local split = {}
        for f = 1, nf do
            local p = objectives[f]
            local state = held(f) and "held" or p.team == 0 and "neutral" or "enemy"
            if contested(f) then
                state ..= ",contested"
            end
            if Points.RecentlyLost(p, team) then
                state ..= ",lost"
            end
            table.insert(split, string.format("%s(%s)=%d%s", p.name, state, counts[f], guards[f] > 0 and ("/" .. guards[f] .. "g") or ""))
        end
        Log.Limited("director", string.format("director: team %d %d bots, %d to take - %s", team, n, hostile, table.concat(split, " ")))
    end
end

-- Once per simulation tick; runs every PERIOD. bots: the bot list; alive: this tick's soldier snapshot (positions).
function Director.Update(bots, deltaTime, alive)
    timer -= deltaTime
    logTimer -= deltaTime
    if timer > 0 then
        return
    end
    timer = PERIOD
    local objectives = {}
    for _, p in ipairs(Points.List()) do
        if Points.IsCapturable(p) and not Points.IsBase(p) then
            table.insert(objectives, p)
        end
    end
    if #objectives == 0 then
        for _, p in ipairs(Points.List()) do
            if Points.IsStaging(p) then
                table.insert(objectives, p)
            end
        end
    end
    if #objectives == 0 then
        clearAll(bots)
        return
    end
    local logNow = logTimer <= 0
    if logNow then
        logTimer = LOG_PERIOD
    end
    for team = 1, 2 do
        local units = {}
        for _, bot in ipairs(bots) do
            if bot.objective and bot.player.teamId == team then
                local entry = Perception.Find(alive, bot.player.id)
                -- (Crews too, so tank drivers get a director flag.)
                local position = entry and entry.position or Vehicles.CrewPosition(bot)
                if position then
                    table.insert(units, { bot = bot, position = position, used = false })
                else
                    bot.objective.directorKey = nil
                end
            end
        end
        if #units > 0 then
            updateTeam(team, units, objectives, logNow)
        end
    end
end

return Director
