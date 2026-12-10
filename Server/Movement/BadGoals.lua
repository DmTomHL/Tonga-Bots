-- Goals bots can't reach: no path from a bot on the navmesh, or paths that end within 6 m of it but 2+ m below (a roof).
-- Twice in a row for the same spot (3 m) marks it for 10 minutes; a marked goal is moved toward the bot at its level.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')

local BadGoals = {}

local KEEP = 600.0
local NEAR_FLAT_SQ = 9.0 -- m^2 (3 m horizontal radius)
local NEAR_DY = 2.5 -- m vertical tolerance
local ROOF_BELOW_MIN = 2.0 -- m below goal to classify as unreachable roof/ledge
local ROOF_FINISH_FLAT_SQ = 36.0 -- m^2 (6 m horizontal radius from goal)
local list = {} -- { x, y, z, untilTime, belowY }

-- Bumped on every change of the list (Water.DryGoal's per-bot cache).
BadGoals.version = 0

function BadGoals.Reset()
    list = {}
    BadGoals.version += 1
end

local function near(p)
    local now = Clock.now
    local found = nil
    local pruned = false
    for i = #list, 1, -1 do
        local b = list[i]
        if b.untilTime < now then
            table.remove(list, i)
            pruned = true
        elseif not found and (b.x - p.x) ^ 2 + (b.z - p.z) ^ 2 < NEAR_FLAT_SQ and math.abs(b.y - p.y) < NEAR_DY then
            found = b
        end
    end
    if pruned then
        BadGoals.version += 1
    end
    return found
end
BadGoals.Near = function(p)
    return near(p) ~= nil
end

-- Returns the observed reachable lower-floor elevation for a bad roof/ledge goal near `p`, or nil.
function BadGoals.BelowY(p)
    local b = near(p)
    return b and b.belowY or nil
end

local function note(goal, belowY)
    local before = #list
    for i = #list, 1, -1 do
        if list[i].untilTime < Clock.now then
            table.remove(list, i)
        end
    end
    if #list ~= before then
        BadGoals.version += 1
    end
    for _, b in ipairs(list) do
        if (b.x - goal.x) ^ 2 + (b.z - goal.z) ^ 2 < NEAR_FLAT_SQ and math.abs(b.y - goal.y) < NEAR_DY then
            b.untilTime = Clock.now + KEEP -- (only extended: the cached answers stand - no version bump)
            if belowY and not b.belowY then
                b.belowY = belowY
                BadGoals.version += 1
            end
            return
        end
    end
    if #list < 256 then
        table.insert(list, { x = goal.x, y = goal.y, z = goal.z, untilTime = Clock.now + KEEP, belowY = belowY })
        BadGoals.version += 1
    end
    Stats.Add("badGoals")
end
BadGoals.Note = note -- (Steering: a repeated long stuck within 8 m of the goal)

-- Hooks for a goal that just went on the list from this bot's own path results (Conquest: its flag spot is re-picked).
BadGoals.OnBadGoal = nil

-- A finished path search (state "ready" / "partial" / "failed"). Only goals that stay put go on the list; a moving one
-- (enemy, vehicle, supplier) is remembered per bot for 20 s only (TargetUnreachable).
function BadGoals.OnPathResult(bot, nav, feet, goal, state, waypoints, moving)
    local unreachable, why, belowY = false, nil, nil
    if state == "failed" then
        local onMesh = NavMesh:Snap(feet)
        unreachable = onMesh ~= nil and math.abs(onMesh.y - feet.y) <= 1.5 and (onMesh.x - feet.x) ^ 2 + (onMesh.z - feet.z) ^ 2 <= 1
        why = "no path, twice, from the navmesh"
    elseif #waypoints > 0 then
        local finish = waypoints[#waypoints]
        local below = goal.y - finish.y
        unreachable = (goal.x - finish.x) ^ 2 + (goal.z - finish.z) ^ 2 < ROOF_FINISH_FLAT_SQ and below > ROOF_BELOW_MIN
        if unreachable then
            belowY = finish.y
        end
        why = string.format("paths end %.1f m below it, twice", below)
    end
    local last = nav.unreachable
    if moving then
        -- (Counted to show the moving-goal rule runs.)
        Stats.Add("movingGoalPathResults")
    end
    if not unreachable then
        nav.unreachable = nil
        return
    end
    if moving then
        Stats.Add("movingGoalUnreachable")
    end
    if last and (goal.x - last.x) ^ 2 + (goal.z - last.z) ^ 2 < NEAR_FLAT_SQ and math.abs(goal.y - last.y) < NEAR_DY then
        nav.unreachable = nil
        if moving then
            Stats.Add("unreachableOtherGoals")
            nav.unreachableOther, nav.unreachableOtherAt = goal, Clock.now
            Log.Limited("unreachable other", string.format("%s: goal [%.1f, %.1f, %.1f] is unreachable - %s - a moving goal (enemy / vehicle / supplier): not chased there for 20 s",
                bot.name, goal.x, goal.y, goal.z, why))
            return
        end
        Stats.Add("goalsUnreachableByPath")
        note(goal, belowY)
        Log.Limited("bad goal", string.format("%s: goal [%.1f, %.1f, %.1f] is unreachable - %s - marked for 10 minutes", bot.name,
            goal.x, goal.y, goal.z, why))
        if BadGoals.OnBadGoal then
            BadGoals.OnBadGoal(bot, feet, goal, belowY)
        end
    else
        nav.unreachable = goal
    end
end

-- True if p is where this bot's paths found a moving goal unreachable in the last 20 s (an enemy on a roof):
-- the bot doesn't chase it there.
function BadGoals.TargetUnreachable(bot, p)
    local nav = bot.nav
    local at = nav and nav.unreachableOther
    if not at or Clock.now - nav.unreachableOtherAt >= 20 then
        return false
    end
    if (p.x - at.x) ^ 2 + (p.z - at.z) ^ 2 < 25 and math.abs(p.y - at.y) < 3 then
        Stats.Add("unreachableTargetTicks")
        return true
    end
    return false
end

return BadGoals
