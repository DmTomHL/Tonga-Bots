-- The level's vehicles for the bots, read every 0.25 s: position, ground velocity, armour or not, crew team (0 = empty).
-- Also where crewed armour drove in the last 2 minutes (the routes AT mines go on), and the bots' own mines.

local Clock = require('Clock')
local Log = require('Log')
local Stats = require('Stats')

local Vehicles = {}

local REFRESH = 0.25
local TRAIL_SECONDS = 120
local MINE_SECONDS = 600

local list = {}       -- { id, entity, position, forward, velocity (flat x/z), armour, crewTeam, type }
local byId = {}
local timer = 0.0
local trailTimer = 0.0
local trail = {}      -- { team, position, at }
local mines = {}      -- { owner (name), team, position, at, passed }
-- Registry lookup every 6 s only: GetIterator walks thousands of entities and is costly. Between lookups the known
-- handles are read, so a newly deployed tank shows within 6 s.
local DISCOVER = 6.0
local discoverTimer = 0.0
local known = {}      -- VehicleEntity handles
local parked = {}     -- id -> { x, z, since }: empty vehicles and since when they stand (blockParked)
-- Placed Recon spawn beacons (a vehicle with a mobile spawn), kept out of `list` so no bot drives or shoots them.
-- { id, entity, position, creator (player or nil) }.
local beacons = {}
-- Beacons a bot just placed, before the registry lookup finds them, so a second one isn't placed beside it.
local placedBeacons = {}

local function isBeacon(controllableType)
    return controllableType ~= nil and controllableType:find("SpawnBeacon", 1, true) ~= nil
end

-- Airborne's paratroop planes (the attackers' spawn), kept out of `list` like the beacons. { id, entity, position, type }.
local planes = {}
local seenTypes = {} -- controllableType -> true (logged once a level)

local function isPlane(controllableType)
    return controllableType ~= nil and controllableType:find("_ParaSpawn", 1, true) ~= nil
