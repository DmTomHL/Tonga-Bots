-- A vehicle crew's guns: target choice, aim and fire for the driver's main gun and for gunner seats (mounted MGs).
-- Aim goes through input:SetVehicleAim as a human's turret camera sends it: hull-relative radians, yaw 0 = hull front.
-- The main gun aims with the engine's aim-at from the seat, moves at a turret's rate within its limits, fires once laid
-- with a clear line, and the tank stops for its target until it has had no shot for DRIVE_ON_AFTER s.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')
local Perception = require('Perception')
local ArmourHits = require('ArmourHits')

local TankGun = {}

local getBot = nil -- player -> Bot (TankGun.Install)

function TankGun.Install(findBot)
    getBot = findBot
end

-- Each crew's last shot: player id -> { at, target (position), d, name, vehicle, shooter }, matched with where its
-- blast landed (Health:WorldDamage).
local shots = {}
local SHOT_WINDOW = 4.0
local HIT_RADIUS = 5.0

-- Soldier damage lately: { position, giverId, giverTeam, at } - who hit a crew.
local recentDamage = {}

-- Soldier:Damage (Combat's hook): where a soldier was hit, and by whom.
function TankGun.NoteDamage(position, giver)
    if not giver or not position then
        return
    end
    table.insert(recentDamage, { position = position, giverId = giver.id, giverTeam = giver.teamId, at = Clock.now })
    if #recentDamage > 32 then
        table.remove(recentDamage, 1)
    end
end

-- Health:WorldDamage (TONGA): a bot crew's shell going off on anything but a soldier - within HIT_RADIUS of its target a
-- hit, else a miss, with how far off and how high / low. One per shot (a shell's blast damages several parts at once).
function TankGun.OnWorldDamage(position, damage, giver, isExplosion)
    Stats.Add("worldDamageEvents")
    if giver and giver.inVehicle then
        Stats.Add("worldDamageFromVehicles")
    end
    local shot = giver and shots[giver.id]
    -- (Not by isExplosion: that bit marks client hit reports. Damage at the tank itself is its own driving into things.)
    if not shot or Clock.now - shot.at > SHOT_WINDOW
        or math.sqrt((position.x - shot.from.x) ^ 2 + (position.z - shot.from.z) ^ 2) < 8 then
        return
    end
    shots[giver.id] = nil
    local off = math.sqrt((position.x - shot.target.x) ^ 2 + (position.z - shot.target.z) ^ 2)
    local hit = off < HIT_RADIUS
    Stats.Add(hit and "tankShellNear" or "tankShellMissed")
    Log.Limited("tank shell landed", string.format("%s's shell at %s%s (%.0f m) landed %.1f m from it, %.1f m %s its feet, %.0f damage, %.2f s after firing%s",
        shot.shooter, shot.name, shot.vehicle and " (armour)" or "", shot.d, off, math.abs(position.y - shot.target.y),
        position.y >= shot.target.y and "above" or "below", damage, Clock.now - shot.at, hit and " - HIT" or ""))
end

-- A crew's shell hit a soldier (Combat's soldier damage): its shot is settled.
function TankGun.OnSoldierHit(giver)
    if giver and shots[giver.id] then
        shots[giver.id] = nil
        Stats.Add("tankShellNear")
    end
end

function TankGun.Reset()
    shots = {}
    recentDamage = {}
end

local SOLDIER_RANGE, ARMOUR_RANGE = 150.0, 250.0  -- targeting, and the main gun's fire
local STOP_SOLDIER, STOP_ARMOUR = 120.0, 200.0    -- the hull stops for a target this close
local GUNNER_FIRE_RANGE = 120.0
-- Gunner team safety: no fire while a teammate or a team-crewed vehicle is near the line to the target, and on a new
-- target none until the gun could have swung onto it.
local GUNNER_TEAM_RADIUS = 1.5      -- metres from the line a teammate holds the fire (the MG's spread on top of a body)
local GUNNER_VEHICLE_RADIUS = 3.5   -- ... a vehicle the team crews
local GUNNER_TRAVERSE = 1.5         -- rad/s the mounted gun is assumed to turn (no read of the real gun's yaw)
local GUNNER_LINE_EVERY = 0.2       -- the line is checked this often
local GUNNER_LINE_HEIGHT = 2.5      -- metres above or below the line a teammate still counts as in it
local GUNNER_PAST = 15.0            -- ... and this far past the target
local GUNNER_CONE = 0.1             -- ... and the radius grows this much per metre out (about 6 deg)
-- Main gun: no shell while a teammate is near its line or within SHELL_BLAST_RADIUS of where it lands.
local SHELL_LINE_RADIUS = 2.5
local SHELL_BLAST_RADIUS = 8.0
local SHELL_MIN_RANGE = 12.0  -- no shell at a target nearer than this: the blast hits the shooter's own crew
local GUNNER_MOUNT = 1.0            -- the line starts this far over the seat (the mounted gun, not the eye)
local GUN_HEIGHT = 2.0
local EYE_HEIGHT = 1.6
local SHELL_SPEED = 300.0
local GRAVITY = 9.81
local MIN_PITCH, MAX_PITCH = -0.2618, 0.3491
local YAW_RATE, PITCH_RATE = 1.0, 0.5
local ON_AIM = 0.01
local SETTLE = 0.35
local KEEP_TARGET = 4.0
-- A crew picks its target this often, sight-checking at most PICK_SIGHT_CHECKS candidates (raycasts are costly);
-- between picks it follows the last one.
local PICK_INTERVAL = 0.25
local PICK_SIGHT_CHECKS = 4
local ATTACKER_TIME = 8.0
local DRIVE_ON_AFTER = 6.0

local FIXED_TRAVERSE = 0.2094 -- a fixed gun's own traverse, +-12 deg (Churchill Gun Carrier)

local TWO_PI = 2 * math.pi

-- A casemate (fixed-gun, no turret) vehicle: true and the barrel's yaw off the hull's front (the Archer fires backward).
local function fixedGun(typeName)
    typeName = typeName or ""
    if typeName:find("VEH_Tank_Archer", 1, true) then
        return true, math.pi
    end
    for _, name in ipairs({ "VEH_Tank_StugIV", "VEH_Tank_ChurchillGunCarrier", "VEH_Tank_Sturmtiger", "VEH_Tank_GrilleH",
        "VEH_Tank_Hummel", "VEH_Tank_Bishop" }) do
        if typeName:find(name, 1, true) then
            return true, 0.0
        end
    end
    return false, 0.0
end

local function wrapPi(angle)
    angle = math.fmod(angle + math.pi, TWO_PI)
    if angle < 0 then
        angle += TWO_PI
    end
    return angle - math.pi
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- The gun's state for this crew (reset with the trip).
local function stateOf(bot)
    local g = bot.tankGun
    if not g then
        g = { yaw = 0.0, pitch = 0.0, onAim = 0.0, fireTimer = 0.0, target = nil, engagedId = nil, targetSince = -1e9,
            fightBlocked = 0.0, pitchBlocked = false, attackerId = nil, attackerTimer = 0.0, reaction = 0.0, logTimer = 0.0 }
        bot.tankGun = g
    end
    return g
end

function TankGun.Forget(bot)
    if bot.tankGun then
        bot.input:ClearVehicleAim()
        bot.tankGun = nil
    end
end

-- The main gun's shell for this vehicle: { speed, gravity, read } (looked up again every 2 s until read).
local function readShell(bot, v, g, deltaTime)
    g.shellTimer = (g.shellTimer or 0) - deltaTime
    -- (Again every 2 s until the gun shows a barrel: a barrel can appear only after ~20 s, and until then the
    -- fastest explosive round may be another loadout's gun.)
    if g.shellVehicle ~= v.id then
        g.shellVehicle, g.shellChecks, g.shell = v.id, 0, nil
    end
    if (g.shell and g.shell.tier == 3) or g.shellTimer > 0 then
        return
    end
    g.shellTimer, g.shellChecks = 2.0, g.shellChecks + 1
    local best, bestTier, count = nil, -1, 0
    local raw = {}
    for _, gun in ipairs(v.entity:GetWeapons()) do
        count += 1
        table.insert(raw, string.format("%.0f%s%s w%s t[%s] f[%s]", gun.speed, gun.explosive and "E" or "", gun.position and "B" or "",
            tostring(gun.hasWeapon), gun.rawTrans and string.format("%.1f %.1f %.1f", gun.rawTrans.x, gun.rawTrans.y, gun.rawTrans.z) or "-",
            gun.rawForward and string.format("%.2f %.2f %.2f", gun.rawForward.x, gun.rawForward.y, gun.rawForward.z) or "-"))
        local shell = gun.explosive and gun.speed >= 140
        local tier = shell and (gun.position and 3 or 2) or 1
        if tier > bestTier or (tier == bestTier and gun.speed > best.speed) then
            best, bestTier = gun, tier
        end
    end
    Log.Limited("tank guns", string.format("%s's %s at [%.1f, %.1f, %.1f], guns: %s", bot.name, (v.type or "?"):match("[^/]+$") or "?",
        v.position.x, v.position.y, v.position.z, table.concat(raw, " | ")))
    local before = g.shell
    g.shell = best and { speed = best.speed, gravity = best.gravity, read = true, tier = bestTier }
        or { speed = SHELL_SPEED, gravity = GRAVITY, read = false, tier = 0 }
    if before and before.tier == g.shell.tier and before.speed == g.shell.speed then
        return
    end
    Log.Limited("tank shell", string.format("%s in %s: shell %s - %.0f m/s, gravity %.2f (%s, tier %d of %d gun(s))", bot.name,
        (v.type or "?"):match("[^/]+$") or "?", best and "read" or "NOT read, assumed", g.shell.speed, g.shell.gravity,
        best and (best.explosive and "explosive" or "not explosive") or "-", bestTier, count))
end

-- A seat's own gun (vehicle:GetWeapons): the not-explosive one whose barrel is nearest the seat, else the first
-- not-explosive one over 100 m/s - { speed, gravity }, or nil.
function TankGun.SeatGun(entity, me)
    local best, bestD, first = nil, 1e9, nil
    for _, gun in ipairs(entity:GetWeapons()) do
        if not gun.explosive and gun.speed > 100 then
            first = first or gun
            if gun.position then
                local d = vector.magnitude(gun.position - me)
                if d < bestD then
                    best, bestD = gun, d
                end
            end
        end
    end
    local gun = best or first
    return gun and { speed = gun.speed, gravity = gun.gravity or GRAVITY } or nil
end

-- Sight from a vehicle's gun: turret height a few metres out to the target's upper hull / chest, ignoring a hit in the
-- last 5 m / 1 m (the target itself). Under 6 m: clear.
local function vehicleSightClear(from, to, targetIsVehicle)
    local dx, dz = to.x - from.x, to.z - from.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 6 then
        return true
    end
    local out = math.min(3.5, length * 0.25) / length
    local start = vector.create(from.x + dx * out, from.y + 2.4, from.z + dz * out)
    local finish = vector.create(to.x, to.y + (targetIsVehicle and 1.8 or 1.2), to.z)
    Stats.Add("tankSightChecks")
    local fraction = Perception.SightFraction(start, finish)
    if fraction > 1 then
        return true
    end
    return (1 - fraction) * vector.magnitude(finish - start) < (targetIsVehicle and 5.0 or 1.0)
end

-- Whether a teammate on foot or a vehicle its team crews is near the line `from` -> `to` (a gunner seat's): the
-- blocker's name, else nil. A shape test, not a ray - a gunner's ray starts inside its own hull.
local function teamInLine(bot, v, from, to, alive, radius)
    radius = radius or GUNNER_TEAM_RADIUS
    local team = bot.player.teamId
    local dx, dy, dz = to.x - from.x, to.y - from.y, to.z - from.z
    local flatSq = math.max(dx * dx + dz * dz, 1e-4)
    -- (A cylinder, not a sphere: the line starts high on the vehicle and passes over teammates near the gun.)
    -- (Past the target too, GUNNER_PAST m: rounds that miss it go on.)
    local beyond = 1.0 + GUNNER_PAST / math.sqrt(flatSq)
    local function near(p, radius)
        local ox, oy, oz = p.x - from.x, p.y - from.y, p.z - from.z
        local t = (ox * dx + oz * dz) / flatSq
        if t <= 0.0 or t >= beyond then
            return false
        end
        local px, pz = ox - dx * t, oz - dz * t
        -- (A cone, not a tube: spread and turret lag put rounds metres to the side far out.)
        local r = math.max(radius, math.sqrt(flatSq) * t * GUNNER_CONE)
        return px * px + pz * pz < r * r and math.abs(oy - dy * t) < GUNNER_LINE_HEIGHT
    end
    for _, entry in ipairs(alive) do
        if entry.team == team and entry.id ~= bot.player.id and not entry.inVehicle
            and near(entry.position + vector.create(0, 1.0, 0), radius) then
            return tostring(entry.player.name)
        end
    end
    -- (Downed teammates too - they aren't in the alive list.)
    for _, entry in ipairs(Perception.Downed()) do
        if entry.team == team and near(entry.position + vector.create(0, 0.3, 0), radius) then
            return tostring(entry.player.name) .. " (downed)"
        end
    end
    for _, other in ipairs(Vehicles.List()) do
        if other.id ~= v.id and other.crewTeam == team and near(other.position + vector.create(0, 1.0, 0), GUNNER_VEHICLE_RADIUS) then
            return (other.type or "?"):match("[^/]+$") or "a vehicle"
        end
    end
    return nil
end

-- A teammate (on foot or downed) within SHELL_BLAST_RADIUS of where a main-gun shell lands: its name, else nil.
local function teamNearBlast(bot, at, alive)
    local team = bot.player.teamId
    local function close(p)
        return (p.x - at.x) ^ 2 + (p.z - at.z) ^ 2 < SHELL_BLAST_RADIUS * SHELL_BLAST_RADIUS and math.abs(p.y - at.y) < 4
    end
    for _, entry in ipairs(alive) do
        if entry.team == team and entry.id ~= bot.player.id and close(entry.position) then
            return tostring(entry.player.name)
        end
    end
    for _, entry in ipairs(Perception.Downed()) do
        if entry.team == team and close(entry.position) then
            return tostring(entry.player.name) .. " (downed)"
        end
    end
    return nil
end

-- This think's target: { id, position (a soldier's feet / a vehicle's origin), vehicle, name, d } or nil.
local function pickTarget(bot, v, g, alive, me, mainGun)
    local team = bot.player.teamId
    local candidates = {}
    for _, entry in ipairs(alive) do
        if entry.team ~= team and (entry.team == 1 or entry.team == 2) and not entry.inVehicle then
            local d = flat(me, entry.position)
            if d <= SOLDIER_RANGE then
                table.insert(candidates, { id = entry.id, position = entry.position, vehicle = false, d = d, name = entry.player.name,
                    player = entry.player })
            end
        end
    end
    if mainGun then
        for _, other in ipairs(Vehicles.List()) do
            if other.id ~= v.id and other.armour and other.crewTeam ~= team and (other.crewTeam == 1 or other.crewTeam == 2) then
                local d = flat(me, other.position)
                if d <= ARMOUR_RANGE then
                    table.insert(candidates, { id = "v" .. tostring(other.id), position = other.position, vehicle = true, d = d,
                        name = (other.type or "?"):match("[^/]+$") or "?", vehicleId = other.id })
                end
            end
        end
    end
    for _, c in ipairs(candidates) do
        local attacker = g.attackerTimer > 0 and c.id == g.attackerId
        local current = c.id == g.engagedId
        local keep = current and mainGun and Clock.now - g.targetSince < KEEP_TARGET
        local headStart = current and (mainGun and math.max(15, c.d * 0.3) or 15) or 0
        c.score = attacker and -1000 or keep and -500 or ((mainGun and c.vehicle) and c.d * 0.4 or c.d) - headStart
    end
    -- (The best score that is seen: in score order the first one in sight is it.)
    table.sort(candidates, function(a, b) return a.score < b.score end)
    local eye = me + vector.create(0, EYE_HEIGHT, 0)
    for i, c in ipairs(candidates) do
        if i > PICK_SIGHT_CHECKS then
            break
        end
        local chest = c.position + vector.create(0, 1.0, 0)
        if not Perception.IsSmokeBetween(eye, chest) then
            local seen
            if mainGun then
                seen = vehicleSightClear(v.position, c.position, c.vehicle)
            else
                Stats.Add("tankSightChecks")
                seen = not Perception.IsSightBlocked(eye, chest)
            end
            if seen then
                return c
            end
        end
    end
    return nil
end

-- Each think of a crew: the driver of an armoured vehicle (its main gun), or a rider (gunner = true: the seat's MG).
-- Sets the gun's aim and the fire key. Returns stop, turn - the driver stands for this target (turn: the hull's steering
-- toward it, when the gun can't reach it in elevation), and target (the table, or nil).
-- fixedMount: the seat is a stationary emplacement (MG / AA / AT gun post), not a vehicle seat. Its seat.forward IS the
-- gun the bot is turning, so aiming relative to it feeds back on itself and jitters; aim relative to the fixed base instead.
function TankGun.Update(bot, v, alive, deltaTime, gunner, fixedMount)
    local g = stateOf(bot)
    local mainGun = not gunner
    local seat = bot.player.seatTransform
    local me = seat and seat.trans or v.position
    if mainGun then
        readShell(bot, v, g, deltaTime)
    end
    -- Hit while in the vehicle: that shooter first, for 8 s - a crew turning on whoever just fired at them.
    g.attackerTimer -= deltaTime
    do
        local hull = v.position + vector.create(0, 1.0, 0)
        local team = bot.player.teamId
        for i = #recentDamage, 1, -1 do
            local event = recentDamage[i]
            if Clock.now - event.at > 0.6 then
                break
            end
            if event.giverTeam ~= team and event.giverId ~= bot.player.id and vector.magnitude(event.position - hull) < 4.5 then
                if g.attackerId ~= event.giverId or g.attackerTimer <= 0 then
                    Log.Limited("crew hit", string.format("%s in %s was hit - turning on the shooter", bot.name, (v.type or "?"):match("[^/]+$") or "?"))
                end
                g.attackerId, g.attackerTimer = event.giverId, ATTACKER_TIME
                break
            end
        end
    end
    -- A new pick every PICK_INTERVAL; between picks the last target, at its live position (gone: none until the next).
    g.pickTimer = (g.pickTimer or 0) - deltaTime
    local target
    if g.pickTimer <= 0 then
        g.pickTimer = PICK_INTERVAL
        target = pickTarget(bot, v, g, alive, me, mainGun)
    elseif g.target then
        target = g.target
        if target.vehicle then
            local other = Vehicles.Find(target.vehicleId)
            target = other and target or nil
            if target then
                target.position = other.position
            end
        else
            local entry = Perception.Find(alive, target.id)
            target = entry and not entry.inVehicle and target or nil
            if target then
                target.position = entry.position
            end
        end
        if target then
            target.d = flat(me, target.position)
        end
    end
    g.target = target

    if gunner then
        if not target then
            return false, 0, nil
        end
        -- The aim sent directly: hull-relative, 0 = the hull's front, yaw sign -1. On a vehicle seat the seat's forward is
        -- the hull's; on a fixed emplacement it's the moving gun, so use the base (v.forward), which doesn't turn with the aim.
        local forward = (fixedMount and v.forward) or (seat and seat.forward) or v.forward
        local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
        if length < 1e-3 then
            return false, 0, target
        end
        -- Led (the target's smoothed velocity over the round's flight, and its drop): the seat's own gun,
        -- re-read every 5 s.
        g.seatGunTimer = (g.seatGunTimer or 0) - deltaTime
        if g.seatGunTimer <= 0 or not g.seatGun then
            g.seatGunTimer = 5.0
            g.seatGun = TankGun.SeatGun(v.entity, me) or { speed = 700.0, gravity = GRAVITY } -- (unread: an MG's ~700 m/s)
        end
        if g.leadId == target.id and g.leadPos and deltaTime > 0 then
            local raw = (target.position - g.leadPos) / deltaTime
            if vector.magnitude(raw) < 15 then -- (a respawn or a teleport isn't a run)
                g.leadVel = g.leadVel + (vector.create(raw.x, 0, raw.z) - g.leadVel) * math.min(1, deltaTime * 3)
            end
        else
            g.leadVel = vector.create(0, 0, 0)
        end
        g.leadId, g.leadPos = target.id, target.position
        local flight = vector.magnitude(target.position - me) / math.max(g.seatGun.speed, 100)
        local aimAt = target.position + g.leadVel * flight
        local ex, ez = aimAt.x - me.x, aimAt.z - me.z
        local eh = math.max(math.sqrt(ex * ex + ez * ez), 0.5)
        local ey = (aimAt.y + 1.0 + 0.5 * g.seatGun.gravity * flight * flight) - (me.y + EYE_HEIGHT)
        local hullYaw = math.atan2(forward.x, forward.z)
        local hullPitch = math.atan2(forward.y, math.max(length, 1e-3))
        local targetRel = wrapPi(math.atan2(ex, ez) - hullYaw)
        local yaw = -targetRel
        g.sentYaw, g.sentPitch = yaw < 0 and yaw + TWO_PI or yaw, math.clamp(math.atan2(ey, eh) - hullPitch, -1.2, 1.2)
        bot.input:SetVehicleAim(g.sentYaw, g.sentPitch)
        -- Fire after a short reaction plus the gun's swing from the last aim (so it doesn't sweep across teammates);
        -- rounds cracking by suppress a bot.
        if target.id ~= g.engagedId then
            g.engagedId = target.id
            local swing = g.gunnerYaw and math.abs(wrapPi(targetRel - g.gunnerYaw)) or 0
            g.reaction = 0.3 + math.random() * 0.3 + swing / GUNNER_TRAVERSE
            g.lineTimer = 0 -- (check the new line now, not the last target's)
            Stats.Add("tankTargets")
        end
        g.gunnerYaw = targetRel
        g.reaction -= deltaTime
        g.fireTimer -= deltaTime
        -- The line to the target, every GUNNER_LINE_EVERY: a teammate or a crewed team vehicle near it holds the fire.
        g.lineTimer = (g.lineTimer or 0) - deltaTime
        if g.lineTimer <= 0 then
            g.lineTimer = GUNNER_LINE_EVERY
            g.lineBlocker = teamInLine(bot, v, me + vector.create(0, GUNNER_MOUNT, 0), target.position + vector.create(0, 1.0, 0), alive)
        end
        if g.lineBlocker and g.reaction <= 0 then
            Stats.Add("gunnerTeamHolds")
            Log.Limited("gunner team hold", string.format("%s (gunner) holds fire on %s - %s in the line", bot.name, tostring(target.name),
                g.lineBlocker))
        end
        if math.sqrt(eh * eh + ey * ey) < GUNNER_FIRE_RANGE and g.reaction <= 0 and not g.lineBlocker then
            bot.action.fire = true
            if g.fireTimer <= 0 then
                g.fireTimer = 0.1
                local victim = getBot and target.player and getBot(target.player)
                if victim and victim.combat then
                    victim.combat.suppression = math.min(1, victim.combat.suppression + 0.06)
                end
                Stats.Add("gunnerBursts")
            end
        end
        return false, 0, target
    end

    -- The hull: stop for the target (armour to 200 m, soldiers to 120 m); the engaged target and its keep start here.
    -- A fixed gun is laid by turning the hull.
    local fixed, fixedRel = fixedGun(v.type)
    local aimGun = not fixed or fixedRel == 0 -- (the Archer's backward gun: its aim's mapping is unknown - the hull only)
    local stop, turn = false, 0
    local hullForward = v.forward
    local hullLength = math.sqrt(hullForward.x ^ 2 + hullForward.z ^ 2)
    g.hullYawError = 10.0
    if target and hullLength > 1e-3 then
        local tx, tz = target.position.x - v.position.x, target.position.z - v.position.z
        local distance = math.sqrt(tx * tx + tz * tz)
        if distance < (target.vehicle and STOP_ARMOUR or STOP_SOLDIER) and distance > 1 then
            local fx, fz = hullForward.x / hullLength, hullForward.z / hullLength
            -- The gun's direction: the hull's front turned by where a fixed gun is mounted.
            local gunX, gunZ = fx, fz
            if fixed and fixedRel ~= 0 then
                local gunYaw = math.atan2(fx, fz) + fixedRel
                gunX, gunZ = math.sin(gunYaw), math.cos(gunYaw)
            end
            local yawError = math.atan2(gunX * (tz / distance) - gunZ * (tx / distance), gunX * (tx / distance) + gunZ * (tz / distance))
            g.hullYawError = yawError
            local layHull = true
            -- A fixed gun spins the hull in place: rays to its four corners must be clear first, else keep driving.
            if fixed and math.abs(yawError) > 0.3 then
                local rightX, rightZ = fz, -fx
                local centre = v.position + vector.create(0, 1, 0)
                for corner = 0, 3 do
                    local along, across = corner < 2 and 3.2 or -3.2, corner % 2 == 0 and 1.6 or -1.6
                    local to = vector.create(v.position.x + fx * along + rightX * across, v.position.y + 1,
                        v.position.z + fz * along + rightZ * across)
                    if Perception.SightFraction(centre, to) <= 1 then
                        g.hullYawError, layHull = 10.0, false
                        Stats.Add("hullNoRoom")
                        break
                    end
                end
            end
            -- A fixed gun off its target for 10 s in a row (no room to swing, or wedged): the crew gets out.
            if fixed then
                g.fixedUnlaid = math.abs(g.hullYawError) > 0.26 and (g.fixedUnlaid or 0) + deltaTime or 0
                if g.fixedUnlaid > 10 then
                    g.fixedUnlaid = 0
                    g.bailOut = true
                    Stats.Add("fixedGunBailouts")
                    Log.Limited("fixed gun bail", string.format("%s: fixed gun of %s not on a target for 10 s - getting out", bot.name,
                        (v.type or "?"):match("[^/]+$") or "?"))
                end
            end
            -- No shot at what it sees for 6 s (line of fire blocked, out of the gun's reach): a turret drives on.
            if not fixed and g.fightBlocked > DRIVE_ON_AFTER then
                layHull = false
            end
            if layHull then
                stop = true
                -- A fixed gun, or a turret out of elevation, turns the hull toward the target (removes the hull's roll
                -- from the angle); a turret otherwise holds still.
                if (fixed or g.pitchBlocked) and math.abs(yawError) >= 0.03 then
                    local magnitude = math.clamp(math.abs(yawError) * 1.5, 0.25, 1.0)
                    turn = yawError < 0 and -magnitude or magnitude
                end
            end
            if g.engagedId ~= target.id then
                g.targetSince = Clock.now
                g.fightBlocked = 0.0 -- a new target: stop for it again
                Stats.Add("tankTargets")
                Log.Limited("tank target", string.format("%s's %s: engaging %s%s at %.0f m", bot.name, (v.type or "?"):match("[^/]+$") or "?",
                    target.name, target.vehicle and " (armour)" or "", distance))
            end
            g.engagedId = target.id
        end
    end

    -- Where the aim has to be: the target's bearing and the shell's drop, relative to the hull. No target: back to the
    -- hull's front, as a human driving along.
    local wantYaw, wantPitch, reachable = 0.0, 0.0, false
    local horizontal = 0.0
    if target then
        local tx, tz = target.position.x - v.position.x, target.position.z - v.position.z
        horizontal = math.max(math.sqrt(tx * tx + tz * tz), 0.5)
        local flight = horizontal / g.shell.speed
        local aimY = target.position.y + (target.vehicle and 1.4 or 1.0) + 0.5 * g.shell.gravity * flight * flight
        local point = vector.create(target.position.x, aimY, target.position.z)
        -- The native aim is from the seat; shift the point by the gun's offset (GUN_HEIGHT up the hull) so the angle is the gun's.
        if seat then
            local hull, up = v.position, seat.up
            point = point - (vector.create(hull.x + up.x * GUN_HEIGHT, hull.y + up.y * GUN_HEIGHT, hull.z + up.z * GUN_HEIGHT) - seat.trans)
        end
        -- (The engine's aim-at only for a gun facing the hull's front; else, and as the fallback, hull-yaw / hull-pitch math.)
        local yaw, pitch = nil, nil
        if fixedRel == 0 then
            yaw, pitch = bot.player:GetVehicleAimAt(point)
        end
        if yaw then
            wantYaw, wantPitch = wrapPi(yaw), pitch
        elseif hullLength > 1e-3 then
            local hullYaw = math.atan2(hullForward.x, hullForward.z)
            local hullPitch = math.atan2(hullForward.y, hullLength)
            wantYaw = -wrapPi(math.atan2(tx, tz) - hullYaw - fixedRel)
            wantPitch = math.atan2(aimY - (v.position.y + GUN_HEIGHT), horizontal) - hullPitch
        end
        -- (0.03 rad past the limit still counts: the gun at its stop is that close.)
        local pitchOk = wantPitch >= MIN_PITCH - 0.03 and wantPitch <= MAX_PITCH + 0.03
        g.pitchBlocked = not pitchOk
        reachable = (not fixed or math.abs(wantYaw) <= FIXED_TRAVERSE) and pitchOk
    else
        g.pitchBlocked = false
    end
    if fixed then
        wantYaw = math.clamp(wantYaw, -FIXED_TRAVERSE, FIXED_TRAVERSE)
    end
    wantPitch = math.clamp(wantPitch, MIN_PITCH, MAX_PITCH)
    -- Toward it at a turret's rate, from the last sent aim (the hull's front on entering).
    g.yaw = wrapPi(g.yaw + math.clamp(wrapPi(wantYaw - g.yaw), -YAW_RATE * deltaTime, YAW_RATE * deltaTime))
    g.pitch += math.clamp(wantPitch - g.pitch, -PITCH_RATE * deltaTime, PITCH_RATE * deltaTime)
    if aimGun then
        bot.input:SetVehicleAim(g.yaw < 0 and g.yaw + TWO_PI or g.yaw, g.pitch)
    end
    local onAim = target ~= nil and aimGun and reachable and math.abs(wrapPi(wantYaw - g.yaw)) < ON_AIM
        and math.abs(wantPitch - g.pitch) < ON_AIM
    g.onAim = onAim and g.onAim + deltaTime or 0.0
    if not target then
        g.fightBlocked = 0.0
        return false, 0, nil
    end

    -- Laid: sent aim on the wanted one for SETTLE, in range, line of fire clear. (The Archer: hull within 0.05 rad.)
    g.fireTimer -= deltaTime
    local laid
    if aimGun then
        laid = horizontal < (target.vehicle and ARMOUR_RANGE or SOLDIER_RANGE) and g.onAim > SETTLE
    else
        laid = math.abs(g.hullYawError) < 0.05
    end
    if laid and aimGun and horizontal >= 8 then
        local ex, ez = (target.position.x - v.position.x) / horizontal, (target.position.z - v.position.z) / horizontal
        local out = math.min(4.0, horizontal * 0.4)
        local from = vector.create(v.position.x + ex * out, v.position.y + GUN_HEIGHT, v.position.z + ez * out)
        local aimY = target.position.y + (target.vehicle and 1.4 or 1.0)
        local span = flat(target.position, from)
        local reach = span > 1e-3 and math.max(0, span - (target.vehicle and 4.0 or 0.5)) / span or 0
        local to = vector.create(from.x + (target.position.x - from.x) * reach, from.y + (aimY - from.y) * reach,
            from.z + (target.position.z - from.z) * reach)
        if reach > 0 and Perception.SightFraction(from, to) <= 1 then
            laid = false
            Stats.Add("tankLineBlocked")
        end
    end
    -- A teammate near the shell's line or landing spot holds the shot (not counted toward driving on).
    local teamHold = nil
    if laid and g.fireTimer <= 0 and horizontal < SHELL_MIN_RANGE then
        teamHold = "its own crew (the target is too close for a shell)"
        Stats.Add("tankTooCloseHolds")
    elseif laid and g.fireTimer <= 0 then
        local gun = v.position + vector.create(0, GUN_HEIGHT, 0)
        teamHold = teamNearBlast(bot, target.position, alive)
            or teamInLine(bot, v, gun, target.position + vector.create(0, target.vehicle and 1.4 or 1.0, 0), alive, SHELL_LINE_RADIUS)
    end
    if teamHold then
        if horizontal >= SHELL_MIN_RANGE then
            Stats.Add("tankTeamHolds")
        end
        Log.Limited("tank team hold", string.format("%s holds the main gun on %s (%.0f m) - %s", bot.name, target.name, horizontal,
            horizontal < SHELL_MIN_RANGE and teamHold or (teamHold .. " near the line or the blast")))
    end
    -- No shot possible (out of reach, or on aim but the line blocked): counted toward driving on.
    do
        local lineBlocked = not fixed and g.onAim > SETTLE and not laid
        local before = g.fightBlocked
        if g.pitchBlocked or lineBlocked then
            g.fightBlocked += deltaTime
        elseif laid then
            g.fightBlocked = 0.0
        end
        if before <= DRIVE_ON_AFTER and g.fightBlocked > DRIVE_ON_AFTER then
            Stats.Add("tankDriveOns")
            Log.Limited("tank drive on", string.format("%s: no main-gun shot at %s (%.0f m) for 6 s (%s) - driving on", bot.name, target.name,
                horizontal, g.pitchBlocked and "beyond the gun's elevation" or "line of fire blocked"))
        end
    end
    if laid and g.fireTimer <= 0 and not teamHold then
        bot.action.fire = true
        g.fireTimer = 2.0 + math.random()
        shots[bot.player.id] = { at = Clock.now, target = target.position, d = target.d, name = target.name, vehicle = target.vehicle,
            shooter = bot.name, from = v.position }
        if target.vehicle then
            ArmourHits.NoteShot(bot, "tank shell", target.name)
        else
            -- The shell's own explosion does the damage; a round landing nearby suppresses a bot.
            local victim = getBot and target.player and getBot(target.player)
            if victim and victim.combat then
                victim.combat.suppression = math.min(1, victim.combat.suppression + 0.4)
            end
        end
        Stats.Add("tankShots")
        Stats.Add(target.vehicle and "tankShotsAtArmour" or "tankShotsAtInfantry")
        Log.Limited("tank fire", string.format("%s fires at %s%s at %.0f m (aim %.3f / %.3f, shell %.0f m/s)", bot.name, target.name,
            target.vehicle and " (armour)" or "", target.d, g.yaw, g.pitch, g.shell.speed))
    end
    g.logTimer -= deltaTime
    if g.logTimer <= 0 then
        g.logTimer = 1.0
        Log.Limited("tank aim", string.format("%s main gun: target %s at %.0f m, wanted %.3f / %.3f%s, sent %.3f / %.3f, on it %.2f s, no shot %.1f s",
            bot.name, target.name, target.d, wantYaw, wantPitch, reachable and "" or " (beyond the gun's pitch limits)", g.yaw, g.pitch,
            g.onAim, g.fightBlocked))
    end
    return stop, turn, target
end

return TankGun
