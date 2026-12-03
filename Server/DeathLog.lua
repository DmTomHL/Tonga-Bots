-- Why each side dies (Player:Killed): where the victim and killer were and whether the victim saw it coming; in Rush,
-- by side and distance to the nearest live objective. Uncapped TEST SUMMARY counters and a capped line per death.

local Clock = require('Clock')
local Log = require('Log')
local Stats = require('Stats')
local Perception = require('Combat/Perception')
local GameMode = require('Objectives/GameMode')
local Mcoms = require('Objectives/Mcoms')

local DeathLog = {}

local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Recent friendly casualty spots per team, used by Conquest flanking to steer around active kill zones.
local CASUALTY_WINDOW = 90.0
local CASUALTY_RADIUS = 25.0
local CASUALTY_MAX = 64
local casualties = { [1] = {}, [2] = {} }
local casualtyNext = { [1] = 1, [2] = 1 }

local function noteCasualty(team, position)
    local list = casualties[team]
    if not list then
        return
    end
    local idx = casualtyNext[team]
    list[idx] = { x = position.x, z = position.z, at = Clock.now }
    casualtyNext[team] = idx % CASUALTY_MAX + 1
end

function DeathLog.Reset()
    casualties = { [1] = {}, [2] = {} }
    casualtyNext = { [1] = 1, [2] = 1 }
end

-- Decayed friendly casualty heat around (x, z) for `team` (0 = quiet, >= 1.5 = active kill zone).
function DeathLog.HeatAt(team, x, z)
    local list = casualties[team]
    if not list then
        return 0.0
    end
    local now = Clock.now
    local rSq = CASUALTY_RADIUS * CASUALTY_RADIUS
    local heat = 0.0
    for i = 1, #list do
        local c = list[i]
        local age = now - c.at
        if age >= 0 and age < CASUALTY_WINDOW then
            local dx, dz = x - c.x, z - c.z
            local dSq = dx * dx + dz * dz
            if dSq < rSq then
                local timeW = 1.0 - age / CASUALTY_WINDOW
                local distW = 1.0 - math.sqrt(dSq) / CASUALTY_RADIUS
                heat += timeW * distW
            end
        end
    end
    return heat
end

local getBot = nil -- player -> Bot or nil (BotManager.GetBot)

function DeathLog.Install(findBot)
    getBot = findBot
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- Flat distance to the nearest live Rush objective (arming or defusing interaction enabled) and that objective, or nil.
local function mcomDistance(position)
    local best, nearest = nil, nil
    for _, m in ipairs(Mcoms.List()) do
        if m.enabled then
            local d = flat(m.position, position)
            if not best or d < best then
                best, nearest = d, m
            end
        end
    end
    return best, nearest
end

local function bucket(d)
    if not d then
        return "noMcom"
    end
    return d < 10 and "mcomUnder10" or d < 30 and "mcom10to30" or d < 60 and "mcom30to60" or "mcomOver60"
end

local POSE_NAMES = { [0] = "standing", [1] = "crouched", [2] = "prone" }

