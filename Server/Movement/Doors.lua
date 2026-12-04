-- Doors and gates: opening a closed one ahead, and swinging an open one the other way when a bot is caught on its leaf.
-- Door triggers are client-only, so bots use barrier:FollowEdge (the server's handler for the client's open message).
-- A regular door: state 0 closed, with edges to open states 1 and 2 (one per side); each open state leads back to 0.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')

local Doors = {}

local REACH = 2.8        -- the door handle interaction's UseWithinRadius
local STUCK_REACH = 1.5  -- bots caught on an open leaf stand 0.5-1.1 m from the door
-- Doors don't move (their leaf does): refreshed every 10 s for doors streamed in later; every second cost up to 12 ms.
local REFRESH = 10.0

local doors = {}         -- { entity, position, fx, fz, id }
local refreshTimer = 0.0
-- Doors whose open side is flipped (a bot got stuck on the open leaf). Which open state is which side isn't in the data.
local flipped = {}
-- Re-swings per door: after both ways (2 within 15 s) with a bot still stuck, it isn't the door - left alone for 30 s.
local reswings = {}

function Doors.Reset()
    doors, flipped, reswings = {}, {}, {}
    refreshTimer = 0.0
end

-- Once per simulation tick: the live server doors (they don't move; their leaf does).
function Doors.Update(deltaTime)
    refreshTimer -= deltaTime
    if refreshTimer > 0 then
        return
    end
    refreshTimer = REFRESH
    local list = {}
    local iterator = EntityManager:GetIterator("ServerAnimatedBarrierEntity")
    local entity = iterator:Next()
    while entity do
        local barrier = BarrierEntity(entity)
        local transform = barrier and barrier.transform
        if transform then
            local forward = transform.forward
            local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
            table.insert(list, {
                entity = barrier,
                id = barrier.uniqueId,
                position = transform.trans,
                fx = length > 1e-3 and forward.x / length or 0,
                fz = length > 1e-3 and forward.z / length or 1,
            })
        end
        entity = iterator:Next()
    end
    doors = list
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
    for _, door in ipairs(doors) do
        local ox, oz = door.position.x - feet.x, door.position.z - feet.z
        local barrier = door.entity
        if math.abs(door.position.y - feet.y) <= 2.5 and ox * ox + oz * oz <= REACH * REACH and ox * dx + oz * dz >= -0.5
            and not barrier.isMoving then
            local maxDistance = barrier.maxDistance
            local edges = barrier.edges
            local low, high = destinations(edges)
            if #edges > 0 and low ~= high and not (maxDistance and maxDistance > 0 and ox * ox + oz * oz > maxDistance * maxDistance) then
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
                                bot.name, door.position.x, door.position.y, door.position.z, math.sqrt(ox * ox + oz * oz), before, after,
                                inFront and "in front of" or "behind", flipped[door.id] and ", flipped" or ""))
                        end
                        return after ~= nil and after ~= before -- (the first door acted on is the answer)
                    end
                end
            end
        end
    end
    return false
end

-- Whether one of the level's doors is within radius metres (flat) of position (Navigator's path check leaves doors alone).
function Doors.Near(position, radius)
    for _, door in ipairs(doors) do
        if (door.position.x - position.x) ^ 2 + (door.position.z - position.z) ^ 2 < radius * radius then
            return true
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

-- Full descriptor of the nearest door within radius metres on the same floor: { position, fx, fz, id }, or nil.
function Doors.NearestInfo(position, radius)
    local best, bestDistance = nil, radius * radius
    for _, door in ipairs(doors) do
        local d = (door.position.x - position.x) ^ 2 + (door.position.z - position.z) ^ 2
        if d < bestDistance and math.abs(door.position.y - position.y) <= 2.5 then
            best, bestDistance = door, d
        end
    end
    return best
end

-- A stuck bot within 1.5 m of an open door is caught on its leaf: close it and open it the other way from now on.
-- True when one closed.
function Doors.Reswing(bot, feet)
    local now = Clock.now
    for _, door in ipairs(doors) do
        local ox, oz = door.position.x - feet.x, door.position.z - feet.z
        local barrier = door.entity
        if math.abs(door.position.y - feet.y) <= 2.5 and ox * ox + oz * oz <= STUCK_REACH * STUCK_REACH and not barrier.isMoving then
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
                        door.position.x, door.position.z))
                else
                    local edges = barrier.edges
                    local low, high = destinations(edges)
                    if #edges > 0 and low == high then -- open: its edges all go back to closed
                        local before = barrier.state
                        local after = barrier:FollowEdge(edges[1].id, bot.player)
                        if after and after ~= before then
                            flipped[door.id] = not flipped[door.id]
                            tries.count += 1
                            Stats.Add("doorReswings")
                            Log.Limited("door reswing", string.format("%s stuck %.1f m from an open door at [%.1f, %.1f] - closed it (state %d -> %d), it now opens the %s way",
                                bot.name, math.sqrt(ox * ox + oz * oz), door.position.x, door.position.z, before, after,
                                flipped[door.id] and "flipped" or "default"))
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

-- Out through the nearest door within `range` with navmesh 1.5 m past it on the far side (OpenAhead opens it on the way).
-- Returns { door, point } or nil and why not.
function Doors.FindExit(feet, range)
    local near = {}
    for _, door in ipairs(doors) do
        local d = math.sqrt((door.position.x - feet.x) ^ 2 + (door.position.z - feet.z) ^ 2)
        if math.abs(door.position.y - feet.y) <= 2.5 and d < range then
            table.insert(near, { door = door, distance = d })
        end
    end
    if #near == 0 then
        return nil, "no door in range"
    end
    table.sort(near, function(a, b)
        return a.distance < b.distance
    end)
    for k = 1, math.min(6, #near) do
        local door = near[k].door
        local at = door.position
        for _, side in ipairs({ 1.5, -1.5 }) do
            local past = vector.create(at.x + door.fx * side, at.y, at.z + door.fz * side)
            -- The side away from the bot, on the navmesh.
            local away = (past.x - at.x) * (at.x - feet.x) + (past.z - at.z) * (at.z - feet.z) > 0
            local snapped = away and NavMesh:Snap(past)
            if snapped and math.abs(snapped.y - past.y) <= 1.5 and math.sqrt((snapped.x - past.x) ^ 2 + (snapped.z - past.z) ^ 2) <= 1.0 then
                return { door = at, point = snapped }
            end
        end
    end
    return nil, "no door with navmesh past it on the far side"
end

return Doors
