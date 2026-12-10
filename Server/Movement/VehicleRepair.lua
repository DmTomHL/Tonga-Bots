-- Real-health vehicle self-repair, defensive countermeasures, and critical-hit cover retreat (armour & planes).
-- Reads VehicleEntity.health / maxHealth directly (real damage tracking, no timer-only guessing):
--   * holds self-repair (EIAFireCountermeasure, BFV's X) below 60% health once braked to <= 0.15 m/s (keeps turret
--     tracking without aborting on distant sightlines, while holding fire/reload since EIAFire interrupts the ring),
--     stopping near full (>= 98%), on attrition cap / stall (8.0 s without rise), or immediately on fresh damage /
--     fixed-hull turn / slope roll / countermeasure / out-of-bounds;
--   * counts repairs done strictly from real HP gained;
--   * triggers smoke / quick-repair gadgets only when damaged AND recently hit (never looping every 25 s for life);
--   * backs critically damaged ground armour (< 45% HP) briefly into smoke/cover when rear space is clear.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')

local VehicleRepair = {}

local REPAIR_START_FRAC = 0.60     -- start hold-to-self-repair below 60% real health
local REPAIR_STOP_FRAC = 0.98      -- stop once back near full health
local REPAIR_STALL_TIME = 8.0 -- s with no HP rise -> stop (covers 5.5-6.5 s heavy tank repair ring)
local REPAIR_STOP_SPEED = 0.15 -- m/s max ground hull speed before starting self-repair hold
local REPAIR_ROLL_ABORT_SPEED = 0.8 -- m/s ground hull speed during repair that indicates slope roll and aborts
local REPAIR_BRAKE_MIN_SPEED = 0.15 -- m/s along-hull speed threshold for active counter-throttle braking before repair
local REPAIR_BRAKE_MAX = 2.5 -- s max wait for ground hull to halt before deferring self-repair
local REPAIR_MAX_DUR = 18.0        -- hard safety cap per repair hold
local GROUND_SAFE_WAIT = 3.0       -- s since last hit before halting ground armour to repair
local PLANE_SAFE_WAIT = 2.5        -- s since last hit before holding in-flight self-repair
local REPAIR_DONE_CD = 12.0        -- s cooldown after a completed repair session
local REPAIR_ABORT_CD = 6.0        -- s backoff after combat / incoming-fire interruption
local REPAIR_NOHEAL_CD = 30.0      -- s backoff when a repair hold hit an attrition cap or produced no healing
local CAP_DROP_MARGIN = 25.0       -- HP drop below recorded attrition cap required before retrying repair

local GROUND_COUNTER_FRAC = 0.65   -- pop smoke / quick-repair when under fire below 65% HP
local PLANE_COUNTER_FRAC = 0.70    -- pop plane quick-repair / smoke when under fire below 70% HP
local COUNTER_HIT_WINDOW = 2.0     -- s after a hit during which countermeasures may trigger
local COUNTER_PULSE_DUR = 0.20     -- s per gadget1 / gadget2 pulse
local COUNTER_COOLDOWN = 25.0      -- s between smoke / quick-repair pulses
local COUNTER_REPAIR_GAP = 3.0     -- s after a pulse before a repair hold (both press EIAFireCountermeasure)

local GROUND_CRIT_FRAC = 0.45      -- critical health: brief rear reverse into smoke/cover when clear
local GROUND_RETREAT_DUR = 1.6     -- s gentle reverse into smoke/behind crest
local GROUND_RETREAT_CD = 12.0     -- s cooldown between critical-hit retreats

local ENTRY_TTL = 180.0            -- prune stale vehicle records after 3 minutes

local REAR_FLAGS = RayCastFlags and bit32 and bit32.bor(
    RayCastFlags.CheckDetailMesh or 0, RayCastFlags.DontCheckWater or 0,
    RayCastFlags.DontCheckRagdoll or 0, RayCastFlags.DontCheckCharacter or 0,
    RayCastFlags.DontCheckPhantoms or 0) or 0

