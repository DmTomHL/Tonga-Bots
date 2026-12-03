-- Counts bots' hits on armour. A bot's last anti-tank shot is kept for SHOT_WINDOW; vehicle damage from that bot inside the
-- window is a hit for it (counted once). Damage with no shot but one of the bot's AT mines nearby is a mine hit.
-- Bullets, damage under 5 and vehicles with the shooter's team aboard don't count. The damage itself is the game's.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')

local ArmourHits = {}

local SHOT_WINDOW = 8.0 -- rocket flight to 150 m with room to spare
local MINE_RADIUS = 6.0

local shots = {}      -- player id -> { kind, at, confirmed, damage, target }
local getBot = nil

function ArmourHits.Install(botOf)
    getBot = botOf
end

function ArmourHits.Reset()
    shots = {}
end

-- A bot sent kind ("rocket", "AT grenade", "lunge mine", "tank shell") at a vehicle (its type, for the log).
function ArmourHits.NoteShot(bot, kind, target)
    shots[bot.player.id] = { kind = kind, at = Clock.now, confirmed = false, damage = 0, target = target, name = bot.name }
end

local function shortType(vehicle)
    return (tostring(vehicle.controllableType)):match("[^/]+$") or "?"
end

-- Vehicle:Damage(vehicle, damage, giver, isBullet, position).
function ArmourHits.OnVehicleDamage(vehicle, damage, giver, isBullet, position)
    if not vehicle or not giver or isBullet or damage < 5 or not getBot or not getBot(giver) then
        return
    end
    local known = Vehicles.Find(vehicle.uniqueId)
    if known and known.crewTeam == giver.teamId then
        return -- (the shooter's own team aboard)
    end
    local shot = shots[giver.id]
    if shot and Clock.now - shot.at < SHOT_WINDOW then
        shot.damage += damage
        Stats.Add("armourDamage", damage)
        if not shot.confirmed then
            shot.confirmed = true
            Stats.Add("armourHits")
            Stats.Add("armourHits_" .. shot.kind:gsub(" ", ""))
            Stats.Add("armourHits_team" .. giver.teamId)
            Log.Limited("armour hit", string.format("%s's %s hit %s for %.0f (%.1f s after the shot)", shot.name, shot.kind,
                shortType(vehicle), damage, Clock.now - shot.at))
        end
        return
    end
    local mine = Vehicles.MineNear(giver.name, position, MINE_RADIUS)
    if mine then
        Stats.Add("armourDamage", damage)
        if not mine.hit then
            mine.hit = true
            Stats.Add("armourHits")
            Stats.Add("armourHits_ATmine")
            Log.Limited("armour hit", string.format("%s's AT mine hit %s for %.0f (placed %.0f s ago)", giver.name, shortType(vehicle),
                damage, Clock.now - mine.at))
        end
    end
end

return ArmourHits
