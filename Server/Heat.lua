-- Where the soldiers are, in Rush: every soldier's 10 m cell every 2 s, per team and per phase (MCOMs destroyed so far),
-- the busiest cells logged with each TEST SUMMARY.

local Config = require('../Shared/Config')
local Clock = require('Clock')
local Log = require('Log')
local GameMode = require('Objectives/GameMode')
local Mcoms = require('Objectives/Mcoms')
local Perception = require('Combat/Perception')

local Heat = {}

local CELL = 10.0
local PERIOD = 2.0
local TOP = 20

-- DEFENSE report: every 4 s per armed MCOM, the defenders within 120 m by what they did last tick and their mean
-- distance, plus downed defenders and attackers within 25 m.
local DEFENSE_RANGE = 120.0
local DEFENSE_NEAR = 25.0
local DEFENSE_PERIOD = 4.0
local defenseTimer = 0.0
local armedSeen = {} -- MCOM key -> Clock.now it was first seen armed

local counts = {} -- "phase|team" -> { ["x,z"] = samples }
-- What each sampled bot was doing: H holding interact at an MCOM, D defuse run, S stuck 3 times in a row, F enemy in
-- sight, M anything else. "phase|team" -> { ["x,z"] = { M = n, ... } }
local states = {}
local timer = 0.0

function Heat.Reset()
    counts = {}
    states = {}
    timer = 0.0
    defenseTimer = 0.0
    armedSeen = {}
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- What a defender did on its last tick, as a short label: the branch, with the objective's activity (numbers dropped)
-- for the objective branches, and whether a fighting bot was also pushing to the armed MCOM.
local function defenseLabel(bot)
    local label = bot.lastBranch or "?"
    if label == "combat hold" then
        local rush = bot.objective and bot.objective.rush
        return (rush and rush.push) and "fight+push" or "fight"
    end
    if label == "objective" or label == "objective commit" or label == "defuse first" then
        local activity = (bot.lastActivity or ""):match("^[%a ]+") or ""
        activity = activity:gsub("%s+$", "")
        return activity ~= "" and (label .. ": " .. activity) or label
    end
    return label
end

