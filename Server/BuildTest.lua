-- Fortification build test (Config.BuildTest): 30 s into a level the fortification spots are counted and logged; then
-- every 30 s a bot is put 2 m from an unfinished spot its team may build, takes the build tool out (EIAToolbox) and
-- holds fire for up to 20 s, logging the spot's currentHealth each second (it climbs if bot input builds).

local Config = require('../Shared/Config')
local Log = require('Log')
local Stats = require('Stats')
local BotManager = require('BotManager')
local Navigator = require('Movement/Navigator')
local Aiming = require('Combat/Aiming')
local Perception = require('Combat/Perception')

local BuildTest = {}

local FIRST = 30.0
local INTERVAL = 30.0
local DRAW_TIME = 5.0      -- the tool in hand within this long, else the try is logged as never drawn
local BUILD_TIME = 20.0
local STAND_DISTANCE = 2.0 -- from the spot (the tool's reach isn't known yet)
local TOOL_SLOT = 3        -- the build tool's kit slot (U_BuildTool_Shared)

local SIGHT_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

local timer = FIRST
local surveyed = false
local running = nil
local tried = {} -- spot uniqueId -> true (each spot once)

function BuildTest.Reset()
    timer, surveyed, running, tried = FIRST, false, nil, {}
end

-- The level's fortification spots: { entity, position, data (ReconstructionEntityData), restriction }.
local function spots()
    local list = {}
    local iterator = EntityManager:GetIterator("ServerReconstructionEntity")
    local entity = iterator:Next()
    while entity do
        local spot = ReconstructionEntity(entity)
        local transform = spot and spot.transform
        local data = spot and spot.data
        if transform and data and data:Is("ReconstructionEntityData") then
            local d = ReconstructionEntityData(data)
            table.insert(list, { entity = spot, position = transform.trans, data = d, restriction = d.TeamRestriction })
        end
        entity = iterator:Next()
    end
    return list
end

