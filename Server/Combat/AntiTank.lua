-- Infantry against armour: rockets (8-60 m, aimed with the launcher's own missile data and led), AT grenades (6-25 m),
-- lunge mines (charge within 45 m), AT mines on recent enemy armour routes, and spawn beacons near objectives.
-- A loaded launcher with no soldier in sight hunts enemy armour within 120 m. The damage is the game's own.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')
local GameMode = require('../Objectives/GameMode')
local Mcoms = require('../Objectives/Mcoms')
local Points = require('../Objectives/Points')
local BotSpawner = require('../BotSpawner')
local Aiming = require('Aiming')
local Perception = require('Perception')
local Weapon = require('Weapon')
local Grenades = require('Grenades')
local ArmourHits = require('ArmourHits')
local Governor = require('../Governor')

local AntiTank = {}

local ROCKET_WINDOW = 8.7  -- at most (the shot ends 1 s after the trigger, or unfired at FIRE_UNTIL)
local FIRE_UNTIL = 7.5
local GADGET_SLOTS = { 2, 5 }
local EYE_HEIGHT = 1.6 -- (fixed standing eye for anti-tank aim and sight)
local HUNT_RANGE = 120.0 -- a loaded launcher closes in on crewed enemy armour this near...
local HUNT_STOP = 35.0   -- ...until this near (or nearer, while the tank isn't in sight in rocket range)
local ROCKET_MIN = 8.0   -- the nearest a rocket is fired from
local HUNT_BACK = 15.0   -- a hunter nearer than this backs off to HUNT_BACK_TO
local HUNT_BACK_TO = 20.0

function AntiTank.NewState()
    return {
        rocket = nil,      -- a rocket shot under way
        lunge = nil,       -- a lunge-mine charge under way
        mine = nil,        -- an AT mine placement under way
        mineGoal = nil, mineWalk = 0.0,
        cooldown = 0.0, lungeCooldown = 0.0,
        armourScan = math.random() * 0.25, -- > 0: no armour search (sight rays) this tick; spread over ticks
        mineCooldown = 10 + math.random(0, 19), -- (not the whole team at once after a spawn)
        beaconCooldown = 10 + math.random(0, 19), beaconCheck = nil, -- (a placed beacon looked for 7 s later)
        missile = nil,     -- the launcher's missile data (false: unreadable)
        hunt = nil, hunting = false, -- where it closes in on enemy armour with its launcher (rocket hunt)
    }
end

-- Which of the bot's gadget slots holds what (its loadout names).
local function slotOf(bot, test)
    for _, slot in ipairs(GADGET_SLOTS) do
        local name = bot.loadoutNames and bot.loadoutNames[slot]
        if name and test(name) then
            return slot
        end
    end
    return nil
end

local function isLauncher(name)
    return name:find("Panzerfaust", 1, true) or name:find("Piat", 1, true) or name:find("PIAT", 1, true) or name:find("Bazooka", 1, true)
        or name:find("Launcher_AntiTank", 1, true) or name:find("Type_10", 1, true) or name:find("Fliegerfaust", 1, true)
end

AntiTank.IsLauncher = isLauncher

local function isMine(name)
    return name:find("AntiTank_Mine", 1, true) ~= nil
end

local function isLunge(name)
    return name:find("LungeMine", 1, true) ~= nil
end

local function isBeacon(name)
    return name:find("SpawnBeacon", 1, true) ~= nil
end

-- The launcher's missile, from its own data.
local function readMissile(soldier, slot)
    local weapons = soldier.weaponsComponent
    local weapon = weapons and weapons.weapons and weapons.weapons[slot + 1]
    local container = weapon and weapon.data
    if not container or not container:Is("SoldierWeaponData") then
        return nil
    end
    local firing = SoldierWeaponData(container).WeaponFiring
    local shot = firing and firing.PrimaryFire and firing.PrimaryFire.Shot
    local projectile = shot and shot.ProjectileData
    if not projectile or not projectile:Is("MissileEntityData") then
        return nil
    end
    local missile = MissileEntityData(projectile)
    local launch = shot.InitialSpeed and shot.InitialSpeed.z or 0
    local m = { launch = launch, accel = missile.EngineStrength or 0, maxSpeed = missile.MaxSpeed or 0,
        engineTime = missile.EngineTimeToLive or 0, gravity = math.abs(missile.Gravity or 9.81) }
    if not (m.launch > 1 and m.launch < 1000 and m.maxSpeed > 1 and m.engineTime >= 0 and m.engineTime < 60 and m.gravity < 50) then
        return nil
    end
    return m
end

-- Flies the missile along `pitch` to `distance`: the height there and the flight time.
local function fly(m, pitch, distance)
    local x, y, t = 0.0, 0.0, 0.0
    local vx, vy = m.launch * math.cos(pitch), m.launch * math.sin(pitch)
    local dt = 0.01
    while x < distance and t < 6.0 do
        local speed = math.sqrt(vx * vx + vy * vy)
        if t < m.engineTime and speed < m.maxSpeed and speed > 1e-3 then
            vx += m.accel * (vx / speed) * dt
            vy += m.accel * (vy / speed) * dt
        end
        vy -= m.gravity * dt
        x += vx * dt
        y += vy * dt
        t += dt
    end
    return y, t
end

-- The launch pitch that puts the missile `height` above the muzzle at `distance` (secant steps), and the flight time.
local function missilePitch(m, distance, height)
    local pitch = math.clamp(math.atan2(height, distance), -0.6, 0.9)
    local t = 0.0
    for _ = 1, 6 do
        local y
        y, t = fly(m, pitch, distance)
        pitch = math.clamp(pitch + math.atan2(height - y, distance), -0.6, 0.9)
    end
    return pitch, t
end

AntiTank.ReadMissile, AntiTank.MissilePitch = readMissile, missilePitch

-- A vehicle in sight: the ray stops 3.5 m short of the hull centre (a ray to the centre hits its own armour).
local function inSight(eye, hull)
    local d = hull - eye
    local length = math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
    if length <= 4 then
        return true
    end
    return not Perception.IsSightBlocked(eye, eye + d * ((length - 3.5) / length))
end

-- A crewed enemy vehicle anti-tank weapons are for: armour, a transport or a halftrack (rifles can't shoot their
-- gunners: Perception leaves soldiers in vehicles out).
local function enemyTarget(v, teamId)
    local t = (v.type or ""):lower()
    return (v.armour or t:find("/veh_transport_", 1, true) ~= nil or t:find("/veh_halftrack_", 1, true) ~= nil)
        and v.crewTeam ~= 0 and v.crewTeam ~= teamId
end

-- The nearest crewed enemy armour or transport in sight between `near` and `far` metres, or nil.
local function enemyArmour(bot, me, near, far)
    local best, bestD = nil, far
    for _, v in ipairs(Vehicles.List()) do
        if enemyTarget(v, bot.player.teamId) then
            local p = v.position
            local d = math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2)
            if d > near and d < bestD and inSight(me.feet + vector.create(0, EYE_HEIGHT, 0), p + vector.create(0, 1.5, 0)) then
                best, bestD = v, d
            end
        end
    end
    return best, bestD
