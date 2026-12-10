-- Spots where vehicles got stuck, per map: known ones from VehicleTrapSpots.lua plus new bails (logged to add there).
-- Each trap is MarkBlocked for the round (small radius: soldiers' paths share the marks). This only steers grid searches,
-- not native vehicle routes; hard blocks were worse (whole routes dropped). A real fix needs a grid detour spliced into
-- the native route.

local Log = require('../Log')
local Stats = require('../Stats')
local Water = require('Water')
local VehicleTrapSpots = require('VehicleTrapSpots')

local VehicleTraps = {}

local MERGE_RANGE = 6.0
local BLOCK_RADIUS = 4.0
local BLOCK_TIME = 600       -- s; marked again before it runs out
local REMARK_EVERY = 500.0

local learned = {}           -- map name -> { x, y, z, count } list, the known spots plus the ones found since the start
local traps = nil            -- learned[map] for this level, nil until the navmesh is up
local remarkTimer = 0.0
-- Optional predicate installed by Driving.lua (avoids circular require) to skip HQ ship decks / walled deck spots
-- where NavMesh:MarkBlocked would poison shared infantry navmesh.
local skipMarkCheck = nil

function VehicleTraps.SetSkipCheck(fn)
    skipMarkCheck = fn
end

local function shouldSkipSpot(position)
    if not position then
        return true
    end
    if skipMarkCheck and skipMarkCheck(position) then
        return true
    end
    if Water.IsDeep(position) then
        return true
    end
    return false
end

local function mapName()
    local map = Game:GetMapName() or ""
    return map:match("([^/]+)$") or map
end

local function markAll()
    for _, t in ipairs(traps or {}) do
        local pos = vector.create(t.x, t.y, t.z)
        if not shouldSkipSpot(pos) then
            NavMesh:MarkBlocked(pos, BLOCK_RADIUS, BLOCK_TIME)
        end
    end
end

local function load()
    local map = mapName()
    traps = learned[map]
    if not traps then
        traps = {}
        -- (The faction-swap levels, MP_Escaut_US / MP_Hannut_US, are their base map's ground.)
        for _, spot in ipairs(VehicleTrapSpots[map] or VehicleTrapSpots[(map:gsub("_US$", ""))] or {}) do
            table.insert(traps, { x = spot[1], y = spot[2], z = spot[3], count = 1 })
        end
        learned[map] = traps
    end
    markAll()
    remarkTimer = REMARK_EVERY
    Log.Info(string.format("vehicle traps: %d known on %s", #traps, map))
end

-- A new level: the list is set up again on first use.
function VehicleTraps.Reset()
    traps, remarkTimer = nil, 0.0
end

-- Once a simulation tick: set up the map's list once, and keep its blocks on.
function VehicleTraps.Update(deltaTime)
    if not traps then
        if NavMesh:IsAvailable() then
            load()
        end
        return
    end
    remarkTimer -= deltaTime
    if remarkTimer <= 0 then
        remarkTimer = REMARK_EVERY
        markAll()
    end
end

-- A vehicle got stuck at `position`: merge with a trap within MERGE_RANGE or add one, block it, log new ones.
function VehicleTraps.Note(position, typeName)
    if shouldSkipSpot(position) then
        return
    end
    if not traps then
        load()
    end
    local trap = nil
    for _, t in ipairs(traps) do
        if (t.x - position.x) ^ 2 + (t.z - position.z) ^ 2 <= MERGE_RANGE * MERGE_RANGE then
            trap = t
            break
        end
    end
    if trap then
        trap.count += 1
    else
        trap = { x = position.x, y = position.y, z = position.z, count = 1 }
        table.insert(traps, trap)
    end
    NavMesh:MarkBlocked(position, BLOCK_RADIUS, BLOCK_TIME)
    Stats.Add(trap.count > 1 and "vehicleTrapsAgain" or "vehicleTrapsNew")
    if trap.count > 1 then
        Log.Limited("vehicle trap", string.format("vehicle trap: %s stuck at [%.1f, %.1f] - a known trap (%d time(s)), %d trap(s) on this map",
            tostring(typeName), position.x, position.z, trap.count, #traps))
    else
        -- Uncapped, so every new spot can be copied into VehicleTrapSpots.lua.
        Log.Info(string.format("vehicle trap: %s stuck at a new spot, %d trap(s) on %s - add to VehicleTrapSpots: { %.1f, %.1f, %.1f },",
            tostring(typeName), #traps, mapName(), position.x, position.y, position.z))
    end
end

return VehicleTraps
