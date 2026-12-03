-- Vehicle test for a dedicated server (Config.VehicleTest, no humans): 40 s into a level it puts a bot in the driver seat
-- of a free ground vehicle, holds throttle for 8 s, logs how far it went, then gets the bot out.

local Config = require('../Shared/Config')
local Clock = require('Clock')
local Log = require('Log')
local BotManager = require('BotManager')

local VehicleTest = {}

local START_AFTER = 40.0
local DRIVE_SECONDS = 8.0

local timer = START_AFTER
local running = nil -- { bot, vehicle, start, until }
local done = false

function VehicleTest.Reset()
    timer, running, done = START_AFTER, nil, false
end

local function isGround(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("/veh_tank_", 1, true) or lower:find("/veh_halftrack_", 1, true) or lower:find("/veh_armoredcar_", 1, true)
        or lower:find("/veh_transport_", 1, true)
end

-- Bot:Update hands the bot to this while it drives.
function VehicleTest.Drives(bot)
    return running ~= nil and running.bot == bot
end

local function finish()
    local bot, vehicle = running.bot, running.vehicle
    local transform = vehicle.isValid and vehicle.transform
    local now = transform and transform.trans
    local moved = now and math.sqrt((now.x - running.start.x) ^ 2 + (now.z - running.start.z) ^ 2) or -1
    Log.Info(string.format("vehicle test: %s drove %s for %.0f s - it moved %.1f m (from [%.1f, %.1f] to %s); in vehicle %s, seat %s",
        bot.name, running.typeName, DRIVE_SECONDS, moved, running.start.x, running.start.z,
        now and string.format("[%.1f, %.1f]", now.x, now.z) or "?", tostring(bot.player.inVehicle), tostring(bot.player.controlledEntryId)))
    Log.Info(string.format("vehicle test: getting out - %s", tostring(bot.player:ExitVehicle(true))))
    bot.move.forward = 0
    bot.vehicleTestDrive = nil
    running = nil
    done = true
end

function VehicleTest.Update(deltaTime)
    if not Config.VehicleTest or done then
        return
    end
    if running then
        -- Each second: still in, which seat, how far so far.
        running.logTimer = (running.logTimer or 0) - deltaTime
        if running.logTimer <= 0 then
            running.logTimer = 1.0
            local transform = running.vehicle.isValid and running.vehicle.transform
            local p = transform and transform.trans
            Log.Info(string.format("vehicle test: %.0f s - in vehicle %s, seat %s, vehicle moved %.1f m, driver %s", Clock.now - running.startedAt,
                tostring(running.bot.player.inVehicle), tostring(running.bot.player.controlledEntryId),
                p and math.sqrt((p.x - running.start.x) ^ 2 + (p.z - running.start.z) ^ 2) or -1,
                tostring(running.vehicle.isValid and running.vehicle:GetPlayerInEntry(0) and running.vehicle:GetPlayerInEntry(0).name)))
        end
        if Clock.now >= running.untilTime or not running.bot:IsValid() then
            finish()
        end
        return
    end
    timer -= deltaTime
    if timer > 0 or BotManager.HumanPresent() then
        return
    end
    timer = 10.0
    local candidates, lines = {}, {}
    local iterator = EntityManager:GetIterator("ServerVehicleEntity")
    local entity = iterator:Next()
    while entity do
        local vehicle = VehicleEntity(entity)
        local kind = vehicle.controllableType or "?"
        local driver = vehicle.entryCount > 0 and vehicle:GetPlayerInEntry(0)
        table.insert(lines, string.format("%s (%d seats, driver %s, accepts %s)", kind:match("[^/]+$") or kind, vehicle.entryCount,
            driver and driver.name or "free", tostring(vehicle.acceptsPlayers)))
        if isGround(kind) and vehicle.entryCount > 0 and not driver and vehicle.acceptsPlayers then
            -- A halftrack first (a Kettenkrad is a motorbike and barely moves).
            if kind:find("Halftrack", 1, true) then
                table.insert(candidates, 1, vehicle)
            else
                table.insert(candidates, vehicle)
            end
        end
        entity = iterator:Next()
    end
    Log.Info(string.format("vehicle test: %d vehicle(s): %s", #lines, table.concat(lines, "; ")))
    if #candidates == 0 then
        Log.Info("vehicle test: no free ground vehicle - trying again in 10 s")
        return
    end
    -- The bot nearest to the first candidate (not one from across the map, who gets shot in the enemy base).
    local vehicle = candidates[1]
    local p = vehicle.transform.trans
    local nearest, nearestSq = nil, math.huge
    for _, bot in ipairs(BotManager.GetBots()) do
        local soldier = bot:Soldier()
        if soldier and not bot.player.inVehicle then
            local q = soldier.worldTransform.trans
            local sq = (q.x - p.x) ^ 2 + (q.z - p.z) ^ 2
            if sq < nearestSq then
                nearest, nearestSq = bot, sq
            end
        end
    end
    for _, bot in ipairs({ nearest }) do
        do
            local entered = bot.player:EnterVehicle(vehicle, 0)
            Log.Info(string.format("vehicle test: %s EnterVehicle(%s, 0) -> %s; in vehicle %s, seat %s", bot.name,
                (vehicle.controllableType or "?"):match("[^/]+$") or "?", tostring(entered), tostring(bot.player.inVehicle),
                tostring(bot.player.controlledEntryId)))
            if entered then
                bot.vehicleTestDrive = true
                running = { bot = bot, vehicle = vehicle, start = vehicle.transform.trans, untilTime = Clock.now + DRIVE_SECONDS,
                    startedAt = Clock.now,
                    typeName = (vehicle.controllableType or "?"):match("[^/]+$") or "?" }
            else
                done = true
            end
            return
        end
    end
end

return VehicleTest