end

local function face(bot, me, tx, tz, pitch, rate, deltaTime)
    local th = math.max(math.sqrt(tx * tx + tz * tz), 0.5)
    local facing = (me.fwdX * tx + me.fwdZ * tz) / th
    local cross = (me.fwdX * tz - me.fwdZ * tx) / th
    local steer = bot.steer
    local step = Aiming.TURN_RATE * rate * deltaTime
    steer.viewYaw = Aiming.Wrap(steer.viewYaw + math.clamp(math.atan2(cross, facing), -step, step))
    steer.viewPitch += math.clamp(pitch - steer.viewPitch, -step, step)
    return facing, th
end

AntiTank.Face = face

local function currentSlot(soldier)
    local weapons = soldier.weaponsComponent
    return weapons and weapons.currentWeaponSlot
end

local function press(slot, elapsed)
    -- The gadget key of that slot, a 0.15 s tap every 0.5 s.
    return math.fmod(elapsed, 0.5) < 0.15, slot <= 2
end

-- True while a rocket, lunge or mine action runs (the weapon keeper leaves the gun alone; the action puts it back).
function AntiTank.Busy(bot)
    local s = bot.antiTank
    return s ~= nil and (s.rocket ~= nil or s.lunge ~= nil or s.mine ~= nil)
