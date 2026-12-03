-- Bots in the level's vehicles: taking a free one (35% of lives) or riding along with a teammate, driving a navmesh
-- vehicle route to the goal, gun posts, watercraft and swimming ashore from ships, and stuck handling (reverse toward
-- breadcrumbs, then bail). The guns are Combat/TankGun's.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')
local Navigator = require('Navigator')
local Bounds = require('Bounds')
local TankGun = require('../Combat/TankGun')
local GameMode = require('../Objectives/GameMode')
local Perf = require('../Perf')
local Points = require('../Objectives/Points')
local VehicleTraps = require('VehicleTraps')
local Water = require('Water')
local Steering = require('Steering')
local Flying = require('Flying')

local Driving = {}

-- Gun posts: a stationary emplacement (some built by supports) or a towable gun. A bot holding its team's flag mans one
-- within POST_RANGE as a gunner seat; out after POST_IDLE s with nothing to shoot, or once the flag is lost.
local POST_RANGE = 30.0
local POST_FLAG_RANGE = 40.0
local POST_IDLE = 45.0
local AREA_MARGIN = 20.0 -- m: a route cut at the combat area ends this far short of the line
-- Only with a fight coming (held flags are mostly quiet): the flag contested, or an enemy within POST_ENEMY_RANGE of it.
local POST_ENEMY_RANGE = 120.0

local function gunPostType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("/veh_stationary_", 1, true) ~= nil or lower:find("/veh_towable_", 1, true) ~= nil
end

-- A towable gun fires shells at armour: it uses TankGun's main-gun path, not the MG gunner's.
local function towableType(controllableType)
    return (controllableType or ""):lower():find("/veh_towable_", 1, true) ~= nil
end

local TOWABLE_ARMOUR_RANGE = 150.0

-- Crewed enemy armour within `range` of `position`.
local function enemyArmourNear(position, team, range)
    for _, v in ipairs(Vehicles.List()) do
        if v.armour and (v.crewTeam == 3 - team) and (v.position.x - position.x) ^ 2 + (v.position.z - position.z) ^ 2 <= range * range then
            return true
        end
    end
    return false
end

-- Enemy soldiers and crewed enemy vehicles, by team: positions, read at most once a second for every bot's check.
local enemyCache = { at = -1e9, byTeam = { {}, {} } }

local function enemiesNear(position, team, range)
    if Clock.now - enemyCache.at >= 1.0 then
        enemyCache.at = Clock.now
        local byTeam = { {}, {} }
        for _, s in ipairs(PlayerManager:GetSoldierSnapshot()) do
            if (s.team == 1 or s.team == 2) and not s.manDown and s.position then
                table.insert(byTeam[s.team], s.position)
            end
        end
        for _, v in ipairs(Vehicles.List()) do
            if v.crewTeam == 1 or v.crewTeam == 2 then
                table.insert(byTeam[v.crewTeam], v.position)
            end
        end
        enemyCache.byTeam = byTeam
    end
    for _, p in ipairs(enemyCache.byTeam[3 - team] or {}) do
        if (p.x - position.x) ^ 2 + (p.z - position.z) ^ 2 <= range * range then
            return true
        end
    end
    return false
end

local CLAIM_RANGE = 40.0
local RIDE_RANGE = 25.0
local ARRIVE = 8.0
local WAYPOINT_REACHED = 8.0

local applySteering -- (below)
local claims = {}       -- vehicle id .. ":0" -> the bot walking to / sitting in its driver seat
local reservations = {} -- vehicle id .. ":" .. seat -> { bot, untilTime }: a passenger seat, held 10 s at a time by the
                        -- bot walking to it (one bot per seat)
