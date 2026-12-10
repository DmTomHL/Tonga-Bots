-- Sector modes (Breakthrough, Frontlines, Rush): the game's fall-back order, where a fallen sector's losers go, and
-- sector-dependent spawn rules. The attack / defend split comes from the flags (Points.lua).

local Log = require('../Log')
local Stats = require('../Stats')
local Navigator = require('../Movement/Navigator')
local GameMode = require('GameMode')
local Points = require('Points')

local Sectors = {}

-- Seconds between retreat checks (every tick costs too much).
local RETREAT_CHECK = 0.5

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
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

local function snapPoint(p)
    local snapped = NavMesh:Snap(p)
    if snapped then
        return snapped
    end
    for drop = 4, 12, 4 do
        snapped = NavMesh:Snap(vector.create(p.x, p.y - drop, p.z))
        if snapped then
            return snapped
        end
    end
    return p
end

-- Pick a valid retreat destination inside `team`'s combat area: prefer active capturable/staging flags (own team first),
-- then own HQ base, then any enabled flag as a last resort — never fallen/disabled sector flags when next-sector flags exist.
local function pickRetreatFlag(feet, team)
    local bestOwn, bestOwnD = nil, math.huge
    local bestActive, bestActiveD = nil, math.huge
    local bestBase, bestBaseD = nil, math.huge
    local bestAny, bestAnyD = nil, math.huge
    for _, p in ipairs(Points.List()) do
        if p.position and not Game:IsOutsideCombatArea(p.position, team) then
            local d = flat(p.position, feet)
            if (Points.IsCapturable(p) or Points.IsStaging(p)) and not Points.IsBase(p) then
                if p.team == team and d < bestOwnD then
                    bestOwn, bestOwnD = p.position, d
                end
                if d < bestActiveD then
                    bestActive, bestActiveD = p.position, d
                end
            elseif Points.IsBase(p) and p.team == team then
                if d < bestBaseD then
                    bestBase, bestBaseD = p.position, d
                end
            elseif p.enabled and d < bestAnyD then
                bestAny, bestAnyD = p.position, d
            end
        end
    end
    if bestOwn then
        return bestOwn, bestOwnD
    elseif bestActive then
        return bestActive, bestActiveD
    elseif bestBase then
        return bestBase, bestBaseD
    end
    return bestAny, bestAnyD
end

-- On the retreat list or outside the combat area (the game drops bots from the list too early): during the fall-back
-- grace period head straight to the next sector's flag; when simply outside bounds head 8 m inside toward a valid flag.
-- True while it drives the bot.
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
        local flag, best = pickRetreatFlag(feet, team)
        if flag then
            if o.retreating then
                -- Fall-back order (often while old sector is still in bounds): run all the way to the next-sector flag.
                o.retreatTo = snapPoint(flag)
            elseif best > 1 then
                -- Outside combat area without an active fall-back order: step 8 m back inside toward the picked flag.
                o.retreatTo = snapPoint(flag)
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
            else
                o.retreatTo = snapPoint(flag)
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
    if d <= 8 then
        -- There (or still outside bounds: Bounds.SteerBack / flag logic take over). retreatTo is kept: clearing it
        -- re-picked the flag (area checks, staging loop, navmesh snaps) every tick for every bot standing there.
        return false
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