end

-- (Bots don't refill an empty launcher: supplies fill the rifle, and the game won't hold an empty launcher.)

-- The rocket in flight to the target: aim (led), draw, reload, sights, fire, check.
local function updateRocket(bot, soldier, me, deltaTime)
    local s, r = bot.antiTank, bot.antiTank.rocket
    local action = bot.action
    r.elapsed += deltaTime
    local elapsed = r.elapsed
    -- The target's hull and its vehicle-tracked ground velocity (4 Hz Vehicles.Update, avoiding 30 Hz finite-diff spikes).
    local target = Vehicles.Find(r.vehicleId)
    local validTarget = target ~= nil and enemyTarget(target, bot.player.teamId)
    if not validTarget and not r.firedAt then
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
        s.rocket = nil
        Log.Limited("rocket abort", string.format("%s aborted rocket at %s - target gone or empty", bot.name, r.typeName))
        return true
    end
    if validTarget then
        r.velocityX = target.velocityX or 0.0
        r.velocityZ = target.velocityZ or 0.0
        r.point = target.position + vector.create(0, 1.2, 0)
    end
    -- Lead: where the vehicle will be when the missile gets there.
    local aimX, aimZ = r.point.x, r.point.z
    local height = r.point.y - (me.feet.y + EYE_HEIGHT)
    local flight = 0.0
    for _ = 1, 2 do
        local _, t = missilePitch(s.missile, math.max(math.sqrt((aimX - me.feet.x) ^ 2 + (aimZ - me.feet.z) ^ 2), 0.5), height)
        flight = t
        aimX, aimZ = r.point.x + r.velocityX * flight, r.point.z + r.velocityZ * flight
    end
    local pitch = missilePitch(s.missile, math.max(math.sqrt((aimX - me.feet.x) ^ 2 + (aimZ - me.feet.z) ^ 2), 0.5), height)
    local facing = face(bot, me, aimX - me.feet.x, aimZ - me.feet.z, Aiming.PITCH_SIGN * pitch, 1.5, deltaTime)
    bot.move.forward, bot.move.strafe, bot.move.sprint = 0, 0, false

    local slot = r.slot
    local inHand = currentSlot(soldier) == slot
    if inHand and not r.inHandAt then
        r.inHandAt = elapsed
    end
    if not inHand and not r.firedAt and elapsed < FIRE_UNTIL - 1 then
        local tap, first = press(slot, elapsed)
        action.gadget1, action.gadget2 = tap and first, tap and not first
    end
    local weapons = soldier.weaponsComponent
    local launcher = weapons and weapons.weapons and weapons.weapons[slot + 1]
    local loadedNow = launcher and launcher.primaryAmmo or 0
    local reloading = launcher and launcher.isReloading == true
    -- Past the draw: 0.3 s in hand and the launcher's own state past AltDeploy (firing earlier doesn't leave the tube).
    local drawn = launcher and launcher.weaponState and launcher.weaponState > Weapon.STATE_ALT_DEPLOY
    local heldRead = inHand and r.inHandAt and elapsed > r.inHandAt + 0.3
    local loaded = heldRead and drawn and loadedNow > 0 and not reloading
    -- (The reload press needs no draw state: a single press during the draw was lost, so it repeats every 0.5 s.)
    action.reload = heldRead and loadedNow <= 0 and not reloading and math.fmod(elapsed, 0.5) < 0.15
    action.zoom = loaded and elapsed > r.inHandAt + 0.4
    if r.firedAt and elapsed > r.firedAt + 0.6 and elapsed < FIRE_UNTIL and Weapon.SlotRounds(soldier, slot) >= r.countBefore then
        r.firedAt = nil -- pressed, the count didn't drop: again
    end
    if not r.firedAt and elapsed > 1.45 and elapsed < FIRE_UNTIL and facing > 0.995 and loaded then
        r.firedAt = elapsed
        ArmourHits.NoteShot(bot, "rocket") -- (at the press: at close range it hits within the second)
    end
    action.fire = r.firedAt ~= nil and elapsed < r.firedAt + 0.15
    r.bestFacing = math.max(r.bestFacing, facing)
    local endAt = r.firedAt and r.firedAt + 1.0 or FIRE_UNTIL
    if elapsed >= endAt then
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
    end
    if elapsed >= endAt + 0.15 or elapsed >= ROCKET_WINDOW then
        local after = Weapon.SlotRounds(soldier, slot)
        local left = after >= 0 and r.countBefore >= 0 and after < r.countBefore
        Stats.Add(left and "rocketsLeftTube" or "rocketsNotFired")
        if not left then
            s.cooldown = math.max(s.cooldown, 15)
        end
        Log.Limited("rocket result", string.format("%s rocket at %s: %s - slot %d %d -> %d, best facing %.3f, %s%s", bot.name, r.typeName,
            left and "it left the tube" or r.firedAt and "fire pressed, count unchanged" or "never fired (never on the aim and loaded)",
            slot, r.countBefore, after, r.bestFacing, r.inHandAt and string.format("in hand at %.1f s", r.inHandAt) or "never in hand",
            string.format(", last read %d loaded%s", loadedNow, reloading and " (reloading)" or "")))
        s.rocket = nil
    end
    return true