local REAR_PROBE_INTERVAL = 0.25     -- s cache interval for rear-room raycast while retreating

local tracked = {}                 -- vehicleId -> state table

function VehicleRepair.Reset()
    tracked = {}
end

function VehicleRepair.IsRepairing(vehicleId)
    local s = vehicleId and tracked[vehicleId] or nil
    return s ~= nil and (s.repairing == true or (s.brakeWait or 0.0) > 0.0)
end

local function readHealth(entity)
    if not entity or not entity.isValid then
        return nil, nil, nil
    end
    local hp, max = entity.health, entity.maxHealth
    if hp and max and max > 0 then
        return hp, max, hp / max
    end
    return nil, nil, nil
end

local function hasRearRetreatRoom(v)
    if not v or not v.position or not v.forward or not RaycastManager or not RaycastManager.Raycast then
        return false
    end
    local fx, fz = v.forward.x, v.forward.z
    local fl = math.sqrt(fx * fx + fz * fz)
    if fl < 1e-3 then
        return false
    end
    local bx, bz = -fx / fl, -fz / fl
    local start = vector.create(v.position.x + bx * 3.8, v.position.y + 0.9, v.position.z + bz * 3.8)
    local finish = vector.create(start.x + bx * 4.5, start.y, start.z + bz * 4.5)
    return RaycastManager:Raycast(start, finish, REAR_FLAGS, 0.98) == nil
end

local function rearRetreatClear(s, v)
    local now = Clock.now
    if not s.rearProbeAt or (now - s.rearProbeAt) >= REAR_PROBE_INTERVAL then
        s.rearProbeAt = now
        s.rearClear = hasRearRetreatRoom(v)
    end
    return s.rearClear
end

local function getOrCreate(id, entity, hp)
    local s = tracked[id]
    if not s then
        s = {
            lastHp = hp,
            lastHitAt = -1e9,
            counterStartedAt = nil,
            counterCooldownUntil = 0.0,
            repairing = false,
            repairStartedAt = 0.0,
            repairStartHp = 0.0,
            repairBestHp = 0.0,
            repairLastRiseAt = 0.0,
            repairCooldownUntil = 0.0,
            repairCapHp = nil,
            brakeWait = 0.0,
            retreatElapsed = 0.0,
            retreatCooldown = 0.0,
            lastSeenAt = Clock.now,
            entity = entity,
        }
        tracked[id] = s
    elseif entity then
        s.entity = entity
    end
    s.lastSeenAt = Clock.now
    return s
end

-- Subscribed to TONGA's Vehicle:Damage(vehicle, damage, giver, isBullet, position).
-- Only stamps lastHitAt (ignoring friendly splash); actual damage & repair decisions read vehicle.health directly.
function VehicleRepair.OnVehicleDamage(vehicle, damage, giver, _isBullet, _position)
    if not vehicle or not damage or damage < 1 then
        return
    end
    local id = vehicle.uniqueId
    if not id then
        return
    end
    local known = Vehicles.Find(id)
    if giver and known and known.crewTeam ~= 0 and known.crewTeam == giver.teamId then
        return -- ignore friendly splash
    end
    local hp = readHealth(vehicle)
    local s = getOrCreate(id, vehicle, hp)
    s.lastHitAt = Clock.now
end

-- Prunes long-gone vehicles occasionally so `tracked` stays tiny.
local pruneAt = 0.0
local function maybePrune()
    local now = Clock.now
    if now < pruneAt then
        return
    end
    pruneAt = now + 30.0
    for id, s in pairs(tracked) do
        if now - s.lastSeenAt > ENTRY_TTL then
            tracked[id] = nil
        end
    end
end