end
Vehicles.IsPlane = isPlane -- (Airborne's plane check too)

function Vehicles.Reset()
    list, byId, trail, mines, known, parked, beacons, placedBeacons, planes = {}, {}, {}, {}, {}, {}, {}, {}, {}
    seenTypes = {}
    timer, trailTimer, discoverTimer = 0.0, 0.0, 0.0
end

local function isArmour(controllableType)
    local lower = controllableType and controllableType:lower() or ""
    return lower:find("/veh_tank_", 1, true) ~= nil or lower:find("/veh_armoredcar_", 1, true) ~= nil
end

local function refresh(deltaTime)
    discoverTimer -= deltaTime
    if discoverTimer <= 0 then
        discoverTimer = DISCOVER
        known = {}
        local iterator = EntityManager:GetIterator("ServerVehicleEntity")
        local entity = iterator:Next()
        while entity do
            table.insert(known, VehicleEntity(entity))
            entity = iterator:Next()
        end
    end
    local now = Clock.now
    local fresh, freshById, freshBeacons, freshPlanes = {}, {}, {}, {}
    for _, vehicle in ipairs(known) do
        local transform = vehicle.isValid and vehicle.transform
        local controllableType = transform and vehicle.controllableType
        if transform and isBeacon(controllableType) then
            table.insert(freshBeacons, { id = vehicle.uniqueId, entity = vehicle, position = transform.trans, creator = vehicle.creator })
        elseif transform and isPlane(controllableType) then
            table.insert(freshPlanes, { id = vehicle.uniqueId, entity = vehicle, position = transform.trans, type = controllableType })
        elseif transform then
            local id = vehicle.uniqueId
            local position = transform.trans
            local crewTeam = 0
            for seat = 0, vehicle.entryCount - 1 do
                local player = vehicle:GetPlayerInEntry(seat)
                if player then
                    crewTeam = player.teamId
                    break
                end
            end
            local entry = { id = id, entity = vehicle, position = position, forward = transform.forward, armour = false,
                crewTeam = crewTeam, velocityX = 0.0, velocityZ = 0.0, at = now }
            local old = byId[id]
            if old then
                entry.armour, entry.type = old.armour, old.type
                local dt = now - old.at
                if dt > 1e-3 then
                    local vx, vz = (position.x - old.position.x) / dt, (position.z - old.position.z) / dt
                    if vx * vx + vz * vz < 900 then -- (a teleport or a respawn isn't a speed)
                        entry.velocityX = old.velocityX + (vx - old.velocityX) * 0.5
                        entry.velocityZ = old.velocityZ + (vz - old.velocityZ) * 0.5
                    end
                end
            else
                entry.type = vehicle.controllableType or "?"
                entry.armour = isArmour(entry.type)
                -- (Each type once a level; built emplacements show up here as stationary guns.)
                if not seenTypes[entry.type] then
                    seenTypes[entry.type] = true
                    Log.Info(string.format("vehicles: new type %s at [%.0f, %.0f, %.0f], %d seat(s)", entry.type, position.x, position.y,
                        position.z, vehicle.entryCount))
                end
            end
            table.insert(fresh, entry)
            freshById[id] = entry
        end
    end
    -- A beacon gone since the last read: log why (deploys left, whether its placer is alive).
    for _, old in ipairs(beacons) do
        local still = false
        for _, b in ipairs(freshBeacons) do
            still = still or b.id == old.id
        end
        if not still then
            local creator = old.creator
            Stats.Add("beaconsRemoved")
            -- (Placer's beacon count, Recon kit slot 5: 1 = picked back up, 0 = destroyed.)
            local soldier = creator and creator.soldier
            local weapons = soldier and soldier.weaponsComponent and soldier.weaponsComponent.weapons
            local beaconWeapon = weapons and weapons[6]
            local carried = beaconWeapon and tostring(beaconWeapon.primaryAmmo) or "?"
            Log.Limited("beacon removed", string.format("spawn beacon of %s at [%.0f, %.0f] removed (%s deploys left at the last read, %.0f s old; its placer %s, carrying %s beacon(s))",
                tostring(creator and creator.name), old.position.x, old.position.z, tostring(old.spawnsLeft), now - (old.since or now),
                creator == nil and "unknown" or soldier ~= nil and "alive" or "dead or not spawned", carried))
        end
    end
    for _, b in ipairs(freshBeacons) do
        b.spawnsLeft = b.entity.mobileSpawnsLeft
        for _, old in ipairs(beacons) do
            if old.id == b.id then
                b.since = old.since
            end
        end
        b.since = b.since or now
    end
    list, byId, beacons, planes = fresh, freshById, freshBeacons, freshPlanes
    -- What's on the level, each time the count changes (first few).
    if #list ~= Vehicles.lastCount then
        Vehicles.lastCount = #list
        local armour, crewed = 0, 0
        for _, v in ipairs(list) do
            armour += v.armour and 1 or 0
            crewed += v.crewTeam ~= 0 and 1 or 0
        end
        Log.Limited("vehicles", string.format("vehicles: %d on the level, %d armour, %d crewed", #list, armour, crewed))
    end
end

-- Where crewed armour drives (every 2 s, a point 8 m+ from that crew team's last), and the bots' mines it drove over.
local function sampleTrail()
    local now = Clock.now
    for i = #trail, 1, -1 do
        if now - trail[i].at > TRAIL_SECONDS then
            table.remove(trail, i)
        end
    end
    for _, v in ipairs(list) do
        if v.armour and v.crewTeam ~= 0 then
            for _, mine in ipairs(mines) do
                if not mine.passed and mine.team ~= v.crewTeam and now - mine.at < MINE_SECONDS
                    and (mine.position.x - v.position.x) ^ 2 + (mine.position.z - v.position.z) ^ 2 < 9 then
                    mine.passed = true
                    Log.Limited("mine pass", string.format("enemy %s drove over %s's AT mine (placed %.0f s ago)",
                        v.type:match("[^/]+$") or v.type, mine.owner, now - mine.at))
                end
            end
            local near = false
            for i = #trail, 1, -1 do
                local p = trail[i]
                if p.team == v.crewTeam and (p.position.x - v.position.x) ^ 2 + (p.position.z - v.position.z) ^ 2 < 64 then
                    near = true
                    break
                end
            end
            if not near and #trail < 2048 then
                table.insert(trail, { team = v.crewTeam, position = v.position, at = now })
            end
        end
    end
end

-- The navmesh doesn't know parked vehicles: an empty one standing 5 s gets its footprint (tank 7 x 3.4 m, else 4.5 x 2.2)
-- marked an obstacle for 4 s, renewed every 2 s, so it frees its cells within 4 s of driving off.
local function blockParked()
    local seen = {}
    for _, v in ipairs(list) do
        if v.crewTeam == 0 then
            local state = parked[v.id]
            if not state or (state.x - v.position.x) ^ 2 + (state.z - v.position.z) ^ 2 > 0.25 then
                state = { x = v.position.x, z = v.position.z, since = Clock.now }
            end
            seen[v.id] = state
            if Clock.now - state.since >= 5 then
                local length, width = v.armour and 7.0 or 4.5, v.armour and 3.4 or 2.2
                local fx, fz = v.forward.x, v.forward.z
                local fl = math.max(math.sqrt(fx * fx + fz * fz), 1e-3)
                fx, fz = fx / fl, fz / fl
                local circles = math.max(1, math.ceil(length / width))
                for c = 0, circles - 1 do
                    local along = circles > 1 and -0.5 * (length - width) + (length - width) * c / (circles - 1) or 0
                    NavMesh:MarkObstacle(vector.create(v.position.x + fx * along, v.position.y, v.position.z + fz * along), width * 0.5 - 0.6, 4.0)
                end
                Stats.Add("parkedVehicleBlocks")
            end
        end
    end
    parked = seen
end

-- Once per tick.
function Vehicles.Update(deltaTime)
    timer -= deltaTime
    if timer <= 0 then
        refresh(REFRESH - timer)
        timer = REFRESH
    end
    trailTimer -= deltaTime
    if trailTimer <= 0 then
        trailTimer = 2.0
        sampleTrail()
        blockParked()
    end
end

-- A vehicle to track now, before the next registry lookup (a bot just spawned in it); read on the next refresh.
function Vehicles.Track(vehicle)
    local id = vehicle.uniqueId
    for _, other in ipairs(known) do
        if other.uniqueId == id then
            return
        end
    end
    table.insert(known, vehicle)
    timer = 0.0
end

-- The placed spawn beacons (see `beacons`), as of the last read (a new one shows within DISCOVER).
function Vehicles.Beacons()
    return beacons
end

function Vehicles.Planes()
    return planes
end

function Vehicles.NotePlacedBeacon(team, position)
    table.insert(placedBeacons, { team = team, position = position, at = Clock.now })
end

-- A beacon of `team` (nil: any team's - listed, or just placed) within `radius` m of `position`.
function Vehicles.BeaconNear(team, position, radius)
    local r2 = radius * radius
    for _, b in ipairs(beacons) do
        if (team == nil or b.creator ~= nil and b.creator.teamId == team)
            and (b.position.x - position.x) ^ 2 + (b.position.z - position.z) ^ 2 < r2 then
            return true
        end
    end
    for i = #placedBeacons, 1, -1 do
        local p = placedBeacons[i]
        if Clock.now - p.at > DISCOVER + 1 then
            table.remove(placedBeacons, i)
        elseif (team == nil or p.team == team) and (p.position.x - position.x) ^ 2 + (p.position.z - position.z) ^ 2 < r2 then
            return true
        end
    end
    return false
end

-- `player`'s own placed beacon, or nil.
function Vehicles.BeaconOf(player)
    for _, b in ipairs(beacons) do
        if b.creator and b.creator.id == player.id then
            return b
        end
    end
    return nil
end

function Vehicles.List()
    return list
end

function Vehicles.Find(id)
    return id and byId[id] or nil
end

-- A bot in a vehicle seat (driving, riding, manning a gun): its vehicle's position, else nil. The perception list
-- leaves crews out, so the objective counts and the director use this for them.
function Vehicles.CrewPosition(bot)
    local d = bot.drive
    local v = d and (d.phase == "driving" or d.phase == "riding" or d.phase == "manning") and Vehicles.Find(d.vehicleId)
    return v and v.position or nil
end

-- The nearest point of an enemy armour route within 80 m of `feet` with no live mine within 12 m, or nil.
function Vehicles.MineSpot(team, feet)
    local now = Clock.now
    local best, bestSq = nil, 80 * 80
    for _, p in ipairs(trail) do
        if p.team ~= team then
            local sq = (p.position.x - feet.x) ^ 2 + (p.position.z - feet.z) ^ 2
            if sq < bestSq then
                local mined = false
                for _, mine in ipairs(mines) do
                    if now - mine.at < MINE_SECONDS and (mine.position.x - p.position.x) ^ 2 + (mine.position.z - p.position.z) ^ 2 < 144 then
                        mined = true
                        break
                    end
                end
                if not mined then
                    best, bestSq = p, sq
                end
            end
        end
    end
    return best and best.position or nil
end

-- One of ownerName's live mines within radius of position (its record - `hit` marks it credited), or nil.
function Vehicles.MineNear(ownerName, position, radius)
    for _, mine in ipairs(mines) do
        if mine.owner == ownerName and Clock.now - mine.at < MINE_SECONDS
            and (mine.position.x - position.x) ^ 2 + (mine.position.z - position.z) ^ 2 < radius * radius then
            return mine
        end
    end
    return nil
end

function Vehicles.NoteMine(ownerName, team, position)
    if #mines >= 256 then
        table.remove(mines, 1)
    end
    table.insert(mines, { owner = ownerName, team = team, position = position, at = Clock.now, passed = false })
end

return Vehicles