end

local function updateLunge(bot, soldier, me, deltaTime)
    local s, l = bot.antiTank, bot.antiTank.lunge
    local action = bot.action
    l.elapsed += deltaTime
    local elapsed = l.elapsed
    local target = Vehicles.Find(l.vehicleId)
    if target and not enemyTarget(target, bot.player.teamId) then
        target = nil
    end
    -- (Not after it out of the combat area: the game kills the bot as a deserter.)
    if target and Game:IsOutsideCombatArea(target.position, bot.player.teamId) then
        target = nil
        Stats.Add("lungeTargetOutside")
    end
    local countNow = Weapon.SlotRounds(soldier, l.slot)
    local struck = countNow >= 0 and l.countBefore >= 0 and countNow < l.countBefore
    if struck and not l.struckAt then
        l.struckAt = elapsed
    end
    local d = target and math.sqrt((target.position.x - me.feet.x) ^ 2 + (target.position.z - me.feet.z) ^ 2) or 1e9
    local inHand = currentSlot(soldier) == l.slot
    if inHand and not l.inHandAt then
        l.inHandAt = elapsed
    end
    if not inHand and not struck and d < 15 then
        local tap, first = press(l.slot, elapsed)
        action.gadget1, action.gadget2 = tap and first, tap and not first
    end
    local mode, goal = "hold", nil
    if target and not struck and d > 4 then
        mode, goal = "navigate", target.position
    elseif target then
        local facing = face(bot, me, target.position.x - me.feet.x, target.position.z - me.feet.z, Aiming.PITCH_SIGN * -0.15, 2.0, deltaTime)
        bot.move.forward, bot.move.sprint = 0.3, false
        if l.firedAt and not struck and elapsed > l.firedAt + 0.8 then
            l.firedAt = nil
        end
        if not l.firedAt and not struck and inHand and elapsed > l.inHandAt + 0.5 and facing > 0.97 then
            l.firedAt, l.fireDistance = elapsed, d
            ArmourHits.NoteShot(bot, "lunge mine")
        end
    end
    action.fire = l.firedAt ~= nil and elapsed < l.firedAt + 0.2
    if (struck and elapsed > (l.firedAt or l.struckAt) + 1.0) or not target or elapsed > 15 then
        s.lungeCooldown = struck and 5 or 20
        Stats.Add(struck and "lungeStrikes" or "lungeMissed")
        Log.Limited("lunge result", string.format("%s lunge mine at %s: %s - count %d -> %d, %s", bot.name, l.typeName,
            struck and "struck" or not target and "target gone" or "never struck", l.countBefore, countNow,
            l.fireDistance and string.format("struck at %.1f m", l.fireDistance) or string.format("last %.1f m", d)))
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
        s.lunge = nil
        return "hold"
    end
    return mode, goal
end

