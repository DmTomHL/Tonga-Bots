-- Cover in a fight: hurt, pinned down or starting a fight at 12-70 m, a bot moves to a nearby spot with something in
-- front of it and peeks over it (waist-high) or side-steps round it (a corner), ducking to reload or when pressed.
-- Done when pushed 2 m off it or after 15 s.

local Log = require('../Log')
local Stats = require('../Stats')
local Aiming = require('Aiming')
local Perception = require('Perception')
local Steering = require('../Movement/Steering')
local Water = require('../Movement/Water')
local Rush = require('../Objectives/Rush')

local Cover = {}

-- (Steering.lua's obstacle flags: static geometry and props, not soldiers, water or ragdolls)
local FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- A hit in the last 2% of a probe counts as none.
local PROBE_REACH = 0.98

local function hits(from, to)
    return RaycastManager:RaycastHits(FLAGS, from, to, PROBE_REACH) ~= false
end

-- Candidates: 0.7 m behind what waist-high rays in 24 directions hit within 8 m, then rings at 2-8 m; nearest first.
-- Returns spot, sideX, sideZ (unit side-step round a corner; 0, 0 for waist-high cover), or nil.
function Cover.Find(feet, enemyChest)
    local x, y, z = feet.x, feet.y, feet.z
    local ex, ez = enemyChest.x - x, enemyChest.z - z
    local el = math.max(math.sqrt(ex * ex + ez * ez), 1e-3)
    local candidates = {}
    local waist = vector.create(x, y + 0.8, z)
    for k = 0, 23 do
        local angle = k * 0.2618
        local hit = RaycastManager:Raycast(waist, waist + vector.create(math.cos(angle) * 8, 0, math.sin(angle) * 8), FLAGS, PROBE_REACH)
        if hit and hit.normal.y < 0.65 then -- (not walkable ground rising)
            local ux, uz = enemyChest.x - hit.position.x, enemyChest.z - hit.position.z
            local ul = math.max(math.sqrt(ux * ux + uz * uz), 1e-3)
            local px, pz = hit.position.x - ux / ul * 0.7, hit.position.z - uz / ul * 0.7
            table.insert(candidates, { x = px, z = pz, d = math.sqrt((px - x) ^ 2 + (pz - z) ^ 2) })
        end
    end
    for _, radius in ipairs({ 2.0, 3.5, 5.5, 8.0 }) do
        for k = 0, 11 do
            local angle = k * 0.5236
            table.insert(candidates, { x = x + math.cos(angle) * radius, z = z + math.sin(angle) * radius, d = radius + 0.01 })
        end
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)
    for _, c in ipairs(candidates) do
        local cdx, cdz = c.x - x, c.z - z
        local cl = math.sqrt(cdx * cdx + cdz * cdz)
        -- Not far toward the enemy (a sandbag 3 m in front is fine), nor where the bot already stands.
        if cl >= 0.5 and cl <= 8.5 and not ((cdx / cl) * (ex / el) + (cdz / cl) * (ez / el) > 0.5 and cl > 4) then
            local spot = NavMesh:Snap(vector.create(c.x, y, c.z))
            if not spot or math.abs(spot.y - y) > 1.2 or math.sqrt((spot.x - c.x) ^ 2 + (spot.z - c.z) ^ 2) > 1.0 then
                Stats.Add("coverRejectOffMesh")
            else
                local sx, sz = enemyChest.x - spot.x, enemyChest.z - spot.z
                local sl = math.max(math.sqrt(sx * sx + sz * sz), 1e-3)
                local crouchEye = spot + vector.create(0, 1.0, 0)
                local standEye = spot + vector.create(0, 1.6, 0)
                local inFront, overIt = RaycastManager:RaycastHits(FLAGS, crouchEye,
                    crouchEye + vector.create(sx / sl * 2.5, 0, sz / sl * 2.5), standEye, enemyChest, PROBE_REACH)
                if inFront == false then
                    Stats.Add("coverRejectNoCover") -- nothing close in front: not cover
                else
                    local sideX, sideZ = 0.0, 0.0
                    local usable = overIt == false
                    if not usable then
                        -- A wall: a corner if a side-step of 1.2 m (across the line to the enemy) sees round it.
                        for _, sign in ipairs({ 1.0, -1.0 }) do
                            local px, pz = -sz / sl * sign, sx / sl * sign
                            local stepEye = standEye + vector.create(px * 1.2, 0, pz * 1.2)
                            if not hits(standEye, stepEye) and not hits(stepEye, enemyChest)
                                and NavMesh:CanGoStraight(spot, vector.create(stepEye.x, spot.y, stepEye.z)) then
                                sideX, sideZ, usable = px, pz, true
                                break
                            end
                        end
                    end
                    if not usable then
                        Stats.Add("coverRejectNoPeek") -- can't see over it or round it
                    elseif not NavMesh:CanGoStraight(feet, spot) then
                        Stats.Add("coverRejectNotStraight")
                    else
                        return spot, sideX, sideZ
                    end
                end
            end
        end
    end
    return nil