local abandoned = {}    -- vehicle id -> { at, position }: left stuck by its crew
local postBarred = {}   -- gun post vehicle id -> Clock.now until which no bot takes it (refused, or idle)
local man               -- (the gun post's gunner, defined with ride)
local unloads = {}      -- watercraft id -> Clock.now its boat landed (its riders get out)
-- Deck spots walled in all round, per map: an amphibian there is never taken and its spawner gets no bot deploys.
-- A new one is only logged ("walled deck spot?"), checked by hand, then added here.
local WALLED_RANGE = 15.0
local walled = {
    MP_WakeIsland = { vector.create(-244.1, 0, -158.1), vector.create(-279.9, 0, -291.5), vector.create(-237.0, 0, -141.5) },
    -- (A ship's hold.)
    MP_Jungle = { vector.create(-585.8, 0, 221.0) },
}

local NONE = {}
local function walledMap()
    local map = Game:GetMapName() or ""
    return walled[map:match("([^/]+)$") or map] or NONE
end

-- Whether this spot is on a walled-in deck spot of this map.
function Driving.Walled(position)
    for _, spot in ipairs(walledMap()) do
        if (position.x - spot.x) ^ 2 + (position.z - spot.z) ^ 2 < WALLED_RANGE * WALLED_RANGE then
            return true
        end
    end
    return false
end

function Driving.Reset()
    claims, reservations, abandoned, postBarred, unloads = {}, {}, {}, {}, {}
end

local function groundType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("/veh_tank_", 1, true) or lower:find("/veh_halftrack_", 1, true) or lower:find("/veh_armoredcar_", 1, true)
        or lower:find("/veh_transport_", 1, true)
end

-- Watercraft: some HQs are ship decks with no navmesh, and water has no vehicle route. Afloat, a watercraft steers
-- straight for a landing point on the line to its goal; ashore, a boat is left with everyone out, an amphibian (LVT,
-- Ka-Mi) drives on like any tank.
local function watercraftType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("higgins", 1, true) ~= nil or lower:find("/veh_tank_lvt", 1, true) ~= nil
        or lower:find("ka-mi", 1, true) ~= nil or lower:find("/veh_boat_", 1, true) ~= nil
end

local function amphibiousType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("/veh_tank_lvt", 1, true) ~= nil or lower:find("ka-mi", 1, true) ~= nil
end

local function drivableType(controllableType)
    return groundType(controllableType) or watercraftType(controllableType)
end

local BOARD_WAIT = 6.0     -- s a watercraft's driver waits at the ship for riders to get in
local LANDED = 15.0        -- m from the landing point a boat counts as landed
local LANDED_KEEP = 120.0  -- s a soldier just landed by boat takes no watercraft
-- Swimming ashore: a bot spawned on a ship and still near it SWIM_AFTER s later (no boat took it) goes over the side and
-- swims for the landing point toward its goal, else the nearest capturable flag. SWIM_AFTER leaves boats time to load.
local SWIM_AFTER = 50.0
local SWIM_SHIP_RANGE = 80.0
local SWIM_GIVE_UP = 420.0 -- (long swims of 500 m+ at ~2 m/s)

-- A hull at the water surface (origin 2.5 m under to 1.5 m over it): afloat. (Not by navmesh: a flooded well deck has
-- soldier navmesh.)
local function afloat(position)
    local surface = Water.Surface(position)
    return surface ~= nil and position.y > surface - 2.5 and position.y < surface + 1.5
end

local onLand = Water.OnLand

-- Scan one bearing from `from` along unit (ux, uz) for landing ground after deep water.
-- Returns shore point and whether the water leg stayed inside `teamId`'s combat area.
local function scanLandingRay(from, ux, uz, maxDist, surface, minDistance, lastShore, teamId)
    local crossedWater = false
    local shore = nil
    local waterClean = true
    local checkWaterOob = teamId ~= nil and not Bounds.IsOutside(from, teamId)
    for t = 8, maxDist, 6 do
        local x, z = from.x + ux * t, from.z + uz * t
        local snap = NavMesh:Snap(vector.create(x, surface + 3, z))
        local land = snap and math.abs(snap.x - x) < 1 and math.abs(snap.z - z) < 1 and snap.y > surface - 0.5 and not Water.IsDeep(snap)
        if land and crossedWater and not shore and t >= (minDistance or 0) then
            if not teamId or not Bounds.IsOutside(snap, teamId) then
                if not lastShore then
                    return snap, waterClean
                end
                shore = snap
            end
        end
        if not land and Water.Depth(x, surface, z) >= 1.4 then
            crossedWater = true
            shore = nil
            if checkWaterOob and t >= 24 and Bounds.IsOutside(vector.create(x, surface, z), teamId) then
                waterClean = false
            end
        end
    end
    return shore, waterClean
end

-- Where a watercraft at `from` lands for `goal`: the first navmesh ground on the line to it after deep water (not the
-- ship's own deck), else the goal. With `lastShore` (swimmers) the last land before the goal, so an islet is skipped.
-- When `teamId` is given, skips out-of-bounds beaches and fans ±15..45 deg to keep the water approach inside bounds.
local LANDING_FAN = { 0, math.rad(15), math.rad(-15), math.rad(30), math.rad(-30), math.rad(45), math.rad(-45) }
local function landingPoint(from, goal, minDistance, lastShore, teamId)
    local dx, dz = goal.x - from.x, goal.z - from.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1 then
        return goal
    end
    local surface = Water.Surface(from) or from.y
    local maxDist = math.min(length, 800)
    local ux0, uz0 = dx / length, dz / length
    if not teamId then
        local shore = scanLandingRay(from, ux0, uz0, maxDist, surface, minDistance, lastShore, nil)
        return shore or goal
    end
    local fallbackShore = nil
    for _, off in ipairs(LANDING_FAN) do
        local c, s = math.cos(off), math.sin(off)
        local ux, uz = ux0 * c - uz0 * s, ux0 * s + uz0 * c
        local shore, clean = scanLandingRay(from, ux, uz, maxDist, surface, minDistance, lastShore, teamId)
        if shore then
            if clean then
                return shore
            end
            fallbackShore = fallbackShore or shore
        end
    end
    if fallbackShore then
        return fallbackShore
    end
    local anyShore = scanLandingRay(from, ux0, uz0, maxDist, surface, minDistance, lastShore, nil)
    return anyShore or goal
end


local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function wrapPi(angle)
    angle = math.fmod(angle + math.pi, 2 * math.pi)
    if angle < 0 then
        angle += 2 * math.pi
    end
    return angle - math.pi
end

-- The bot's vehicle trip, while it has one.
function Driving.Active(bot)
    return bot.drive ~= nil
end

local function seatKey(vehicleId, seat)
    return tostring(vehicleId) .. ":" .. seat
end

-- A trip's route search still under way: cancelled, or the native job stays queued until the level ends.
local function cancelRoute(d)
    if d and (d.request or 0) ~= 0 then
        NavMesh:CancelPath(d.request)
        d.request = 0
    end
end

local function release(bot, why)
    local d = bot.drive
    cancelRoute(d)
    if d and claims[seatKey(d.vehicleId, d.seat)] == bot then
        claims[seatKey(d.vehicleId, d.seat)] = nil
    end
    if d and why then
        Log.Limited("drive end", string.format("%s: %s", bot.name, why))
    end
    -- (A Higgins' passenger reads inVehicle false but its seat still holds it: check the seat too.)
    if bot.player.inVehicle or (d and d.vehicle and d.vehicle.isValid and d.vehicle:GetPlayerInEntry(d.seat) == bot.player) then
        bot.player:ExitVehicle(true)
    end
    TankGun.Forget(bot)
    bot.drive = nil
end

-- A trip's state. Timers count in bot think time (the real time since the bot's last think).
local function newTrip(vehicleId, entity, controllableType, seat, goal, phase)
    local lower = (controllableType or ""):lower()
    return { vehicleId = vehicleId, vehicle = entity, seat = seat, goal = goal, phase = phase, walkTime = 0.0,
        typeName = (controllableType or "?"):match("[^/]+$") or "?",
        -- A tank or a Universal Carrier turns on its tracks (pivots); the rest steer their front wheels.
        tracked = lower:find("/veh_tank_", 1, true) ~= nil or lower:find("universalcarrier", 1, true) ~= nil,
        watercraft = watercraftType(controllableType), amphibious = amphibiousType(controllableType),
        inTime = 0.0, request = 0, path = nil, waypoint = 1, repathTimer = 0.0, traceTimer = 0.0,
        progressTimer = 0.0, progressMark = nil, reverseTimer = 0.0, pivotTimer = 0.0, reverseTurn = 1.0, reverseCount = 0,
        reverseTarget = nil, blockedWait = 0.0, stuckTimer = 0.0, bestGoal = nil, goalMark = nil, markWaypoint = 1, crumbs = {},
        crew = false, holdTimer = 0.0, holds = 0 }
end

-- A bot that spawned in a vehicle's driver seat (TankDeploys): its crew. A crew stays in at the goal and holds still
-- when stuck instead of getting out (a tanker has only a pistol on foot).
function Driving.Adopt(bot, vehicle)
    local d = newTrip(vehicle.uniqueId, vehicle, vehicle.controllableType, 0, nil, "driving")
    d.crew = true
    d.progressMark, d.startPosition = vehicle.transform.trans, vehicle.transform.trans
    claims[seatKey(d.vehicleId, 0)] = bot
    bot.drive = d
    Vehicles.Track(vehicle)
end

-- The obstacle probes' rays (Steering's obstacle flags: static geometry and thin props).
local PROBE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Which input steers each vehicle type, learned by driving it: type -> { known, strafe, sign, attempts }. The first
-- driver tries EIAStrafe then EIAYaw for 0.7 s each; whichever turned the hull more (0.05 rad+) wins. Up to 4 tries.
local steerAxes = {}

local function hullYaw(v)
    return math.atan2(v.forward.x, v.forward.z)
end

-- After the drive's own steering (bot.move.turn, + = toward a smaller heading): the calibration, then the turn onto the
-- learned axis.
applySteering = function(bot, d, v, deltaTime)
    local move = bot.move
    -- A boat isn't calibrated (bumping in its ship gives junk results); both inputs turn a Higgins the same way, so it
    -- gets the turn on both, sign +.
    if d.watercraft and not d.amphibious then
        move.strafe = move.turn
        return
    end
    local axis = steerAxes[v.type or "?"]
    if not axis then
        axis = { known = false, strafe = false, sign = 1.0, attempts = 0 }
        steerAxes[v.type or "?"] = axis
    end
    if not axis.known and axis.attempts < 4 and (d.calPhase or 0) == 0 and d.reverseTimer <= 0 then
        d.calPhase, d.calTimer, d.calStartYaw = 1, 0.7, hullYaw(v)
    end
    if (d.calPhase or 0) ~= 0 then
        d.calTimer -= deltaTime
        move.forward = 0.5
        move.turn = d.calPhase == 2 and 1.0 or 0.0
        move.strafe = d.calPhase == 1 and 1.0 or 0.0
        if d.calTimer > 0 then
            return
        end
        local delta = wrapPi(hullYaw(v) - d.calStartYaw)
        if d.calPhase == 1 then
            d.calStrafeDelta, d.calPhase, d.calTimer, d.calStartYaw = delta, 2, 0.7, hullYaw(v)
            return
        end
        d.calPhase = 0
        axis.attempts += 1
        local strafeDelta, yawDelta = d.calStrafeDelta, delta
        if math.max(math.abs(strafeDelta), math.abs(yawDelta)) >= 0.05 then
            axis.known = true
            axis.strafe = math.abs(strafeDelta) > math.abs(yawDelta)
            local turned = axis.strafe and strafeDelta or yawDelta
            axis.sign = turned < 0 and 1.0 or -1.0
        end
        Log.Limited("steer calibration", string.format("steering calibration for %s by %s: EIAStrafe turned the hull %.3f rad, EIAYaw %.3f rad -> %s",
            tostring(v.type), bot.name, strafeDelta, yawDelta, axis.known and string.format("steer with %s (sign %s)",
                axis.strafe and "EIAStrafe" or "EIAYaw", axis.sign > 0 and "+" or "-") or "inconclusive, retry later"))
        return
    end
    if not axis.known then
        return
    end
    local turn = move.turn * axis.sign
    if axis.strafe then
        move.strafe, move.turn = turn, 0.0
    else
        move.turn = turn
    end
end

-- A bot found in a vehicle with no trip (spawned in one from the deploy screen, or entered one it lost track of): takes
-- it over - a driver's trip in seat 0, a ride in another - once the vehicle list has it. True when it did.
function Driving.TakeOver(bot)
    for _, v in ipairs(Vehicles.List()) do
        if v.entity.isValid then
            for seat = 0, v.entity.entryCount - 1 do
                if v.entity:GetPlayerInEntry(seat) == bot.player then
                    local d = newTrip(v.id, v.entity, v.type, seat, nil, seat == 0 and "driving" or "riding")
                    d.progressMark, d.startPosition = v.position, v.position
                    if seat == 0 then
                        claims[seatKey(v.id, 0)] = bot
                    end
                    bot.drive = d
                    Stats.Add("vehicleTakeOvers")
                    Log.Limited("drive in", string.format("%s took over the %s (seat %d)", bot.name, d.typeName, seat))
                    return true
                end
            end
        end
    end
    return false
end

-- A vehicle its crew left stuck is passed over for 5 minutes - while it still stands within 5 m of where it was left
-- (one that got moved is fine again).
local function wedged(v)
    local left = abandoned[v.id]
    return left ~= nil and Clock.now - left.at < 300 and flat(v.position, left.position) < 5
end

-- A trip to start (no enemy in view): ride in a teammate-driven vehicle with a free seat within 25 m, man a gun post,
-- or - if it wants a vehicle this life - drive the nearest free one within 40 m. About once a second (seat reads cost).
function Driving.Consider(bot, feet, goal)
    bot.driveCheck = (bot.driveCheck or 0) - 1
    if bot.driveCheck > 0 then
        return false
    end
    bot.driveCheck = 30 -- (about once a second at 30 thinks / s)
    local team = bot.player.teamId
    -- Just landed by boat: no watercraft for LANDED_KEEP s (riders in the shallows read as stranded).
    local justLanded = bot.boatLandedAt ~= nil and Clock.now - bot.boatLandedAt < LANDED_KEEP
    -- Left on the ships with no boat: over the side and swim (SWIM_AFTER).
    if bot.shipBorneAt then
        bot.shipBorneFrom = bot.shipBorneFrom or feet
        if Clock.now - bot.shipBorneAt > SWIM_AFTER and goal then
            local onShip = flat(feet, bot.shipBorneFrom) < SWIM_SHIP_RANGE
            bot.shipBorneAt, bot.shipBorneFrom = nil, nil
            if onShip then
                -- (80 m out at least: the ship's own decks read as land.)
                -- (The islet rule in sector modes only: elsewhere the first shore can be connected land across a lagoon.)
                local lastShore = GameMode.HasSectors()
                local landing = landingPoint(feet, goal, SWIM_SHIP_RANGE, lastShore, team)
                if landing == goal then
                    -- (No land on the line to the goal: toward the nearest capturable flag.)
                    local nearest, nearestD = nil, math.huge
                    for _, p in ipairs(Points.List()) do
                        if Points.IsCapturable(p) and flat(feet, p.position) < nearestD then
                            nearest, nearestD = p, flat(feet, p.position)
                        end
                    end
                    if nearest then
                        landing = landingPoint(feet, nearest.position, SWIM_SHIP_RANGE, lastShore, team)
                    end
                end
                bot.drive = { phase = "swimming", vehicleId = "swim", seat = -1, goal = goal, landing = landing,
                    start = Clock.now, from = feet, wet = false, lastFeet = feet, stillTime = 0.0, jumpTimer = 0.0 }
                Stats.Add("swimsAshore")
                Log.Limited("swim ashore", string.format("%s: no boat in %.0f s - over the side at [%.1f, %.1f, %.1f], swimming for [%.1f, %.1f, %.1f] %.0f m away",
                    bot.name, SWIM_AFTER, feet.x, feet.y, feet.z, landing.x, landing.y, landing.z, flat(feet, landing)))
                return true
            end
        end
    end
    for _, v in ipairs(Vehicles.List()) do
        local id = v.id
        if drivableType(v.type) and id ~= bot.avoidVehicleId and v.entity.isValid and v.entity.acceptsPlayers
            and flat(feet, v.position) <= RIDE_RANGE and not unloads[id] and not (justLanded and watercraftType(v.type))
            and not (amphibiousType(v.type) and Driving.Walled(v.position)) then
            local driver = v.entity:GetPlayerInEntry(0)
            -- (A watercraft's driver may still be walking to it: its claim counts, so a boat fills before it leaves.)
            local claimer = watercraftType(v.type) and claims[seatKey(id, 0)]
            if (driver and driver ~= bot.player and driver.teamId == team) or (not driver and claimer and claimer ~= bot) then
                for s = 1, v.entity.entryCount - 1 do
                    local key = seatKey(id, s)
                    local reserved = reservations[key]
                    if not v.entity:GetPlayerInEntry(s) and not (reserved and reserved.bot ~= bot and reserved.untilTime > Clock.now) then
                        reservations[key] = { bot = bot, untilTime = Clock.now + 10 }
                        bot.drive = newTrip(id, v.entity, v.type, s, goal, "walking")
                        Stats.Add("rideClaims")
                        Log.Limited("drive start", string.format("%s going to ride in seat %d of the %s %.0f m away", bot.name, s,
                            bot.drive.typeName, flat(feet, v.position)))
                        return true
                    end
                end
            end
        end
    end
    -- A gun post by the flag it holds (bot and gun within POST_FLAG_RANGE of it, gun within POST_RANGE of the bot).
    local o = bot.objective
    local flag = o and o.flag and Points.Get(o.flag.key)
    if flag and Points.Secured(flag, team) and flat(feet, flag.position) <= POST_FLAG_RANGE
        and (flag.contested or enemiesNear(flag.position, team, POST_ENEMY_RANGE)) then
        for _, v in ipairs(Vehicles.List()) do
            local id = v.id
            local key = seatKey(id, 0)
            if gunPostType(v.type) and v.entity.isValid and v.entity.acceptsPlayers and not v.entity:GetPlayerInEntry(0)
                and not (claims[key] and claims[key] ~= bot) and Clock.now >= (postBarred[id] or 0)
                and flat(feet, v.position) <= POST_RANGE and flat(flag.position, v.position) <= POST_FLAG_RANGE then
                claims[key] = bot
                bot.drive = newTrip(id, v.entity, v.type, 0, nil, "walking")
                bot.drive.post = true
                bot.drive.postFlag = flag.key
                Stats.Add("gunPostClaims")
                Log.Limited("gun post", string.format("%s going to man the %s %.0f m away (flag %s)", bot.name, bot.drive.typeName,
                    flat(feet, v.position), flag.name))
                return true
            end
        end
    end
    -- A towable AT gun anywhere (they stand by HQs, not flags): taken while crewed enemy armour is within range of it.
    for _, v in ipairs(Vehicles.List()) do
        local id = v.id
        local key = seatKey(id, 0)
        if towableType(v.type) and v.entity.isValid and v.entity.acceptsPlayers and not v.entity:GetPlayerInEntry(0)
            and not (claims[key] and claims[key] ~= bot) and Clock.now >= (postBarred[id] or 0)
            and flat(feet, v.position) <= POST_RANGE and enemyArmourNear(v.position, team, TOWABLE_ARMOUR_RANGE) then
            claims[key] = bot
            bot.drive = newTrip(id, v.entity, v.type, 0, nil, "walking")
            bot.drive.post = true
            Stats.Add("towableClaims")
            Log.Limited("gun post", string.format("%s going to man the %s %.0f m away (enemy armour within %.0f m)", bot.name,
                bot.drive.typeName, flat(feet, v.position), TOWABLE_ARMOUR_RANGE))
            return true
        end
    end
    -- Stranded off the navmesh (a ship deck) with a watercraft within CLAIM_RANGE: take it, whatever the roll.
    if not bot.wantsVehicle and not justLanded then
        for _, v in ipairs(Vehicles.List()) do
            if watercraftType(v.type) and v.entity.isValid and not unloads[v.id] and flat(feet, v.position) <= CLAIM_RANGE
                and not (amphibiousType(v.type) and Driving.Walled(v.position)) then
                if onLand(feet) then
                    break
                end
                bot.wantsVehicle = true
                Stats.Add("strandedBoarding")
                Log.Limited("boat stranded", string.format("%s is off the navmesh at [%.1f, %.1f, %.1f] with the %s %.0f m away - taking it ashore",
                    bot.name, feet.x, feet.y, feet.z, (v.type or "?"):match("[^/]+$") or "?", flat(feet, v.position)))
                break
            end
        end
    end
    if not bot.wantsVehicle then
        return false
    end
    local best, bestD = nil, CLAIM_RANGE
    local ashore = nil -- (a boat only takes a stranded bot; asked once)
    for _, v in ipairs(Vehicles.List()) do
        local id = v.id
        local boat = watercraftType(v.type) and not amphibiousType(v.type)
        if boat and ashore == nil and flat(feet, v.position) < bestD then
            ashore = onLand(feet)
        end
        if drivableType(v.type) and id ~= bot.avoidVehicleId and v.entity.isValid and v.entity.acceptsPlayers and not wedged(v)
            and not unloads[id] and not (boat and ashore ~= false) and not (justLanded and watercraftType(v.type))
            and not (amphibiousType(v.type) and Driving.Walled(v.position)) then
            -- (An amphibian counts 15 m nearer for a bot off the navmesh: it drives on ashore, and a parked one blocks
            -- its spawner's deploys.)
            local d = flat(feet, v.position)
            if amphibiousType(v.type) then
                if ashore == nil then
                    ashore = onLand(feet)
                end
                if ashore == false then
                    d -= 15
                end
            end
            local claim = claims[seatKey(id, 0)]
            if d < bestD and not v.entity:GetPlayerInEntry(0) and not (claim and claim ~= bot) then
                best, bestD = v, d
            end
        end
    end
    if not best then
        bot.wantsVehicle = false -- nothing near: on foot this life
        return false
    end
    claims[seatKey(best.id, 0)] = bot
    bot.drive = newTrip(best.id, best.entity, best.type, 0, goal, "walking")
    Stats.Add("driveClaims")
    Log.Limited("drive start", string.format("%s going to drive the %s %.0f m away", bot.name, bot.drive.typeName, bestD))
    return true
end

-- Walking to the vehicle and getting in. True while walking (it owns the move).
local function walk(bot, transform, deltaTime)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    if not v or not d.vehicle.isValid then
        release(bot, "the vehicle is gone")
        return false
    end
    local distance = flat(transform.trans, v.position)
    if d.seat > 0 then
        -- A ride: while a teammate drives it within 25 m and the seat is free - no time limit. The reservation is renewed
        -- as it walks.
        local driver = d.vehicle:GetPlayerInEntry(0)
        local claimer = d.watercraft and not driver and claims[seatKey(d.vehicleId, 0)]
        if (not driver and not claimer) or (driver and driver.teamId ~= bot.player.teamId) or distance > RIDE_RANGE
            or d.vehicle:GetPlayerInEntry(d.seat) then
            release(bot, "the ride in the " .. d.typeName .. " is off")
            return false
        end
        reservations[seatKey(d.vehicleId, d.seat)] = { bot = bot, untilTime = Clock.now + 10 }
        if distance >= 5.0 then
            Navigator.NavigateTo(bot, transform, v.position, deltaTime, true, true)
            return true
        end
        if bot.player:EnterVehicle(d.vehicle, d.seat) then
            d.phase = "riding"
            d.progressMark, d.startPosition = v.position, v.position
            Stats.Add("rideEntered")
            Log.Limited("drive in", string.format("%s in the %s, seat %d", bot.name, d.typeName, d.seat))
            return true
        end
        release(bot, "the " .. d.typeName .. " refused seat " .. d.seat)
        return false
    end
    -- The driver's seat: taken by someone else, or 30 s of walking - on foot this life.
    d.walkTime += deltaTime
    if d.vehicle:GetPlayerInEntry(0) or d.walkTime > 30 then
        Stats.Add("driveWalkTimeouts")
        bot.wantsVehicle = false
        release(bot, "the " .. d.typeName .. " is taken or out of reach")
        return false
    end
    if distance >= 4.5 then
        Navigator.NavigateTo(bot, transform, v.position, deltaTime, true, true)
        return true
    end
    local entered = bot.player:EnterVehicle(d.vehicle, 0)
    if d.post then
        if entered then
            d.phase = "manning"
            d.idle = 0.0
            Stats.Add("gunPostEntered")
            Log.Limited("gun post in", string.format("%s manning the %s", bot.name, d.typeName))
            return true
        end
        postBarred[d.vehicleId] = Clock.now + 60
        release(bot, "the " .. d.typeName .. " refused its gunner")
        return false
    end
    bot.wantsVehicle = entered
    if entered then
        d.phase = "driving"
        d.progressMark, d.startPosition = v.position, v.position
        Stats.Add("driveEntered")
        Log.Limited("drive in", string.format("%s in the %s, seat 0", bot.name, d.typeName))
        return true
    end
    release(bot, "the " .. d.typeName .. " refused the driver's seat")
    return false
end


-- A crewed vehicle within 9 m ahead of this one (60-degree cone) - a blocker that moves on its own.
local function crewedVehicleAhead(v)
    local fx, fz = v.forward.x, v.forward.z
    local length = math.sqrt(fx * fx + fz * fz)
    if length < 1e-3 then
        return false
    end
    for _, other in ipairs(Vehicles.List()) do
        if other.id ~= v.id and other.crewTeam ~= 0 then
            local ox, oz = other.position.x - v.position.x, other.position.z - v.position.z
            local od = math.sqrt(ox * ox + oz * oz)
            if od > 0.5 and od < 9 and (ox * fx + oz * fz) / (od * length) > 0.5 then
                return true
            end
        end
    end
    return false
end

-- The driver: a vehicle-layer path to the goal, followed with the learned steering axis and throttle, plus stuck handling.
local function drive(bot, deltaTime, alive)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    d.inTime += deltaTime
    -- An armoured vehicle's main gun (Combat/TankGun): with a target the tank stands and fights (not counted as stuck).
    if v and v.armour and bot.player.inVehicle then
        local gunStart = Perf.Start()
        local stop, turn, target = TankGun.Update(bot, v, alive, deltaTime)
        Perf.Stop("tankGun", gunStart) -- (TEST PERF: inside "driving")
        -- Outside the combat area the gun fires on the move: stopping there to fight gets the crew killed as deserters.
        if bot.bounds and bot.bounds.outside then
            stop, target = false, nil
        end
        if bot.tankGun.bailOut then
            -- A fixed gun that couldn't be laid for 10 s: out, to fight on foot.
            bot.avoidVehicleId, bot.wantsVehicle = d.vehicleId, false
            release(bot, "its fixed gun couldn't be laid on a target for 10 s - fighting on foot")
            return
        end
        -- A fight is progress (the stuck timer and the failed reverses start over) - until the gun has had no shot at
        -- its target for 6 s; then the tank drives on and they count again.
        d.fighting = target ~= nil and bot.tankGun.fightBlocked <= 6.0
        if d.fighting then
            d.stuckTimer, d.reverseCount = 0.0, 0
            d.progressTimer, d.progressMark = 0.0, v.position -- (no back-off either)
        end
        -- Stopped for a near target; the hull turns to it only when the gun can't reach it in elevation.
        -- (Not while reversing out of a wedge.)
        if stop and d.reverseTimer <= 0 then
            bot.move.forward, bot.move.turn = 0, turn
            applySteering(bot, d, v, deltaTime)
            return
        end
    else
        d.fighting = false
    end
    -- (A deployed vehicle shows in Vehicles' list on its next refresh - Vehicles.Track - so a moment without it is fine.)
    if (not v and (d.inTime > 2 or not d.vehicle.isValid)) or (not bot.player.inVehicle and d.inTime > 1.5) then
        release(bot, "out of the vehicle")
        return
    end
    if not v then
        return
    end
    -- A crew holding still after getting stuck (20 s as a gun position, then it drives again).
    if d.holdTimer > 0 then
        d.holdTimer -= deltaTime
        if d.holdTimer <= 0 then
            d.repathTimer = 0.0
        end
        return
    end
    if not d.goal then
        return
    end
    local position = v.position
    -- Within 8 m of the goal the vehicle stands and everyone stays in: vehicles fight, so nobody gets out on arrival.
    if flat(position, d.goal) < ARRIVE then
        if not d.arrived then
            d.arrived = true
            Stats.Add("driveArrived")
            Log.Limited("drive arrived", string.format("%s's %s at its goal (%.0f m) - holding there", bot.name, d.typeName,
                flat(position, d.goal)))
        end
        d.stuckTimer, d.progressTimer, d.reverseCount = 0.0, 0.0, 0
        return
    end
    d.arrived = false
    local forward = v.forward
    local fwdLength = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
    local fwdX, fwdZ = forward.x / math.max(fwdLength, 1e-3), forward.z / math.max(fwdLength, 1e-3)
    -- Ground speed (smoothed).
    if d.lastPosition and deltaTime > 1e-4 then
        local step = flat(position, d.lastPosition)
        if step < 20 then
            d.speed = (d.speed or 0) + (step / deltaTime - (d.speed or 0)) * 0.2
        end
    end
    d.lastPosition = position
    -- Breadcrumbs (a point every 4 m driven, the last 12): where a reverse backs out to - the road it came on.
    local crumbs = d.crumbs
    if #crumbs == 0 or flat(position, crumbs[#crumbs]) > 4 then
        table.insert(crumbs, position)
        if #crumbs > 12 then
            table.remove(crumbs, 1)
        end
    end
    -- Afloat, a watercraft has no navmesh route: after BOARD_WAIT s for riders, straight for its landing point. Landed
    -- (near the point, out of the water, or aground): a boat is left with everyone out, an amphibian drives on.
    local sailing = false
    if d.watercraft and not d.ashore then
        local floating = afloat(position)
        if not d.sailed and not floating and d.amphibious and not d.forceSail then
            d.ashore = true -- (a boat always sails: it can start well above the water inside its ship)
        end
        sailing = not d.ashore
        if sailing then
            cancelRoute(d)
            d.path = nil
            local team = bot.player.teamId
            if not d.landing or flat(d.landingGoal, d.goal) > 30 or Bounds.IsOutside(d.landing, team) then
                d.landing, d.landingGoal = landingPoint(position, d.goal, nil, nil, team), d.goal
                Stats.Add("boatCourses")
                Log.Limited("boat course", string.format("%s's %s at [%.1f, %.1f, %.1f] (water %s): landing at [%.1f, %.1f, %.1f], %.0f m away, for a goal %.0f m away",
                    bot.name, d.typeName, position.x, position.y, position.z, tostring(Water.Surface(position)), d.landing.x,
                    d.landing.y, d.landing.z, flat(position, d.landing), flat(position, d.goal)))
            end
            if not d.sailed then
                if d.inTime < BOARD_WAIT then
                    bot.move.forward, bot.move.turn = 0.0, 0.0
                    d.stuckTimer, d.progressTimer, d.progressMark = 0.0, 0.0, position
                    return
                end
                d.sailed, d.sailStart, d.sailFrom = true, Clock.now, position
                -- Out of the ship first: 35 m straight along the way it lies (turning at once spins it against the hull),
                -- astern when the way ahead is blocked and astern is free.
                -- (Free distance each way, from 6 m out: a Higgins is ~11 m long.)
                local function free(sign)
                    local from = vector.create(position.x + fwdX * 6 * sign, position.y + 1.5, position.z + fwdZ * 6 * sign)
                    local hit = RaycastManager:Raycast(from, vector.create(from.x + fwdX * 30 * sign, from.y, from.z + fwdZ * 30 * sign),
                        PROBE_FLAGS, 0.98)
                    return hit and flat(from, hit.position) or 30.0
                end
                local ahead, astern = free(1), free(-1)
                d.exitAstern = astern > ahead + 3 and not d.deckPath
                local sign = d.exitAstern and -1 or 1
                d.exitPoint = vector.create(position.x + fwdX * 35 * sign, position.y, position.z + fwdZ * 35 * sign)
                -- A deck amphibian (forceSail) drives off the deck's edge into the water. The edge: the first of 8
                -- bearings (nearest the landing's first) with no wall in the way and no deck under the point.
                local edge = nil
                if d.forceSail then
                    local surface = Water.Surface(position) or (position.y - 5)
                    local base = math.atan2(d.landing.x - position.x, d.landing.z - position.z)
                    -- (The wall ray starts 5 m out, past the hull, or it hits the vehicle itself.)
                    local why = {}
                    for _, k in ipairs({ 0, 1, -1, 2, -2, 3, -3, 4 }) do
                        local angle = base + k * math.pi / 4
                        local dx, dz = math.sin(angle), math.cos(angle)
                        -- (At 0.5 m too: decks have a ~1 m bulwark; its gaps are the ways off.)
                        local from = vector.create(position.x + dx * 5, position.y + 1.5, position.z + dz * 5)
                        local fromLow = vector.create(from.x, position.y + 0.5, from.z)
                        -- (Out to 50 m: along the ship the deck can run on, with the way off at its end.)
                        local reason = "deck to 50 m"
                        for _, reach in ipairs({ 8, 12, 16, 20, 26, 32, 38, 44, 50 }) do
                            local x, z = position.x + dx * reach, position.z + dz * reach
                            local wall = RaycastManager:Raycast(from, vector.create(x, from.y, z), PROBE_FLAGS, 0.98)
                                or RaycastManager:Raycast(fromLow, vector.create(x, fromLow.y, z), PROBE_FLAGS, 0.98)
                            if wall then
                                reason = string.format("wall at %.0f m", 5 + flat(from, wall.position))
                                break -- (a wall or the superstructure this way)
                            end
                            local deck = RaycastManager:Raycast(vector.create(x, position.y + 1, z), vector.create(x, surface - 1, z), PROBE_FLAGS, 0.98)
                            if not deck or deck.position.y < surface + 0.5 then
                                edge = { dx = dx, dz = dz, reach = reach, off = math.deg(angle - base) }
                                break
                            end
                        end
                        if edge then
                            break
                        end
                        table.insert(why, string.format("%+d: %s", k * 45, reason))
                    end
                    if not edge then
                        -- (Walled in: left after 5 s, not 35.)
                        d.noEdge = true
                        -- (Only logged, not learned: a vehicle on land near water can read as walled by mistake.)
                        Log.Limited("deck edge", string.format("%s's %s at [%.1f, %.1f, %.1f]: no deck edge found (%s)", bot.name, d.typeName,
                            position.x, position.y, position.z, table.concat(why, ", ")))
                        if not Driving.Walled(position) then
                            -- Not a known walled deck: back to its route on land, not left. sailed stays set, so it isn't
                            -- sent sailing again.
                            Log.Info(string.format("walled deck spot? check it, then add to Driving's walled list: vector.create(%.1f, 0, %.1f) (%s) - driving its route instead",
                                position.x, position.z, d.typeName))
                            d.forceSail, d.ashore, d.noEdge, d.deckPath, d.exitPoint = false, true, false, nil, nil
                            return
                        end
                    end
                    if edge then
                        -- (Log what stands low on the way: a rail under the 1.5 m wall ray can stop it on deck.)
                        local low = {}
                        for _, h in ipairs({ 0.3, 0.8, 1.2 }) do
                            local from = vector.create(position.x + edge.dx * 5, position.y + h, position.z + edge.dz * 5)
                            local hit = RaycastManager:Raycast(from, vector.create(position.x + edge.dx * (edge.reach + 4), from.y,
                                position.z + edge.dz * (edge.reach + 4)), PROBE_FLAGS, 0.98)
                            table.insert(low, string.format("%.1f m: %s", h, hit and string.format("hit at %.1f m", 5 + flat(from, hit.position)) or "clear"))
                        end
                        Log.Limited("deck edge low", string.format("%s's %s: low rays toward the edge (%.0f m) - %s", bot.name, d.typeName,
                            edge.reach, table.concat(low, ", ")))
                        d.exitAstern, d.deckPath, d.exitDrop = false, nil, true
                        d.exitPoint = vector.create(position.x + edge.dx * (edge.reach + 15), position.y, position.z + edge.dz * (edge.reach + 15))
                        Stats.Add("amphibianDeckDrops")
                    end
                end
                Stats.Add(d.exitAstern and "boatExitsAstern" or "boatExitsAhead")
                Log.Limited("boat exit", string.format("%s's %s leaving its ship %s (free %.0f m ahead, %.0f m astern), then %.0f m to the landing",
                    bot.name, d.typeName, edge and string.format("off the deck's edge %.0f m away, %.0f deg off the landing", edge.reach, edge.off)
                    or d.exitAstern and "astern" or "ahead", ahead, astern, flat(position, d.landing)))
                Stats.Add("boatDepartures")
            end
            -- (An edge drop runs until it floats - its edge can be 50 m off - or 30 s; cancel a straight exit early if
            -- it points outside the combat area once clear of the ship.)
            if d.exitPoint and (d.exitDrop and (afloat(position) or Clock.now - d.sailStart > 30)
                or not d.exitDrop and (flat(position, d.sailFrom) > 30 or Clock.now - d.sailStart > 15
                    or (flat(position, d.sailFrom) > 15 and Bounds.IsOutside(d.exitPoint, team)))) then
                d.exitDrop = false
                d.exitPoint, d.exitAstern = nil, false
            end
            if d.exitAstern then
                -- Straight astern out of the ship (no back-off counting meanwhile).
                bot.move.forward, bot.move.turn = -1.0, 0.0
                d.stuckTimer, d.progressTimer, d.progressMark, d.reverseCount = 0.0, 0.0, position, 0
                applySteering(bot, d, v, deltaTime)
                return
            end
            if d.forceSail and d.sailStart and Clock.now - d.sailStart > (d.noEdge and 5 or 35) and not afloat(position)
                and flat(position, d.sailFrom) < 40 then
                -- (In unloads: crew and riders out, and never taken again this level.)
                unloads[d.vehicleId] = Clock.now
                bot.avoidVehicleId = d.vehicleId
                Stats.Add("amphibiansDeckBound")
                Log.Limited("boat deck bound", string.format("%s's %s still on its deck at [%.1f, %.1f, %.1f] after 20 s - left there, not taken again",
                    bot.name, d.typeName, position.x, position.y, position.z))
                release(bot, nil)
                return
            end
            d.sailTrace = (d.sailTrace or 0) - deltaTime
            if d.sailTrace <= 0 then
                d.sailTrace = 3.0
                local surface = Water.Surface(position)
                Log.Limited("boat trace", string.format("%s's %s sailing at [%.1f, %.1f, %.1f] (%s the water), %.1f m/s, %.0f m to the landing, %.0f s out, %d failed back-off(s); hull %.0f deg, course %.0f deg, off by %.0f deg, leaving the ship %d",
                    bot.name, d.typeName, position.x, position.y, position.z,
                    surface and string.format("%+.1f m on", position.y - surface) or "no", d.speed or 0, flat(position, d.landing),
                    Clock.now - d.sailStart, d.reverseCount, math.deg(math.atan2(v.forward.x, v.forward.z)),
                    math.deg(math.atan2(v.velocityX, v.velocityZ)), math.deg(d.sailError or 0), d.exitPoint and 1 or 0))
            end
        end
        local toLanding = d.landing and flat(position, d.landing) or math.huge
        -- (Out of the water only once it has gone 20 m: a boat starting high in its ship isn't landed.)
        local ashore = d.sailed and not floating and d.sailFrom ~= nil and flat(position, d.sailFrom) > SWIM_SHIP_RANGE
        -- (Or aground anywhere soldiers walk, e.g. a sand spit short of the point - but only 80 m+ from where it set off,
        -- since the ship's deck has navmesh too.)
        local landed = sailing and d.sailed and (ashore or toLanding < LANDED
            or (d.reverseCount >= 1 and (toLanding < 45 or onLand(position)) and flat(position, d.sailFrom) > SWIM_SHIP_RANGE))
        if landed and not d.amphibious then
            local aboard = 0
            for seat = 0, d.vehicle.entryCount - 1 do
                if d.vehicle:GetPlayerInEntry(seat) then
                    aboard += 1
                end
            end
            unloads[d.vehicleId] = Clock.now
            abandoned[d.vehicleId] = { at = Clock.now, position = position }
            bot.avoidVehicleId, bot.boatLandedAt = d.vehicleId, Clock.now
            Stats.Add("boatLandings")
            Stats.Add("boatLandedSoldiers", aboard)
            Log.Limited("boat landed", string.format("%s's %s landed at [%.1f, %.1f, %.1f] (%s), %.0f m from its landing point, %.0f s after leaving - %d aboard get out",
                bot.name, d.typeName, position.x, position.y, position.z, ashore and "out of the water" or toLanding < LANDED and "at the point"
                or "aground", toLanding, Clock.now - (d.sailStart or Clock.now), aboard))
            release(bot, nil)
            return
        end
        if landed then
            d.ashore, d.landing, d.repathTimer, d.reverseCount, d.stuckTimer = true, nil, 0.0, 0, 0.0
            sailing = false
            Stats.Add("amphibiousAshore")
            Log.Limited("boat landed", string.format("%s's %s ashore at [%.1f, %.1f, %.1f] after %.0f s afloat (%s) - on along the navmesh",
                bot.name, d.typeName, position.x, position.y, position.z, Clock.now - (d.sailStart or Clock.now),
                ashore and "out of the water" or toLanding < LANDED and "at the point" or "aground"))
        end
    end
    -- The route: re-planned every 8 s or when the goal moved 15 m+; a vehicle-sized search first, a soldier-sized one
    -- once after a vehicle-sized one found nothing (a tight spawn bay); five failures in a row count as stuck.
    d.repathTimer -= deltaTime
    local goalMoved = not d.pathGoal or flat(d.goal, d.pathGoal) > 15
    if not sailing and d.request == 0 and (d.repathTimer <= 0 or goalMoved) then
        d.requestWide = not d.narrowNext
        d.narrowNext = false
        d.request = NavMesh:RequestPath(position, d.goal, math.random(1, 1000000), d.requestWide, true)
        d.pathGoal = d.goal
        d.repathTimer = 8.0
    end
    if d.request ~= 0 then
        local state, points = NavMesh:TakePath(d.request)
        if state ~= "pending" then
            d.request = 0
            -- An amphibian on its ship's deck (dry, so taken as ashore) gets no real route - the deck's navmesh ends at
            -- the rail: within 8 m over the water with no route or a partial one ending 50 m+ short, it sails instead.
            if d.amphibious and d.ashore and not d.sailed and not d.forceSail
                and (state == "failed" or (state == "partial" and points and #points > 0 and flat(points[#points], d.goal) > 50)) then
                local surface = Water.Surface(position)
                if surface and position.y - surface < 8 then
                    d.forceSail, d.ashore, d.inTime = true, false, BOARD_WAIT
                    d.pathFailures, d.routeStuck, d.stuckTimer, d.reverseCount, d.path = 0, false, 0.0, 0, nil
                    -- The partial route ends at the deck's ramp / edge, the way off: driven to its end first.
                    if state == "partial" and points and #points > 0 then
                        d.deckPath, d.deckWaypoint = points, 1
                    end
                    Stats.Add("amphibiansOffDeck")
                    Log.Limited("boat course", string.format("%s's %s on a deck at [%.1f, %.1f, %.1f] (%.1f m over the water) has no route (%s) - sailing",
                        bot.name, d.typeName, position.x, position.y, position.z, position.y - surface, state))
                end
            end
            if state == "failed" then
                Stats.Add("drivePathsFailed")
                d.pathFailures = (d.pathFailures or 0) + 1
                if d.pathFailures >= 5 then
                    d.pathFailures, d.routeStuck, d.stuckTimer = 0, true, 26.0
                    Log.Limited("drive no route", string.format("%s in the %s - no vehicle route for 5 tries, treating it as stuck", bot.name, d.typeName))
                end
            end
            if d.requestWide and (state == "failed" or (state == "partial" and (not points or #points < 2))) then
                d.narrowNext, d.repathTimer = true, 0.0
            end
            if (state == "ready" or state == "partial") and points then
                d.pathFailures, d.routeStuck = 0, false
                -- Planned from where the vehicle WAS: start at the waypoint nearest it now, then skip any behind it on
                -- the way to the goal; planned from too far back (12 m+), a fresh one at once.
                local start, best = 1, math.huge
                for i, point in ipairs(points) do
                    local dist = flat(position, point)
                    if dist < best then
                        start, best = i, dist
                    end
                end
                local gx, gz = d.goal.x - position.x, d.goal.z - position.z
                while start < #points and (points[start].x - position.x) * gx + (points[start].z - position.z) * gz < 0 do
                    start += 1
                end
                d.path, d.waypoint, d.markWaypoint = points, start, start
                if best > 12 then
                    d.repathTimer = 0.0
                end
                Stats.Add("drivePaths")
                -- The route against the combat area, as Navigator's checkArea: where it leaves, the spot is blocked and
                -- the route asked again, up to 3 times a goal; then, or for a goal outside, cut short of the line.
                -- Already outside: only the part after the way back in is checked; a route that never comes back in is
                -- swapped for the last spot inside.
                local checkFrom, checkFirst = position, start
                if Bounds.IsOutside(position, bot.player.teamId) then
                    local k = start
                    while k <= #points and Bounds.IsOutside(points[k], bot.player.teamId) do
                        k += 1
                    end
                    local back = bot.bounds and (bot.bounds.returnTo or bot.bounds.lastInside)
                    if k > #points and back then
                        table.clear(points)
                        table.insert(points, back)
                        d.waypoint, d.markWaypoint, start = 1, 1, 1
                        k = 2
                        Stats.Add("drivePathsBackInside")
                    end
                    checkFrom, checkFirst = points[math.min(k, #points)], k + 1
                end
                local outside, lastInside = Bounds.FirstOutside(points, checkFirst, checkFrom, bot.player.teamId, 6.0, 500.0)
                if outside then
                    local sameGoal = d.areaGoal and flat(d.areaGoal, d.goal) < 10
                    d.areaReplans = sameGoal and (d.areaReplans or 0) or 0
                    d.areaGoal = d.goal
                    if d.areaReplans >= 3 or Bounds.IsOutside(d.goal, bot.player.teamId) then
                        for j = #points, math.max(lastInside, start - 1) + 1, -1 do
                            table.remove(points, j)
                        end
                        -- And AREA_MARGIN m short of the line: vehicles roll past their last waypoint.
                        while #points >= start and flat(points[#points], outside) < AREA_MARGIN do
                            table.remove(points, #points)
                        end
                        Stats.Add("drivePathsCutAtArea")
                        Log.Limited("drive area cut", string.format("%s in the %s: its route leaves the combat area at [%.0f, %.0f] - cut at the line",
                            bot.name, d.typeName, outside.x, outside.z))
                    else
                        d.areaReplans += 1
                        NavMesh:MarkBlocked(outside, 12.0, 300)
                        d.repathTimer = 0.0
                        Stats.Add("drivePathsOutOfArea")
                        Log.Limited("drive area", string.format("%s in the %s: its route leaves the combat area at [%.0f, %.0f] - blocked, asking again",
                            bot.name, d.typeName, outside.x, outside.z))
                    end
                end
            end
        end
    end
    local target = d.goal
    if d.path then
        while d.waypoint <= #d.path and flat(position, d.path[d.waypoint]) < WAYPOINT_REACHED do
            d.waypoint += 1
        end
        if d.waypoint <= #d.path then
            target = d.path[d.waypoint]
        end
    end
    -- Route used up, or none at all: park there (fight from the turret) instead of driving blind at the goal.
    local parked = not d.path or d.waypoint > #d.path
    if sailing then
        -- (A deck amphibian: its partial route to the deck's end first, until it floats.)
        if d.deckPath then
            while d.deckWaypoint <= #d.deckPath and flat(position, d.deckPath[d.deckWaypoint]) < 4 do
                d.deckWaypoint += 1
            end
            if d.deckWaypoint > #d.deckPath or afloat(position) then
                d.deckPath = nil
                Log.Limited("boat course", string.format("%s's %s off the deck at [%.1f, %.1f, %.1f] - on for the landing", bot.name,
                    d.typeName, position.x, position.y, position.z))
            end
        end
        target, parked = d.deckPath and d.deckPath[d.deckWaypoint] or d.exitPoint or d.landing, false
    end
    -- The driver outside the combat area: straight back in, to Bounds' walk-back spot (Bounds only walks soldiers on foot).
    local bounds = bot.bounds
    local boatBoundsAvoid = false
    -- (A boat too, once out of its ship: they drift over the line on their way to the landing.)
    if bounds and bounds.outside and bounds.lastInside and not (sailing and (d.exitPoint or d.deckPath)) then
        target, parked = bounds.returnTo or bounds.lastInside, false
        Stats.Add(sailing and "boatBoundsReturnTicks" or "driveBoundsReturnTicks")
    elseif sailing and not d.exitPoint and not d.deckPath and fwdLength > 1e-3 then
        -- Proactive combat-area guard while afloat: boats turn wide, so steer inside before crossing the border.
        local team = bot.player.teamId
        local speed2d = math.sqrt(v.velocityX ^ 2 + v.velocityZ ^ 2)
        local cx, cz = speed2d > 2 and (v.velocityX / speed2d) or fwdX, speed2d > 2 and (v.velocityZ / speed2d) or fwdZ
        local aheadNear = vector.create(position.x + cx * 18, position.y, position.z + cz * 18)
        local aheadFar = vector.create(position.x + cx * 32, position.y, position.z + cz * 32)
        if Bounds.IsOutside(aheadNear, team) or Bounds.IsOutside(aheadFar, team) then
            local side = 1
            if d.landing then
                local lx, lz = d.landing.x - position.x, d.landing.z - position.z
                if cx * lz - cz * lx < 0 then
                    side = -1
                end
            end
            for _, deg in ipairs({ 35, -35, 70, -70, 105, -105, 180 }) do
                local a = math.rad(deg * side)
                local ca, sa = math.cos(a), math.sin(a)
                local tx, tz = cx * ca - cz * sa, cx * sa + cz * ca
                local probe = vector.create(position.x + tx * 25, position.y, position.z + tz * 25)
                if not Bounds.IsOutside(probe, team) then
                    target = probe
                    boatBoundsAvoid = true
                    Stats.Add("boatBoundsAvoidTicks")
                    break
                end
            end
        end
    end
    local move = bot.move

    -- Every 3 s: under 1.5 m from the last mark (or creeping with no progress for 8 s, then 16 s) -> back off. A crewed
    -- vehicle ahead is waited for up to 6 s first. 1.5 m+ clears the failed reverses.
    local goalDistance = flat(position, d.goal)
    d.progressTimer += deltaTime
    if parked then
        d.progressTimer, d.progressMark = 0.0, position
    end
    if d.progressTimer > 3 then
        local moved = flat(position, d.progressMark)
        if moved < 1.5 and d.blockedWait < 6 and crewedVehicleAhead(v) then
            if d.blockedWait == 0 then
                Stats.Add("driveBlockedWaits")
            end
            d.blockedWait += d.progressTimer
        elseif (moved < 1.5 or (d.stuckTimer > 8 * ((d.creepReverses or 0) + 1) and (d.creepReverses or 0) < 2))
            and d.reverseTimer <= 0 and goalDistance > 8 then
            if moved >= 1.5 then
                d.creepReverses = (d.creepReverses or 0) + 1
            end
            d.blockedWait = 0.0
            -- (Diagnostics: what holds it - rays ahead low and high, and the ground 4 m ahead; driveBlock_* stats.)
            if fwdLength > 1e-3 then
                local function ahead(up)
                    local from = vector.create(position.x + fwdX * 2.5, position.y + up, position.z + fwdZ * 2.5)
                    local hit = RaycastManager:Raycast(from, vector.create(from.x + fwdX * 5, from.y, from.z + fwdZ * 5), PROBE_FLAGS)
                    return hit and vector.magnitude(hit.position - from) or nil
                end
                local low, high = ahead(0.4), ahead(2.0)
                local top = vector.create(position.x + fwdX * 4, position.y + 4, position.z + fwdZ * 4)
                local ground = RaycastManager:Raycast(top, vector.create(top.x, top.y - 8, top.z), PROBE_FLAGS)
                local step = ground and ground.position.y - position.y or nil
                local kind = high and "wall" or low and "low" or step and step > 1 and "step" or step and step < -2 and "drop" or "clear"
                d.lastBlock = string.format("%s (low %s, high %s, ground %s m, pitch %.0f deg, %.1f m moved, %s)", kind,
                    low and string.format("%.1f m", low) or "-", high and string.format("%.1f m", high) or "-",
                    step and string.format("%+.1f", step) or "-", math.deg(math.asin(math.clamp(forward.y, -1, 1))), moved,
                    d.lastMode or "forward")
                Stats.Add("driveBlock_" .. kind)
                Log.Limited("drive block", string.format("%s's %s at [%.1f, %.1f, %.1f] backs off: %s", bot.name, d.typeName,
                    position.x, position.y, position.z, d.lastBlock))
            end
            -- Back out the way it came: the newest breadcrumb 6 m+ away; longer each time (2.5, 3.5, 4.5 s); a tracked
            -- hull pivots on the spot every second try (reversing alone doesn't free a wedged tank).
            d.reverseTarget = nil
            for k = #crumbs, 1, -1 do
                if flat(crumbs[k], position) >= 6 then
                    d.reverseTarget = crumbs[k]
                    break
                end
            end
            d.reverseTimer = 2.5 + math.min(d.reverseCount, 2)
            d.reverseTurn = math.random() < 0.5 and -1.0 or 1.0
            -- A tracked hull turns toward the side with more room ahead (rays 0.6 rad either way, 3-18 m out), not a
            -- random side. (+ turn = toward +angle, the probes' and the steering's convention.)
            if d.tracked and fwdLength > 1e-3 then
                local function room(angle)
                    local c, s = math.cos(angle), math.sin(angle)
                    local dx, dz = fwdX * c - fwdZ * s, fwdX * s + fwdZ * c
                    local from = vector.create(position.x + dx * 3, position.y + 1, position.z + dz * 3)
                    local hit = RaycastManager:Raycast(from, vector.create(from.x + dx * 15, from.y, from.z + dz * 15), PROBE_FLAGS)
                    return hit and vector.magnitude(hit.position - from) or 15
                end
                local left, right = room(0.6), room(-0.6)
                if math.abs(left - right) > 1 then
                    d.reverseTurn = left > right and 1.0 or -1.0
                    Stats.Add("drivePivotsProbed")
                end
            end
            if d.tracked and d.reverseCount % 2 == 1 then
                d.reverseTimer, d.pivotTimer = 0.0, 2.5
            end
            d.reverseCount += 1
            NavMesh:MarkBlocked(vector.create(position.x + fwdX * 4, position.y, position.z + fwdZ * 4), 3.0, 60)
            d.repathTimer = 0.0 -- (a new route round it once it has backed off)
            Stats.Add("driveReverses")
        elseif moved >= 1.5 then
            d.reverseCount, d.blockedWait = 0, 0.0
        end
        d.progressMark, d.progressTimer = position, 0.0
    end
    if d.pivotTimer > 0 then
        d.pivotTimer -= deltaTime
        move.forward, move.turn = 0.0, d.reverseTurn -- full turn, no throttle: a track-pivot
    end
    if d.reverseTimer > 0 then
        d.reverseTimer -= deltaTime
        -- Steering mirrors in reverse for every hull, tracked too (d.reverseTurn: the side the front should swing to).
        move.forward, move.turn = -1.0, -d.reverseTurn
        if d.reverseTarget and fwdLength > 1e-3 then
            local rx, rz = d.reverseTarget.x - position.x, d.reverseTarget.z - position.z
            local rd = math.sqrt(rx * rx + rz * rz)
            if rd < 2 then
                d.reverseTimer, move.forward, move.turn = 0.0, 0.0, 0.0 -- (back on the trail)
            else
                -- The rear (-forward) toward the crumb, steering mirrored while backing; a tracked one pivots first when far
                -- off (in place: not mirrored).
                local backX, backZ = -fwdX, -fwdZ
                local backError = math.atan2(backX * (rz / rd) - backZ * (rx / rd), backX * (rx / rd) + backZ * (rz / rd))
                local turn = math.clamp(backError * 1.5, -1, 1)
                local pivoting = d.tracked and math.abs(backError) > 1.4
                move.turn = pivoting and turn or -turn
                move.forward = pivoting and 0.0 or -1.0
            end
        end
    end

    -- Obstacle probes from the front of the hull (3 m ahead, 1 m up, 7 m long, so the ray starts outside the vehicle):
    -- blocked straight ahead -> steer toward the clearer side for 1.2 s.
    local aim = target
    if d.reverseTimer <= 0 and fwdLength > 1e-3 then
        local function blocked(angle)
            local c, s = math.cos(angle), math.sin(angle)
            local dx, dz = fwdX * c - fwdZ * s, fwdX * s + fwdZ * c
            local from = vector.create(position.x + dx * 3, position.y + 1, position.z + dz * 3)
            return RaycastManager:RaycastHits(PROBE_FLAGS, from, vector.create(from.x + dx * 7, from.y, from.z + dz * 7), 0.98) ~= false
        end
        d.avoidTimer = (d.avoidTimer or 0) - deltaTime
        if d.avoidTimer <= 0 and blocked(0) then
            for _, side in ipairs({ 0.5, -0.5, 1.0, -1.0 }) do
                if not blocked(side) then
                    d.avoidYaw, d.avoidTimer = side, 1.2
                    Stats.Add("driveSwerves")
                    break
                end
            end
        end
        if d.avoidTimer > 0 then
            local ax, az = target.x - position.x, target.z - position.z
            local c, s = math.cos(d.avoidYaw), math.sin(d.avoidYaw)
            aim = vector.create(position.x + ax * c - az * s, target.y, position.z + ax * s + az * c)
        end
    end

    -- Steering and throttle (only past 8 m of the goal): turn by the error, full throttle only when lined up; easing
    -- off for a sharp bend in the next leg, downhill, and for a fast turn.
    local heading = math.atan2(fwdX, fwdZ)
    local error = 0.0
    local gx, gz = aim.x - position.x, aim.z - position.z
    local aimDistance = math.sqrt(gx * gx + gz * gz)
    if d.pivotTimer > 0 then
        -- (pivoting, set above)
    elseif parked and d.reverseTimer <= 0 then
        -- Parked or waiting for a route: braked (throttle against the roll), not coasting - a coasting vehicle can roll
        -- out of the combat area.
        local along = v.velocityX * fwdX + v.velocityZ * fwdZ
        move.forward, move.turn = along > 1 and -1.0 or along < -1 and 1.0 or 0.0, 0.0
        if move.forward ~= 0 then
            Stats.Add("driveParkBrakeTicks")
        end
    elseif d.reverseTimer <= 0 and goalDistance > 8 and fwdLength > 1e-3 and aimDistance > 0.5 then
        local dirX, dirZ = gx / aimDistance, gz / aimDistance
        -- A boat under way steers by its velocity, not its hull's forward (by the hull it swings wide and circles).
        local hx, hz = fwdX, fwdZ
        local overGround = math.sqrt(v.velocityX ^ 2 + v.velocityZ ^ 2)
        if sailing and overGround > 3 then
            hx, hz = v.velocityX / overGround, v.velocityZ / overGround
        end
        error = math.atan2(hx * dirZ - hz * dirX, hx * dirX + hz * dirZ)
        move.turn = math.clamp(error * 1.5, -1, 1)
        if sailing then
            d.sailError = error
        end
        local throttle = math.abs(error) < 0.35 and 1.0 or math.abs(error) < 0.9 and 0.6 or (sailing and 0.6 or 0.35)
        if d.path and d.waypoint < #d.path and aimDistance < 14 then
            local a, b = d.path[d.waypoint], d.path[d.waypoint + 1]
            local lx, lz = b.x - a.x, b.z - a.z
            local ll = math.sqrt(lx * lx + lz * lz)
            if ll > 0.5 and (dirX * lx + dirZ * lz) / ll < 0.5 then -- the next leg bends more than 60 degrees
                throttle = math.min(throttle, (d.speed or 0) > 6 and 0.3 or 0.6)
            end
        end
        if forward.y / math.max(fwdLength, 1e-3) < -0.25 then -- nose down more than ~14 degrees
            throttle = math.min(throttle, (d.speed or 0) > 5 and 0.0 or 0.5)
        end
        if (d.speed or 0) > 14 and math.abs(error) > 0.2 then
            throttle = math.min(throttle, 0.3)
        end
        if boatBoundsAvoid then
            throttle = math.min(throttle, 0.45)
        end
        move.forward = throttle
    end
    -- (Diagnostics: whether the hull turns the way the steering asks, by kind and mode - steerAgree_* / steerAgainst_*.)
    local intent = move.turn
    applySteering(bot, d, v, deltaTime)
    local nowHeading = math.atan2(fwdX, fwdZ)
    if d.lastIntent and math.abs(d.lastIntent) > 0.5 and d.lastHeading and not d.watercraft then
        local turned = wrapPi(nowHeading - d.lastHeading)
        if math.abs(turned) > 0.003 then
            local mode = d.lastMode or "forward"
            local kind = d.typeName:find("UniversalCarrier", 1, true) and "carrier" or d.tracked and "tracked" or "wheeled"
            Stats.Add(((turned < 0) == (d.lastIntent > 0) and "steerAgree_" or "steerAgainst_") .. kind .. "_" .. mode)
        end
    end
    d.lastIntent, d.lastHeading = intent, nowHeading
    d.lastMode = d.reverseTimer > 0 and "reverse" or d.pivotTimer > 0 and "pivot" or "forward"

    -- Progress for the stuck exit: route used up, 3 m closer to the goal than ever, within 15 m of it, 2+ waypoints and
    -- 6 m since the last mark, or (a crew) 6 m driven. A new goal resets the best; fighting from a stop doesn't count.
    if not d.fighting then
        d.stuckTimer += deltaTime
    end
    if not d.goalMark or flat(d.goal, d.goalMark) > 10 then
        d.goalMark, d.bestGoal, d.stuckTimer = d.goal, goalDistance, 0.0
    end
    local routeDone = d.path ~= nil and #d.path > 0 and d.waypoint > #d.path
    local closer = goalDistance < d.bestGoal - 3 or goalDistance < 15
    if closer or not d.stuckMark then
        d.bestGoal = goalDistance
    end
    local movedFromMark = d.stuckMark and flat(position, d.stuckMark) or 0
    local routeAdvanced = d.waypoint > d.markWaypoint + 1 and movedFromMark > 6
    if not d.routeStuck and (routeDone or not d.stuckMark or closer or routeAdvanced or (d.crew and movedFromMark > 6)) then
        d.markWaypoint, d.creepReverses = d.waypoint, 0
        if d.stuckMark and not routeDone then
            d.holds = 0 -- drove on: free again
        end
        d.stuckMark, d.stuckTimer = position, 0.0
    end

    -- A trace of drivers in trouble (a failed reverse, or 8 s without progress), every 2 s.
    d.traceTimer -= deltaTime
    if d.traceTimer <= 0 and (d.reverseCount > 0 or d.stuckTimer > 8) then
        d.traceTimer = 2.0
        Log.Limited("drive trace", string.format("%s driving the %s at [%.1f, %.1f]: %.1f m/s, heading %.0f deg, off by %.0f deg, throttle %.1f, turn %.2f, waypoint %d/%d %.0f m away, goal %.0f m (best %.0f), %.0f s without progress, %d failed reverse(s)%s",
            bot.name, d.typeName, position.x, position.z, math.sqrt(v.velocityX ^ 2 + v.velocityZ ^ 2), math.deg(heading), math.deg(error),
            move.forward, move.turn, d.waypoint, d.path and #d.path or 0, flat(position, target), goalDistance, d.bestGoal, d.stuckTimer,
            d.reverseCount, d.reverseTimer > 0 and ", reversing" or d.pivotTimer > 0 and ", pivoting" or ""))
    end

    -- Out when a 4th reverse in a row is due (3 failed) or after 25 s without progress; the vehicle is left alone for 5 minutes.
    if d.reverseCount >= 3 or d.stuckTimer > 25 then
        -- A crew holds still for 20 s instead (a stuck tank as a gun position), twice; a third time it gets out.
        if d.crew and d.holds < 2 then
            d.holds += 1
            d.holdTimer, d.stuckTimer, d.reverseCount, d.reverseTimer, d.pivotTimer, d.progressTimer = 20.0, 0.0, 0, 0.0, 0.0, 0.0
            move.forward, move.turn = 0, 0
            Stats.Add("crewHolds")
            Log.Limited("crew hold", string.format("%s's %s stuck at [%.1f, %.1f] - holding 20 s (%d/2)", bot.name, d.typeName,
                position.x, position.z, d.holds))
            return
        end
        -- The spot is a trap (VehicleTraps: kept per map, blocked for later routes). The first time: one more go round it
        -- - backed out, the trap blocked, a new route - before the crew gets out.
        if not sailing then -- (a spot out on the water is no route's trap)
            VehicleTraps.Note(position, d.typeName)
        end
        if not d.lastTry then
            d.lastTry = true
            d.stuckTimer, d.reverseCount, d.progressTimer, d.repathTimer = 0.0, 0, 0.0, 0.0
            d.path = nil
            Stats.Add("driveLastTries")
            Log.Limited("drive last try", string.format("%s's %s stuck at [%.1f, %.1f] - a new route round it before getting out", bot.name,
                d.typeName, position.x, position.z))
            return
        end
        -- An amphibian still on its ship's deck (within 8 m over the water): off the deck's edge instead of bailing (a
        -- "ready" route there can run into the rail).
        local surface = d.amphibious and not d.sailed and not d.forceSail and d.startPosition
            and flat(position, d.startPosition) < 60 and Water.Surface(position)
        if surface and position.y - surface < 8 then
            d.forceSail, d.ashore, d.inTime = true, false, BOARD_WAIT
            d.pathFailures, d.routeStuck, d.stuckTimer, d.reverseCount, d.path, d.lastTry = 0, false, 0.0, 0, nil, false
            Stats.Add("amphibiansOffDeckWhenStuck")
            Log.Limited("boat course", string.format("%s's %s stuck on a deck at [%.1f, %.1f, %.1f] (%.1f m over the water) - sailing off its edge",
                bot.name, d.typeName, position.x, position.y, position.z, position.y - surface))
            return
        end
        Stats.Add("driveBailed")
        -- Left where it stands: passed over while it stays there (wedged), not taken again by this bot, and the bot plays
        -- on foot for the rest of this life.
        abandoned[d.vehicleId] = { at = Clock.now, position = position }
        bot.avoidVehicleId, bot.wantsVehicle = d.vehicleId, false
        release(bot, string.format("the %s is stuck at [%.1f, %.1f] (%d failed reverse(s), %.0f s without progress, %.0f m driven, goal %.0f m (best %.0f), waypoint %d of %d, last block %s) - bailing",
            d.typeName, position.x, position.z, d.reverseCount, d.stuckTimer, flat(position, d.startPosition), goalDistance, d.bestGoal,
            d.waypoint, d.path and #d.path or 0, d.lastBlock or "none"))
    end
end

-- A gun post's gunner: TankGun's gunner-seat logic each tick; out when the gun is gone, the flag is lost, or after
-- POST_IDLE s with no target. True while it mans it.
function man(bot, deltaTime, alive)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    d.inTime += deltaTime
    local flag = Points.Get(d.postFlag)
    local why = not v and "the gun post is gone"
        or (not bot.player.inVehicle and d.inTime > 1.5) and "not on the gun post any more"
        or (flag and not Points.Secured(flag, bot.player.teamId)) and "its flag is lost"
        or nil
    if not why and bot.player.inVehicle then
        local gunStart = Perf.Start()
        local towable = towableType(v.type)
        local _, _, target = TankGun.Update(bot, v, alive, deltaTime, not towable)
        -- (A gunner on a built emplacement can read kilometres from the gun and die as a deserter: log the jump.)
        local soldier = bot.player.soldier
        local at = soldier and soldier.worldTransform and soldier.worldTransform.trans
        local g = bot.tankGun
        if at and flat(at, v.position) > 50 then
            -- Off the gun before the out-of-area timer kills it, and the post left alone a while (an engine fault on
            -- built emplacements, not ours to fix).
            if not why then
                why = string.format("its soldier reads %.0f m from the %s", flat(at, v.position), d.typeName)
                postBarred[d.vehicleId] = Clock.now + 120
                Stats.Add("gunPostFarReleases")
            end
            if not d.postJumpLogged then
                d.postJumpLogged = true
                local seat = bot.player.seatTransform
                Stats.Add("gunPostFarSoldier")
                Log.Limited("gun post far", string.format("%s on the %s at [%.0f, %.0f, %.0f]: soldier at [%.0f, %.0f, %.0f], seat at %s, %.1f s on it, aim sent %s / %s (before %s / %s), target %s",
                    bot.name, d.typeName, v.position.x, v.position.y, v.position.z, at.x, at.y, at.z,
                    seat and string.format("[%.0f, %.0f, %.0f]", seat.trans.x, seat.trans.y, seat.trans.z) or "none", d.inTime,
                    tostring(g and g.sentYaw), tostring(g and g.sentPitch), tostring(d.lastSentYaw), tostring(d.lastSentPitch),
                    tostring(target and target.name)))
            end
        elseif g then
            d.lastSentYaw, d.lastSentPitch = g.sentYaw, g.sentPitch
        end
        if towable then
            Stats.Add(target and (target.vehicle and "towableArmourTicks" or "towableSoldierTicks") or "towableIdleTicks")
        end
        Perf.Stop("tankGun", gunStart)
        d.idle = target and 0.0 or (d.idle or 0.0) + deltaTime
        Stats.Add(target and "gunPostFightTicks" or "gunPostTicks")
        if d.idle > POST_IDLE then
            why = string.format("nothing to shoot at from the %s for %.0f s", d.typeName, POST_IDLE)
            postBarred[d.vehicleId] = Clock.now + 30
        end
    end
    if why then
        release(bot, why)
        return false
    end
    return true
end

-- A passenger: sits until the driver is out, the goal is near, or the vehicle is gone.
local function ride(bot, deltaTime, alive)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    local driver = v and d.vehicle.isValid and d.vehicle:GetPlayerInEntry(0)
    d.inTime += deltaTime
    -- A rider works its seat's gun if it has one (a halftrack's MG, a tank's top gun); no dismount for an enemy in sight.
    -- (A plane's gunner seat: Flying's air gunner - enemy planes, not soldiers on foot.)
    local plane = d.typeName:find("VEH_Airplane_", 1, true) ~= nil
    if v and bot.player.inVehicle then
        local gunStart = Perf.Start()
        if plane then
            Flying.Gunner(bot, d.vehicle, deltaTime)
        else
            TankGun.Update(bot, v, alive, deltaTime, true)
        end
        Perf.Stop("tankGun", gunStart) -- (TEST PERF: inside "driving")
    end
    -- (inVehicle can read false for a moment after EnterVehicle, and always for a Higgins' passengers: the seat counts.)
    local aboard = bot.player.inVehicle or (v ~= nil and d.vehicle.isValid and d.vehicle:GetPlayerInEntry(d.seat) == bot.player)
    if not aboard and d.watercraft and d.inTime > 1.5 and not d.loggedOut then
        d.loggedOut = true
        Log.Limited("boat rider out", string.format("%s: out of seat %d of the %s after %.1f s (inVehicle %s, the seat holds %s)", bot.name,
            d.seat, d.typeName, d.inTime, tostring(bot.player.inVehicle), tostring(v ~= nil and d.vehicle.isValid and d.vehicle:GetPlayerInEntry(d.seat) ~= nil)))
    end
    local why = not v and "the vehicle is gone"
        or not aboard and d.inTime > 1.5 and "not in the vehicle any more"
        or unloads[d.vehicleId] and "the boat landed"
    if unloads[d.vehicleId] then
        bot.avoidVehicleId = d.vehicleId -- (not back into the beached boat)
        bot.boatLandedAt = Clock.now
    end
    -- The driver's seat empty for 2 s: take the wheel - unless the driver just left it stuck (the last 60 s) or the seat
    -- is refused; then out too.
    -- (Not in a plane: a gunner can't fly it - it rides it down.)
    if not why and not plane then
        -- (A boat's driver still walking to it counts: riders board first and mustn't take its wheel.)
        local claimer = d.watercraft and claims[seatKey(d.vehicleId, 0)]
        local coming = claimer and claimer ~= bot and claimer.drive and claimer.drive.vehicleId == d.vehicleId
        d.driverless = (driver or coming) and 0.0 or (d.driverless or 0.0) + deltaTime
        if d.driverless > 2 then
            d.driverless = 0.0
            local left = abandoned[d.vehicleId]
            local stuck = left ~= nil and Clock.now - left.at < 60
            if not stuck and bot.player:EnterVehicle(d.vehicle, 0) then
                Log.Limited("drive in", string.format("%s moved from seat %d to the driver seat of the %s", bot.name, d.seat, d.typeName))
                d.seat, d.phase, d.repathTimer = 0, "driving", 0.0
                d.progressMark, d.startPosition = v.position, v.position
                claims[seatKey(d.vehicleId, 0)] = bot
                Stats.Add("rideTookWheel")
                return
            end
            why = stuck and "the driver left it stuck" or "the driver got out and its seat was refused"
        end
    end
    if why then
        Stats.Add("rideEnded")
        release(bot, string.format("ride in the %s over - %s (seat %s)", d.typeName, why, tostring(bot.player.controlledEntryId)))
    end
end

-- Swimming ashore (SWIM_AFTER): facing the landing point and swimming at it - Steering's walk would hold the bot back at
-- the water's edge - jumping every second while it makes no headway on the deck (the rail). Out once it has been in the
-- water and stands on land, within 6 m of the point, or after SWIM_GIVE_UP s. True while it owns the move.
local function swim(bot, transform, deltaTime)
    local d = bot.drive
    local feet = transform.trans
    d.wet = d.wet or Water.InWater(feet.x, feet.y, feet.z)
    local toLanding = flat(feet, d.landing)
    -- (Ashore only away from the ship - its flooded well deck has navmesh - and near the landing, past any islet.)
    local ashore = d.wet and flat(feet, d.from) > SWIM_SHIP_RANGE and toLanding < 40 and onLand(feet)
        and not Water.InWater(feet.x, feet.y, feet.z)
    if ashore or toLanding < 6 or Clock.now - d.start > SWIM_GIVE_UP then
        Stats.Add(ashore and "swimsLanded" or toLanding < 6 and "swimsAtPoint" or "swimsGivenUp")
        Log.Limited("swim landed", string.format("%s: swim over after %.0f s at [%.1f, %.1f, %.1f] - %s, %.0f m from the landing point",
            bot.name, Clock.now - d.start, feet.x, feet.y, feet.z, ashore and "ashore" or toLanding < 6 and "at the point" or "given up",
            toLanding))
        bot.boatLandedAt = Clock.now -- (not back to a boat at once, as a boat's riders)
        bot.drive = nil
        return false
    end
    d.traceTimer = (d.traceTimer or 0) - deltaTime
    if d.traceTimer <= 0 then
        d.traceTimer = 10.0
        Log.Limited("swim trace", string.format("%s swimming at [%.1f, %.1f, %.1f] (%s), %.0f m to the landing point, %.0f s in, %.0f m from the ship",
            bot.name, feet.x, feet.y, feet.z, d.wet and "in the water" or "still dry", toLanding, Clock.now - d.start, flat(feet, d.from)))
    end
    -- Still on deck with no headway for 3 s (the line to the landing runs into the ship): 4 s toward the first bearing
    -- with 8 m clear (else the clearest), then on for the landing.
    local fx, fz = d.landing.x - feet.x, d.landing.z - feet.z
    if d.escape and Clock.now < d.escape.untilTime then
        fx, fz = d.escape.dx, d.escape.dz
    else
        d.escape = nil
    end
    Steering.Face(bot, transform, fx, fz, deltaTime)
    bot.move.forward = 1.0
    -- Over the rail: no headway (under 0.5 m in a second) while still dry - a jump.
    d.jumpTimer -= deltaTime
    if d.jumpTimer <= 0 then
        d.jumpTimer = 1.0
        local stuck = not d.wet and flat(feet, d.lastFeet) < 0.5
        d.dryStill = stuck and (d.dryStill or 0) + 1 or 0
        if stuck then
            bot.move.jump = true
            Stats.Add("swimJumps")
        end
        if d.dryStill >= 3 and not d.escape then
            local base = math.atan2(d.landing.x - feet.x, d.landing.z - feet.z)
            local chest = vector.create(feet.x, feet.y + 1.2, feet.z)
            local best, bestFree = nil, -1
            for _, k in ipairs({ 0, 1, -1, 2, -2, 3, -3, 4 }) do
                local angle = base + k * math.pi / 4
                local dx, dz = math.sin(angle), math.cos(angle)
                local hit = RaycastManager:Raycast(chest, vector.create(chest.x + dx * 12, chest.y, chest.z + dz * 12), PROBE_FLAGS, 0.98)
                local free = hit and flat(chest, hit.position) or 12.0
                if free >= 8 then
                    best, bestFree = { dx = dx, dz = dz }, free
                    break
                elseif free > bestFree then
                    best, bestFree = { dx = dx, dz = dz }, free
                end
            end
            if best then
                best.untilTime = Clock.now + 4.0
                d.escape, d.dryStill = best, 0
                Stats.Add("swimDeckDetours")
                Log.Limited("swim detour", string.format("%s: no way to the water at [%.1f, %.1f, %.1f] for 3 s - 4 s toward open deck (%.0f m clear, %.0f deg off the landing)",
                    bot.name, feet.x, feet.y, feet.z, bestFree, math.deg(math.atan2(best.dx, best.dz) - base)))
            end
        end
        d.lastFeet = feet
    end
    return true
end

local HUNT_RANGE = 300.0

-- The nearest crewed enemy armour within HUNT_RANGE of the crew's vehicle: { position, id, type, d } or nil.
local function nearestEnemyArmour(bot, d)
    local own = Vehicles.Find(d.vehicleId)
    if not own then
        return nil
    end
    local team = bot.player.teamId
    local best, bestD = nil, HUNT_RANGE
    for _, v in ipairs(Vehicles.List()) do
        if v.id ~= own.id and v.armour and v.crewTeam ~= 0 and v.crewTeam ~= team then
            local dist = flat(own.position, v.position)
            if dist < bestD then
                best, bestD = v, dist
            end
        end
    end
    return best and { position = best.position, id = best.id, type = best.type, d = bestD } or nil
end

-- Each think, before the bot's on-foot movement: the trip under way. True when it owns the move this tick.
-- goal: where the order sends the bot now (it follows a changing goal).
function Driving.Update(bot, transform, goal, deltaTime, alive)
    local d = bot.drive
    if not d then
        return false
    end
    if d.phase == "swimming" then
        return swim(bot, transform, deltaTime)
    end
    if goal then
        d.goal = goal
    end
    -- An armour driver with nothing in its sights drives at enemy armour within HUNT_RANGE, not to the objective.
    -- (Not in Rush with an objective: the MCOM comes first.)
    local own = d.phase == "driving" and Vehicles.Find(d.vehicleId) or nil
    local rushGoal = GameMode.IsRush() and goal ~= nil
    if own and own.armour and not rushGoal and not (bot.tankGun and bot.tankGun.target) then
        local hunt = nearestEnemyArmour(bot, d)
        if hunt then
            d.goal = hunt.position
            if d.huntId ~= hunt.id then
                d.huntId = hunt.id
                Stats.Add("crewHunts")
                Log.Limited("crew hunt", string.format("%s's %s hunting enemy %s %.0f m away", bot.name, d.typeName,
                    (hunt.type or "?"):match("[^/]+$") or "?", hunt.d))
            end
        else
            d.huntId = nil
        end
    end
    if d.phase == "walking" then
        return walk(bot, transform, deltaTime)
    elseif d.phase == "manning" then
        return man(bot, deltaTime, alive or {})
    elseif d.phase == "driving" then
        drive(bot, deltaTime, alive or {})
        return true
    else
        ride(bot, deltaTime, alive or {})
        return bot.drive ~= nil
    end
end

-- The bot died or respawned: its claim and trip end.
function Driving.Forget(bot)
    if bot.drive then
        local d = bot.drive
        cancelRoute(d)
        if claims[seatKey(d.vehicleId, d.seat)] == bot then
            claims[seatKey(d.vehicleId, d.seat)] = nil
        end
        bot.drive = nil
    end
    TankGun.Forget(bot)
end

return Driving