-- Syncs real vehicle.health into state `s`, stamping lastHitAt on any real HP drop and clearing stale attrition caps.
local function syncHealth(s, hp)
    if s.lastHp and hp < s.lastHp - 0.5 then
        s.lastHitAt = Clock.now
    end
    if s.repairCapHp and (hp > s.repairCapHp + 20.0 or hp < s.repairCapHp - CAP_DROP_MARGIN) then
        s.repairCapHp = nil
    end
    s.lastHp = hp
end

-- Reads repair/smoke/countermeasure weapon ammo counts (via vehicle:GetWeaponAmmo) for live verification.
local function readGadgetAmmo(entity)
    if not entity or not entity.isValid or not entity.GetWeaponAmmo then
        return nil
    end
    local list = entity:GetWeaponAmmo()
    if type(list) ~= "table" then
        return nil
    end
    local parts = {}
    for _, w in ipairs(list) do
        local name = tostring(w.name or "")
        local low = name:lower()
        if low:find("repair", 1, true) or low:find("smoke", 1, true) or low:find("counter", 1, true)
            or low:find("emergency", 1, true) or low:find("flare", 1, true) then
            table.insert(parts, string.format("%s %d+%d", name, w.ammo or 0, w.spare or 0))
        end
    end
    return #parts > 0 and table.concat(parts, ", ") or nil
end

-- Drives a short countermeasure pulse: EIAFireCountermeasure + gadget1 (and gadget2 for ground armour only; planes
-- never press gadget2 because Pacific fighters carry bombs on gadget2).
local function tickCountermeasure(bot, s, triggerNow, hp, maxHp, statPrefix, label, allowGadget2)
    local now = Clock.now
    -- (Never during a repair hold: the pulse's EIAFireCountermeasure is the hold's key.)
    if not s.counterStartedAt and not s.repairing and triggerNow and now >= s.counterCooldownUntil then
        s.counterStartedAt = now
        s.counterCooldownUntil = now + COUNTER_COOLDOWN
        s.counterAmmoBefore = readGadgetAmmo(s.entity)
        Stats.Add(statPrefix .. "Countermeasures")
        Log.Limited("vehicle countermeasure", string.format("%s's %s popping smoke / quick-repair (hp %.0f/%.0f%s)",
            bot.name, label, hp, maxHp, s.counterAmmoBefore and (", gadgets: " .. s.counterAmmoBefore) or ""))
    end
    if s.counterStartedAt then
        local elapsed = now - s.counterStartedAt
        if elapsed <= COUNTER_PULSE_DUR then
            bot.action.countermeasure = true
            bot.action.gadget1 = true
        elseif allowGadget2 and elapsed <= COUNTER_PULSE_DUR * 2.0 + 0.08 then
            if elapsed >= COUNTER_PULSE_DUR + 0.08 then
                bot.action.gadget2 = true
            end
        else
            local ammoAfter = readGadgetAmmo(s.entity)
            if s.counterAmmoBefore and ammoAfter and ammoAfter ~= s.counterAmmoBefore then
                Stats.Add(statPrefix .. "CountermeasuresConfirmed")
                Log.Limited("vehicle countermeasure", string.format("%s's %s gadget fired [%s] -> [%s]",
                    bot.name, label, s.counterAmmoBefore, ammoAfter))
            end
            s.counterAmmoBefore = nil
            s.counterStartedAt = nil
            s.counterEndedAt = now
        end
    end
end

