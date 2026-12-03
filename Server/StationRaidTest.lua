-- Station destroy / rebuild test (Config.StationRaidTest): every INTERVAL s a bot with a rocket launcher is put near an
-- enemy-held finished station and fires up to MAX_ROCKETS at it. Each hit station is then watched, and the time until
-- the holders' builder (Objectives/Fortify.lua) finishes it again is logged ("station raid:").

local Config = require('../Shared/Config')
local Clock = require('Clock')
local Log = require('Log')
local Stats = require('Stats')
local BotManager = require('BotManager')
local Navigator = require('Movement/Navigator')
local Aiming = require('Combat/Aiming')
local Perception = require('Combat/Perception')
local Weapon = require('Combat/Weapon')
local AntiTank = require('Combat/AntiTank')
local Points = require('Objectives/Points')
local Build = require('Objectives/Build')

local StationRaidTest = {}

local FIRST = 60.0
local INTERVAL = 60.0
local STAND_DISTANCE = 12.0  -- (from 20 m the rockets rarely hit)
local STATION_RANGE = 60.0
local MAX_ROCKETS = 3
local TRY_TIME = 25.0        -- the whole raid at most
local WATCH_TIME = 180.0     -- a hit station is watched this long for its rebuild
local GADGET_SLOTS = { 2, 5 }

local SIGHT_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

local timer = FIRST
local running = nil
local watched = {}   -- { entity, category, flag, team (the holder), hitAt, healthAfter, logged }
local tried = {}     -- station uniqueId -> true