end

-- Walks straight toward point (a cover spot, a side-step) on the body's own rows so the aim stays put. False once there.
local function stepToward(bot, transform, point)
    local feet = transform.trans
    local dx, dz = point.x - feet.x, point.z - feet.z
    local d = math.sqrt(dx * dx + dz * dz)
    local f, r = transform.forward, transform.right
    local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
    if d < 0.35 or rowF < 1e-3 or rowR < 1e-3 then
        return false
    end
    if not Water.InWater(feet.x, feet.y, feet.z) and Water.IsWaterAt(point.x, feet.y, point.z) then
        return false -- not into the water
    end
    bot.move.forward = (dx * f.x + dz * f.z) / (d * rowF)
    bot.move.strafe = -(dx * r.x + dz * r.z) / (d * rowR) -- (strafe is against the right row)
    bot.move.sprint = false
    return true
end

function Cover.NewState()
    return { active = false, cooldown = 0.0, spot = nil, sideX = 0.0, sideZ = 0.0, timer = 0.0, stay = 0.0, duck = 0.0, peek = 0.0,
        forFight = false, engagedId = nil }
end

-- Each fighting tick, after firing: overrides move and stance while it has cover. health 0..1; armed: an own Rush
-- objective is armed within 120 m (no new cover, the bot pushes to it). Returns true while in charge.
function Cover.Update(bot, combat, transform, target, aim, health, reloading, armed, deltaTime)
    local c = bot.cover
    c.cooldown -= deltaTime
    local feet = transform.trans
    local range = aim.distance
    local pressed = health < 0.6 or combat.suppression > 0.5
    -- Hurt, pinned down, or a new fight (combat.engageCover, set by Firing): get behind cover before trading shots.
    if not c.active and not armed and not bot.move.prone and c.cooldown <= 0 and range > 12 and range < 70
        and (pressed or combat.engageCover) then
        c.cooldown = 4.0
        c.forFight = not pressed
        combat.engageCover = false
        Stats.Add("coverSearches")
        if c.forFight then
            Stats.Add("coverEngageSearches")
        end
        local chest = target.position + vector.create(0, Perception.ChestHeight(target.pose), 0)
        local spot, sideX, sideZ = Cover.Find(feet, chest)
        if spot then
            Stats.Add("coverFound")
            if sideX ~= 0 or sideZ ~= 0 then
                Stats.Add("coverCorners")
            end
            c.active, c.spot, c.sideX, c.sideZ = true, spot, sideX, sideZ
            c.timer, c.stay, c.duck, c.peek = 6.0, 0.0, 0.0, 0.0
        end
        Log.Limited("cover", string.format("%s %s at %.0f m from its enemy - %s", bot.name,
            health < 0.6 and string.format("hurt (%d%%)", math.floor(health * 100)) or c.forFight and "new fight" or "pinned down", range,
            spot and string.format("taking %s cover %.1f m away", (sideX ~= 0 or sideZ ~= 0) and "corner" or "waist-high",
                math.sqrt((spot.x - feet.x) ^ 2 + (spot.z - feet.z) ^ 2)) or "no cover within 8 m"))
    end
    if not c.active then
        return false
    end
    local toSpot = math.sqrt((c.spot.x - feet.x) ^ 2 + (c.spot.z - feet.z) ^ 2)
    if c.stay <= 0 and toSpot > 0.8 then
        -- Getting there, still aimed at the enemy and firing (the move is short) - on the push's own path.
        c.timer -= deltaTime
        if c.timer <= 0 or not Rush.PushTo(bot, transform, c.spot, deltaTime) then
            if c.timer <= 0 then
                c.active = false
                Rush.StopPushing(bot)
                Stats.Add("coverTimeouts")
            end
        end
        bot.wantCrouch = false
        combat.proneHold = 0
        bot.move.prone = false
        return true
    end
    if toSpot > 2.0 or c.stay > 15 then
        c.active, c.cooldown = false, 6.0 -- pushed off it, or held long enough
        return false
    end
    if c.stay <= 0 then
        Stats.Add("coverReached")
        Rush.StopPushing(bot)
    end
    c.stay += deltaTime
    Stats.Add("coverTicks")
    bot.move.forward, bot.move.strafe, bot.move.prone = 0, 0, false
    combat.proneHold = 0
    Steering.Hold(bot) -- (holding on purpose: not stuck)
    -- Up and fighting (peek) 2-4 s, then down behind it 1.5-3 s - always to reload, and while hurt or pinned down.
    c.peek -= deltaTime
    if c.duck > 0 then
        c.duck -= deltaTime
        bot.action.fire = false
        combat.burstShotsLeft = 0
        if c.duck <= 0 then
            c.peek = 2 + math.random() * 2
            Stats.Add("coverPeeks")
        end
    elseif reloading or (c.peek <= 0 and (health < 0.8 or combat.suppression > 0.3)) then
        c.duck = 1.5 + math.random() * 1.5
        Stats.Add("coverDucks")
    elseif c.peek <= 0 and c.forFight then
        c.peek = 2 + math.random() * 2 -- taken for the fight: another peek while the enemy is in view
    elseif c.peek <= 0 then
        c.active, c.cooldown = false, 6.0
        return false
    end
    local corner = c.sideX ~= 0 or c.sideZ ~= 0
    -- Waist-high: duck = crouch. Corner: duck = step back behind the wall (HoldHidden does the step out).
    bot.wantCrouch = c.duck > 0 and not corner
    if corner and c.duck > 0 then
        stepToward(bot, transform, c.spot)
    end
    return true
