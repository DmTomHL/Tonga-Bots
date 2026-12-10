-- Doors and gates: opening a closed one ahead, and swinging an open one the other way when a bot is caught on its leaf.
-- Door triggers are client-only, so bots use barrier:FollowEdge (the server's handler for the client's open message).
-- A regular door: state 0 closed, with edges to open states 1 and 2 (one per side); each open state leads back to 0.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')

local Doors = {}

local REACH = 2.8        -- the door handle interaction's UseWithinRadius
local STUCK_REACH = 1.5  -- bots caught on an open leaf stand 0.5-1.1 m from the door
local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
-- Doors don't move (their leaf does): refreshed every 10 s for doors streamed in later; every second cost up to 12 ms.
local REFRESH = 10.0
local CELL = 10.0        -- spatial grid cell size (m); matches Windows.lua so Near/NearestInfo are O(1)
local INV_CELL = 1.0 / CELL
local KEY_STRIDE = 65536

local grid = {}          -- (cx * KEY_STRIDE + cz) -> { door, ... }
local refreshTimer = 0.0
-- Doors whose open side is flipped (a bot got stuck on the open leaf). Which open state is which side isn't in the data.
local flipped = {}
-- Re-swings per door: after both ways (2 within 15 s) with a bot still stuck, it isn't the door - left alone for 30 s.
local reswings = {}

local function cellKey(cx, cz)
    return cx * KEY_STRIDE + cz
end

function Doors.Reset()
    grid, flipped, reswings = {}, {}, {}
    refreshTimer = 0.0
end