-- Ends an active self-repair hold, counting real HP gained and setting the appropriate cooldown / attrition cap.
local function finishRepair(bot, s, hp, maxHp, reason, detail, statPrefix, label, speed)
    local healed = math.max(0.0, math.max(hp, s.repairBestHp) - s.repairStartHp)
    local held = Clock.now - (s.repairStartedAt or Clock.now)
    local peakSpd = math.max(s.repairPeakSpeed or 0.0, speed or 0.0)
    local afterCounter = s.counterEndedAt and string.format("%.1fs", Clock.now - s.counterEndedAt) or "none"
    s.repairing = false
    s.repairPeakSpeed = 0.0
    if healed >= 1.0 then
        Stats.Add(statPrefix .. "RepairsDone")
        Stats.Add(statPrefix .. "RepairHpHealed", math.floor(healed + 0.5))
        Log.Limited("vehicle repair", string.format("%s's %s repaired %.0f -> %.0f / %.0f (+%.0f hp in %.1fs, %s%s)",
            bot.name, label, s.repairStartHp, hp, maxHp, healed, held, reason,
            detail and ("/" .. detail) or ""))
    elseif reason == "stalled" or reason == "maxtime" then
        Stats.Add(statPrefix .. "RepairsNoHeal")
        Log.Limited("vehicle repair", string.format("%s's %s repair hold produced no heal at %.0f / %.0f (held %.1fs, peakSpd %.1f m/s, afterCounter=%s, %s)",
            bot.name, label, hp, maxHp, held, peakSpd, afterCounter, reason))
    else
        Log.Limited("vehicle repair", string.format("%s's %s repair %s (%s) at %.0f -> %.0f / %.0f (held %.1fs, spd %.1f m/s)",
            bot.name, label, reason, detail or "unknown", s.repairStartHp, hp, maxHp, held, speed or 0.0))
    end
    if reason == "aborted" then
        Stats.Add(statPrefix .. "RepairsAborted")
        s.repairCooldownUntil = Clock.now + REPAIR_ABORT_CD
    elseif reason == "stalled" or reason == "maxtime" then
        if hp / maxHp < REPAIR_STOP_FRAC then
            s.repairCapHp = hp
        end
        s.repairCooldownUntil = Clock.now + REPAIR_NOHEAL_CD
    else
        s.repairCapHp = nil
        s.repairCooldownUntil = Clock.now + REPAIR_DONE_CD
    end
end

-- Runs the real-health hold-to-self-repair state machine. Returns true while actively holding self-repair.
local function tickSelfRepair(bot, s, hp, maxHp, frac, canRepair, abortWhy, safeWait, statPrefix, label, speed, checkRoll)
    local now = Clock.now
    if s.repairing then
        if speed and speed > (s.repairPeakSpeed or 0.0) then
            s.repairPeakSpeed = speed
        end
        local hitDuring = hp < s.repairBestHp - 2.0 or s.lastHitAt > s.repairStartedAt + 0.25
        local rolling = checkRoll and speed ~= nil and speed > REPAIR_ROLL_ABORT_SPEED
        if hitDuring or not canRepair or rolling then
            local detail = hitDuring and "hit" or (not canRepair and (abortWhy or "blocked")) or "rolling"
            finishRepair(bot, s, hp, maxHp, "aborted", detail, statPrefix, label, speed)
            return false
        end
        if hp > s.repairBestHp + 0.5 then
            s.repairBestHp = hp
            s.repairLastRiseAt = now
        end
        if frac >= REPAIR_STOP_FRAC then
            finishRepair(bot, s, hp, maxHp, "full", nil, statPrefix, label, speed)
            return false
        end
        if now - s.repairLastRiseAt >= REPAIR_STALL_TIME then
            finishRepair(bot, s, hp, maxHp, "stalled", nil, statPrefix, label, speed)
            return false
        end
        if now - s.repairStartedAt >= REPAIR_MAX_DUR then
            finishRepair(bot, s, hp, maxHp, "maxtime", nil, statPrefix, label, speed)
            return false
        end
        bot.action.selfRepair = true
        return true
    end

    if not canRepair or frac >= REPAIR_START_FRAC or now < s.repairCooldownUntil then
        return false
    end
    if now - s.lastHitAt < safeWait or now - (s.counterEndedAt or -1e9) < COUNTER_REPAIR_GAP then
        return false
    end
    if s.repairCapHp and hp >= s.repairCapHp - CAP_DROP_MARGIN then
        return false
    end
    s.repairing = true
    s.repairStartedAt = now
    s.repairStartHp = hp
    s.repairBestHp = hp
    s.repairLastRiseAt = now
    s.repairPeakSpeed = speed or 0.0
    Stats.Add(statPrefix .. "RepairsStarted")
    Log.Limited("vehicle repair", string.format("%s's %s starting self-repair at %.0f / %.0f (%.0f%%, spd %.2f m/s)",
        bot.name, label, hp, maxHp, frac * 100.0, speed or 0.0))
    bot.action.selfRepair = true
    return true