end

-- In cover with the enemy out of sight: stay ducked, watch where it was, peek once the duck is over. False when cover
-- is given up (2 m off, 15 s on it, or up 3 s with nothing in view). Keeps a duck from walking the bot out into the open.
function Cover.HoldHidden(bot, combat, transform, me, deltaTime)
    local c = bot.cover
    local feet = transform.trans
    if math.sqrt((c.spot.x - feet.x) ^ 2 + (c.spot.z - feet.z) ^ 2) > 2.0 then
        return false
    end
    c.stay += deltaTime
    if c.duck > 0 then
        c.duck -= deltaTime
        bot.wantCrouch = true
        if c.duck <= 0 then
            c.peek = 2 + math.random() * 2
            Stats.Add("coverPeeks")
        end
    else
        c.peek -= deltaTime
        bot.wantCrouch = false -- peeking: up over the cover (or out round the corner, below)
        if c.peek <= -3 then
            return false -- up a while and still nothing in view: the fight moved on
        end
    end
    if c.stay > 15 then
        return false
    end
    if combat.lastSeen then
        Aiming.Watch(bot, me, combat.lastSeen, deltaTime)
    end
    bot.move.forward, bot.move.strafe, bot.move.prone = 0, 0, false
    if c.sideX ~= 0 or c.sideZ ~= 0 then
        -- A corner: peek by side-stepping out of it, duck by stepping back in.
        if c.duck > 0 then
            stepToward(bot, transform, c.spot)
        else
            stepToward(bot, transform, c.spot + vector.create(c.sideX * 1.2, 0, c.sideZ * 1.2))
        end
    end
    bot.steer.progressMark = nil -- holding cover is not "stuck"
    Stats.Add("coverHiddenTicks")
    return true
end

return Cover