local function survey()
    local list = spots()
    local built, empty, partial, disabled = 0, 0, 0, 0
    for _, s in ipairs(list) do
        local e = s.entity
        if not e.isEnabled then
            disabled += 1
        elseif e.isConstructed then
            built += 1
        elseif e.currentHealth <= 0 then
            empty += 1
        else
            partial += 1
        end
    end
    Log.Info(string.format("build test: %d fortification spot(s) - %d finished, %d empty, %d part-built, %d disabled",
        #list, built, empty, partial, disabled))
    for i = 1, math.min(12, #list) do
        local s = list[i]
        local e = s.entity
        Log.Info(string.format("build test:   spot %d at [%.1f, %.1f, %.1f]: health %.1f / %.1f, team %d, restriction %s, enabled %s, start constructed %s, empty %s",
            e.uniqueId, s.position.x, s.position.y, s.position.z, e.currentHealth or -1, e.maxHealth or -1, e.team or -1,
            tostring(s.restriction), tostring(e.isEnabled), tostring(s.data.StartConstructed), tostring(s.data.StartEmpty)))
    end
end

-- A navmesh spot STAND_DISTANCE from `at`, at its level, with a clear line from the eye to it.
local function standSpot(at)
    for k = 0, 11 do
        local bearing = k * math.pi / 6
        local p = vector.create(at.x + math.cos(bearing) * STAND_DISTANCE, at.y, at.z + math.sin(bearing) * STAND_DISTANCE)
        local snapped = NavMesh:Snap(p)
        if snapped and math.abs(snapped.y - at.y) < 1.5 and (snapped.x - p.x) ^ 2 + (snapped.z - p.z) ^ 2 < 0.5
            and RaycastManager:Raycast(snapped + vector.create(0, 1.6, 0), at + vector.create(0, 0.4, 0), SIGHT_FLAGS, 0.9) == nil then
            return snapped
        end
    end
    return nil
end

local function finish(test, why)
    local bot = test.bot
    local e = test.spot.entity
    local after = e.isValid and e.currentHealth or -1
    local result = after > test.before + 0.01 and "BUILT ON" or "no change"
    Stats.Add("buildTests")
    Stats.Add("buildTest_" .. result:gsub("%s", ""))
    Log.Info(string.format("build test: %s at spot %d -> %s (%s): health %.1f -> %.1f of %.1f, team %d -> %d, tool in hand %s, %d hit(s) seen, fire held %.1f s",
        bot.name, test.id, result, why, test.before, after, e.isValid and e.maxHealth or -1, test.teamBefore, e.isValid and e.team or -1,
        test.inHandAt and string.format("at %.1f s", test.inHandAt) or "never", test.hits, test.fireTime))
    bot.buildTest = nil
    bot.passive = false
    bot.order = test.previousOrder
    bot.action.selectWeapon = 1
    Navigator.Reset(bot)
end

-- Bot:Update hands a bot in the test here every tick (bot.buildTest.drive), then applies its input.
local function drive(bot, soldier, transform, deltaTime)
    local test = bot.buildTest
    test.elapsed += deltaTime
    local e = test.spot.entity
    if not e.isValid then
        finish(test, "the spot went away")
        return
    end
    local weapons = soldier.weaponsComponent
    local slot = weapons and weapons.currentWeaponSlot
    if slot ~= test.lastSlot then
        test.lastSlot = slot
        Log.Info(string.format("build test: %s weapon slot now %s at %.1f s", bot.name, tostring(slot), test.elapsed))
    end
    -- Face the spot (yaw and pitch, at the turn rate).
    local feet = transform.trans
    local aim = test.spot.position + vector.create(0, 0.4, 0)
    local flatDistance = math.sqrt((aim.x - feet.x) ^ 2 + (aim.z - feet.z) ^ 2)
    local forward = transform.forward
    local me = { feet = feet, eyeHeight = 1.6, fwdX = forward.x, fwdZ = forward.z }
    -- (Watch adds chest height, so it's taken off to aim 0.4 m over the spot's base.)
    Aiming.Watch(bot, me, test.spot.position + vector.create(0, 0.4 - Perception.ChestHeight(0), 0), deltaTime)
    local inHand = slot == TOOL_SLOT
    if inHand and not test.inHandAt then
        test.inHandAt = test.elapsed
    end
    if not test.inHandAt then
        if test.elapsed > DRAW_TIME then
            finish(test, string.format("tool never in hand, slot %s", tostring(slot)))
            return
        end
        bot.action.toolbox = math.fmod(test.elapsed, 0.6) < 0.15 -- (a tap every 0.6 s)
        return
    end
    -- Built on: hold fire until finished or BUILD_TIME.
    bot.action.fire = true
    test.fireTime += deltaTime
    local health = e.currentHealth or 0
    if health > test.lastHealth + 0.01 then
        test.hits += 1
    end
    test.lastHealth = health
    test.logTimer -= deltaTime
    if test.logTimer <= 0 then
        test.logTimer = 1.0
        Log.Info(string.format("build test: %s building spot %d - health %.1f / %.1f, %.1f m away, slot %s",
            bot.name, test.id, health, e.maxHealth or -1, flatDistance, tostring(slot)))
    end
    if e.isConstructed then
        finish(test, "finished")
    elseif test.elapsed - test.inHandAt > BUILD_TIME then
        finish(test, string.format("%.0f s of fire", BUILD_TIME))
    end
end

-- Once per simulation tick.
function BuildTest.Update(deltaTime)
    if not Config.BuildTest then
        return
    end
    if running then
        if not running.bot:IsValid() or not running.bot.buildTest then
            if running.bot:IsValid() and running.bot.buildTest then
                finish(running, "the bot went away")
            end
            running = nil
        end
        return
    end
    timer -= deltaTime
    if timer > 0 then
        return
    end
    timer = INTERVAL
    -- (Runs with a human on the server too, so it can be spectated.)
    if not surveyed then
        surveyed = true
        survey()
    end
    local bots = BotManager.GetBots()
    for _, s in ipairs(spots()) do
        local e = s.entity
        if not tried[e.uniqueId] and e.isEnabled and not e.isConstructed then
            local stand = standSpot(s.position)
            if stand then
                for _, bot in ipairs(bots) do
                    local soldier = bot:Soldier()
                    local team = bot.player.teamId
                    -- (TeamRestriction: 0 neutral, else the team's id.)
                    local allowed = s.restriction == nil or s.restriction == 0 or s.restriction == team
                    if soldier and not bot.player.inVehicle and allowed and not Game:IsOutsideCombatArea(stand, team) then
                        tried[e.uniqueId] = true
                        local health = e.currentHealth or 0
                        running = {
                            bot = bot, spot = s, id = e.uniqueId, elapsed = 0.0, before = health, lastHealth = health,
                            teamBefore = e.team or -1, hits = 0, fireTime = 0.0, logTimer = 0.0, previousOrder = bot.order,
                            drive = drive,
                        }
                        soldier:SetPosition(stand + vector.create(0, 0.2, 0))
                        Navigator.Reset(bot)
                        bot.passive = true
                        bot.order = { kind = "goto", position = stand }
                        bot.buildTest = running
                        Log.Info(string.format("build test: %s (team %d) put at [%.1f, %.1f, %.1f], %.1f m from spot %d at [%.1f, %.1f, %.1f] (health %.1f / %.1f, restriction %s)",
                            bot.name, team, stand.x, stand.y, stand.z, STAND_DISTANCE, e.uniqueId, s.position.x, s.position.y,
                            s.position.z, health, e.maxHealth or -1, tostring(s.restriction)))
                        return
                    end
                end
            end
        end
    end
    Log.Limited("build test none", "build test: no enabled unfinished spot with a stand spot and a bot that may build it")
end

return BuildTest