function StationRaidTest.Reset()
    timer, running, watched, tried = FIRST, nil, {}, {}
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function launcherSlot(bot)
    for _, slot in ipairs(GADGET_SLOTS) do
        local name = bot.loadoutNames and bot.loadoutNames[slot]
        -- (Rocket launchers only: AT / flare pistol grenades don't damage a station.)
        if name and AntiTank.IsLauncher(name) and not name:find("Pistol", 1, true) then
            return slot
        end
    end
    return nil
end

-- Finished stations by a flag a team holds: { entity, category, flag, holder }.
local function stations()
    local flags = {}
    for _, p in ipairs(Points.List()) do
        if not Points.IsBase(p) and p.team ~= 0 and Points.Secured(p, p.team) then
            table.insert(flags, p)
        end
    end
    local list = {}
    local iterator = EntityManager:GetIterator("ServerReconstructionEntity")
    local entity = iterator:Next()
    while entity do
        local piece = ReconstructionEntity(entity)
        local transform = piece and piece.transform
        if transform and piece.isConstructed and piece.data and piece.data:Is("ReconstructionEntityData") then
            local category = Build.Category(ReconstructionEntityData(piece.data))
            if Build.SUPPLY_PRIORITY[category] then
                for _, p in ipairs(flags) do
                    if flat(transform.trans, p.position) <= STATION_RANGE then
                        table.insert(list, { entity = piece, category = category, flag = p, holder = p.team })
                        break
                    end
                end
            end
        end
        entity = iterator:Next()
    end
    return list
end

-- A navmesh spot STAND_DISTANCE from the station with a clear line from the eye to it, inside the raider's area.
local function standSpot(at, team)
    for k = 0, 15 do
        local bearing = k * math.pi / 8
        local p = vector.create(at.x + math.cos(bearing) * STAND_DISTANCE, at.y, at.z + math.sin(bearing) * STAND_DISTANCE)
        local snapped = NavMesh:Snap(p + vector.create(0, 1.0, 0))
        if snapped and math.abs(snapped.y - at.y) < 4 and flat(snapped, p) < 2 and not Game:IsOutsideCombatArea(snapped, team)
            and RaycastManager:Raycast(snapped + vector.create(0, 1.6, 0), at + vector.create(0, 0.8, 0), SIGHT_FLAGS, 0.95) == nil then
            return snapped
        end
    end
    return nil
end

local function finish(test, why)
    local bot = test.bot
    local e = test.station.entity
    local after = e.isValid and (e.currentHealth or 0) or -1
    local hit = after >= 0 and after < test.before - 0.01
    Stats.Add(hit and "stationRaidHits" or "stationRaidMisses")
    Log.Info(string.format("station raid: %s (team %d) at the %s %d by flag %s (team %d's) -> %s (%s): health %.0f -> %.0f of %.0f, %d rocket(s) left the tube, constructed %s, build-locked %s",
        bot.name, bot.player.teamId, test.station.category, test.id, test.station.flag.name, test.station.holder,
        hit and "HIT" or "no damage", why, test.before, after, e.isValid and e.maxHealth or -1, test.rockets,
        tostring(e.isValid and e.isConstructed), tostring(e.isValid and e.isBuildLocked)))
    if hit then
        table.insert(watched, { entity = e, id = test.id, category = test.station.category, flag = test.station.flag,
            team = test.station.holder, hitAt = Clock.now, healthAfter = after, lowest = after })
    end
    bot.buildTest = nil
    bot.passive = false
    bot.order = test.previousOrder
    bot.action.selectWeapon = 1
    Navigator.Reset(bot)
end

-- Bot:Update hands the raider here every tick (bot.buildTest.drive - the build test's hook), then applies its input.
local function drive(bot, soldier, transform, deltaTime)
    local test = bot.buildTest
    test.elapsed += deltaTime
    local e = test.station.entity
    if not e.isValid then
        finish(test, "the station went away")
        return
    end
    local health = e.currentHealth or 0
    if health < test.before - 0.01 and test.rockets > 0 and test.elapsed > test.lastFire + 1.5 then
        finish(test, "damaged")
        return
    end
    if test.elapsed > TRY_TIME or test.rockets >= MAX_ROCKETS and test.elapsed > test.lastFire + 2.0 then
        finish(test, test.elapsed > TRY_TIME and string.format("%.0f s", TRY_TIME) or string.format("%d rockets", MAX_ROCKETS))
        return
    end
    local feet = transform.trans
    local forward = transform.forward
    local me = { feet = feet, eyeHeight = Perception.EyeHeight(0), fwdX = forward.x, fwdZ = forward.z }
    local base = e.transform and e.transform.trans or test.station.position
    local slot = test.slot
    -- The launcher's own missile flown to the station, 0.6 m over its base (AntiTank's rocket aim); straight at it
    -- while the missile can't be read.
    if test.missile == nil then
        test.missile = AntiTank.ReadMissile(soldier, slot) or false
    end
    local tx, tz = base.x - feet.x, base.z - feet.z
    local height = base.y + 0.6 - (feet.y + Perception.EyeHeight(0))
    local distance = math.max(math.sqrt(tx * tx + tz * tz), 0.5)
    local pitch = test.missile and AntiTank.MissilePitch(test.missile, distance, height) or math.atan2(height, distance)
    local facing = AntiTank.Face(bot, me, tx, tz, Aiming.PITCH_SIGN * pitch, 1.5, deltaTime)
    local weapons = soldier.weaponsComponent
    local inHand = weapons and weapons.currentWeaponSlot == slot
    if not inHand then
        test.inHandAt = nil
        local tap = math.fmod(test.elapsed, 0.5) < 0.15
        bot.action.gadget1, bot.action.gadget2 = tap and slot <= 2, tap and slot > 2
        return
    end
    test.inHandAt = test.inHandAt or test.elapsed
    local launcher = weapons.weapons and weapons.weapons[slot + 1]
    local loaded = launcher and (launcher.primaryAmmo or 0) > 0 and launcher.isReloading ~= true
    local drawn = launcher and launcher.weaponState and launcher.weaponState > Weapon.STATE_ALT_DEPLOY
    local ready = drawn and test.elapsed > test.inHandAt + 0.5
    bot.action.reload = ready and not loaded and math.fmod(test.elapsed, 0.5) < 0.15
    bot.action.zoom = ready and loaded
    -- A press once the sights are up (1 s in hand), loaded; the count read 0.8 s later says whether it left the tube.
    if test.pressAt and test.elapsed > test.pressAt + 0.8 then
        local now = Weapon.SlotRounds(soldier, slot)
        if now >= 0 and test.countBefore >= 0 and now < test.countBefore then
            test.rockets += 1
            test.lastFire = test.elapsed
            Stats.Add("stationRaidRockets")
        end
        test.pressAt = nil
    end
    if not test.pressAt and ready and loaded and facing > 0.995 and test.elapsed > test.inHandAt + 1.0 and test.elapsed > test.lastFire + 2.0
        and test.rockets < MAX_ROCKETS then
        test.pressAt = test.elapsed
        test.countBefore = Weapon.SlotRounds(soldier, slot)
    end
    bot.action.fire = test.pressAt ~= nil and test.elapsed < test.pressAt + 0.15
end

-- The hit stations: rebuilt (finished again) or not within WATCH_TIME.
local function watch()
    local keep = {}
    for _, w in ipairs(watched) do
        local e = w.entity
        if not e.isValid then
            Log.Info(string.format("station raid: the %s %d by flag %s went away (%.0f s after the hit)", w.category, w.id, w.flag.name,
                Clock.now - w.hitAt))
        else
            local health = e.currentHealth or 0
            w.lowest = math.min(w.lowest, health)
            if e.isConstructed then
                Stats.Add("stationRaidRebuilt")
                Log.Info(string.format("station raid: the %s %d by flag %s REBUILT %.0f s after the hit (lowest %.0f, now %.0f/%.0f, team %d; flag now team %d's)",
                    w.category, w.id, w.flag.name, Clock.now - w.hitAt, w.lowest, health, e.maxHealth or -1, e.team or -1, w.flag.team))
            elseif Clock.now - w.hitAt > WATCH_TIME then
                Stats.Add("stationRaidNotRebuilt")
                Log.Info(string.format("station raid: the %s %d by flag %s NOT rebuilt %.0f s after the hit: %.0f/%.0f (lowest %.0f), enabled %s, build-locked %s, build team %s, flag now team %d's%s",
                    w.category, w.id, w.flag.name, WATCH_TIME, health, e.maxHealth or -1, w.lowest, tostring(e.isEnabled),
                    tostring(e.isBuildLocked), tostring(e.buildTeam), w.flag.team, w.flag.controlled and "" or " (not held)"))
            else
                table.insert(keep, w)
            end
        end
    end
    watched = keep
end

-- Once per simulation tick.
function StationRaidTest.Update(deltaTime)
    if not Config.StationRaidTest then
        return
    end
    if math.fmod(Clock.now, 2.0) < deltaTime then
        watch()
    end
    if running then
        if not running.bot:IsValid() or running.bot.buildTest ~= running then
            running = nil
        end
        return
    end
    timer -= deltaTime
    if timer > 0 then
        return
    end
    timer = INTERVAL
    local bots = BotManager.GetBots()
    for _, s in ipairs(stations()) do
        local e = s.entity
        if not tried[e.uniqueId] then
            local raiderTeam = 3 - s.holder
            local stand = standSpot(e.transform.trans, raiderTeam)
            if stand then
                for _, bot in ipairs(bots) do
                    local soldier = bot:Soldier()
                    local slot = soldier and bot.player.teamId == raiderTeam and not bot.player.inVehicle and launcherSlot(bot)
                    -- (Not one with its launcher empty.)
                    if slot and not bot.buildTest and Weapon.SlotRounds(soldier, slot) ~= 0 then
                        tried[e.uniqueId] = true
                        local health = e.currentHealth or 0
                        running = {
                            bot = bot, station = s, id = e.uniqueId, slot = slot, elapsed = 0.0, before = health, rockets = 0,
                            lastFire = -10.0, pressAt = nil, countBefore = -1, missile = nil, previousOrder = bot.order, drive = drive,
                        }
                        soldier:SetPosition(stand + vector.create(0, 0.2, 0))
                        Navigator.Reset(bot)
                        bot.passive = true
                        bot.order = { kind = "goto", position = stand }
                        bot.buildTest = running
                        Log.Info(string.format("station raid: %s (team %d, launcher %s in slot %d) put %.0f m from the %s %d by flag %s (team %d's), health %.0f/%.0f",
                            bot.name, raiderTeam, tostring(bot.loadoutNames[slot]), slot, flat(stand, e.transform.trans), s.category,
                            e.uniqueId, s.flag.name, s.holder, health, e.maxHealth or -1))
                        return
                    end
                end
            end
        end
    end
    Log.Limited("station raid none", "station raid: no finished station by a held flag with a stand spot and an enemy bot with a launcher")
end

return StationRaidTest