local function defenseReport(alive, byId)
    -- (Mcoms.Teams reads the sides off the MCOMs: the attackers are the team that can arm them.)
    local attackerTeam, defenderTeam = Mcoms.Teams()
    local armed = {}
    for _, m in ipairs(Mcoms.List()) do
        if Mcoms.IsArmed(m, defenderTeam) then
            table.insert(armed, m)
            armedSeen[m.key] = armedSeen[m.key] or Clock.now
        end
    end
    for key in pairs(armedSeen) do
        local still = false
        for _, m in ipairs(armed) do
            still = still or m.key == key
        end
        if not still then
            armedSeen[key] = nil
        end
    end
    for _, m in ipairs(armed) do
        local groups, order, total, attackersNear = {}, {}, 0, 0
        -- Each defender walking in to defuse against its distance 4 s before (within 2 m counts as no change).
        local closer, same, farther, new = 0, 0, 0, 0
        -- The closing ones: mean speed toward the MCOM (m/s) and how many sprint this tick (BFV sprint ~6 m/s, run ~3.5).
        local closingSpeed, sprinting = 0, 0
        -- ...and their ground speed: well above the closing speed means a winding path.
        local groundSpeed = 0
        -- ...and why the ones that didn't close in didn't: their Navigator / steering state.
        local why = {}
        local function noteWhy(bot)
            local nav, steer = bot.nav, bot.steer
            local reason
            if nav and nav.request ~= 0 and #nav.path == 0 then
                reason = "waiting for a path"
            elseif nav and (nav.failed or 0) > 0 then
                reason = "path failed"
            elseif steer and (steer.stuckStreak or 0) > 0 then
                reason = "stuck"
            elseif nav and #nav.path == 0 then
                reason = "no path"
            else
                reason = "on a path"
            end
            why[reason] = (why[reason] or 0) + 1
        end
        for _, soldier in ipairs(alive) do
            local d = flat(soldier.position, m.position)
            if soldier.team == defenderTeam and d < DEFENSE_RANGE then
                local bot = byId[soldier.id]
                local label = bot and defenseLabel(bot) or "human"
                if bot and label:find("to defuse", 1, true) then
                    local last = bot.defenseLast and bot.defenseLast[m.key]
                    if last and Clock.now - last.at < DEFENSE_PERIOD + 1 then
                        if d < last.d - 2 then
                            closer += 1
                            closingSpeed += (last.d - d) / math.max(Clock.now - last.at, 0.1)
                            if last.position then
                                groundSpeed += flat(soldier.position, last.position) / math.max(Clock.now - last.at, 0.1)
                            end
                            if bot.move and bot.move.sprint then
                                sprinting += 1
                            end
                        elseif d > last.d + 2 then
                            farther += 1
                            noteWhy(bot)
                        else
                            same += 1
                            noteWhy(bot)
                        end
                    else
                        new += 1
                    end
                end
                if bot then
                    bot.defenseLast = bot.defenseLast or {}
                    bot.defenseLast[m.key] = { d = d, at = Clock.now, position = soldier.position }
                end
                local g = groups[label]
                if not g then
                    g = { n = 0, distance = 0 }
                    groups[label] = g
                    table.insert(order, label)
                end
                g.n += 1
                g.distance += d
                total += 1
            elseif soldier.team ~= defenderTeam and d < DEFENSE_NEAR then
                attackersNear += 1
            end
        end
        local downedNear = 0
        for _, entry in ipairs(Perception.Downed()) do
            if entry.team == defenderTeam and flat(entry.position, m.position) < DEFENSE_NEAR then
                downedNear += 1
            end
        end
        table.sort(order, function(a, b)
            return groups[a].n > groups[b].n
        end)
        local parts = {}
        for _, label in ipairs(order) do
            local g = groups[label]
            table.insert(parts, string.format("%s %d (%.0f m)", label, g.n, g.distance / g.n))
        end
        local whyParts = {}
        for reason, n in pairs(why) do
            table.insert(whyParts, string.format("%s %d", reason, n))
        end
        table.sort(whyParts)
        Log.Info(string.format("DEFENSE MCOM [%.0f, %.0f] armed %.0f s (defenders team %s, attackers team %s): %d defender(s) within %.0f m - %s; downed defenders within %.0f m %d, attackers within %.0f m %d; to-defuse walkers since the last line: closer %d (%.1f m/s toward it, %.1f m/s over the ground, %d sprinting), no change %d, farther %d, new %d (not closing: %s)",
            m.position.x, m.position.z, Clock.now - armedSeen[m.key], tostring(defenderTeam), tostring(attackerTeam), total,
            DEFENSE_RANGE, table.concat(parts, ", "), DEFENSE_NEAR, downedNear, DEFENSE_NEAR, attackersNear, closer,
            closer > 0 and closingSpeed / closer or 0, closer > 0 and groundSpeed / closer or 0, sprinting, same,
            farther, new, #whyParts > 0 and table.concat(whyParts, ", ") or "-"))
    end
end

local function stateOf(bot, defender)
    local rush = bot.objective and bot.objective.rush
    if rush and (rush.hold or 0) > 0 then
        return "H"
    elseif defender and bot.objective and bot.objective.rushCommitting then
        return "D"
    elseif bot.steer and (bot.steer.stuckStreak or 0) >= 3 then
        return "S"
    elseif bot.combat and bot.combat.targetVisible then
        return "F"
    end
    return "M"
end

-- alive: this tick's soldier snapshot (Perception.Snapshot); bots: the bot list (for what each one is doing).
function Heat.Update(alive, deltaTime, bots)
    timer -= deltaTime
    -- (Airborne too: where the defenders stand round its guns.)
    if timer > 0 or not GameMode.HasPlantObjectives() then
        return
    end
    timer = PERIOD
    local phase = Mcoms.DestroyedCount()
    local attackerTeam = Mcoms.Teams()
    local byId = {}
    for _, bot in ipairs(bots or {}) do
        if bot.player then
            byId[bot.player.id] = bot
        end
    end
    -- Config.TrailLog: every living soldier's position, a "TRAIL <s> phase <p> team <t> x,z ..." line per team (metres).
    local trail = Config.TrailLog and {} or nil
    for _, soldier in ipairs(alive) do
        local p = soldier.position
        if trail then
            local list = trail[soldier.team]
            if not list then
                list = {}
                trail[soldier.team] = list
            end
            table.insert(list, string.format("%d,%d", math.floor(p.x + 0.5), math.floor(p.z + 0.5)))
        end
        local key = phase .. "|" .. soldier.team
        local cells = counts[key]
        if not cells then
            cells = {}
            counts[key] = cells
            states[key] = {}
        end
        local cell = string.format("%d,%d", math.floor(p.x / CELL) * CELL, math.floor(p.z / CELL) * CELL)
        cells[cell] = (cells[cell] or 0) + 1
        local bot = byId[soldier.id]
        if bot then
            local letter = stateOf(bot, soldier.team ~= attackerTeam)
            if trail and letter == "S" then
                -- (stuck 3 times in a row: the trails page's "Stuck" layer, against the BLOCKED spots)
                trail.stuck = trail.stuck or {}
                table.insert(trail.stuck, string.format("%d,%d", math.floor(p.x + 0.5), math.floor(p.z + 0.5)))
            end
            local cellStates = states[key][cell]
            if not cellStates then
                cellStates = {}
                states[key][cell] = cellStates
            end
            cellStates[letter] = (cellStates[letter] or 0) + 1
        end
    end
    for team, list in pairs(trail or {}) do
        if team == "stuck" then
            Log.Info(string.format("TRAILSTUCK %.0f phase %d %s", Clock.now, phase, table.concat(list, " ")))
        else
            Log.Info(string.format("TRAIL %.0f phase %d team %d %s", Clock.now, phase, team, table.concat(list, " ")))
        end
    end
    defenseTimer -= PERIOD
    if defenseTimer <= 0 and GameMode.IsRush() then
        defenseTimer = DEFENSE_PERIOD
        defenseReport(alive, byId)
    end
end

local LETTERS = { "M", "F", "S", "H", "D" }

local function describe(stateCounts)
    local parts = {}
    for _, letter in ipairs(LETTERS) do
        if stateCounts[letter] then
            table.insert(parts, letter .. " " .. stateCounts[letter])
        end
    end
    return table.concat(parts, " ")
end

-- One line per phase and team: its busiest cells (cell x,z = the cell's lower corner) with their samples.
function Heat.Report()
    if not GameMode.HasPlantObjectives() then
        return
    end
    local attackerTeam = Mcoms.Teams()
    local keys = {}
    for key in pairs(counts) do
        table.insert(keys, key)
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
        local list, total = {}, 0
        for cell, n in pairs(counts[key]) do
            table.insert(list, { cell = cell, n = n })
            total += n
        end
        table.sort(list, function(a, b)
            return a.n > b.n
        end)
        local parts = {}
        for i = 1, math.min(TOP, #list) do
            table.insert(parts, string.format("[%s] %d", list[i].cell, list[i].n))
        end
        local phase, team = key:match("^(%d+)|(%d+)$")
        Log.Info(string.format("HEAT phase %s (%s MCOM(s) destroyed) team %s (%s), %d samples: %s", phase, phase, team,
            tonumber(team) == attackerTeam and "attackers" or "defenders", total, table.concat(parts, " ")))
        -- The same phase and team: what the bots were doing, overall and in its 5 busiest cells.
        local all, cellParts = {}, {}
        for _, cellStates in pairs(states[key] or {}) do
            for letter, n in pairs(cellStates) do
                all[letter] = (all[letter] or 0) + n
            end
        end
        for i = 1, math.min(5, #list) do
            local cellStates = states[key] and states[key][list[i].cell]
            if cellStates then
                table.insert(cellParts, string.format("[%s] %s", list[i].cell, describe(cellStates)))
            end
        end
        Log.Info(string.format("HEAT STATES phase %s team %s: all %s | %s", phase, team, describe(all), table.concat(cellParts, " | ")))
    end
end

return Heat
