-- Sector modes (Breakthrough, Frontlines, Rush): the game's fall-back order, where a fallen sector's losers go, and
-- sector-dependent spawn rules. The attack / defend split comes from the flags (Points.lua).

local Log = require('../Log')
local Stats = require('../Stats')
local Navigator = require('../Movement/Navigator')
local GameMode = require('GameMode')
local Points = require('Points')
local Mcoms = require('Mcoms')

local Sectors = {}

-- Seconds between retreat checks (every tick costs too much).
local RETREAT_CHECK = 0.5

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- True while a sector-mode bot is on the game's retreat list or already outside its combat area.
function Sectors.MustRetreat(bot)
    local o = bot.objective
    return GameMode.HasSectors() and o ~= nil and (o.retreating == true or o.outside == true)
end

-- Pick the safest retreat destination inside this team's combat area:
-- 1) active next-sector (staging) or capturable non-base flag (never a fallen enemy flag from the lost sector),
-- 2) own-held flag / base, or a live Rush MCOM inside the combat area,
-- 3) any remaining capture point inside the combat area.
local function pickRetreatDestination(feet, team)
    local best1, flag1 = math.huge, nil
    local best2, flag2 = math.huge, nil
    local best3, flag3 = math.huge, nil
    for _, p in ipairs(Points.List()) do
        if not Game:IsOutsideCombatArea(p.position, team) then
            local d = flat(p.position, feet)
            local activeNext = Points.IsStaging(p) or (Points.IsCapturable(p) and not Points.IsBase(p))
            if activeNext then
                if d < best1 then
                    best1, flag1 = d, p.position
                end
            elseif p.team == team then
                if d < best2 then
                    best2, flag2 = d, p.position
                end
            elseif d < best3 then
                best3, flag3 = d, p.position
            end
        end
    end
    if flag1 then
        return flag1, best1
    end
    if GameMode.HasPlantObjectives() then
        for _, m in ipairs(Mcoms.List()) do
            if m.kind == 1 and not m.destroyed and not Game:IsOutsideCombatArea(m.position, team) then
                local d = flat(m.position, feet)
                if d < best2 then
                    best2, flag2 = d, m.position
                end
            end
        end
    end
    if flag2 then
        return flag2, best2
    end
    return flag3, best3
end

-- The game's own "fall back" order for this bot (player.isRetreating, the HUD warning after a sector falls).
-- Sets and returns bot.objective.retreating.
function Sectors.NoteRetreat(bot, deltaTime)
    local o = bot.objective
    o.retreatTimer -= deltaTime
    if o.retreatTimer > 0 then
        return o.retreating
    end
    o.retreatTimer = RETREAT_CHECK
    local retreating = GameMode.HasSectors() and bot.player.isRetreating == true
    if retreating ~= o.retreating then
        o.retreating = retreating
        if retreating then
            Stats.Add("nativeRetreats")
        end
        Log.Limited("retreat", string.format("%s (team %d) %s the game's retreat list", bot.name, bot.player.teamId,
            retreating and "is ON" or "left"))
    end
    return retreating
end

-- On the retreat list or outside the combat area (the game drops bots from the list too early): head 8 m inside the
-- area, toward the nearest capture point inside. True while it drives the bot.
function Sectors.UpdateRetreat(bot, transform, deltaTime)
    local o = bot.objective
    local feet = transform.trans
    local team = bot.player.teamId
    o.outsideTimer = (o.outsideTimer or 0) - deltaTime
    if o.outsideTimer <= 0 then
        o.outsideTimer = RETREAT_CHECK
        o.outside = Game:IsOutsideCombatArea(feet, team)
    end
    if not o.retreating and not o.outside then
        o.retreatTo = nil
        return false
    end
    o.retreatPickTimer -= deltaTime
    if o.retreatPickTimer <= 0 or not o.retreatTo then
        o.retreatPickTimer = 3.0
        o.retreatTo = nil
        local flag, best = pickRetreatDestination(feet, team)
        o.retreatTo = flag
        -- Only cut short 8 m past the border when already outside the combat area (urgent re-entry).
        -- While still inside the fallen sector during the retreat grace window, keep running all the way to the next
        -- sector's flag so the defender isn't left stranded when the combat area shrinks.
        if o.outside and flag and best > 1 then
            local dx, dz = (flag.x - feet.x) / best, (flag.z - feet.z) / best
            for t = 5, best, 5 do
                local at = vector.create(feet.x + dx * t, feet.y, feet.z + dz * t)
                if not Game:IsOutsideCombatArea(at, team) then
                    local inside = math.min(t + 8, best)
                    local spot = vector.create(feet.x + dx * inside, feet.y, feet.z + dz * inside)
                    o.retreatTo = NavMesh:Snap(spot) or spot -- (the ground there, not the flag's height)
                    best = inside
                    break
                end
            end
        end
        if o.retreatTo then
            Stats.Add(o.retreating and "retreatPicks" or "outsideRetreatPicks")
            Log.Limited("retreat pick", string.format("%s %s - into its combat area at [%.0f, %.0f] %.0f m away",
                bot.name, o.retreating and "retreating" or "outside its combat area", o.retreatTo.x, o.retreatTo.z, best))
        else
            Log.Limited("retreat none", string.format("%s is retreating but no flag of %d is inside its combat area", bot.name, #Points.List()))
        end
    end
    if not o.retreatTo then
        return false
    end
    local d = flat(o.retreatTo, feet)
    local arrive = o.outside and 8 or 12
    if d <= arrive then
        return false -- there: the flag logic takes over
    end
    o.why = "the game's fall-back order"
    o.activity = string.format("retreating (%.0f m to go)", d)
    Stats.Add("retreatTicks")
    Navigator.NavigateTo(bot, transform, o.retreatTo, deltaTime, true)
    return true
end

-- Breakthrough's first sector: defenders deploy at their flags only, no squad spawns. Keyed on the defending team,
-- not on who holds a flag right now.
function Sectors.IsFirstSectorDefender(teamId)
    return GameMode.Current() == "Breakthrough" and Points.SectorFalls() == 0 and Points.DefenderTeam() ~= 0
        and teamId == Points.DefenderTeam()
end

return Sectors