end

-- Ground armoured vehicle (tank / LVT / halftrack / armoured car): countermeasures, critical retreat, and self-repair.
-- Returns true while actively retreating or halted for self-repair (caller yields throttle/turn to the maneuver).
-- `hullTurnNeeded`: true when a fixed gun needs hull rotation; `closeThreat`: true for enemy armour or close targets.
function VehicleRepair.UpdateGround(bot, v, d, deltaTime, hullTurnNeeded, outsideBounds, closeThreat)
    maybePrune()
    if not v or not v.armour or not bot.player.inVehicle then
        return false
    end
    local hp, maxHp, frac = readHealth(v.entity)
    if not hp then
        return false
    end
    local s = tracked[v.id]
    if not s then
        if frac >= 0.995 then
            return false
        end
        s = getOrCreate(v.id, v.entity, hp)
    else
        s.entity = v.entity
        s.lastSeenAt = Clock.now
    end
    syncHealth(s, hp)

    local shortType = d.typeName or s.shortType
    if not shortType then
        shortType = (v.type or "?"):match("[^/]+$") or "?"
        s.shortType = shortType
    end
    local sinceHit = Clock.now - s.lastHitAt
    local underFire = sinceHit < COUNTER_HIT_WINDOW
    tickCountermeasure(bot, s, underFire and frac < GROUND_COUNTER_FRAC, hp, maxHp, "veh", shortType, true)

    local speed = math.sqrt((v.velocityX or 0.0) ^ 2 + (v.velocityZ or 0.0) ^ 2)

    -- Critically damaged under fire (0.4-3.0 s since hit, clear rear room): back up briefly into smoke / behind crest.
    if not outsideBounds and frac < GROUND_CRIT_FRAC and sinceHit >= 0.4 and sinceHit < 3.0 and (s.retreatCooldown or 0) <= Clock.now then
        s.brakeWait = 0.0
        if s.repairing then
            finishRepair(bot, s, hp, maxHp, "aborted", "retreat", "veh", shortType, speed)
        end
        if (s.retreatElapsed or 0) == 0 then
            s.rearProbeAt = nil -- fresh probe at start of each retreat
        end
        if (s.retreatElapsed or 0) > 0 or rearRetreatClear(s, v) then
            if (s.retreatElapsed or 0) == 0 then
                Stats.Add("vehRepairRetreats")
            end
            s.retreatElapsed = (s.retreatElapsed or 0.0) + deltaTime
            if s.retreatElapsed <= GROUND_RETREAT_DUR and rearRetreatClear(s, v) then
                bot.move.forward, bot.move.turn = -0.78, 0.0
                d.stuckTimer, d.progressTimer = 0.0, 0.0
                return true
            else
                s.retreatElapsed = 0.0
                s.retreatCooldown = Clock.now + GROUND_RETREAT_CD
            end
        end
    elseif (s.retreatElapsed or 0) > 0 then
        s.retreatElapsed = 0.0
    end

    -- Ground self-repair: brake to a near-full stop inside the combat area and hold fire/reload during the cycle
    -- (EIAFire resets the self-repair ring in BFV, while turret tracking / sightlines alone do not).
    local abortWhy = outsideBounds and "outside"
        or hullTurnNeeded and "hullTurn"
        or closeThreat and "closeThreat"
        or s.counterStartedAt ~= nil and "counter"
        or nil
    local canRepair = abortWhy == nil
    local eligibleToStart = canRepair and not s.repairing and frac < REPAIR_START_FRAC
        and Clock.now >= s.repairCooldownUntil
        and Clock.now - s.lastHitAt >= GROUND_SAFE_WAIT
        and Clock.now - (s.counterEndedAt or -1e9) >= COUNTER_REPAIR_GAP
        and not (s.repairCapHp and hp >= s.repairCapHp - CAP_DROP_MARGIN)
    if eligibleToStart and speed > REPAIR_STOP_SPEED then
        s.brakeWait = (s.brakeWait or 0.0) + deltaTime
        if s.brakeWait <= REPAIR_BRAKE_MAX then
            local brakeForward = 0.0
            if v.forward then
                local fl = math.sqrt(v.forward.x * v.forward.x + v.forward.z * v.forward.z)
                if fl > 1e-3 then
                    local along = ((v.velocityX or 0.0) * v.forward.x + (v.velocityZ or 0.0) * v.forward.z) / fl
                    if along > REPAIR_BRAKE_MIN_SPEED then
                        brakeForward = -1.0
                    elseif along < -REPAIR_BRAKE_MIN_SPEED then
                        brakeForward = 1.0
                    end
                end
            end
            bot.move.forward = brakeForward
            bot.move.turn = 0.0
            bot.move.strafe = 0.0
            bot.action.fire = false
            bot.action.reload = false
            d.stuckTimer = 0.0
            d.progressTimer = 0.0
            return true
        end
        s.brakeWait = 0.0
        s.repairCooldownUntil = Clock.now + REPAIR_ABORT_CD
        Stats.Add("vehRepairBrakeTimeouts")
        Log.Limited("veh repair brake", string.format("vehicle repair: %s's %s could not brake below %.2f m/s in %.1f s (speed %.2f m/s) - deferred",
            bot.name, shortType, REPAIR_STOP_SPEED, REPAIR_BRAKE_MAX, speed))
        return false
    end
    s.brakeWait = 0.0
    if tickSelfRepair(bot, s, hp, maxHp, frac, canRepair, abortWhy, GROUND_SAFE_WAIT, "veh", shortType, speed, true) then
        bot.move.forward = 0.0
        bot.move.turn = 0.0
        bot.move.strafe = 0.0
        bot.action.fire = false
        bot.action.reload = false
        d.stuckTimer = 0.0
        d.progressTimer = 0.0
        return true
    end

    return false