function DeathLog.OnKilled(victim, killer, weapon, roadKill, headshot, wasDown)
    if not victim then
        return
    end
    -- (Unknown whether the kill comes on going down or on dying for good, so man-down kills are also counted apart.)
    if wasDown then
        Stats.Add("deathsWhileDown")
    end
    local team = victim.teamId
    local side = "team" .. tostring(team)
    if GameMode.IsRush() then
        local attackerTeam = Mcoms.Teams()
        side = team == attackerTeam and "attacker" or "defender"
    end
    local was = Perception.Last(victim.id)
    local selfKill = killer ~= nil and killer.id == victim.id
    local by = killer and not selfKill and Perception.Last(killer.id) or nil
    Stats.Add("deaths_" .. side)
    -- (Deaths to vehicles, uncapped.)
    if tostring(weapon):sub(1, 4) == "VEH_" then
        Stats.Add("deaths_" .. side .. "_byVehicle")
    end
    if not was then
        return
    end
    noteCasualty(team, was.position)
    local toMcom, nearestMcom = nil, nil
    if GameMode.IsRush() then
        toMcom, nearestMcom = mcomDistance(was.position)
    end
    if toMcom then
        Stats.Add("deaths_" .. side .. "_" .. bucket(toMcom))
    end

    -- The victim's own view of it: was the killer its visible target (a bot only).
    local victimBot = getBot and getBot(victim)
    local saw = nil
    if victimBot and victimBot.combat and by then
        saw = victimBot.combat.targetVisible == true and victimBot.combat.targetId == killer.id
        Stats.Add("deaths_" .. side .. (saw and "_sawKiller" or "_killerUnseen"))
    end

    local killerText = "no killer"
    if by then
        local range = flat(by.position, was.position)
        local above = by.position.y - was.position.y
        -- The killer behind waist-high cover toward the victim (the same 2.5 m waist ray Combat's crouch check uses).
        local dx, dz = was.position.x - by.position.x, was.position.z - by.position.z
        local length = math.max(math.sqrt(dx * dx + dz * dz), 0.01)
        local waist = by.position + vector.create(0, 0.8, 0)
        local covered = RaycastManager:Raycast(waist, waist + vector.create(dx / length * 2.5, 0, dz / length * 2.5), OBSTACLE_FLAGS) ~= nil
        if covered then
            Stats.Add("deaths_" .. side .. "_killerInCover")
        end
        if above > 2 then
            Stats.Add("deaths_" .. side .. "_killerAbove")
        end
        Stats.Add("deaths_" .. side .. "_range" .. Perception.RangeBucket(range))
        -- Where the killer stood against the victim's facing (0 ahead, 180 behind): an unseen killer out of view, or in
        -- front and still not seen.
        local off = nil
        if was.fwdX and range > 0.5 then
            local c = ((by.position.x - was.position.x) * was.fwdX + (by.position.z - was.position.z) * was.fwdZ) / range
            off = math.deg(math.acos(math.clamp(c, -1, 1)))
            if saw == false then
                Stats.Add("deaths_" .. side .. "_unseen" .. (off < 60 and "Ahead" or off < 120 and "Side" or "Behind"))
            end
        end
        killerText = string.format("by %s (team %d) %.0f m away, %.1f m %s, %s%s%s", tostring(killer.name), killer.teamId, range,
            math.abs(above), above >= 0 and "above" or "below", POSE_NAMES[by.pose or 0] or "?", covered and ", behind cover" or "",
            off and string.format(", %.0f deg off its facing", off) or "")
    elseif selfKill then
        killerText = "by itself"
    end
    -- What the victim was doing (a bot: its objective activity, in cover). Capped per live objective, not per round, so
    -- every objective's fight gets logged.
    local doing = ""
    if victimBot and victimBot.objective then
        doing = string.format(" [doing: %s%s]", tostring(victimBot.objective.activity or victimBot.objective.why or "?"),
            victimBot.cover and victimBot.cover.active and ", in cover" or "")
    end
    Log.Limited("death " .. side .. " " .. (nearestMcom and nearestMcom.key or "none"), string.format("DEATH %s %s (team %d, %s%s) at [%.0f, %.0f, %.0f]%s - %s, %s%s%s%s%s",
        side, tostring(victim.name),
        team, wasDown and "man-down, " or "", POSE_NAMES[was.pose or 0] or "?", was.position.x, was.position.y, was.position.z,
        toMcom and string.format(", %.0f m from the MCOM at [%.0f, %.0f]", toMcom, nearestMcom.position.x, nearestMcom.position.z) or "",
        killerText, tostring(weapon),
        headshot and ", headshot" or "", roadKill and ", roadkill" or "",
        saw == nil and "" or saw and ", it saw the killer" or ", killer UNSEEN", doing))
end

return DeathLog