-- Once per simulation tick: the live server doors (they don't move; their leaf does).
function Doors.Update(deltaTime)
    refreshTimer -= deltaTime
    if refreshTimer > 0 then
        return
    end
    refreshTimer = REFRESH
    local newGrid = {}
    local iterator = EntityManager:GetIterator("ServerAnimatedBarrierEntity")
    local entity = iterator:Next()
    while entity do
        local barrier = BarrierEntity(entity)
        local transform = barrier and barrier.transform
        if transform then
            local pos = transform.trans
            local forward = transform.forward
            local length = math.sqrt(forward.x * forward.x + forward.z * forward.z)
            local px, py, pz = pos.x, pos.y, pos.z
            local entry = {
                entity = barrier,
                id = barrier.uniqueId,
                position = pos,
                x = px,
                y = py,
                z = pz,
                fx = length > 1e-3 and forward.x / length or 0,
                fz = length > 1e-3 and forward.z / length or 1,
            }
            local key = cellKey(math.floor(px * INV_CELL), math.floor(pz * INV_CELL))
            local bucket = newGrid[key]
            if not bucket then
                bucket = { entry }
                newGrid[key] = bucket
            else
                bucket[#bucket + 1] = entry
            end
        end
        entity = iterator:Next()
    end
    grid = newGrid
end

-- The current state's edge destinations: lowest and highest, and whether they all go to one state (an open door: its
-- only edge goes back to closed).
local function destinations(edges)
    local low, high = math.huge, -math.huge
    for _, edge in ipairs(edges) do
        low, high = math.min(low, edge.destination), math.max(high, edge.destination)
    end
    return low, high
end

-- A walking bot: a closed door within reach ahead (along dx, dz) is opened, away from the bot. True when one swung.
function Doors.OpenAhead(bot, feet, dx, dz)
    local fx, fy, fz = feet.x, feet.y, feet.z
    local cx, cz = math.floor(fx * INV_CELL), math.floor(fz * INV_CELL)
    local reachSq = REACH * REACH
    for gx = cx - 1, cx + 1 do
        local row = gx * KEY_STRIDE
        for gz = cz - 1, cz + 1 do
            local bucket = grid[row + gz]
            if bucket then
                for i = 1, #bucket do
                    local door = bucket[i]
                    local ox, oz = door.x - fx, door.z - fz
                    local d2 = ox * ox + oz * oz
                    if d2 <= reachSq and math.abs(door.y - fy) <= 2.5 and ox * dx + oz * dz >= -0.5 then
                        local barrier = door.entity
                        if barrier and barrier.isValid and not barrier.isMoving then
                            local maxDistance = barrier.maxDistance
                            local edges = barrier.edges
                            if edges and #edges > 0 then
                                local low, high = destinations(edges)
                                if low ~= high and not (maxDistance and maxDistance > 0 and d2 > maxDistance * maxDistance) then
                                    -- Swing it away from the bot: which open state is which side isn't in the data, so it follows the side
                                    -- of the door's forward the bot stands on, flipped where a bot got caught on the leaf.
                                    local inFront = -(ox * door.fx + oz * door.fz) > 0
                                    local wanted = (inFront ~= (flipped[door.id] == true)) and high or low
                                    for _, edge in ipairs(edges) do -- the first edge to it is the normal-speed one
                                        if edge.destination == wanted then
                                            local before = barrier.state
                                            local after = barrier:FollowEdge(edge.id, bot.player)
                                            if after and after ~= before then
                                                Stats.Add("doorsOpened")
                                                Log.Limited("door open", string.format("%s opened a door at [%.1f, %.1f, %.1f], %.1f m (state %d -> %d, %s its forward%s)",
                                                    bot.name, door.x, door.y, door.z, math.sqrt(d2), before, after,
                                                    inFront and "in front of" or "behind", flipped[door.id] and ", flipped" or ""))
                                                return true
                                            end
                                            break
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return false
end

-- Whether one of the level's doors is within radius metres (flat, within 2.5 m of its height) of position.
function Doors.Near(position, radius)
    local px, py, pz = position.x, position.y, position.z
    local cx, cz = math.floor(px * INV_CELL), math.floor(pz * INV_CELL)
    local span = radius <= CELL and 1 or math.ceil(radius * INV_CELL)
    local r2 = radius * radius
    for gx = cx - span, cx + span do
        local row = gx * KEY_STRIDE
        for gz = cz - span, cz + span do
            local bucket = grid[row + gz]
            if bucket then
                for i = 1, #bucket do
                    local door = bucket[i]
                    local ox, oz = door.x - px, door.z - pz
                    if ox * ox + oz * oz < r2 and math.abs(door.y - py) <= 2.5 then
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- The level's door nearest position within radius metres (flat, within 2.5 m of its height): its position, or nil
-- (Airborne's walk onto a bomb in a hut goes through its door first).
function Doors.Nearest(position, radius)
    local info = Doors.NearestInfo(position, radius)
    return info and info.position or nil
end

-- Full descriptor of the nearest door within radius metres on the same floor: { position, x, y, z, fx, fz, id }, or nil.
function Doors.NearestInfo(position, radius)
    local px, py, pz = position.x, position.y, position.z
    local cx, cz = math.floor(px * INV_CELL), math.floor(pz * INV_CELL)
    local span = radius <= CELL and 1 or math.ceil(radius * INV_CELL)
    local best, bestDistance = nil, radius * radius
    for gx = cx - span, cx + span do
        local row = gx * KEY_STRIDE
        for gz = cz - span, cz + span do
            local bucket = grid[row + gz]
            if bucket then
                for i = 1, #bucket do
                    local door = bucket[i]
                    local ox, oz = door.x - px, door.z - pz
                    local d = ox * ox + oz * oz
                    if d < bestDistance and math.abs(door.y - py) <= 2.5 then
                        best, bestDistance = door, d
                    end
                end
            end
        end
    end
    return best
end

-- A stuck bot within 1.5 m of an open door is caught on its leaf: close it and open it the other way from now on.
-- True when one closed.
function Doors.Reswing(bot, feet)
    local now = Clock.now
    local fx, fy, fz = feet.x, feet.y, feet.z
    local cx, cz = math.floor(fx * INV_CELL), math.floor(fz * INV_CELL)
    local stuckSq = STUCK_REACH * STUCK_REACH
    for gx = cx - 1, cx + 1 do
        local row = gx * KEY_STRIDE
        for gz = cz - 1, cz + 1 do
            local bucket = grid[row + gz]
            if bucket then
                for i = 1, #bucket do
                    local door = bucket[i]
                    local ox, oz = door.x - fx, door.z - fz
                    local d2 = ox * ox + oz * oz
                    if d2 <= stuckSq and math.abs(door.y - fy) <= 2.5 then
                        local barrier = door.entity
                        if barrier and barrier.isValid and not barrier.isMoving then
                            local tries = reswings[door.id]
                            if not tries or now - tries.first > 15 then
                                tries = { count = 0, first = now, blockedUntil = tries and tries.blockedUntil or 0 }
                                reswings[door.id] = tries
                            end
                            if now >= tries.blockedUntil then
                                if tries.count >= 2 then
                                    tries.blockedUntil = now + 30
                                    tries.count = 0
                                    Log.Limited("door leave", string.format("door at [%.1f, %.1f] re-swung both ways and a bot is still stuck there - not the door, left alone for 30 s",
                                        door.x, door.z))
                                else
                                    local edges = barrier.edges
                                    if edges and #edges > 0 then
                                        local low, high = destinations(edges)
                                        if low == high then -- open: its edges all go back to closed
                                            local before = barrier.state
                                            local after = barrier:FollowEdge(edges[1].id, bot.player)
                                            if after and after ~= before then
                                                flipped[door.id] = not flipped[door.id]
                                                tries.count += 1
                                                Stats.Add("doorReswings")
                                                Log.Limited("door reswing", string.format("%s stuck %.1f m from an open door at [%.1f, %.1f] - closed it (state %d -> %d), it now opens the %s way",
                                                    bot.name, math.sqrt(d2), door.x, door.z, before, after,
                                                    flipped[door.id] and "flipped" or "default"))
                                                return true
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return false
end

-- Out through the nearest reachable door within `range` with navmesh 1.5 m past it on the far side (OpenAhead opens
-- it on the way). Skips doors blocked by an intervening wall or listed in `ignoreIds` (id -> untilTime).
-- Returns { door, point, id } or nil and why not.
function Doors.FindExit(feet, range, ignoreIds)
    local fx, fy, fz = feet.x, feet.y, feet.z
    local cx, cz = math.floor(fx * INV_CELL), math.floor(fz * INV_CELL)
    local span = math.max(1, math.ceil(range * INV_CELL))
    local r2 = range * range
    local now = Clock.now
    local near = {}
    for gx = cx - span, cx + span do
        local row = gx * KEY_STRIDE
        for gz = cz - span, cz + span do
            local bucket = grid[row + gz]
            if bucket then
                for i = 1, #bucket do
                    local door = bucket[i]
                    local ignored = ignoreIds and ignoreIds[door.id] and now < ignoreIds[door.id]
                    if not ignored then
                        local ox, oz = door.x - fx, door.z - fz
                        local d2 = ox * ox + oz * oz
                        if d2 < r2 and math.abs(door.y - fy) <= 2.5 then
                            near[#near + 1] = { door = door, distance = math.sqrt(d2) }
                        end
                    end
                end
            end
        end
    end
    if #near == 0 then
        return nil, "no door in range"
    end
    table.sort(near, function(a, b)
        return a.distance < b.distance
    end)
    local wallBlocked = false
    for k = 1, math.min(6, #near) do
        local door = near[k].door
        local dist = near[k].distance
        local at = door.position
        -- Reject doors in an adjacent room behind a solid wall (stop 0.7 m short so a closed door leaf itself passes).
        local blocked = false
        if dist > 1.3 then
            local scale = (dist - 0.7) / dist
            local toX = fx + (at.x - fx) * scale
            local toZ = fz + (at.z - fz) * scale
            blocked = RaycastManager:RaycastHits(OBSTACLE_FLAGS,
                vector.create(fx, fy + 1.2, fz),
                vector.create(toX, at.y + 1.2, toZ), 0.98) ~= false
        end
        if blocked then
            wallBlocked = true
            Stats.Add("doorExitWallBlocked")
        else
            for _, side in ipairs({ 1.5, -1.5 }) do
                local past = vector.create(at.x + door.fx * side, at.y, at.z + door.fz * side)
                -- The side away from the bot, on the navmesh.
                local away = (past.x - at.x) * (at.x - feet.x) + (past.z - at.z) * (at.z - feet.z) > 0
                local snapped = away and NavMesh:Snap(past)
                if snapped and math.abs(snapped.y - past.y) <= 1.5 and math.sqrt((snapped.x - past.x) ^ 2 + (snapped.z - past.z) ^ 2) <= 1.0 then
                    return { door = at, point = snapped, id = door.id }
                end
            end
        end
    end
    return nil, wallBlocked and "nearby door blocked by wall" or "no door with navmesh past it on the far side"
end

return Doors