-- The nearest placed beacon to `feet` and its placer, for the placement log.
local function nearestBeacon(feet)
    local best, bestD = nil, 1e9
    for _, b in ipairs(Vehicles.Beacons()) do
        local d = math.sqrt((b.position.x - feet.x) ^ 2 + (b.position.z - feet.z) ^ 2)
        if d < bestD then
            best, bestD = b, d
        end
    end
    if not best then
        return "none"
    end
    local creator = best.creator and best.creator.isValid and best.creator or nil
    return string.format("%.1f m (%s, team %s)", bestD, tostring(creator and creator.name),
        tostring(creator and creator.teamId))
end

local function updateMine(bot, soldier, me, deltaTime)
    local s, m = bot.antiTank, bot.antiTank.mine
    local action = bot.action
    m.elapsed += deltaTime
    local elapsed = m.elapsed
    local inHand = currentSlot(soldier) == m.slot
    -- A beacon already out when the placement starts is put away and drawn again, so the gadget starts a fresh preview.
    if m.beacon and m.elapsed <= deltaTime + 1e-6 and inHand then
        m.redraw = true
    end
    if m.redraw then
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
        if not inHand or elapsed > 1.5 then
            m.redraw, m.redrawn, m.redrawAt = false, true, elapsed
        end
        inHand = false
    end
    if inHand and not m.inHandAt then
        m.inHandAt = elapsed
    end
    if not inHand and not m.redraw and not m.firedAt and elapsed < (m.redrawAt or 0) + 3 then
        local tap, first = press(m.slot, elapsed)
        action.gadget1, action.gadget2 = tap and first, tap and not first
    end
    bot.move.forward, bot.move.strafe, bot.move.sprint = 0, 0, false
    if m.beacon then
        bot.wantCrouch = true -- (crouch to place it)
    end
    -- A beacon goes to the spot looked at, only if it passes the game's deploy test (flat ground nearby, nothing in
    -- between). After a press that didn't place it, look at another spot: a quarter turn, steeper / shallower in turn.
    local steer = bot.steer
    local lookPitch = m.beacon and (m.presses or 0) % 2 == 1 and -0.95 or -0.6
    steer.viewPitch += math.clamp(Aiming.PITCH_SIGN * lookPitch - steer.viewPitch, -Aiming.TURN_RATE * deltaTime, Aiming.TURN_RATE * deltaTime)
    local countNow = Weapon.SlotRounds(soldier, m.slot)
    if not m.droppedAt and countNow >= 0 and m.countBefore >= 0 and countNow < m.countBefore then
        m.droppedAt = elapsed
    end
    local dropped = m.droppedAt ~= nil
    if m.firedAt and not dropped and elapsed > m.firedAt + 0.8 then
        m.firedAt = nil
        if m.beacon then
            steer.viewYaw = Aiming.Wrap(steer.viewYaw + 1.57)
            m.settleUntil = elapsed + 0.4 -- (the preview moves to the new spot before the next press)
        end
    end
    local pressUntil = m.beacon and 6.5 + (m.redrawAt or 0) or 4
    -- (In hand 0.6 s and drawn - the mine's own state past AltDeploy.)
    local mineWeapon = inHand and soldier.weaponsComponent and soldier.weaponsComponent.currentWeapon
    local drawn = mineWeapon and mineWeapon.weaponState and mineWeapon.weaponState > Weapon.STATE_ALT_DEPLOY
        and (mineWeapon.primaryAmmo or 0) > 0
    if not m.firedAt and not dropped and inHand and drawn and elapsed > m.inHandAt + 0.6 and elapsed < pressUntil
        and elapsed >= (m.settleUntil or 0) then
        m.firedAt = elapsed
        m.presses = (m.presses or 0) + 1
    end
    m.drawnSeen = m.drawnSeen or drawn and true or false
    m.lastState = mineWeapon and mineWeapon.weaponState or m.lastState
    action.fire = m.firedAt ~= nil and elapsed < m.firedAt + 0.2
    local hardTimeout = m.beacon and 10.0 or 6.0
    local endAt = dropped and ((m.droppedAt or m.firedAt or elapsed) + 0.8) or (pressUntil + 0.5)
    if elapsed >= endAt or elapsed >= hardTimeout then
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
    end
    local done = elapsed >= endAt + 0.15 or elapsed >= hardTimeout
    if done and m.beacon then
        s.beaconCooldown = dropped and 60 or 30
        bot.wantCrouch = false
        Stats.Add(dropped and "beaconsPlaced" or "beaconsNotPlaced")
        if dropped then
            s.beaconCheck = { at = Clock.now + 7, where = me.feet }
            Vehicles.NotePlacedBeacon(bot.player.teamId, me.feet)
        end
        Log.Limited("beacon result", string.format("%s spawn beacon %s at [%.1f, %.1f], %.0f m from the nearest objective - count %d -> %d%s%s",
            bot.name, dropped and "placed" or "NOT placed", me.feet.x, me.feet.z, m.mcomDistance, m.countBefore, countNow,
            dropped and string.format(" (on press %d, in hand at %.1f s%s)", m.presses or 1, m.inHandAt or -1,
                m.redrawn and ", redrawn" or "") or "",
            dropped and "" or string.format(" (%s, %s, fire pressed %d time(s), last weapon state %s; nearest beacon %s, pose %s)",
                m.inHandAt and string.format("in hand at %.1f s", m.inHandAt) or "never in hand",
                m.drawnSeen and "drawn" or "never drawn", m.presses or 0, tostring(m.lastState), nearestBeacon(me.feet),
                tostring(soldier.pose))))
        s.mine = nil
    elseif done then
        s.mineCooldown = dropped and 20 or 30
        Stats.Add(dropped and "minesPlaced" or "minesNotPlaced")
        if dropped then
            Vehicles.NoteMine(bot.name, bot.player.teamId, me.feet)
        end
        Log.Limited("mine result", string.format("%s AT mine %s on an enemy armour route at [%.1f, %.1f] - count %d -> %d", bot.name,
            dropped and "placed" or "NOT placed", me.feet.x, me.feet.z, m.countBefore, countNow))
        s.mine = nil
    end
    return true
end

-- Each tick, from Combat.Update. Returns nil (nothing to do), "hold" (an action owns the view and the move) or
-- "navigate", goal, sprint (walking to a mine spot / charging with a lunge mine).
function AntiTank.Update(bot, soldier, combat, me, deltaTime)
    local s = bot.antiTank
    s.cooldown -= deltaTime
    s.lungeCooldown -= deltaTime
    s.mineCooldown -= deltaTime
    if s.rocket then
        updateRocket(bot, soldier, me, deltaTime)
        return "hold"
    end
    -- (Order: AT grenade, lunge mine, AT mine, beacon, then a new rocket last, so a mine carrier doesn't start a rocket.)
    local reviving = bot.revive ~= nil and bot.revive.started == true
    -- Armour searches cast sight rays, so they run at the target scan's rate (Governor), not every tick.
    s.armourScan -= deltaTime
    local scan = s.armourScan <= 0
    if scan then
        s.armourScan = Governor.ScanInterval()
    end

    -- An AT grenade at armour 6-25 m away (never interrupting an active lunge charge or mine placement).
    if not s.lunge and not s.mine and not reviving and Grenades.CanAntiTank(bot, soldier) then
        local target = scan and enemyArmour(bot, me, 6, 25)
        if target and Grenades.TryAntiTank(bot, soldier, target.position + vector.create(0, 1.0, 0),
            "an AT grenade at " .. (target.type:match("[^/]+$") or target.type)) then
            Stats.Add("atGrenadesAtArmour")
            ArmourHits.NoteShot(bot, "AT grenade")
            Grenades.Update(bot, soldier, me, deltaTime)
            return "hold"
        end
    end

    -- A lunge mine at armour within 45 m.
    local lungeSlot = slotOf(bot, isLunge)
    if scan and not s.lunge and not s.mine and not reviving and lungeSlot and s.lungeCooldown <= 0 and Weapon.SlotRounds(soldier, lungeSlot) > 0 then
        local target, d = enemyArmour(bot, me, 0, 45)
        if target and not Game:IsOutsideCombatArea(target.position, bot.player.teamId) then
            s.lunge = { slot = lungeSlot, vehicleId = target.id, typeName = target.type:match("[^/]+$") or target.type, elapsed = 0.0,
                countBefore = Weapon.SlotRounds(soldier, lungeSlot) }
            Stats.Add("lungeCharges")
            Log.Limited("lunge start", string.format("%s charging %s with a lunge mine, %.0f m away", bot.name, s.lunge.typeName, d))
        end
    end
    if s.lunge then
        local mode, goal = updateLunge(bot, soldier, me, deltaTime)
        return mode, goal, true
    end

    -- An AT mine on an enemy armour route, with nobody in sight.
    local mineSlot = slotOf(bot, isMine)
    if not s.mine and not reviving and mineSlot and s.mineCooldown <= 0 and not combat.targetVisible
        and Weapon.SlotRounds(soldier, mineSlot) > 0 then
        if not s.mineGoal then
            s.mineGoal = Vehicles.MineSpot(bot.player.teamId, me.feet)
            s.mineWalk = 0.0
            if not s.mineGoal then
                s.mineCooldown = 5
            end
        end
        if s.mineGoal then
            s.mineWalk += deltaTime
            local g = s.mineGoal
            local d = math.sqrt((g.x - me.feet.x) ^ 2 + (g.z - me.feet.z) ^ 2)
            if s.mineWalk > 30 then
                s.mineGoal, s.mineCooldown = nil, 15
            elseif d > 2.5 then
                return "navigate", g, true
            else
                s.mineGoal = nil
                s.mine = { slot = mineSlot, elapsed = 0.0, countBefore = Weapon.SlotRounds(soldier, mineSlot) }
                Stats.Add("minePlacements")
            end
        end
    end
    -- A spawn beacon: nobody in sight, 20-120 m from the nearest live objective, none of its own out - drop it at its feet.
    s.beaconCooldown -= deltaTime
    if s.beaconCheck and Clock.now >= s.beaconCheck.at then
        local beacon = Vehicles.BeaconOf(bot.player)
        Stats.Add(beacon and "beaconsSeen" or "beaconsNotSeen")
        Log.Limited("beacon seen", beacon
            and string.format("%s's spawn beacon is on the level at [%.1f, %.1f], %s deploys left", bot.name, beacon.position.x,
                beacon.position.z, tostring(beacon.entity.isValid and beacon.entity.mobileSpawnsLeft))
            or string.format("%s's spawn beacon (placed at [%.1f, %.1f]) is not among the level's %d beacons", bot.name,
                s.beaconCheck.where.x, s.beaconCheck.where.z, #Vehicles.Beacons()))
        s.beaconCheck = nil
    end
    local beaconSlot = slotOf(bot, isBeacon)
    if not s.mine and not reviving and beaconSlot and s.beaconCooldown <= 0 and not combat.targetVisible
        and Weapon.SlotRounds(soldier, beaconSlot) > 0 then
        s.beaconCooldown = 5
        -- The nearest live objective: an MCOM in plant modes, else a capturable flag (not an HQ base).
        local nearest = 1e9
        local function consider(p)
            nearest = math.min(nearest, math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2))
        end
        if GameMode.HasPlantObjectives() then
            for _, m in ipairs(Mcoms.List()) do
                if m.enabled and not m.destroyed then
                    consider(m.position)
                end
            end
        else
            for _, p in ipairs(Points.List()) do
                if Points.IsCapturable(p) and not Points.IsBase(p) then
                    consider(p.position)
                end
            end
        end
        -- (Our policy, not a game rule: no beacon within 13 m of any team's beacon - placements fail near one - or near
        -- an own spawn.)
        local crowded = Vehicles.BeaconNear(nil, me.feet, 13) or BotSpawner.NearOwnSpawn(bot.player.teamId, me.feet, 25)
        if nearest >= 20 and nearest <= 120 and not crowded and not Vehicles.BeaconOf(bot.player) then
            s.mine = { slot = beaconSlot, beacon = true, mcomDistance = nearest, elapsed = 0.0,
                countBefore = Weapon.SlotRounds(soldier, beaconSlot) }
            Stats.Add("beaconPlacements")
        end
    end
    if s.mine then
        updateMine(bot, soldier, me, deltaTime)
        return "hold"
    end

    -- A rocket at armour ROCKET_MIN-60 m away, on the missile's own flight data (unread: the M1A1 Bazooka's).
    local launcherSlot = slotOf(bot, isLauncher)
    local rocketTarget, rocketDist, rocketChecked = nil, nil, false
    local function findRocketTarget()
        if not rocketChecked then
            rocketChecked = true
            rocketTarget, rocketDist = enemyArmour(bot, me, ROCKET_MIN, 60)
        end
        return rocketTarget, rocketDist
    end
    -- (Stat: which condition stops a bot with crewed enemy armour within 60 m from firing, by team.)
    if scan then
        local nearD = 60
        for _, v in ipairs(Vehicles.List()) do
            if enemyTarget(v, bot.player.teamId) then
                nearD = math.min(nearD, math.sqrt((v.position.x - me.feet.x) ^ 2 + (v.position.z - me.feet.z) ^ 2))
            end
        end
        if nearD < 60 then
            local why = not launcherSlot and "noLauncher" or Weapon.SlotRounds(soldier, launcherSlot) <= 0 and "empty"
                or reviving and "reviving" or s.cooldown > 0 and "cooldown" or nearD < ROCKET_MIN and "tooClose"
                or not findRocketTarget() and "notInSight" or "fires"
            Stats.Add("rocketGate_team" .. bot.player.teamId .. "_" .. why)
        end
    end
    if scan and not reviving and launcherSlot and s.cooldown <= 0 and Weapon.SlotRounds(soldier, launcherSlot) > 0 then
        local target, d = findRocketTarget()
        if target then
            local read = readMissile(soldier, launcherSlot)
            s.missile = read or { launch = 30.0, accel = 62.5, maxSpeed = 150.0, engineTime = 4.0, gravity = 2.45 }
            local m = s.missile
            Log.Limited("missile data", string.format("%s launcher slot %d missile%s: %.0f m/s +%.1f m/s2 to %.0f for %.2f s, gravity %.2f",
                bot.name, launcherSlot, read and "" or " (data not read - defaults)", m.launch, m.accel, m.maxSpeed, m.engineTime, m.gravity))
            s.cooldown = 6
            s.rocket = { slot = launcherSlot, vehicleId = target.id, typeName = target.type:match("[^/]+$") or target.type,
                point = target.position + vector.create(0, 1.2, 0), velocityX = target.velocityX or 0.0,
                velocityZ = target.velocityZ or 0.0, elapsed = 0.0,
                countBefore = Weapon.SlotRounds(soldier, launcherSlot), bestFacing = -1 }
            Stats.Add("rocketsStarted")
            Stats.Add("rocketsStarted_team" .. bot.player.teamId)
            Log.Limited("rocket start", string.format("%s firing a rocket at %s %.0f m away (%d left)", bot.name, s.rocket.typeName, d,
                s.rocket.countBefore))
            updateRocket(bot, soldier, me, deltaTime)
            return "hold"
        end
    end
    -- A loaded launcher and no soldier in sight: close in on crewed enemy armour within 120 m until 35 m, where the
    -- rocket above takes it once in sight (otherwise bots walk past tanks and die to them).
    if combat.targetVisible then
        s.hunt = nil
        s.hunting = false
    elseif scan then
        s.hunt = nil
        if launcherSlot and not reviving and Weapon.SlotRounds(soldier, launcherSlot) > 0 then
            local bestD = HUNT_RANGE
            for _, v in ipairs(Vehicles.List()) do
                if enemyTarget(v, bot.player.teamId) then
                    local d = math.sqrt((v.position.x - me.feet.x) ^ 2 + (v.position.z - me.feet.z) ^ 2)
                    if d < bestD and (d > HUNT_STOP or not findRocketTarget()) then
                        s.hunt, bestD = v.position, d
                        -- Too near to see it round a house or fire: back off along the line from it.
                        if d < HUNT_BACK then
                            local away = math.max(d, 0.5)
                            s.hunt = v.position + vector.create((me.feet.x - v.position.x) / away * HUNT_BACK_TO, 0,
                                (me.feet.z - v.position.z) / away * HUNT_BACK_TO)
                        end
                    end
                end
            end
            if s.hunt and not s.hunting then
                Stats.Add("rocketHunts")
                Log.Limited("rocket hunt", string.format("%s hunting enemy armour %.0f m away with its launcher", bot.name, bestD))
            end
            s.hunting = s.hunt ~= nil
        else
            s.hunting = false
        end
    end
    if s.hunt then
        return "navigate", s.hunt, true
    end
    return nil
end

return AntiTank
