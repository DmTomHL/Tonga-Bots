-- Records a human pilot's flight to the log, to show how a real pilot flies a turn onto a target. Every RECORD_STEP s:
-- "PLANE REC" with position, height, speed, pitch, bank, heading (as Movement/Flying) and every input level; a change
-- in the plane's weapon rounds gets its own "PLANE REC ammo" line, next to the input that fired.

local Config = require('../Shared/Config')
local Log = require('Log')

local PlaneRecorder = {}

local RECORD_STEP = 0.1 -- s
local GROUND_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
local NAMED = { "EIAPitch", "EIARoll", "EIAYaw", "EIAThrottle", "EIABrake", "EIAFire", "EIAZoom", "EIASelectWeapon1",
    "EIASelectWeapon2", "EIASelectWeapon3", "EIADynamicGadget1", "EIADynamicGadget2", "EIAFireCountermeasure",
    "EIASprint", "EIABreathControl", "EIAChangeVehicle", "EIAInteract" }

local actionName = nil -- EntryInputActionEnum value -> its name without "EIA"
local timer = 0.0
local flights = {}     -- player id -> { last rounds by weapon name, start clock }
local clock = 0.0

function PlaneRecorder.Reset()
    flights = {}
    timer = 0.0
    clock = 0.0
end

local function names()
    if not actionName then
        actionName = {}
        for _, name in ipairs(NAMED) do
            local value = EntryInputActionEnum[name]
            if value ~= nil then
                actionName[value] = name:sub(4)
            end
        end
    end
    return actionName
end

local function isPlane(vehicle)
    return tostring(vehicle.controllableType):find("Airplane") ~= nil
end

local function rounds(vehicle)
    local list = {}
    for _, w in ipairs(vehicle:GetWeaponAmmo()) do
        local key = w.name ~= "" and w.name or "?"
        list[key] = (list[key] or 0) + math.max(w.ammo, 0) + math.max(w.spare, 0)
    end
    return list
end

local function inputs(player)
    local levels = player:GetInputLevels()
    if not levels then
        return "no input frame"
    end
    local parts = {}
    local known = names()
    for action, level in pairs(levels) do
        table.insert(parts, string.format("%s %.2f", known[action] or ("#" .. tostring(action)), level))
    end
    table.sort(parts)
    return #parts > 0 and table.concat(parts, ", ") or "none"
end

local function record(player, vehicle)
    local t = vehicle.transform
    local p, f, r = t.trans, t.forward, t.right
    local hit = RaycastManager:Raycast(p - vector.create(0, 8, 0), p - vector.create(0, 1000, 0), GROUND_FLAGS)
    local agl = hit and (p.y - hit.position.y) or 1000
    local state = flights[player.id]
    if not state then
        state = { rounds = rounds(vehicle), start = clock }
        flights[player.id] = state
        Log.Info(string.format("PLANE REC start: %s in %s", player.name, tostring(vehicle.controllableType):match("[^/]+$") or "?"))
    end
    local speed = state.lastPosition and vector.magnitude(p - state.lastPosition) / math.max(clock - state.lastAt, 0.001) or 0
    state.lastPosition, state.lastAt = p, clock
    Log.Info(string.format("PLANE REC %s t=%.1f pos=[%.0f, %.0f, %.0f] agl=%.0f speed=%.0f pitch=%.3f roll=%.3f heading=%.3f | %s",
        player.name, clock - state.start, p.x, p.y, p.z, agl, speed, math.asin(math.clamp(f.y, -1, 1)),
        math.asin(math.clamp(-r.y, -1, 1)), math.atan2(f.x, f.z), inputs(player)))
    local now = rounds(vehicle)
    for name, before in pairs(state.rounds) do
        if now[name] and now[name] ~= before then
            Log.Info(string.format("PLANE REC ammo %s t=%.1f: %s %d -> %d", player.name, clock - state.start, name, before, now[name]))
        end
    end
    state.rounds = now
end

function PlaneRecorder.Update(deltaTime)
    if not Config.PlaneRecorder then
        if next(flights) ~= nil then
            table.clear(flights)
        end
        return
    end
    clock += deltaTime
    timer -= deltaTime
    if timer > 0 then
        return
    end
    timer = RECORD_STEP
    local present = {}
    for _, player in ipairs(PlayerManager:GetPlayers()) do
        present[player.id] = true
        local vehicle = player.onlineId ~= 0 and player.vehicle
        if vehicle and vehicle.isValid and isPlane(vehicle) then
            record(player, vehicle)
        elseif flights[player.id] then
            Log.Info(string.format("PLANE REC end: %s after %.1f s", player.name, clock - flights[player.id].start))
            flights[player.id] = nil
        end
    end
    for id in pairs(flights) do
        if not present[id] then
            flights[id] = nil
        end
    end
end

return PlaneRecorder