end

-- Plane defensive quick-repair / smoke pulse & in-flight self-repair during safe cruise (never during dive/fire/bomb/pull-up).
function VehicleRepair.UpdatePlane(bot, f, deltaTime, safeCruise)
    maybePrune()
    if not f or not f.vehicle or not f.vehicle.isValid then
        return false
    end
    local hp, maxHp, frac = readHealth(f.vehicle)
    if not hp then
        return false
    end
    local id = f.vehicle.uniqueId
    if not id then
        return false
    end
    local s = tracked[id]
    if not s then
        if frac >= 0.995 then
            return false
        end
        s = getOrCreate(id, f.vehicle, hp)
    else
        s.entity = f.vehicle
        s.lastSeenAt = Clock.now
    end
    syncHealth(s, hp)

    local shortType = f.short or "plane"
    local sinceHit = Clock.now - s.lastHitAt
    local underFire = sinceHit < COUNTER_HIT_WINDOW
    if safeCruise and not f.press then
        tickCountermeasure(bot, s, underFire and frac < PLANE_COUNTER_FRAC, hp, maxHp, "plane", shortType, false)
    end

    local abortWhy = (not safeCruise) and "unsafeCruise"
        or f.press and "bombPress"
        or s.counterStartedAt ~= nil and "counter"
        or nil
    local canRepair = abortWhy == nil
    return tickSelfRepair(bot, s, hp, maxHp, frac, canRepair, abortWhy, PLANE_SAFE_WAIT, "plane", shortType, nil, false)
end

return VehicleRepair
